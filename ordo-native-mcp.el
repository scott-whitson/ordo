;;; ordo-native-mcp.el --- native loop: the MCP client -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; A Claude session gets its outside tools from the agent program's
;; own MCP client.  A native session runs no agent program, so ordo is
;; the client: this file starts each server of `ordo-session-mcp-servers'
;; over stdio, lists its tools, and calls one when the model asks.
;;
;; The framing is ACP's, one JSON object per line, so the connection is
;; `ordo-acp-connection' rather than a second copy of it.  MCP handshakes
;; with `initialize' before it lists tools; only `initialize', `tools/list'
;; and `tools/call' are used, and a server's own request is refused (part
;; 2's non-goals).
;;
;; A tool is offered to the model as `mcp__<server>__<tool>', the name
;; Claude Code uses, so instructions and habits carry over.  A
;; character a provider may refuse is replaced, and a name longer than
;; `ordo-native-mcp--name-max' is cut and marked with a hash of what it
;; was; each offered name maps back to the server's own tool name.
;;
;; Servers start in the background and the first prompt waits for them
;; (`ordo-native-mcp-wait'), so a slow server delays the session instead
;; of being lost.  They stop when the session stops.  The design is
;; docs/design/2026-12-11-native-loop-part-2-mcp.md.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'jsonrpc)
(require 'ordo-session)
(require 'ordo-acp)
(require 'ordo-acp-connection)

;; The tool list and the secret-free environment belong to the permission
;; rule's file, which loads this one; requiring it back would be a cycle.
(declare-function ordo-native-tools--environment "ordo-native-tools" ())
(declare-function ordo-native-tools--names "ordo-native-tools" ())
(defvar ordo-native-tools-crew-tools)
(defvar ordo-version)                    ; ordo.el, which loads this file's callers

(defconst ordo-native-mcp--protocol-version "2024-11-05"
  "The MCP protocol version ordo asks a server for.
A server answers with the version it supports, and ordo takes what it
answers: ordo's own server answers this one whatever it is asked.")

(defconst ordo-native-mcp--startup-timeout 10
  "Seconds the first prompt waits for a server to list its tools.
A server that misses it is left out for the session, with one notice.")

(defconst ordo-native-mcp--call-timeout 120
  "Seconds a `tools/call' may run before its result is an error.")

(defconst ordo-native-mcp--name-max 64
  "The longest tool name a provider is asked to accept.")

;;;; State

(cl-defstruct (ordo-native-mcp--server
               (:constructor ordo-native-mcp--server-create))
  "One MCP server of a native session.
NAME, COMMAND, ARGS, ENV and TRUST are its entry in
`ordo-session-mcp-servers'.  PROCESS and CONNECTION are its stdio
process and the JSON-RPC connection over it, both nil once it stops.
TOOLS are the tools it listed, as (:full NAME :tool NAME :description
TEXT :schema PLIST).  LISTED is non-nil once `tools/list' has answered,
and WHY, when non-nil, is why the server was left out."
  name command args env trust process connection tools listed why)

(defun ordo-native-mcp--servers (session)
  "Return SESSION's MCP servers, each an `ordo-native-mcp--server'."
  (plist-get (ordo-session-state session) :mcp))

(defun ordo-native-mcp--set-servers (session servers)
  "Make SERVERS session SESSION's MCP servers."
  (setf (ordo-session-state session)
        (plist-put (ordo-session-state session) :mcp servers)))

(defun ordo-native-mcp-servers (session)
  "Return the MCP server entries SESSION starts, in configuration order.
That is SESSION's own list, else `ordo-session-mcp-servers', minus the
servers that cannot start, each said once
\(`ordo-acp--usable-mcp-servers').  A native crew member's own list
already leaves out the crew's server (part 1)."
  (ordo-acp--usable-mcp-servers (or (ordo-session-mcp-servers session)
                                    ordo-session-mcp-servers)))

;;;; Names

(defun ordo-native-mcp--clean (text)
  "Return TEXT with every character a provider may refuse replaced by `_'."
  (replace-regexp-in-string "[^A-Za-z0-9_-]" "_" text))

(defun ordo-native-mcp--full-name (server tool)
  "Return the name SERVER's TOOL is offered to the model as.
It is `mcp__<server>__<tool>', cleaned, and cut to
`ordo-native-mcp--name-max' with a hash of the whole when it is longer."
  (let ((full (concat "mcp__" (ordo-native-mcp--clean server) "__"
                      (ordo-native-mcp--clean tool))))
    (if (<= (length full) ordo-native-mcp--name-max)
        full
      (concat (substring full 0 (- ordo-native-mcp--name-max 9))
              "_" (substring (secure-hash 'md5 full) 0 8)))))

(defun ordo-native-mcp--reserved-p (name)
  "Return non-nil when NAME is already one of ordo's own tool names."
  (or (member name (ordo-native-tools--names))
      (member name ordo-native-tools-crew-tools)))

(defun ordo-native-mcp--collide (session server)
  "Drop SERVER's tools from SESSION when another server already offers the name.
A name that is one of ordo's own is dropped too, which cannot happen
while every MCP name begins `mcp__'; the check is here so that it stays
true.  Each dropped name is said once."
  (let ((taken (cl-loop for other in (ordo-native-mcp--servers session)
                        unless (eq other server)
                        append (mapcar (lambda (tool) (plist-get tool :full))
                                       (ordo-native-mcp--server-tools other)))))
    (setf (ordo-native-mcp--server-tools server)
          (cl-remove-if
           (lambda (tool)
             (let ((full (plist-get tool :full)))
               (when (or (member full taken) (ordo-native-mcp--reserved-p full))
                 (message "ordo-native: leaving out the MCP tool %s of %s: %s is already a tool name"
                          (plist-get tool :tool) (ordo-native-mcp--server-name server) full)
                 t)))
           (ordo-native-mcp--server-tools server)))))

;;;; Starting

(defun ordo-native-mcp--environment (server)
  "Return the environment SERVER's process gets.
That is Emacs's own with the secret-looking names removed
\(`ordo-native-tools--environment'), then SERVER's own `:env' entries,
which win because the first of two entries for a name is the one used."
  (append (mapcar (lambda (kv) (format "%s=%s" (car kv) (cdr kv)))
                  (ordo-native-mcp--server-env server))
          (ordo-native-tools--environment)))

(defun ordo-native-mcp--request (_conn method _params)
  "Refuse a request from an MCP server, METHOD naming it.
Part 2 calls `initialize', `tools/list' and `tools/call', and serves
nothing: sampling and roots are what this refuses."
  (jsonrpc-error "ordo-native: Does not serve %s" method))

(defun ordo-native-mcp--kill (server)
  "Stop SERVER's process, if it has one, and forget its connection.
The buffers `jsonrpc.el' made for it go with it."
  (when-let* ((proc (ordo-native-mcp--server-process server)))
    (when (process-live-p proc) (delete-process proc))
    (ordo-acp-connection-kill-buffers proc))
  (setf (ordo-native-mcp--server-process server) nil
        (ordo-native-mcp--server-connection server) nil))

(defun ordo-native-mcp--give-up (server why)
  "Leave SERVER out because WHY, and say so once.
The first reason stands: killing the process makes jsonrpc report the
requests still in flight as failed, which would otherwise overwrite it."
  (unless (ordo-native-mcp--server-why server)
    (setf (ordo-native-mcp--server-why server) why)
    (ordo-native-mcp--kill server)
    (message "ordo-native: leaving out the MCP server %s: %s"
             (ordo-native-mcp--server-name server) why)))

(defun ordo-native-mcp--start-one (session entry)
  "Start one configured ENTRY for SESSION, and return its server record.
A server that cannot start carries WHY instead of a process."
  (let ((server (ordo-native-mcp--server-create
                 :name (plist-get entry :name)
                 :command (plist-get entry :command)
                 :args (plist-get entry :args)
                 :env (plist-get entry :env)
                 :trust (plist-get entry :trust))))
    (condition-case err
        (let* ((name (format "ordo-mcp %s %s"
                             (ordo-native-mcp--server-name server)
                             (ordo-session-id session)))
               ;; `jsonrpc.el' finds a connection's stderr by this exact
               ;; name, and a server that logs to a mixed stderr would
               ;; corrupt the JSON-RPC stream.
               (stderr (get-buffer-create (format "*%s stderr*" name)))
               (default-directory (file-name-as-directory (ordo-session-project session)))
               ;; `make-process' has no environment argument: the
               ;; subprocess takes `process-environment' as it is bound
               ;; here.
               (process-environment (ordo-native-mcp--environment server))
               (proc (condition-case err
                         (make-process
                          :name name
                          :command (cons (ordo-native-mcp--server-command server)
                                         (ordo-native-mcp--server-args server))
                          :connection-type 'pipe :noquery t
                          :coding 'binary
                          :stderr stderr)
                       (error (kill-buffer stderr)
                              (signal (car err) (cdr err))))))
          (setf (ordo-native-mcp--server-process server) proc
                (ordo-native-mcp--server-connection server)
                (make-instance 'ordo-acp-connection
                               :name name
                               :process proc
                               :events-buffer-config '(:size 0)
                               :request-dispatcher #'ordo-native-mcp--request
                               :notification-dispatcher #'ignore
                               :on-shutdown
                               (lambda (_conn)
                                 (setf (ordo-native-mcp--server-connection server) nil)
                                 ;; After the sentinel's last line.  The
                                 ;; stderr of a server that died says why,
                                 ;; and stays until the server is stopped.
                                 (ordo-acp-connection-kill-buffers proc t))))
          (ordo-native-mcp--initialize session server))
      (error (ordo-native-mcp--give-up server (error-message-string err))))
    server))

(defun ordo-native-mcp--initialize (session server)
  "Handshake with SERVER for SESSION, then ask it for its tools."
  (jsonrpc-async-request
   (ordo-native-mcp--server-connection server) "initialize"
   (list :protocolVersion ordo-native-mcp--protocol-version
         :capabilities (list)
         :clientInfo (list :name "ordo" :version (or (bound-and-true-p ordo-version) "0")))
   :timeout ordo-native-mcp--startup-timeout
   :timeout-fn (lambda () (ordo-native-mcp--give-up server "it did not answer initialize"))
   :error-fn (lambda (err)
               (ordo-native-mcp--give-up
                server (format "initialize failed: %s" (plist-get err :message))))
   :success-fn
   (lambda (_result)
     ;; A server that has been given up on by the wait has no connection.
     (when (ordo-native-mcp--server-connection server)
       (jsonrpc-notify (ordo-native-mcp--server-connection server)
                       "notifications/initialized" nil)
       (ordo-native-mcp--list-tools session server)))))

(defun ordo-native-mcp--list-tools (session server)
  "Ask SERVER for its tools, and keep them for SESSION under offered names."
  (jsonrpc-async-request
   (ordo-native-mcp--server-connection server) "tools/list" nil
   :timeout ordo-native-mcp--startup-timeout
   :timeout-fn (lambda () (ordo-native-mcp--give-up server "it did not answer tools/list"))
   :error-fn (lambda (err)
               (ordo-native-mcp--give-up
                server (format "tools/list failed: %s" (plist-get err :message))))
   :success-fn
   (lambda (result)
     (setf (ordo-native-mcp--server-tools server)
           (cl-loop for tool across (or (plist-get result :tools) [])
                    for name = (plist-get tool :name)
                    when (stringp name)
                    collect (list :full (ordo-native-mcp--full-name
                                         (ordo-native-mcp--server-name server) name)
                                  :tool name
                                  :description (plist-get tool :description)
                                  :schema (plist-get tool :inputSchema)))
           (ordo-native-mcp--server-listed server) t)
     (ordo-native-mcp--collide session server))))

(defun ordo-native-mcp-start (session)
  "Start SESSION's MCP servers in the background, and return them.
Each gets the environment the configuration gives it, and is asked for
its tool list.  Servers already started are left alone, so a start and a
resume both work."
  (unless (ordo-native-mcp--servers session)
    (ordo-native-mcp--set-servers
     session
     (mapcar (lambda (entry) (ordo-native-mcp--start-one session entry))
             (ordo-native-mcp-servers session))))
  (ordo-native-mcp--servers session))

(defun ordo-native-mcp-stop (session)
  "Stop SESSION's MCP servers, and forget them."
  (dolist (server (ordo-native-mcp--servers session))
    (ordo-native-mcp--kill server))
  (ordo-native-mcp--set-servers session nil))

(defun ordo-native-mcp--pending (session)
  "Return SESSION's servers that have not listed their tools yet."
  (cl-remove-if (lambda (server)
                  (or (ordo-native-mcp--server-listed server)
                      (ordo-native-mcp--server-why server)
                      (null (ordo-native-mcp--server-connection server))))
                (ordo-native-mcp--servers session)))

(defun ordo-native-mcp-wait (session)
  "Wait until every MCP server of SESSION has listed its tools, or a bound.
The bound is `ordo-native-mcp--startup-timeout' seconds.  A server that
misses it is left out for the session, with one notice.  A session whose
servers have all answered returns at once."
  (let ((deadline (+ (float-time) ordo-native-mcp--startup-timeout)))
    (while (and (ordo-native-mcp--pending session) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (dolist (server (ordo-native-mcp--pending session))
      (ordo-native-mcp--give-up server "it did not list its tools in time"))))

;;;; Tools

(defun ordo-native-mcp-definitions (session)
  "Return SESSION's MCP tools as OpenAI tool definitions, in a list."
  (cl-loop for server in (ordo-native-mcp--servers session)
           append (cl-loop for tool in (ordo-native-mcp--server-tools server)
                           collect
                           (list :type "function"
                                 :function
                                 (list :name (plist-get tool :full)
                                       :description (or (plist-get tool :description) "")
                                       :parameters (or (plist-get tool :schema)
                                                       (list :type "object")))))))

(defun ordo-native-mcp--find (session tool)
  "Return (SERVER . REAL-NAME) for MCP TOOL of SESSION, or nil."
  (cl-loop for server in (ordo-native-mcp--servers session)
           for entry = (cl-find tool (ordo-native-mcp--server-tools server)
                                :key (lambda (tool-entry) (plist-get tool-entry :full))
                                :test #'equal)
           when entry return (cons server (plist-get entry :tool))))

(defun ordo-native-mcp-trusted-p (session tool)
  "Return non-nil when TOOL is an MCP tool of a trusted server of SESSION.
A server is trusted when its `ordo-session-mcp-servers' entry carries
`:trust t' (Scott, 2026-12-11): its tools then run without asking in
every mode, ask included.  Anything else, an unknown tool among them,
asks, because the answer is only ever used to skip a question."
  (when-let* ((found (ordo-native-mcp--find session tool)))
    (ordo-native-mcp--server-trust (car found))))

(defun ordo-native-mcp--item (item)
  "Return ITEM, one item of an MCP tool result, as one line of text.
A text item is its text; anything else is described, because the model
can read text and not a picture or a file handle."
  (pcase (plist-get item :type)
    ("text" (plist-get item :text))
    ("image" (format "[image %s, %s bytes]"
                     (or (plist-get item :mimeType) "unknown type")
                     (length (or (plist-get item :data) ""))))
    ("audio" (format "[audio %s]" (or (plist-get item :mimeType) "unknown type")))
    ("resource" (format "[resource %s]"
                        (or (plist-get (plist-get item :resource) :uri) "unknown")))
    (_ (format "[%s]" (or (plist-get item :type) "unknown")))))

(defun ordo-native-mcp--text (result)
  "Return the text of RESULT, an MCP tool result, as a string."
  (string-join (delq nil (mapcar #'ordo-native-mcp--item
                                 (append (plist-get result :content) nil)))
               "\n"))

(defun ordo-native-mcp--failed-p (result)
  "Return non-nil when RESULT, an MCP tool result, is an error result."
  (eq (plist-get result :isError) t))

(defun ordo-native-mcp-call (session tool args done)
  "Call MCP TOOL with ARGS for SESSION, and call DONE once with its result.
DONE is called with (TEXT . FAILED).  An unknown tool, a server that is
not running, a call that fails and one that times out are all a failed
result: the turn goes on.  A call in flight when the turn ends is
dropped by the caller's own liveness check."
  (let ((found (ordo-native-mcp--find session tool)))
    (cond
     ((null found)
      (funcall done (cons (format "No MCP tool named %s is available" tool) t)))
     ((null (ordo-native-mcp--server-connection (car found)))
      (funcall done (cons (format "The MCP server %s is not running"
                                  (ordo-native-mcp--server-name (car found)))
                          t)))
     (t
      (let ((server (car found)) (real (cdr found)))
        (jsonrpc-async-request
         (ordo-native-mcp--server-connection server) "tools/call"
         (append (list :name real) (and args (list :arguments args)))
         :timeout ordo-native-mcp--call-timeout
         :timeout-fn (lambda ()
                       (funcall done
                                (cons (format "The MCP tool %s did not answer within %d seconds"
                                              tool ordo-native-mcp--call-timeout)
                                      t)))
         :error-fn (lambda (err)
                     (funcall done (cons (format "The MCP tool %s failed: %s"
                                                 tool (plist-get err :message))
                                         t)))
         :success-fn (lambda (result)
                       (funcall done (cons (ordo-native-mcp--text result)
                                           (ordo-native-mcp--failed-p result))))))))))

;;;; Memory
;;
;; Recall keys on a server named "unidex" (part 2): a session with no
;; such server recalls nothing, and one whose unidex is not running says
;; so once and recalls nothing.

(defun ordo-native-mcp-unidex (session)
  "Return SESSION's unidex server, or nil when it has none."
  (cl-find "unidex" (ordo-native-mcp--servers session)
           :key #'ordo-native-mcp--server-name :test #'equal))

(defun ordo-native-mcp-recall (session text limit timeout)
  "Return what SESSION's unidex server recalls for TEXT, or nil.
The call is `unidex_recall' with TEXT and LIMIT, and it waits up to
TIMEOUT seconds.  It passes touch false: ordo recalls on its own at every
start and prompt, and a claim shown that way has not been used, so it can
still fade.  A session with no unidex server, a call that fails, an
error result and one that times out all recall nothing."
  (when-let* ((server (ordo-native-mcp-unidex session))
              (conn (ordo-native-mcp--server-connection server)))
    (condition-case nil
        (let ((result (jsonrpc-request conn "tools/call"
                                       (list :name "unidex_recall"
                                             :arguments (list :query text :limit limit
                                                         :touch :json-false))
                                       :timeout timeout)))
          ;; An error result is a failure to recall, not a belief.
          (unless (ordo-native-mcp--failed-p result)
            (ordo-native-mcp--text result)))
      (error nil))))

(provide 'ordo-native-mcp)
;;; ordo-native-mcp.el ends here
