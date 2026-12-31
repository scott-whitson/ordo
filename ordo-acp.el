;;; ordo-acp.el --- run coding agents for a session over ACP -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; The ACP backend for `ordo-session'.  ACP, the Agent Client Protocol, is
;; how an editor drives a coding agent: the agent runs as a child process
;; and the two exchange JSON-RPC over its stdin and stdout
;; (see `ordo-acp-connection').  This file turns that conversation into the
;; session model's terms, and nothing in the session model knows ACP.
;;
;; Everything the backend keeps for a session is in the session's `state'
;; plist: `:conn' and `:process' (the connection and the agent), `:held'
;; (ids of permission requests whose reply is still owed),
;; `:held-elicitations' (ids of elicitation requests whose reply is still
;; owed), `:ended' (we stopped the agent ourselves, so its exit is not a
;; failure) and `:capabilities'.  What a display shows, the modes, the
;; config options, the model, the usage and the slash commands, is in the
;; session's public slots instead.
;;
;; A permission request, an elicitation and a file write that would
;; overwrite unsaved edits (see `ordo-acp-fs'), are the places an agent
;; waits on the person, so their replies are held until the person answers.  `jsonrpc.el' always replies to
;; a request with whatever its dispatcher returns, so a reply cannot be
;; put off from there.  An :around method on `ordo-acp-connection-receive'
;; takes that one request before the dispatcher sees it.
;;
;; All agent I/O is asynchronous.  Nothing here blocks Emacs waiting for
;; the agent, so a slow or hung agent costs a status, never a frozen editor.

;;; Code:

(require 'cl-lib)
(require 'jsonrpc)
;; For `server-socket-dir', which says where an `ORDO_SOCKET' daemon's
;; socket is.  Loading the library starts nothing.
(require 'server)
(require 'ordo-config)
(require 'ordo-session)
(require 'ordo-acp-connection)
(require 'ordo-acp-fs)

(defvar ordo-version)                    ; ordo.el, which loads this file's callers

(defcustom ordo-session-mcp-servers
  '((:name "ordo" :command "ordo" :args ("mcp") :env (("ORDO_SOCKET" . "ordo"))))
  "MCP servers every new session offers its agent.
Each element is a plist (:name STRING :command STRING :args (STRING...)
:env ((NAME . VALUE)...) :trust BOOL).  The default gives the agent
ordo's own search tools; `ordo' must be on PATH.

A Claude session hands the list to its agent, which starts the
servers; a native session starts them itself (ordo-native-mcp.el).  A
server marked `:trust t' has its tools run without asking in every mode,
ask included, so only a server whose tools write to something of the
person's own rather than to his files should carry it (Scott,
2026-12-11).

A server that cannot start here is left out of the session rather than
handed to the agent to fail on: its command must be on PATH, and an
`ORDO_SOCKET' entry names an Emacs daemon whose socket must be there.
See `ordo-acp--usable-mcp-servers'."
  :type '(repeat (plist :key-type symbol :value-type sexp))
  :group 'ordo)

(defconst ordo-acp--startup-timeout 60
  "Seconds `initialize' and `session/new' each get before the session fails.")

(defconst ordo-acp--load-timeout 900
  "Seconds `session/load' gets before the session fails.
Its reply comes only after the whole stored conversation has been
replayed, so a long session needs far longer than a startup step.")

(cl-defstruct ordo-acp-backend
  "An agent reached over ACP.
NAME is its display name; COMMAND is the argument list `make-process' runs."
  name command)

(defvar ordo-acp--sessions (make-hash-table :test #'eq :weakness 'key)
  "The session each connection serves.
A callback given only a connection can find it.")

;;;; State

(defun ordo-acp--get (session key)
  "Return KEY from SESSION's backend state."
  (plist-get (ordo-session-state session) key))

(defun ordo-acp--put (session key value)
  "Set KEY to VALUE in SESSION's backend state."
  (setf (ordo-session-state session)
        (plist-put (ordo-session-state session) key value)))

(defun ordo-acp-capabilities (session)
  "Return the `agentCapabilities' plist SESSION's agent sent at `initialize'."
  (ordo-acp--get session :capabilities))

(defun ordo-acp--live-p (session)
  "Return non-nil if SESSION's agent process is running."
  (process-live-p (ordo-acp--get session :process)))

;;;; Starting

(defun ordo-acp--mcp-server (server)
  "Return SERVER, a plist of `ordo-session-mcp-servers', as ACP wants it."
  (list :name (plist-get server :name)
        :command (plist-get server :command)
        :args (vconcat (plist-get server :args))
        :env (vconcat (mapcar (lambda (kv) (list :name (car kv) :value (cdr kv)))
                              (plist-get server :env)))))

;;;; MCP servers that cannot start
;;
;; A server that cannot start is not a server: the agent's first turn
;; carries its failure, and a member starts degraded without knowing it.
;; The two ways one fails here are knowable before the session is opened,
;; so they are checked then, and what is left out is said once.

(defvar ordo-acp--mcp-reported nil
  "MCP servers already reported as unusable, by name.")

(defun ordo-acp--mcp-unusable (server)
  "Return why SERVER cannot start, or nil when it can.
Its command has to be a program on PATH, and an `ORDO_SOCKET' entry
names an Emacs daemon, whose socket lives in `server-socket-dir' and has
to be there.  A half-written entry, with no command or a command that is
not a string, is unusable rather than a signal: this runs while a session
is opening, outside the `condition-case' that turns a failure into a
failed session."
  (let ((command (plist-get server :command))
        (socket (cdr (assoc "ORDO_SOCKET" (plist-get server :env)))))
    (cond ((not (and (stringp command) (not (string-empty-p command))))
           "it has no command")
          ((not (executable-find command))
           (format "%s is not on PATH" command))
          ((and (stringp socket)
                (not (file-exists-p (expand-file-name socket server-socket-dir))))
           (format "no Emacs daemon at %s"
                   (expand-file-name socket server-socket-dir))))))

(defun ordo-acp--usable-mcp-servers (servers)
  "Return SERVERS without the ones that cannot start, each said once.
One notice per server per Emacs, not one per session: a crew starts
several members, and every one of them would otherwise repeat it."
  (cl-loop for server in servers
           for why = (ordo-acp--mcp-unusable server)
           if (null why)
           collect server
           else do (let ((name (plist-get server :name)))
                     (unless (member name ordo-acp--mcp-reported)
                       (push name ordo-acp--mcp-reported)
                       (message "ordo-acp: leaving out the MCP server %s: %s" name why)))))

(defun ordo-acp--mcp-servers (session)
  "Return the MCP servers to open SESSION with.
That is SESSION's own list, else `ordo-session-mcp-servers', minus the
servers that cannot start; see `ordo-acp--usable-mcp-servers'."
  (ordo-acp--usable-mcp-servers (or (ordo-session-mcp-servers session)
                                    ordo-session-mcp-servers)))

(defun ordo-acp--fail (session reason &optional error)
  "Fail SESSION for REASON, and stop its agent.
ERROR, the JSON-RPC error (:code :message) when there is one, goes on
the notice, so a display can show it as the agent's error."
  (ordo-session-add-entry session (append (list :type 'notice :text reason)
                                         (and error (list :error error))))
  (ordo-session-set-status session 'failed)
  (ordo-acp--kill session))

(defun ordo-acp--kill (session)
  "Kill SESSION's agent, which its `:on-shutdown' then takes as intended."
  (ordo-acp--put session :ended t)
  (when (ordo-acp--live-p session)
    (delete-process (ordo-acp--get session :process))))

(defun ordo-acp--startup-error (session what)
  "Return an error function failing SESSION when WHAT fails.
A -1 code means the agent died, which `ordo-acp--shutdown' reports."
  (lambda (err)
    (unless (eql (plist-get err :code) -1)
      (ordo-acp--fail session (format "The agent failed at %s: %s" what
                                     (plist-get err :message))
                     (list :code (plist-get err :code) :message (plist-get err :message))))))

(defun ordo-acp--startup-timeout-fn (session what &optional seconds)
  "Return a function failing SESSION because WHAT timed out.
SECONDS is the timeout it had, `ordo-acp--startup-timeout' by default."
  (lambda ()
    (ordo-acp--fail session (format "The agent did not answer %s within %d seconds."
                                   what (or seconds ordo-acp--startup-timeout)))))

(defun ordo-acp--open-session (session)
  "Send `session/new' for SESSION, then free it for prompts."
  (ordo-session-startup-step session '(:step "Creating session..."))
  (jsonrpc-async-request
   (ordo-acp--get session :conn) "session/new"
   (list :cwd (ordo-session-project session)
         :mcpServers (vconcat (mapcar #'ordo-acp--mcp-server
                                      (ordo-acp--mcp-servers session))))
   :timeout ordo-acp--startup-timeout
   :timeout-fn (ordo-acp--startup-timeout-fn session "session/new")
   :error-fn (ordo-acp--startup-error session "session/new")
   :success-fn
   (lambda (result)
     (let ((wanted (ordo-session-model session)))
       (setf (ordo-session-backend-id session) (plist-get result :sessionId))
       (ordo-acp--keep-info session result)
       (ordo-session-startup-step session '(:ready t))
       (ordo-acp--apply-defaults session wanted)))))

(defun ordo-acp--default (session what value set then)
  "Set SESSION's default WHAT to VALUE by calling SET, then call THEN.
WHAT is \"model\" or \"session mode\".  SET is called with an error
function and THEN.  Each step goes to `ordo-session-startup-step', and a
refusal too, instead of a notice: as agent-shell, the session goes on
with what the agent chose."
  (ordo-session-startup-step session (list :setting what :value value))
  (funcall set
           (lambda (err)
             (ordo-session-startup-step
              session (list :unapplied what :value value :message (plist-get err :message))))
           (lambda ()
             (unless (cl-find-if (lambda (step) (equal (plist-get step :unapplied) what))
                                 (ordo-session-startup session))
               (ordo-session-startup-step session (list :set what)))
             (funcall then))))

(defun ordo-acp--apply-defaults (session model)
  "Ask SESSION's agent for MODEL and the default mode, then free SESSION.
MODEL, when non-nil, is the model SESSION was made for.  The mode is the
backend's in `ordo-session-default-modes', asked for even when the agent
is in it already, as agent-shell asks."
  (let* ((backend (ordo-session-backend session))
         (mode (cdr (assoc (ordo-backend-name backend) ordo-session-default-modes)))
         (ready (lambda () (ordo-acp--ready session)))
         (then (if mode
                   (lambda ()
                     (ordo-acp--default session "session mode" mode
                                       (lambda (on-error then)
                                         (ordo-acp--set-mode session mode then on-error))
                                       ready))
                 ready)))
    (if model
        (ordo-acp--default session "model" model
                          (lambda (on-error then)
                            (ordo-acp--set-config session (ordo-acp--model-id session) model
                                                 then on-error))
                          then)
      (funcall then))))

(defun ordo-acp--ready (session)
  "Free SESSION for prompts.
Nothing is running, so this is a turn end that sets `idle' and sends any
prompt queued while the session was starting."
  (ordo-session-turn-ended session nil))

;;;; Modes and config options

(defun ordo-acp--config-model (options)
  "Return the model's `currentValue' in OPTIONS, or nil.
OPTIONS is a `configOptions' sequence."
  (plist-get (ordo-session-model-option options) :currentValue))

(defun ordo-acp--model-id (session)
  "Return the id of SESSION's model config option, \"model\" if it has none."
  (or (plist-get (ordo-session-model-option (ordo-session-config-options session)) :id)
      "model"))

(defun ordo-acp--record-model (session model)
  "Set SESSION's model to MODEL when that is non-nil and new, and say so."
  (when (and model (not (equal model (ordo-session-model session))))
    (setf (ordo-session-model session) model)
    (ordo-session-info-changed session)))

(defun ordo-acp--keep-config (session options)
  "Keep OPTIONS, a `configOptions' sequence, as SESSION's, with its model.
Nil OPTIONS changes nothing."
  (when options
    (setf (ordo-session-config-options session) (append options nil))
    (when-let* ((model (ordo-acp--config-model options)))
      (setf (ordo-session-model session) model))
    (ordo-session-info-changed session)))

(defun ordo-acp--keep-info (session result)
  "Keep SESSION's `modes', legacy `models' and `configOptions' from RESULT.
RESULT is the reply to `session/new' or `session/load'."
  (when-let* ((models (plist-get result :models)))
    (setf (ordo-session-models session) models))
  (when-let* ((modes (plist-get result :modes)))
    (setf (ordo-session-modes session) modes)
    (ordo-session-info-changed session))
  (ordo-acp--keep-config session (plist-get result :configOptions)))

(defun ordo-acp--current-mode (session mode-id)
  "Record MODE-ID as SESSION's current mode, and say the agent switched mode.
Called on `current_mode_update' and when `session/set_mode' succeeds."
  (setf (ordo-session-modes session)
        (plist-put (copy-sequence (ordo-session-modes session)) :currentModeId mode-id))
  (ordo-session-info-changed session 'mode))

(defun ordo-acp--ask (session method params what on-result &optional then on-error)
  "Send SESSION's agent METHOD with PARAMS, and pass its result to ON-RESULT.
WHAT says what the request does, for the notice a refusal or a timeout
adds.  ON-ERROR, when non-nil, is called with the refusal's error instead
of that notice.  THEN, when non-nil, is called with no argument when the
agent answers or times out, so a startup step goes on whether or not the
agent agreed.  It is not called when the agent died: there is nothing
left to go on with, and `ordo-acp--shutdown' reports the death."
  (unless (ordo-acp--live-p session)
    (user-error "The agent is not running"))
  (let ((finish (lambda () (when then (funcall then)))))
    (jsonrpc-async-request
     (ordo-acp--get session :conn) method params
     :timeout ordo-acp--startup-timeout
     :timeout-fn (lambda ()
                   (ordo-session-notice session (format "The agent did not %s within %d seconds."
                                                    what ordo-acp--startup-timeout))
                   (funcall finish))
     ;; A -1 code means the agent died, which `ordo-acp--shutdown' reports.
     :error-fn (lambda (err)
                 (unless (eql (plist-get err :code) -1)
                   (if on-error
                       (funcall on-error err)
                     (ordo-session-notice session (format "The agent refused to %s: %s"
                                                      what (plist-get err :message))))
                   (funcall finish)))
     :success-fn (lambda (result)
                   (funcall on-result result)
                   (funcall finish)))))

(defun ordo-acp--set-config (session id value &optional then on-error)
  "Ask SESSION's agent to set config option ID to VALUE, then call THEN.
ON-ERROR is as for `ordo-acp--ask'.
The reply's `configOptions' replace SESSION's.  A reply without them
sets option ID's `currentValue' to VALUE, as agent-shell does.  A model
the reply does not name is taken to be VALUE."
  (ordo-acp--ask session "session/set_config_option"
                (list :sessionId (ordo-session-backend-id session) :configId id :value value)
                (format "set %s %s" id value)
                (lambda (result)
                  (let ((options (plist-get result :configOptions)))
                    (ordo-acp--keep-config
                     session
                     (or options
                         (mapcar (lambda (option)
                                   (if (equal (plist-get option :id) id)
                                       (plist-put (copy-sequence option) :currentValue value)
                                     option))
                                 (ordo-session-config-options session))))
                    (when (and (equal id (ordo-acp--model-id session))
                               (not (ordo-acp--config-model options)))
                      (ordo-acp--record-model session value))))
                then on-error))

(defun ordo-acp--set-mode (session mode-id &optional then on-error)
  "Ask SESSION's agent to switch to MODE-ID, then call THEN.
ON-ERROR is as for `ordo-acp--ask'."
  (ordo-acp--ask session "session/set_mode"
                (list :sessionId (ordo-session-backend-id session) :modeId mode-id)
                (format "set mode %s" mode-id)
                (lambda (_result) (ordo-acp--current-mode session mode-id))
                then on-error))

(cl-defmethod ordo-backend-name ((backend ordo-acp-backend))
  "Return BACKEND's display name."
  (ordo-acp-backend-name backend))

(cl-defmethod ordo-backend-mode ((_backend ordo-acp-backend) session)
  "Return SESSION's current ACP mode id, or nil."
  (plist-get (ordo-session-modes session) :currentModeId))

(cl-defmethod ordo-backend-set-mode ((_backend ordo-acp-backend) session mode-id
                                    &optional then)
  "Set SESSION's ACP mode to MODE-ID, then call THEN."
  (ordo-acp--set-mode session mode-id then))

(cl-defmethod ordo-backend-set-model ((_backend ordo-acp-backend) session model-id
                                     &optional then)
  "Set SESSION's ACP model to MODEL-ID, then call THEN."
  (ordo-acp--set-config session (ordo-acp--model-id session) model-id then))

(cl-defmethod ordo-backend-set-config-option ((_backend ordo-acp-backend) session id value
                                             &optional then)
  "Set SESSION's ACP config option ID to VALUE, then call THEN."
  (ordo-acp--set-config session id value then))

(defun ordo-acp--launch (backend session on-ready)
  "Run BACKEND's agent for SESSION, initialize it, and call ON-READY.
ON-READY is called with SESSION once `initialize' has answered, and the
capabilities are known.  `ordo-backend-start' and `ordo-backend-resume'
differ only in what they ask the agent next."
  (let* ((project (ordo-session-project session))
         (default-directory (if (file-directory-p project)
                                (file-name-as-directory project)
                              default-directory))
         (name (format "ordo-acp %s" (ordo-session-id session)))
         ;; `jsonrpc.el' finds the agent's stderr by this exact name, so
         ;; it owns the buffer.
         (stderr (get-buffer-create (format "*%s stderr*" name)))
         (proc (condition-case err
                   (make-process
                    :name name
                    :command (ordo-acp-backend-command backend)
                    :connection-type 'pipe :noquery t
                    :stderr stderr)
                 (error (kill-buffer stderr)
                        (ordo-acp--fail session (error-message-string err))
                        nil))))
    (when proc
      (let ((conn (make-instance
                   'ordo-acp-connection
                   :name name
                   :process proc
                   ;; No events log: it grows for as long as the agent runs.
                   :events-buffer-config '(:size 0)
                   :request-dispatcher #'ordo-acp--request
                   :notification-dispatcher
                   (lambda (_conn method params)
                     (ordo-acp--notification session method params))
                   :on-shutdown (lambda (_conn) (ordo-acp--shutdown session)))))
        (puthash conn session ordo-acp--sessions)
        ;; A resumed session may have had an agent before, whose exit set
        ;; `:ended'; the new agent's exit must not be taken as intended.
        (ordo-acp--put session :ended nil)
        (ordo-acp--put session :no-load nil)
        (ordo-acp--put session :held nil)
        (ordo-acp--put session :held-elicitations nil)
        (ordo-acp--put session :conn conn)
        (ordo-acp--put session :process proc)
        (setf (ordo-session-startup session) nil)
        (dolist (step '("Creating client..." "Subscribing..." "Initializing..."))
          (ordo-session-startup-step session (list :step step)))
        ;; `false' can exit before `initialize' is written.
        (condition-case err
            (jsonrpc-async-request
             conn "initialize"
             (list :protocolVersion 1
		   ;; `:auth (:terminal t)`: ordo can run the agent's own
		   ;; terminal login in a comint buffer (`ordo-chat-login'),
		   ;; which is the only login claude-agent-acp offers.
		   :clientCapabilities '(:fs (:readTextFile t :writeTextFile t)
                                             :terminal :json-false
                                             :auth (:terminal t)
                                             ;; ACP wants an object here, and nil is
                                             ;; written as {}.  claude-agent-acp drops any
                                             ;; other value and turns AskUserQuestion off.
                                             :elicitation (:form nil))
		   :clientInfo (list :name "ordo"
                                     :version (or (bound-and-true-p ordo-version) "unknown")))
             :timeout ordo-acp--startup-timeout
             :timeout-fn (ordo-acp--startup-timeout-fn session "initialize")
             :error-fn (ordo-acp--startup-error session "initialize")
             :success-fn
             (lambda (result)
               (when-let* ((capabilities (plist-get result :agentCapabilities)))
		 (ordo-acp--put session :capabilities capabilities)
		 (ordo-session-startup-step session (list :capabilities capabilities)))
               ;; Kept so a sign-in can offer the agent's own login methods;
               ;; claude-agent-acp sends them only when the client asks for
               ;; terminal auth, which `:auth (:terminal t)' does.
               (ordo-acp--put session :auth-methods
                              (append (plist-get result :authMethods) nil))
               (funcall on-ready session)))
        (error (ordo-acp--fail session (error-message-string err))))))))

(cl-defmethod ordo-backend-start ((backend ordo-acp-backend) session)
  "Start BACKEND's ACP agent for SESSION."
  (ordo-acp--launch backend session #'ordo-acp--open-session))

;;;; Resuming

(defun ordo-acp--can-load-p (session)
  "Return non-nil when SESSION's agent can load a stored session.
The advertised value is `:json-false' for an agent that cannot, which is
non-nil in Lisp, so it is compared with t."
  (eq (plist-get (ordo-acp-capabilities session) :loadSession) t))

(defun ordo-acp--load-session (session)
  "Ask the agent to replay SESSION's stored conversation, once initialized.
An agent without `loadSession' is stopped and the transcript file is
shown instead.  The replay arrives as ordinary `session/update'
notifications, so it rebuilds the entries by the code that builds them
live."
  (if (not (and (ordo-acp--can-load-p session) (ordo-session-backend-id session)))
      (progn
        ;; Read by `ordo-session-distill', which then starts a fresh session.
        (ordo-acp--put session :no-load t)
        (ordo-session-notice session "This agent cannot resume a session; showing the transcript.")
        (ordo-acp--kill session)
        (ordo-session-set-status session 'done)
        (ordo-session-show-transcript session))
    ;; Stale until the replay is whole: a save before then would replace
    ;; the stored transcript with the part replayed so far.
    (setf (ordo-session-entries session) nil
          (ordo-session-stale session) t
          (ordo-session-appended session) nil)
    (ordo-acp--put session :replaying t)
    (ordo-session-startup-step session '(:step "Creating session..."))
    (ordo-session-startup-step session (list :loading (ordo-session-backend-id session)))
    (let ((wanted (ordo-session-model session)))
      (jsonrpc-async-request
       (ordo-acp--get session :conn) "session/load"
       (list :sessionId (ordo-session-backend-id session)
             :cwd (ordo-session-project session)
             :mcpServers (vconcat (mapcar #'ordo-acp--mcp-server
					  (ordo-acp--mcp-servers session))))
       :timeout ordo-acp--load-timeout
       :timeout-fn (ordo-acp--startup-timeout-fn session "session/load"
                                                 ordo-acp--load-timeout)
       :error-fn (ordo-acp--startup-error session "session/load")
       :success-fn (lambda (result)
                     (ordo-acp--put session :replaying nil)
                     ;; Every entry now is the replay: a display may show
                     ;; only part of it, as agent-shell's restore verbosity.
                     (dolist (entry (ordo-session-entries session))
                       (plist-put entry :replayed t))
                     (ordo-acp--keep-info session result)
                     (ordo-session-startup-step
                      session (list :resumed (ordo-session-backend-id session)))
                     (ordo-session-startup-step session '(:ready t))
                     ;; The stored transcript must never shrink.  A replay
                     ;; that produced no conversation, notices aside, or
                     ;; fewer messages than the file holds (an agent may
                     ;; replay a compacted history) is no proof the file
                     ;; holds no more: a rewrite would lose it.  The
                     ;; session then stays stale, and what it adds from
                     ;; now on is appended.
                     (if (ordo-session-replay-whole-p session)
			 (setf (ordo-session-stale session) nil)
                       (setf (ordo-session-appended session)
                             (length (ordo-session-entries session))))
                     ;; As on a new session, and as agent-shell on a load.
                     (ordo-acp--apply-defaults session wanted))))))

(cl-defmethod ordo-backend-resume ((backend ordo-acp-backend) session)
  "Resume SESSION's agent on BACKEND.
`starting' makes a prompt sent meanwhile wait in the queue."
  (ordo-session-set-status session 'starting)
  ;; A session never prompted has nothing stored on the agent's side:
  ;; Claude Code writes no transcript until the first prompt, and answers
  ;; `session/load' with "Resource not found".  Its transcript here holds
  ;; no message either, so it starts afresh in place.  So does a blank
  ;; session, which has no file; any other missing file says nothing, and
  ;; still loads.
  (ordo-acp--launch backend session
                    (if (or (ordo-session-blank-p session)
                            (and (file-exists-p (ordo-session-file session))
                                 (null (ordo-session-transcript-tail session 1))))
                        #'ordo-acp--open-session
                      #'ordo-acp--load-session)))

(defun ordo-acp--kill-buffers (session)
  "Kill the buffers `jsonrpc.el' made for SESSION's agent.
The stderr buffer stays when SESSION has `failed', for diagnosis.
Otherwise SESSION also lets go of an agent that has exited: Emacs keeps
every session, and a process object keeps its killed buffers in memory."
  (when-let* ((proc (ordo-acp--get session :process)))
    (let ((failed (eq (ordo-session-status session) 'failed)))
      (ordo-acp-connection-kill-buffers proc failed)
      (unless (or failed (process-live-p proc))
        (ordo-acp--put session :process nil)
        (ordo-acp--put session :conn nil)))))

(defun ordo-acp--shutdown (session)
  "Handle SESSION's agent process being gone.
An exit we did not ask for fails the session; the queue is kept, so the
prompts waiting are not lost.  A permission or elicitation request can
no longer be answered, so the requests are dropped without a reply and
their entries marked `cancelled'.  A write waiting on the person is
marked `cancelled', and its reply goes nowhere."
  (let ((proc (ordo-acp--get session :process)))
    (unless (ordo-acp--get session :ended)
      (ordo-session-notice session (format "The agent exited with exit status %s."
                                       (process-exit-status proc)))
      (ordo-session-set-status session 'failed)))
  ;; Marked answered, so no display keeps a card for a request the dead
  ;; agent can no longer hear the answer to.
  (ordo-session-drop-requests session 'cancelled 'cancelled)
  (ordo-acp--put session :held nil)
  (ordo-acp--put session :held-elicitations nil)
  (ordo-acp--cancel-conflicts session)
  (ordo-acp--kill-buffers session))

;;;; Prompts and cancelling

(cl-defmethod ordo-backend-prompt ((_backend ordo-acp-backend) session text)
  "Send TEXT to SESSION's ACP agent."
  (if (not (ordo-acp--live-p session))
      (progn (ordo-session-notice session "The agent is not running.")
             (ordo-session-set-status session 'failed))
    (jsonrpc-async-request
     (ordo-acp--get session :conn) "session/prompt"
     (list :sessionId (ordo-session-backend-id session)
           :prompt (vector (list :type "text" :text text)))
     ;; A turn can run for as long as the agent likes.
     :timeout nil
     :success-fn (lambda (result)
                   ;; The turn is over, so a request still held will never
                   ;; be answered in time.
                   (ordo-acp--cancel-held session)
                   (ordo-acp--cancel-conflicts session)
                   (ordo-session-turn-ended session (plist-get result :stopReason)))
     :error-fn (lambda (err)
                 (unless (eql (plist-get err :code) -1)
                   (ordo-session-add-entry
                    session (list :type 'notice
                                  :text (format "The prompt failed: %s" (plist-get err :message))
                                  :error (list :code (plist-get err :code)
                                               :message (plist-get err :message))))
                   (ordo-session-turn-ended session "error"))))))

(defun ordo-acp--reply (session id result)
  "Reply to the agent's request ID on SESSION with RESULT."
  (when (ordo-acp--live-p session)
    (jsonrpc-connection-send (ordo-acp--get session :conn) :id id :result result)))

(defun ordo-acp--reply-error (session id error)
  "Reply to the agent's request ID on SESSION with ERROR, a (:code :message) plist."
  (when (ordo-acp--live-p session)
    (jsonrpc-connection-send (ordo-acp--get session :conn) :id id :error error)))

(defun ordo-acp--cancel-held (session)
  "Reply `cancelled' to every request SESSION's agent still waits on.
A permission request gets the permission outcome, an elicitation the
elicitation cancel action."
  (dolist (id (ordo-acp--get session :held))
    (ordo-acp--reply session id '(:outcome (:outcome "cancelled"))))
  (dolist (id (ordo-acp--get session :held-elicitations))
    (ordo-acp--reply session id '(:action "cancel")))
  (ordo-acp--put session :held nil)
  (ordo-acp--put session :held-elicitations nil))

(defun ordo-acp--cancel-conflicts (session)
  "Settle every write of SESSION still waiting on the person as `cancelled'.
Each replies to the agent while the connection lives, and touches neither
disk nor buffer."
  (dolist (entry (ordo-session-pending-conflicts session))
    (funcall (plist-get entry :resolve) 'cancelled)))

(cl-defmethod ordo-backend-cancel ((_backend ordo-acp-backend) session)
  "Cancel SESSION's ACP turn.
The agent waits on each held request, and will not read the cancel
until they are answered."
  (ordo-acp--cancel-held session)
  (ordo-acp--cancel-conflicts session)
  (when (and (ordo-acp--live-p session) (ordo-session-backend-id session))
    (jsonrpc-notify (ordo-acp--get session :conn) "session/cancel"
                    (list :sessionId (ordo-session-backend-id session)))))

(cl-defmethod ordo-backend-stop ((_backend ordo-acp-backend) session)
  "Stop SESSION's ACP agent.
A live agent's buffers are killed by `ordo-acp--shutdown', once the
process sentinel has logged its last line.  A dead one has no sentinel
left to run, so its buffers, the stderr buffer a failure kept
included, go here."
  (let ((live (ordo-acp--live-p session)))
    (ordo-acp--kill session)
    (unless live
      (ordo-session-set-status session 'done)
      (ordo-acp--kill-buffers session))))

;;;; Logging in

(cl-defmethod ordo-backend-auth-methods ((_backend ordo-acp-backend) session)
  "Return the auth methods SESSION's agent advertised at `initialize'."
  (ordo-acp--get session :auth-methods))

(cl-defmethod ordo-backend-login-command ((_backend ordo-acp-backend) session
                                         &optional method-id)
  "Return the command that logs SESSION's agent in, or nil.
That is the terminal method the agent advertised with METHOD-ID, else
its first terminal method, run as the backend is run with the method's
`args' appended.  When the backend is not known here, the command of
`_meta.terminal-auth' stands in."
  (let* ((methods (ordo-acp--get session :auth-methods))
         (terminal (cl-remove-if-not (lambda (m) (equal (plist-get m :type) "terminal"))
                                     methods))
         (method (if method-id
                     (cl-find method-id terminal :key (lambda (m) (plist-get m :id))
                              :test #'equal)
                   (car terminal))))
    (when method
      (let* ((meta (plist-get (plist-get method :_meta) :terminal-auth))
             (command (plist-get meta :command))
             (args (append (plist-get method :args) nil))
             (backend-command (ordo-acp-backend-command
                               (ordo-session-backend session))))
        (cond (backend-command (append backend-command args))
              ((and (stringp command) (not (string-empty-p command)))
               (append (list command) (append (plist-get meta :args) nil))))))))

;;;; Emacs exiting

;; An agent is a child process, and a `:noquery' process dies with Emacs
;; only if the signal reaches it.  A hung or detached agent would outlive
;; the editor, so every live one is killed on the way out.
(defun ordo-acp--stop-all ()
  "Kill every live agent.  Runs from `kill-emacs-hook'.
`ordo-session--save-running' has saved the sessions by then."
  (maphash (lambda (_conn session)
             (when (ordo-acp--live-p session)
               (ordo-acp--kill session)))
           ordo-acp--sessions))

(add-hook 'kill-emacs-hook #'ordo-acp--stop-all)

;;;; Permissions

(cl-defmethod ordo-acp-connection-receive :around ((conn ordo-acp-connection) message)
  "Take the requests whose reply may wait for the person out of MESSAGE's dispatch.
These are `session/request_permission', `elicitation/create' and
`fs/write_text_file'; the dispatcher cannot put a reply off."
  (let ((session (gethash conn ordo-acp--sessions))
        (id (plist-get message :id))
        (method (plist-get message :method)))
    (cond
     ((not (and session id)) (cl-call-next-method))
     ((equal method "session/request_permission")
      (ordo-acp--hold-permission session id (plist-get message :params)))
     ((equal method "elicitation/create")
      (ordo-acp--hold-elicitation session id (plist-get message :params)))
     ((equal method "fs/write_text_file")
      (ordo-acp--write session id (plist-get message :params)))
     (t (cl-call-next-method)))))

(defun ordo-acp--hold-permission (session id params)
  "Hold the agent's permission request ID with PARAMS, and show it on SESSION."
  (let ((options (append (plist-get params :options) nil)))
    (ordo-acp--put session :held (append (ordo-acp--get session :held) (list id)))
    (ordo-session-request-permission
     session (list :request (list :id id :options options)
                   :title (plist-get (plist-get params :toolCall) :title)
                   :options options
                   :toolCall (plist-get params :toolCall)))))

(defun ordo-acp--hold-elicitation (session id params)
  "Hold the agent's elicitation request ID with PARAMS, and show it on SESSION.
An elicitation in `url' mode has no form here, so it is declined at once."
  (if (not (equal (plist-get params :mode) "form"))
      (ordo-acp--reply session id '(:action "decline"))
    (ordo-acp--put session :held-elicitations
                   (append (ordo-acp--get session :held-elicitations) (list id)))
    (ordo-session-request-elicitation
     session (list :request (list :id id)
                   :message (plist-get params :message)
                   :schema (plist-get params :requestedSchema)
                   :toolCallId (plist-get params :toolCallId)))))

(cl-defmethod ordo-backend-answer ((_backend ordo-acp-backend) session request choice)
  "Answer SESSION's REQUEST with CHOICE."
  (let* ((options (plist-get request :options))
         (kind (pcase choice
                 ('allow "allow_once") ('always "allow_always") (_ "reject_once")))
         ;; An agent may not offer the kind asked for.  Fall back to the
         ;; option nearest in spirit: the first allows, the last denies.
         (option (or (cl-find kind options :test #'equal
                              :key (lambda (o) (plist-get o :kind)))
                     (if (eq choice 'deny) (car (last options)) (car options))))
         (id (plist-get request :id)))
    (ordo-acp--put session :held (delq id (ordo-acp--get session :held)))
    (ordo-acp--reply session id
                    (if option
                        (list :outcome (list :outcome "selected"
                                             :optionId (plist-get option :optionId)))
                      '(:outcome (:outcome "cancelled"))))))

(cl-defmethod ordo-backend-answer-elicitation ((_backend ordo-acp-backend)
                                               session request action content)
  "Answer SESSION's elicitation REQUEST with ACTION and CONTENT."
  (let ((id (plist-get request :id)))
    (ordo-acp--put session :held-elicitations
                   (delq id (ordo-acp--get session :held-elicitations)))
    (ordo-acp--reply session id
                     (if (equal action "accept")
                         (list :action "accept" :content content)
                       (list :action action)))))

;;;; Agent requests

(defun ordo-acp--write (session id params)
  "Serve the agent's `fs/write_text_file' request ID with PARAMS for SESSION.
The reply is sent when `ordo-acp-fs-write' calls back, which may be after
the person answers.  A refused path is an error reply, like any other."
  (condition-case err
      (progn
        (ordo-acp-fs-check params t)
        (ordo-acp-fs-write
         session (plist-put (copy-sequence params) :path
                            (ordo-acp-fs-resolve session (plist-get params :path)))
         (lambda (error)
           (if error
               (ordo-acp--reply-error session id error)
             ;; The schema's WriteTextFileResponse is an object, and an
             ;; empty hash table is how `json-serialize' writes {}.
             (ordo-acp--reply session id (make-hash-table))))))
    (jsonrpc-error
     (ordo-acp--reply-error session id
                           (list :code (alist-get 'jsonrpc-error-code (cdr err))
                                 :message (alist-get 'jsonrpc-error-message (cdr err)))))
    ;; An error escaping would leave the agent waiting for ever.
    (error (ordo-acp--reply-error session id (list :code -32603
                                                  :message (error-message-string err))))))

(defun ordo-acp--request (conn method params)
  "Serve the agent's request METHOD with PARAMS on CONN, or refuse it.
`fs/read_text_file' is answered at once; a `jsonrpc-error' signalled here
is sent back as the error reply.  `fs/write_text_file' never gets here: see
`ordo-acp-connection-receive'.  Nothing else is a client method."
  ;; Emacs 30 passes METHOD as a keyword and Emacs 31 as a plain symbol.
  (let ((session (gethash conn ordo-acp--sessions)))
    (if (and session (equal (string-remove-prefix ":" (if (symbolp method) (symbol-name method) method))
                            "fs/read_text_file"))
        (progn
          (ordo-acp-fs-check params)
          (ordo-acp-fs-read
           (plist-put (copy-sequence params) :path
                      (ordo-acp-fs-resolve session (plist-get params :path)))))
      (jsonrpc-error :code -32601 :message (format "Method not supported: %s" method)))))

;;;; Updates

(defun ordo-acp--payload (update)
  "Return UPDATE as an entry's fields, in ACP's own names.
`:sessionUpdate' is dropped because the entry's `:type' says it.  `:id' and
`:type' are the model's keys, so an agent that sends them cannot rewrite
them.  An empty `:title' is dropped, so it does not blank the one shown."
  (cl-loop for (key value) on update by #'cddr
           unless (or (memq key '(:sessionUpdate :id :type))
                      (and (eq key :title) (equal value "")))
           append (list key value)))

(defun ordo-acp--add-block (content block)
  "Return CONTENT, a list of content blocks, with BLOCK added.
A text block next to a text block is joined to it."
  (let ((tail (car (last content))))
    (if (and (equal (plist-get block :type) "text") (equal (plist-get tail :type) "text"))
        (append (butlast content)
                (list (list :type "text"
                            :text (concat (plist-get tail :text) (plist-get block :text)))))
      (append content (list block)))))

(defun ordo-acp--chunk (session type update)
  "Add the content block of UPDATE to SESSION as entry TYPE.
A chunk extends the newest entry when that is of TYPE and the same
message, and starts one otherwise.  As in agent-shell, a chunk with a
`messageId' is the same message only as one with that id, and one
without is the same as any.  After a tool call the text starts a new
entry, below the call, which is where a reader expects it.

Text is joined into `:text'.  Once a block that is not text arrives,
`:content' holds every block in arrival order, text joined, so the block
keeps its place in the text."
  (when-let* ((block (plist-get update :content)))
    (let* ((last (car (last (ordo-session-entries session))))
           (id (plist-get update :messageId))
           (same (and (eq (plist-get last :type) type)
                      (or (null id) (equal id (plist-get last :messageId)))))
           (before (if same (plist-get last :text) ""))
           (old (and same (plist-get last :content)))
           (text (and (equal (plist-get block :type) "text")
                      (or (plist-get block :text) "")))
           (content (cond
                     ((not text)
                      (ordo-acp--add-block
                       (or old (unless (string-empty-p before)
                                 (list (list :type "text" :text before))))
                       block))
                     (old (ordo-acp--add-block old (list :type "text" :text text)))))
           (fields (append (list :text (concat before text))
                           (and content (list :content content))
                           (and id (list :messageId id)))))
      (if same
          (ordo-session-update-entry session (plist-get last :id) fields)
        (ordo-session-add-entry session (cons :type (cons type fields)))))))

(defun ordo-acp--tool-entry (session id)
  "Return SESSION's `tool' entry whose `:toolCallId' is ID."
  (cl-find-if (lambda (e) (and (eq (plist-get e :type) 'tool)
                               (equal (plist-get e :toolCallId) id)))
              (ordo-session-entries session)))

;; Run once per call, on its first `completed': an agent may repeat the
;; status, and each run could raise a conflict.  Not during a replay, which
;; describes calls of an earlier life whose files have moved on.
(defun ordo-acp--tool-settled (session entry)
  "Reconcile the files of the tool ENTRY if it just completed on SESSION."
  (when (and (equal (plist-get entry :status) "completed")
             (not (plist-get entry :reconciled))
             (not (ordo-acp--get session :replaying)))
    (ordo-session-update-entry session (plist-get entry :id) (list :reconciled t))
    (ordo-acp-fs-after-tool session entry)))

(defun ordo-acp--update (session update)
  "Apply the `session/update' UPDATE to SESSION."
  (pcase (plist-get update :sessionUpdate)
    ("agent_message_chunk" (ordo-acp--chunk session 'agent update))
    ("agent_thought_chunk" (ordo-acp--chunk session 'thought update))
    ("user_message_chunk" (ordo-acp--chunk session 'user update))
    ("tool_call"
     (ordo-acp--tool-settled
      session (ordo-session-add-entry session (cons :type (cons 'tool (ordo-acp--payload update))))))
    ("tool_call_update"
     (ordo-acp--tool-settled
      session
      (if-let* ((entry (ordo-acp--tool-entry session (plist-get update :toolCallId))))
          (ordo-session-update-entry session (plist-get entry :id)
                                    (ordo-acp--payload update))
        ;; An update for a call we never saw is still worth showing.
        (ordo-session-add-entry session (cons :type (cons 'tool (ordo-acp--payload update)))))))
    ("plan"
     (if-let* ((entry (ordo-session-last-entry session 'plan)))
         (ordo-session-update-entry session (plist-get entry :id)
                                   (ordo-acp--payload update))
       (ordo-session-add-entry session (cons :type (cons 'plan (ordo-acp--payload update))))))
    ("usage_update"
     ;; Merged, as agent-shell does: a field an update leaves out, such
     ;; as the cost, keeps its last value.
     (let ((usage (copy-sequence (ordo-session-usage session))))
       (cl-loop for (key value) on update by #'cddr
                do (setq usage (plist-put usage key value)))
       (setf (ordo-session-usage session) usage))
     (ordo-session-info-changed session))
    ("available_commands_update"
     (setf (ordo-session-commands session) (plist-get update :availableCommands))
     (ordo-session-info-changed session))
    ("current_mode_update"
     (ordo-acp--current-mode session (plist-get update :currentModeId)))
    ("config_option_update"
     (ordo-acp--keep-config session (plist-get update :configOptions)))
    ("session_info_update"
     ;; An empty or missing title leaves the one shown, as in agent-shell.
     ;; A crew member keeps its NAME@PROJECT title, the agent's never wins.
     (let ((title (plist-get update :title)))
       (when (and (stringp title) (not (string-empty-p title))
                  (not (ordo-session-crew session))
                  (not (equal title (ordo-session-title session))))
         (setf (ordo-session-title session) title)
         (ordo-session-info-changed session))))))

(defun ordo-acp--notification (session method params)
  "Handle the agent's notification METHOD with PARAMS for SESSION."
  ;; Emacs 30 passes METHOD as a keyword and Emacs 31 as a plain symbol.
  (when (equal (string-remove-prefix ":" (symbol-name method)) "session/update")
    (ordo-acp--update session (plist-get params :update))))

;;;; Output that is not JSON

(defun ordo-acp--junk (conn line)
  "Show LINE, which the agent printed on stdout and is not JSON, on CONN's session.
It is cut to 200 characters: a banner is a hint, and a minified blob is not."
  (when-let* ((session (gethash conn ordo-acp--sessions)))
    (ordo-session-notice session (format "Ignored non-JSON agent output: %s"
                                     (substring line 0 (min 200 (length line)))))))

(setq ordo-acp-connection-junk-function #'ordo-acp--junk)

(provide 'ordo-acp)
;;; ordo-acp.el ends here
