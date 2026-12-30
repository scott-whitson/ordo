;;; ordo-native-tools.el --- native loop: the tools and their permission rule -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; The ten tools a native session's model can call -- read, write, edit,
;; shell, grep, find, web_fetch, web_search, history and delegate -- and the rule
;; that decides which calls ask the person first.
;;
;; The rule lives here, whole: `ordo-native-tools-asks-p' holds the mode
;; table, and `ordo-native-tools-outside-p' decides what is outside the
;; session's project.  A path outside always asks, in every mode, and a
;; symlink or a `..' that leads out counts as outside.  The dispatch,
;; `ordo-native-tools-dispatch', takes each of the model's calls, applies
;; the rule and runs or refuses it; ordo-native.el hands it the calls and
;; never decides itself.  A crew member's model also gets the crew's
;; tools, which never ask: the dispatch calls the crew in this Emacs, as
;; the member the crew started the session as.
;;
;; read, write and edit go through ordo-acp-fs.el, as a Claude session's
;; file requests do: a read sees a buffer's unsaved edits, a write goes
;; through the buffer that visits the file, and a write over unsaved
;; edits becomes a `conflict' entry for the person.  `shell' cannot be
;; confined to a directory: it starts in the project, and in Auto mode a
;; command can still reach anywhere.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ordo-session)
(require 'ordo-acp-fs)
(require 'ordo-native-mcp)
(require 'ordo-native-web)

;; The crew is not required: a session is a crew member only once
;; ordo-crew.el, which loads ordo-crew-rpc.el, has started it.
(declare-function ordo-crew-session-identity "ordo-crew" (session))
(declare-function ordo-crew--mcp-call "ordo-crew-rpc" (actor root params))
(declare-function ordo-crew--rpc-call "ordo-crew-rpc" (function &rest args))
(declare-function ordo-crew--mcp-tools-for "ordo-crew-rpc" (actor))
(declare-function ordo-native-delegate "ordo-native-delegate" (session args limit done))
(declare-function ordo-native-history "ordo-native" (session args limit))
(defvar ordo-crew--mcp-tools)
(defvar ordo-crew-rpc-heard-function)

(defcustom ordo-native-tools-shell-timeout 120
  "Seconds a native session's `shell' call may run before it is killed.
A call may ask for another limit with its `timeout' argument."
  :type 'natnum :group 'ordo)

(defvar ordo-native-tools-rg-program "rg"
  "The ripgrep program `grep' and `find' use, or nil to use Emacs and grep.")

;;;; Definitions

(defun ordo-native-tools--def (name description properties required)
  "Return the OpenAI tool definition NAME with DESCRIPTION.
PROPERTIES is a plist of argument name to JSON schema, and REQUIRED the
names that must be given."
  (list :type "function"
        :function (list :name name :description description
                        :parameters (list :type "object" :properties properties
                                          :required (vconcat required)))))

(defun ordo-native-tools--offered (session)
  "Return the base tools offered to SESSION, in list order.
A session started as another session's delegate is offered all but
`delegate': the per-session decision `ordo-native-tools-definitions'
makes, so its system message and its tools agree."
  (if (and session (ordo-native-tools-delegated-p session))
      (cl-remove "delegate" (ordo-native-tools--ten)
                 :key (lambda (d) (plist-get (plist-get d :function) :name)) :test #'equal)
    (ordo-native-tools--ten)))

(defun ordo-native-tools-definitions (&optional session)
  "Return the ten tools as OpenAI tool definitions, in a list.
For SESSION, when it is a crew member, the crew tools follow them, and
the tools of its MCP servers come last.  A session started as another
session's delegate is offered the other nine: a child cannot delegate."
  (append
   (ordo-native-tools--offered session)
   (when-let* ((identity (and session (ordo-native-tools-crew-identity session))))
     (ordo-native-tools--crew-definitions (car identity)))
   (and session (ordo-native-mcp-definitions session))))

(defconst ordo-native-tools-mcp-prefix "mcp__"
  "The prefix an MCP server's tool is offered under.
`ordo-native-mcp--full-name' builds one, and `ordo-native-mcp-call'
resolves it back to the server's own name.")

(defun ordo-native-tools-mcp-p (tool)
  "Return non-nil when TOOL is a name an MCP server's tool is offered as.
The name is only a name: whether the session has that tool is decided
when the call runs, which answers an unknown one with an error result."
  (and (stringp tool) (string-prefix-p ordo-native-tools-mcp-prefix tool)))

(defun ordo-native-tools--ten ()
  "Return the ten tools as OpenAI tool definitions, in a list."
  (let ((path '(:type "string" :description "File or directory; relative to the project, or absolute")))
    (list
     (ordo-native-tools--def
      "read" "Read a text file, with line numbers.  OFFSET is the first line (1-based), LIMIT the number of lines."
      `(:path ,path :offset (:type "integer") :limit (:type "integer")) '("path"))
     (ordo-native-tools--def
      "write" "Create a file or replace all of its content."
      `(:path ,path :content (:type "string")) '("path" "content"))
     (ordo-native-tools--def
      "edit" "Replace OLD_STRING with NEW_STRING in a file.  OLD_STRING must occur exactly once."
      `(:path ,path :old_string (:type "string") :new_string (:type "string"))
      '("path" "old_string" "new_string"))
     (ordo-native-tools--def
      "shell" "Run a shell command in the project directory.  Output and exit code are returned."
      '(:command (:type "string") :timeout (:type "integer" :description "Seconds"))
      '("command"))
     (ordo-native-tools--def
      "grep" "Search file contents for a regular expression.  GLOB limits the files."
      `(:pattern (:type "string") :path ,path :glob (:type "string")) '("pattern"))
     (ordo-native-tools--def
      "find" "List files whose names match GLOB, such as *.el or src/*.c."
      `(:glob (:type "string") :path ,path) '("glob"))
     (ordo-native-tools--def
      "web_fetch" "Read a web page as text.  URL is its address; http and https only."
      '(:url (:type "string" :description "The page's address")) '("url"))
     (ordo-native-tools--def
      "web_search" "Search the web.  Returns titles, URLs and a passage from each."
      '(:query (:type "string")
        :count (:type "integer" :description "How many results, 1 to 10"))
      '("query"))
     (ordo-native-tools--def
      "history" "Read back what was cut from this session's context.  CALL_ID returns the full text of a tool result that was cut; MESSAGES true returns the messages from before the latest compaction or trim, filtered by PATTERN, a regular expression.  OFFSET and LIMIT page the text in characters, or the messages by count.  Use it when an exact earlier output is needed and what is left in context does not hold it."
      '(:call_id (:type "string") :messages (:type "boolean")
        :pattern (:type "string") :offset (:type "integer") :limit (:type "integer"))
      '())
     (ordo-native-tools--def
      "delegate" "Hand a task to a second session, which works in its own git worktree, and wait for its answer.  TASK is the work to hand over; WAIT names a delegation already running, to wait for it again."
      '(:task (:type "string" :description "The task to hand to a second session")
        :wait (:type "string" :description "The name of a delegation already running"))
      '()))))

;;;; The permission rule
;;
;; Everything that decides whether a call asks is defined in this section.

(define-error 'ordo-native-tools-error "Tool call refused")

(defconst ordo-native-tools-modes
  '(("ask" "Ask" "Ask before writing, editing or running a command")
    ("edit" "Edit" "Write and edit project files freely; ask before a command")
    ("auto" "Auto" "Write, edit and run commands in the project without asking"))
  "A native session's modes, as (ID NAME DESCRIPTION).
`ordo-native-tools-asks-p' gives each its meaning.")

(defun ordo-native-tools-check-mode (mode)
  "Signal a `user-error' unless MODE is the id of a native mode."
  (unless (assoc mode ordo-native-tools-modes)
    (user-error "No mode %s: the modes are %s" mode
                (mapconcat #'car ordo-native-tools-modes ", "))))

(defvar ordo-native-tools--store (make-hash-table :test #'eq :weakness 'key)
  "Each native session's permission state, a plist (:mode ID :always TOOLS).
It is kept here, not in the session's slots, because the backend and
the chat buffer write those: the session's `modes' object only shows
the mode, and nothing outside this file can change what asks.")

(defun ordo-native-tools--mode (session)
  "Return SESSION's mode id, \"ask\" until one is set."
  (or (plist-get (gethash session ordo-native-tools--store) :mode) "ask"))

(defun ordo-native-tools--set-mode (session mode)
  "Make MODE SESSION's mode, after `ordo-native-tools-check-mode' accepts it."
  (ordo-native-tools-check-mode mode)
  (puthash session (plist-put (gethash session ordo-native-tools--store) :mode mode)
           ordo-native-tools--store))

(defun ordo-native-tools--always (session)
  "Return the tools SESSION's person allowed for the rest of the session."
  (plist-get (gethash session ordo-native-tools--store) :always))

(defun ordo-native-tools--allow-always (session tool)
  "Allow TOOL for the rest of SESSION, inside the project."
  (puthash session (plist-put (gethash session ordo-native-tools--store) :always
                              (cons tool (ordo-native-tools--always session)))
           ordo-native-tools--store))

(defvar ordo-native-tools--delegated (make-hash-table :test #'eq :weakness 'key)
  "Sessions started as another session's delegate.
`ordo-native-tools-definitions' leaves `delegate' out for them, so a
child cannot start a child of its own.")

(defun ordo-native-tools-delegated-p (session)
  "Return non-nil when SESSION was started as another session's delegate."
  (gethash session ordo-native-tools--delegated))

(defun ordo-native-tools-mark-delegated (session)
  "Mark SESSION as another session's delegate.
See `ordo-native-tools-delegated-p'."
  (puthash session t ordo-native-tools--delegated))

(defun ordo-native-tools-starting-mode (session)
  "Return the mode id SESSION starts in.
That is the entry for its backend in `ordo-session-default-modes' when
`ordo-native-tools-check-mode' accepts it, else \"ask\"."
  (let ((mode (cdr (assoc (ordo-backend-name (ordo-session-backend session))
                          ordo-session-default-modes))))
    (condition-case nil
        (progn (ordo-native-tools-check-mode mode) mode)
      (error "ask"))))

(defun ordo-native-tools-begin (session)
  "Give SESSION its starting mode and an empty `always' list.
A start and a resume both call it, so neither a mode set during an
earlier run nor an `always' answer given in one survives into the next:
`always' is \"for the rest of the session\", and a resume is a new run."
  (puthash session (list :mode (ordo-native-tools-starting-mode session))
           ordo-native-tools--store))

(defconst ordo-native-tools-crew-tools
  '("crew_mine" "crew_list" "crew_show" "crew_create" "crew_claim" "crew_note"
    "crew_handoff" "crew_checkpoint" "crew_stage" "crew_park" "crew_done")
  "The crew tools a native member may call without asking.
They are the names `ordo-crew--mcp-tools' registers; the crew checks
their caller and arguments itself.  Any other name, `crew_'-prefixed or
not, is not exempt: the model chooses the name.")

(defconst ordo-native-tools-guarded
  '(:directories (".git" ".githooks")
    :files (".envrc" ".dir-locals.el" ".dir-locals-2.el"))
  "Paths whose write or edit asks in every mode but Auto.
A file under one of `:directories' or named one of `:files' can run
code once written: a git hook, `core.fsmonitor' in .git/config, an
.envrc that direnv loads, a .dir-locals.el that Emacs evaluates.  An
edit there is a command, so Edit mode asks for it as it does for shell.")

(defun ordo-native-tools-resolve (session path)
  "Return PATH as an absolute file name; a relative PATH is from SESSION's project.
Signal `ordo-native-tools-error' for a PATH that is not a non-empty
string, holds a NUL byte, or is remote.  A remote path is refused
before anything touches it: deciding whether it is outside the project
would open the connection, or start sudo.  See `ordo-acp-fs-remote-p'
for a PATH that is remote only once expanded."
  (unless (and (stringp path) (not (string-empty-p path)))
    (signal 'ordo-native-tools-error (list "path must be a non-empty string")))
  (when (string-search "\0" path)
    (signal 'ordo-native-tools-error (list "path holds a NUL byte")))
  (when (or (file-remote-p (ordo-session-project session))
            (ordo-acp-fs-remote-p path (ordo-session-project session)))
    (signal 'ordo-native-tools-error (list (format "remote paths are not supported: %s" path))))
  (expand-file-name path (file-name-as-directory (ordo-session-project session))))

(defun ordo-native-tools--true (file)
  "Return FILE with symlinks resolved, through its nearest existing parent.
A dangling symlink counts as existing, so it resolves to its target
rather than being skipped for the directory that holds it."
  (let ((existing (directory-file-name file)))
    (while (and (not (or (file-exists-p existing) (file-symlink-p existing)))
                (not (equal existing (directory-file-name (file-name-directory existing)))))
      (setq existing (directory-file-name (file-name-directory existing))))
    (concat (file-truename existing) (substring (directory-file-name file) (length existing)))))

(defun ordo-native-tools-outside-p (session file)
  "Return non-nil when FILE, absolute, is outside SESSION's project.
Both are compared after symlinks are resolved, a dangling one included.
For a FILE that does not exist yet, its nearest existing parent decides."
  (let ((root (file-name-as-directory (file-truename (ordo-session-project session))))
        (true (ordo-native-tools--true file)))
    (not (or (equal (file-name-as-directory true) root)
             (string-prefix-p root true)))))

(defun ordo-native-tools-guarded-p (file)
  "Return non-nil when FILE, or what its symlinks lead to, is guarded.
See `ordo-native-tools-guarded'.  Names match in any case, because a
case-insensitive file system (drvfs, macOS) writes .GIT/config to
.git/config.  A guarded directory name is guarded as the last component
too: in a worktree or a submodule `.git' is a file that tells git where
the repository is."
  (let ((dirs (plist-get ordo-native-tools-guarded :directories))
        (files (plist-get ordo-native-tools-guarded :files)))
    (cl-some (lambda (name)
               (let ((parts (split-string (downcase name) "/" t)))
                 (or (member (car (last parts)) (append files dirs))
                     (cl-intersection (butlast parts) dirs :test #'equal))))
             (list file (ordo-native-tools--true file)))))

(defun ordo-native-tools-paths (tool args)
  "Return the paths a call of TOOL with ARGS touches, as given.
`grep' and `find' without a path search the project, \".\"; `shell'
names none."
  (pcase tool
    ((or "read" "write" "edit") (list (plist-get args :path)))
    ((or "grep" "find") (list (or (plist-get args :path) ".")))
    (_ nil)))

(defun ordo-native-tools-asks-p (tool mode outside &optional guarded)
  "Return non-nil when a call of TOOL in MODE must ask the person.
OUTSIDE non-nil means the call touches a path outside the project, which
asks in every mode.  GUARDED non-nil means a write or edit of a guarded
path (`ordo-native-tools-guarded'), which asks in every mode but Auto.
The crew tools of `ordo-native-tools-crew-tools' never ask, and a
`shell' command, a `delegate' and an MCP tool follow the same rule as
each other, for the same reason: what they run can do anything their
program can.  An unknown mode asks like `ask'."
  (cond
   ((member tool ordo-native-tools-crew-tools) nil)
   (outside t)
   ;; `history' reads only what the session was already given.
   ((member tool '("read" "grep" "find" "history")) nil)
   ((member tool '("write" "edit"))
    (if guarded (not (equal mode "auto")) (not (member mode '("edit" "auto")))))
   ((equal tool "shell") (not (equal mode "auto")))
   ;; A delegation starts a child that can write and run commands, so it
   ;; follows the shell rule: it asks in Ask and Edit, and not in Auto.
   ((equal tool "delegate") (not (equal mode "auto")))
   ;; An MCP tool can do anything its server can, so it follows the shell
   ;; rule; `ordo-native-tools-call-asks-p' exempts a trusted server.
   ((ordo-native-tools-mcp-p tool) (not (equal mode "auto")))
   ;; The web tools follow the shell rule too, which is a loosening: the
   ;; default below asks in every mode, `auto' included.  What they reach
   ;; is outside the project and no path in the call says where, and a
   ;; session reading documentation would otherwise ask on every page.
   ((member tool '("web_fetch" "web_search")) (not (equal mode "auto")))
   (t t)))

(defun ordo-native-tools--exposure (session tool args)
  "Return (OUTSIDE . GUARDED) for SESSION's call of TOOL with ARGS.
OUTSIDE is non-nil when a path of the call is outside the project, and
GUARDED when one is guarded.  Signal `ordo-native-tools-error' when a
path cannot be resolved, which `ordo-native-tools-run' refuses too.  A
path whose symlinks cannot be followed, a cycle say, makes
`file-truename' signal a plain `error'; where it leads is unknown, so it
counts as both outside and guarded."
  (let ((files (mapcar (lambda (p) (ordo-native-tools-resolve session p))
                       (ordo-native-tools-paths tool args))))
    (condition-case nil
        (cons (cl-some (lambda (f) (ordo-native-tools-outside-p session f)) files)
              (cl-some #'ordo-native-tools-guarded-p files))
      (error (cons t t)))))

(defun ordo-native-tools-call-asks-p (session tool args mode)
  "Return non-nil when SESSION's call of TOOL with ARGS must ask in MODE.
It resolves the call's paths and applies `ordo-native-tools-asks-p'.  A
call whose paths cannot be resolved, a remote one say, does not ask:
`ordo-native-tools-run' answers it with an error and touches nothing.
Any other error asks: the rule fails closed.

An MCP tool of a trusted server does not ask in any mode, ask included
(Scott, 2026-12-11), because automatic remembering would otherwise stop
for a question on every memory.  Only a server the configuration marks
`:trust t' is trusted, and only its own tools are: a name it does not
offer asks, so the answer can only ever skip a question."
  (cond
   ((ordo-native-mcp-trusted-p session tool) nil)
   (t
    (condition-case nil
        (let ((exposure (ordo-native-tools--exposure session tool args)))
          (ordo-native-tools-asks-p tool mode (car exposure) (cdr exposure)))
      (ordo-native-tools-error nil)
      (error t)))))

(defun ordo-native-tools-always-covers-p (session tool args)
  "Return non-nil when an `always' answer may cover SESSION's call of TOOL.
It may not when the call touches a path outside the project or a
guarded path: those ask every time, and their prompt offers no
`always'.  A call whose paths cannot be resolved is not covered."
  (condition-case nil
      (let ((exposure (ordo-native-tools--exposure session tool args)))
        (not (or (car exposure) (cdr exposure))))
    (error nil)))

(defconst ordo-native-tools-secret-environment
  "_KEY\\'\\|SECRET\\|TOKEN\\|PASSW\\|CREDENTIAL\\|_PAT\\'"
  "Environment variable names a tool process does not inherit.
Matched without regard to case.  A shell command the model runs would
otherwise read a key or token from Emacs's own environment.")

(defun ordo-native-tools--environment ()
  "Return `process-environment' without the secret variables.
See `ordo-native-tools-secret-environment'."
  (let ((case-fold-search t))
    (cl-remove-if (lambda (entry)
                    (string-match-p ordo-native-tools-secret-environment
                                    (substring entry 0 (string-search "=" entry))))
                  process-environment)))

;;;; Dispatch
;;
;; A model's tool call comes in here whole, as the reply gave it, and
;; leaves as one result: run, refused, or an error.  Whether it asks is
;; decided only by `ordo-native-tools-call-asks-p', and the session's
;; `always' list is kept here.  The mode is read from the session and the
;; request is queued here too, so ordo-native.el hands over only the call
;; and its display fields, and decides nothing.

(defun ordo-native-tools--names ()
  "Return the names of ordo's own tools."
  (mapcar (lambda (d) (plist-get (plist-get d :function) :name))
          (ordo-native-tools-definitions)))

(defun ordo-native-tools--echo (value)
  "Return VALUE as text for an error result, cut to 200 characters.
VALUE is the model's own output, which may be of any length."
  (let ((text (format "%s" value)))
    (if (> (length text) 200) (concat (substring text 0 200) "...") text)))

(defun ordo-native-tools-parse (call)
  "Return (TOOL . ARGS) for CALL, a reply's (:id ID :name NAME :arguments JSON).
ARGS is the arguments object as a plist.  Signal `ordo-native-tools-error'
for a NAME that is none of the ten tools, a crew tool or an MCP tool's
offered name, and for arguments that are not a JSON object."
  (let ((name (plist-get call :name)))
    (unless (or (member name (ordo-native-tools--names))
                (member name ordo-native-tools-crew-tools)
                (ordo-native-tools-mcp-p name))
      (signal 'ordo-native-tools-error
              (list (format "Unknown tool %s; the tools are %s"
                            (ordo-native-tools--echo name) (string-join (ordo-native-tools--names) ", ")))))
    (let ((args (condition-case err
                    (json-parse-string (or (plist-get call :arguments) "")
                                       :object-type 'plist :array-type 'array
                                       :null-object nil :false-object nil)
                  (json-error
                   (signal 'ordo-native-tools-error
                           (list (format "The arguments are not valid JSON (%s): %s"
                                         (error-message-string err)
                                         (ordo-native-tools--echo
                                          (plist-get call :arguments)))))))))
      (unless (listp args)
        (signal 'ordo-native-tools-error (list "The arguments must be a JSON object")))
      (cons name args))))

(defun ordo-native-tools-options (once)
  "Return the permission options, without `always' when ONCE is non-nil.
The kinds are ACP's, which the chat buffer's keys read."
  (vconcat
   (list (list :optionId "allow" :name "Allow" :kind "allow_once"))
   (unless once
     (list (list :optionId "always" :name "Always allow" :kind "allow_always")))
   (list (list :optionId "deny" :name "Deny" :kind "reject_once"))))

(defun ordo-native-tools-crew-identity (session)
  "Return (MEMBER . ROOT) when SESSION is a crew member, else nil.
It is the crew's own record of the member it started SESSION as, which
`ordo crew-mcp' gets as CREW_AGENT and CREW_PROJECT; nothing the model
sends can change it."
  (and (fboundp 'ordo-crew-session-identity)
       (featurep 'ordo-crew-rpc)
       (ordo-crew-session-identity session)))

(defun ordo-native-tools--crew-definitions (actor)
  "Return the crew tools ACTOR is offered as OpenAI definitions.
They are the tools of `ordo-native-tools-crew-tools' that the crew's MCP
server lists to ACTOR, so a lead session is offered the lead's four; see
`ordo-crew--mcp-tools-for'.  Their descriptions and schemas are the crew
MCP server's own."
  (cl-loop for tool in (ordo-crew--mcp-tools-for actor)
           when (member (plist-get tool :name) ordo-native-tools-crew-tools)
           collect (list :type "function"
                         :function (list :name (plist-get tool :name)
                                         :description (plist-get tool :description)
                                         :parameters (plist-get tool :inputSchema)))))

(defun ordo-native-tools-crew-heard (session)
  "Tell the crew that SESSION's crew tools are loaded, when it is a member.
An ACP member's crew MCP program does so when its tool list is read;
a native member's tools are in Emacs, so they are loaded at start."
  (when-let* ((identity (ordo-native-tools-crew-identity session)))
    (ordo-crew--rpc-call ordo-crew-rpc-heard-function (car identity) (cdr identity) nil)))

(defun ordo-native-tools--crew (session tool args limit)
  "Return the result of crew TOOL with ARGS, called as SESSION's member.
The call goes to the crew in this Emacs as `ordo crew-mcp' sends it,
with the member and project of `ordo-native-tools-crew-identity'.  An
argument the tool's schema lacks, such as an actor, is dropped by the
crew.  A session that is not a crew member gets an error result."
  (if-let* ((identity (ordo-native-tools-crew-identity session)))
      (let* ((arguments (cl-loop for (key value) on args by #'cddr
                                 collect (cons (intern (substring (symbol-name key) 1)) value)))
             (result (ordo-crew--mcp-call (car identity) (cdr identity)
                                          `((name . ,tool) (arguments . ,arguments)))))
        (ordo-native-tools--result (plist-get (aref (plist-get result :content) 0) :text)
                                   (eq (plist-get result :isError) t) limit))
    (ordo-native-tools--result
     (format "%s is a crew tool, and this session is not a crew member" tool) t nil)))

(defun ordo-native-tools--call (session tool args limit done &optional process)
  "Run TOOL with ARGS for SESSION, as `ordo-native-tools-run' does.
A crew tool of `ordo-native-tools-crew-tools' goes to the crew, as
`ordo-native-tools--crew' says, and returns no process.  PROCESS is called
with each process the tool starts, so that a fetch's second hop is
cancellable as its first is."
  (if (member tool ordo-native-tools-crew-tools)
      (progn (funcall done (ordo-native-tools--crew session tool args limit)) nil)
    (ordo-native-tools-run session tool args limit done process)))

(cl-defun ordo-native-tools-dispatch (session call &key limit live display run process done)
  "Run CALL, a model's tool call, for SESSION; ask first if need be.
CALL is (:id ID :name NAME :arguments JSON), as a reply gives it.  The
mode is SESSION's own.  DONE is called once with the result, as for
`ordo-native-tools-run', whose LIMIT this is.  An unknown tool or
arguments that are not a JSON object give an error result and ask
nothing.  RUN, when given, is called with no argument just before the
tool starts, and PROCESS with the tool's process when one starts.

When the call must ask, this queues the request on SESSION with
`ordo-session-request-permission'; DISPLAY is its `toolCall', whose
`:title' is the request's title.  The person's answer reaches
`ordo-native-tools-answer'.  LIVE, when given, is a predicate: once it
returns nil, an answer does nothing.  `always' allows the tool for the
rest of the session only when the options offered it; otherwise it
allows this call once."
  (let ((parsed (condition-case err
                    (ordo-native-tools-parse call)
                  (ordo-native-tools-error
                   (funcall done (ordo-native-tools--result (cadr err) t nil))
                   nil))))
    (when parsed
      (let* ((tool (car parsed))
             (args (cdr parsed))
             (mode (ordo-native-tools--mode session))
             (start
              (lambda ()
                ;; An error before DONE is this call's result; one after
                ;; it comes from DONE's own work and is passed on.
                (let ((called nil))
                  (condition-case err
                      (progn
                        (when run (funcall run))
                        (let ((proc (ordo-native-tools--call
                                     session tool args limit
                                     (lambda (result) (setq called t) (funcall done result))
                                     process)))
                          (when (and process (processp proc)) (funcall process proc))))
                    (error
                     (when called (signal (car err) (cdr err)))
                     (funcall done (ordo-native-tools--result
                                    (format "failed: %s" (ordo-native-tools--echo
                                                          (error-message-string err)))
                                    t nil))))))))
        (cond
         ((not (ordo-native-tools-call-asks-p session tool args mode))
          (funcall start))
         ((and (member tool (ordo-native-tools--always session))
               (ordo-native-tools-always-covers-p session tool args))
          (funcall start))
         (t
          (let ((once (not (ordo-native-tools-always-covers-p session tool args))))
            (ordo-session-request-permission
             session
             (list :request
                   (list :call call
                         :answer
                         (lambda (choice)
                           (when (or (null live) (funcall live))
                             (pcase choice
                               ((or 'allow 'always)
                                (when (and (eq choice 'always) (not once))
                                  (ordo-native-tools--allow-always session tool))
                                (funcall start))
                               ('deny
                                (funcall done (ordo-native-tools--result
                                               "denied by the user" t nil)))
                               (_
                                (funcall done (ordo-native-tools--result
                                               "cancelled by the user" t nil)))))))
                   :title (plist-get display :title)
                   :options (ordo-native-tools-options once)
                   :toolCall display)))))
        nil))))

(defun ordo-native-tools-answer (request choice)
  "Answer REQUEST, as `ordo-native-tools-dispatch' queued it, with CHOICE."
  (when-let* ((answer (plist-get request :answer)))
    (funcall answer choice)))

;;;; Entries

(defun ordo-native-tools-entry (tool args session)
  "Return the tool entry fields for a call of TOOL with ARGS in SESSION.
The kinds and `:rawInput' are ACP's, so the chat buffer draws them as it
draws a Claude tool call."
  (let ((path (plist-get args :path)))
    (list :title (pcase tool
                   ((pred ordo-native-tools-mcp-p) tool)
                   ("web_fetch" (format "Fetch %s" (plist-get args :url)))
                   ("web_search" (format "Search the web for %s" (plist-get args :query)))
                   ("read" (format "Read %s" path))
                   ("write" (format "Write %s" path))
                   ("edit" (format "Edit %s" path))
                   ("shell" (format "Run %s" (plist-get args :command)))
                   ("grep" (format "Search for %s" (plist-get args :pattern)))
                   ("find" (format "Find %s" (plist-get args :glob)))
                   ("history" (if (plist-get args :call_id)
                                  (format "Read back %s" (plist-get args :call_id))
                                "Read back earlier messages"))
                   (_ tool))
          :kind (pcase tool
                  ((or "read" "history") "read")
                  ((or "write" "edit") "edit")
                  ("shell" "execute")
                   ((or "grep" "find" "web_search") "search")
                  (_ "other"))
          :rawInput args
          :locations (condition-case nil
                         (vector (list :path (ordo-native-tools-resolve session path)))
                       ;; No path, or one the call's run refuses.
                       (ordo-native-tools-error [])))))

;;;; Running

(defun ordo-native-tools-cut (text limit &optional note)
  "Return TEXT, or its first and last LIMIT/2 characters when it is longer.
A line between them says how much was cut, followed by NOTE when it is
given.  A nil LIMIT cuts nothing."
  (if (or (null limit) (<= (length text) limit))
      text
    (let ((half (/ limit 2)))
      (concat (substring text 0 half)
              (format "\n[... %d characters cut%s ...]\n"
                      (- (length text) (* 2 half)) (if note (concat "; " note) ""))
              (substring text (- (length text) half))))))

(defun ordo-native-tools--text-item (text)
  "Return the ACP content item for TEXT."
  (list :type "content" :content (list :type "text" :text text)))

(defun ordo-native-tools--result (text failed limit)
  "Return the result plist for TEXT cut to LIMIT, FAILED or not.
A cut result also holds the uncut TEXT as `:full', for the message log.
A NUL or a byte that is not UTF-8 becomes U+FFFD: the request is JSON,
which carries no raw bytes, and one would fail every later request."
  (let* ((text (replace-regexp-in-string "[\0\x3fff80-\x3fffff]" "\uFFFD" text t t))
         (cut (ordo-native-tools-cut text limit)))
    (append (list :text cut :failed failed :content (list (ordo-native-tools--text-item cut)))
            (unless (eq cut text) (list :full text)))))

(defun ordo-native-tools--read (file args limit)
  "Return the result of reading FILE with ARGS' range, cut to LIMIT."
  (condition-case err
      (let* ((offset (or (plist-get args :offset) 1))
             (text (plist-get (ordo-acp-fs-read (list :path file :line offset
                                                      :limit (plist-get args :limit)))
                              :content)))
        (if (string-search "\0" text)
            (ordo-native-tools--result (format "%s is a binary file" file) t nil)
          (ordo-native-tools--result
           (let ((n (1- offset)))
             (mapconcat (lambda (line) (format "%d\t%s" (cl-incf n) line))
                        (string-lines text) "\n"))
           nil limit)))
    (jsonrpc-error
     (ordo-native-tools--result (alist-get 'jsonrpc-error-message (cdr err)) t nil))
    (error (ordo-native-tools--result (error-message-string err) t nil))))

(defun ordo-native-tools--old-text (file)
  "Return FILE's text as the session sees it, or nil when there is none."
  (condition-case nil
      (plist-get (ordo-acp-fs-read (list :path file)) :content)
    (error nil)))

(defun ordo-native-tools--write (session file old new done)
  "Write NEW to FILE for SESSION through ordo-acp-fs, then call DONE.
OLD is the text before, for the diff.  A buffer with unsaved edits
raises a conflict entry, and DONE waits for the person."
  (ordo-acp-fs-write
   session (list :path file :content new)
   (lambda (failure)
     (funcall done
              (if failure
                  (ordo-native-tools--result
                   (format "Not written: %s" (plist-get failure :message)) t nil)
                (list :text (format "Wrote %s" file) :failed nil
                      :content (list (list :type "diff" :path file
                                           :oldText old :newText new))))))))

(defun ordo-native-tools--edit (session file args done)
  "Replace ARGS' `old_string' with `new_string' once in FILE, then call DONE."
  (let ((old (ordo-native-tools--old-text file))
        (from (plist-get args :old_string))
        (to (plist-get args :new_string)))
    (cond
     ((null old) (funcall done (ordo-native-tools--result (format "File not found: %s" file) t nil)))
     ((not (and (stringp from) (not (string-empty-p from)) (stringp to)))
      (funcall done (ordo-native-tools--result "old_string and new_string must be strings, and old_string not empty" t nil)))
     (t
      (let ((count (cl-loop with start = 0
                            for at = (string-search from old start)
                            while at count t do (setq start (+ at (length from))))))
        (if (/= count 1)
            (funcall done (ordo-native-tools--result
                           (if (zerop count)
                               (format "old_string does not occur in %s" file)
                             (format "old_string occurs %d times in %s; it must occur once" count file))
                           t nil))
          (let ((at (string-search from old)))
            (ordo-native-tools--write
             session file old
             (concat (substring old 0 at) to (substring old (+ at (length from))))
             done))))))))

(defun ordo-native-tools--relative (text project)
  "Return TEXT with each line's leading PROJECT or \"./\" taken off."
  (let ((prefix (regexp-quote (file-name-as-directory project))))
    (replace-regexp-in-string (concat "^\\(?:" prefix "\\|\\./\\)") "" text t t)))

(defconst ordo-native-tools--default-cap 250000
  "Characters a tool process may print, over 4.
The cap does not follow the result limit: the whole output goes to the
message log, and only the result in the conversation is cut.")

(defun ordo-native-tools--timeout (requested)
  "Return the seconds a shell call may run: REQUESTED, capped.
A REQUESTED that is not a positive number is ignored, and none may pass
`ordo-native-tools-shell-timeout'."
  (if (and (numberp requested) (> requested 0))
      (min requested ordo-native-tools-shell-timeout)
    ordo-native-tools-shell-timeout))

(defun ordo-native-tools--process (session name command limit done &optional timeout finish)
  "Run COMMAND in SESSION's project and call DONE with its result, once.
NAME names the process.  TIMEOUT, in seconds, kills it.  FINISH, when
given, turns (OUTPUT . EXIT-CODE) into the result plist; the default
reports the output and fails on a non-zero exit.  Return the process."
  (let* ((project (file-name-as-directory (ordo-session-project session)))
         (default-directory project)
         (process-environment (ordo-native-tools--environment))
         (buffer (generate-new-buffer (format " *ordo-native-%s*" name)))
         (called nil) (timed-out nil) (timer nil)
         (finish (or finish
                     (lambda (output code)
                       (ordo-native-tools--result
                        (if (zerop code) output
                          (format "%s\n[exit code %d]" output code))
                        (not (zerop code)) limit))))
         (cap (* 4 ordo-native-tools--default-cap))
         (stopped nil)
         (proc nil))
    (setq proc
          (condition-case err
              (make-process
           :name (format "ordo-native-%s" name) :buffer buffer
           :command command :connection-type 'pipe :noquery t
           ;; Keep at most CAP characters: a command that prints without
           ;; end is killed rather than filling Emacs.
           :filter
           (lambda (p chunk)
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (if (> (+ (buffer-size) (length chunk)) cap)
                     (progn (insert (substring chunk 0 (max 0 (- cap (buffer-size)))))
                            (unless stopped
                              (setq stopped t)
                              (delete-process p)))
                   (goto-char (point-max))
                   (insert chunk)))))
           :sentinel
           (lambda (p _event)
             (unless (or called (process-live-p p))
               (setq called t)
               (when timer (cancel-timer timer))
               (let ((output (with-current-buffer buffer (buffer-string))))
                 (kill-buffer buffer)
                 (funcall done
                          (cond
                           (timed-out
                            (ordo-native-tools--result
                             (format "%s\n[timed out after %s seconds]" output timeout)
                             t limit))
                           (stopped
                            (ordo-native-tools--result
                             (format "%s\n[output stopped after %d characters; the command was killed]"
                                     output cap)
                             t limit))
                           (t
                            (funcall finish (ordo-native-tools--relative output project)
                                     (process-exit-status p)))))))))
            ;; A command that cannot start leaves no buffer behind.
            (error (kill-buffer buffer)
                   (signal (car err) (cdr err)))))
    ;; Nothing is ever typed at a tool: a command that reads its input
    ;; (`cat', or ripgrep given no path) gets end-of-file, not a hang.
    ;; A command may already have exited, and then there is no one to
    ;; tell: the sentinel reports it.
    (ignore-errors (process-send-eof proc))
    (when timeout
      (setq timer (run-at-time timeout nil
                               (lambda ()
                                 (when (process-live-p proc)
                                   (setq timed-out t)
                                   (delete-process proc))))))
    proc))

(defun ordo-native-tools--search-finish (limit)
  "Return the FINISH function for grep: exit 1 is no match, not a failure."
  (lambda (output code)
    (pcase code
      (0 (ordo-native-tools--result output nil limit))
      (1 (ordo-native-tools--result "No matches." nil nil))
      (_ (ordo-native-tools--result (format "%s\n[exit code %d]" output code) t limit)))))

(defun ordo-native-tools--rg ()
  "Return the ripgrep program's file name, or nil when there is none."
  (and ordo-native-tools-rg-program (executable-find ordo-native-tools-rg-program)))

(defun ordo-native-tools--find-in-emacs (session dir glob limit)
  "Return the result of listing files under DIR matching GLOB, without ripgrep.
A GLOB without \"/\" matches file names, one with \"/\" the path
relative to SESSION's project.  `.git' is skipped."
  (let* ((project (file-name-as-directory (ordo-session-project session)))
         (regexp (wildcard-to-regexp glob))
         (files (directory-files-recursively
                 dir "" nil (lambda (d) (not (equal (file-name-nondirectory d) ".git")))))
         (hits (cl-loop for f in files
                        for rel = (file-relative-name f project)
                        when (string-match-p regexp (if (string-search "/" glob)
                                                        rel
                                                      (file-name-nondirectory f)))
                        collect rel)))
    (ordo-native-tools--result (if hits (string-join (sort hits #'string<) "\n") "No files.")
                               nil limit)))

(defun ordo-native-tools--check-args (session tool args)
  "Signal `ordo-native-tools-error' unless ARGS fit TOOL's definition.
The definitions are SESSION's, so an MCP tool of one of its servers is
found too.  Each required argument must be a string, and so must
an optional `path', `glob', `call_id' or `pattern' that is given;
`offset' and `limit' must be integers.  An MCP tool's own schema is
not applied here: its server checks its arguments and answers with
an error result when they are wrong, and its schema may require what
is not a string."
  (let ((def (cl-find tool (ordo-native-tools-definitions session)
                      :key (lambda (d) (plist-get (plist-get d :function) :name))
                      :test #'equal)))
    (unless def
      (signal 'ordo-native-tools-error (list (format "No tool named %s" tool))))
    (unless (ordo-native-tools-mcp-p tool)
      (dolist (name (append (plist-get (plist-get (plist-get def :function) :parameters) :required)
                            nil))
        (unless (stringp (plist-get args (intern (concat ":" name))))
          (signal 'ordo-native-tools-error (list (format "%s needs %s as a string" tool name)))))
      (dolist (key '(:path :glob :call_id :pattern))
        (unless (or (null (plist-get args key)) (stringp (plist-get args key)))
          (signal 'ordo-native-tools-error (list (format "%s must be a string" key)))))
      (dolist (key '(:offset :limit :count))
        (unless (or (null (plist-get args key)) (integerp (plist-get args key)))
          (signal 'ordo-native-tools-error (list (format "%s must be an integer" key))))))))

(defun ordo-native-tools-run (session tool args limit done &optional process)
  "Run TOOL with ARGS for SESSION, and call DONE once with its result.
The result is (:text STRING :failed BOOL :content ITEMS), with TEXT cut
to LIMIT characters.  Return the process for `shell', `grep' and `find'
when one runs, else nil; an MCP call has none, and calls DONE from its
server's own answer, as the web tools do.  PROCESS, when given, is called
with each process the tool starts.  The caller has checked the permission.
Malformed arguments, an unknown tool and a remote path are an error
result, never a Lisp error.  An error raised after DONE was called comes
from DONE's own work, so it is passed on and DONE is not called again."
  (let ((called nil))
    (condition-case err
        (progn
          (ordo-native-tools--check-args session tool args)
          (ordo-native-tools--run session tool args limit
                                  (lambda (result) (setq called t) (funcall done result))
                                  process))
      (error
       (when called (signal (car err) (cdr err)))
       (funcall done (ordo-native-tools--result
                      (if (eq (car err) 'ordo-native-tools-error)
                          (cadr err)
                        (error-message-string err))
                      t nil))
       nil))))

(defun ordo-native-tools--run (session tool args limit done &optional process)
  "Run TOOL with ARGS, checked, for SESSION; see `ordo-native-tools-run'."
  (let* ((path (plist-get args :path))
         (file (and path (ordo-native-tools-resolve session path)))
         (rg (ordo-native-tools--rg))
         (answer (lambda (result)
                   (funcall done (ordo-native-tools--result
                                  (car result) (cdr result) limit)))))
    (pcase tool
      ("web_fetch"
       (ordo-native-web-fetch (plist-get args :url) answer process))
      ("web_search"
       (ordo-native-web-search (plist-get args :query)
                               (or (plist-get args :count) 5)
                               answer process))
      ((pred ordo-native-tools-mcp-p)
       (ordo-native-mcp-call
        session tool args
        (lambda (result)
          (funcall done (ordo-native-tools--result (car result) (cdr result) limit))))
       nil)
      ("read" (funcall done (ordo-native-tools--read file args limit)) nil)
      ;; The pages are cut to LIMIT already; a second cut would point
      ;; `history' at itself.
      ("history" (funcall done (let ((r (ordo-native-history session args limit)))
                                 (ordo-native-tools--result (car r) (cdr r) nil)))
                 nil)
      ("write"
       (ordo-native-tools--write session file (ordo-native-tools--old-text file)
                                 (plist-get args :content) done)
       nil)
      ("edit" (ordo-native-tools--edit session file args done) nil)
      ;; The child is another session, not a process, so the delegate
      ;; answers DONE itself; see ordo-native-delegate.el.
      ("delegate" (ordo-native-delegate session args limit done) nil)
      ("shell"
       (let ((timeout (ordo-native-tools--timeout (plist-get args :timeout))))
         (ordo-native-tools--process
          session "shell"
          (list shell-file-name shell-command-switch (plist-get args :command))
          limit done timeout)))
      ("grep"
       (let ((pattern (plist-get args :pattern)) (glob (plist-get args :glob)))
         (ordo-native-tools--process
          session "grep"
          (if rg
              `(,rg "--line-number" "--no-heading" "--color" "never" "-e" ,pattern
                    ,@(and glob (list "-g" glob)) ,(or file "."))
            `("grep" "-rnE" "--exclude-dir=.git" "-e" ,pattern
              ,@(and glob (list (concat "--include=" glob))) ,(or file ".")))
          limit done nil (ordo-native-tools--search-finish limit))))
      ("find"
       (let ((glob (plist-get args :glob)))
         (if rg
             (ordo-native-tools--process
              session "find" `(,rg "--files" "-g" ,glob ,(or file "."))
              limit done nil (ordo-native-tools--search-finish limit))
           (funcall done (ordo-native-tools--find-in-emacs
                          session (or file (ordo-session-project session)) glob limit))
           nil))))))

(provide 'ordo-native-tools)
;;; ordo-native-tools.el ends here
