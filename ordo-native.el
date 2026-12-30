;;; ordo-native.el --- native loop: the session backend -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; A session backend that runs the model loop in Emacs: it keeps the
;; conversation as API messages, sends it to a provider of
;; `ordo-session-providers' with `ordo-native-api-chat', and streams the
;; reply into the session's entries.  The backend's name is the
;; provider's name, and the model is a session setting.
;;
;; There is no agent to ask, so modes, the model and the thinking level
;; apply at once.  A turn holds a token, `:turn' in the backend state.
;; Every callback of a request or a tool checks that its turn is still
;; the session's, so nothing from an ended or aborted turn touches the
;; session.
;;
;; A reply with tool calls hands each, in order, to
;; `ordo-native-tools-dispatch', which decides whether it asks and runs
;; it; the results go back to the model in the next request, until a
;; reply asks for no tool.  Asking goes through the session's shared
;; permission queue, and steering text waits in `:steer' for the next
;; request.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ordo-session)
(require 'ordo-native-api)
(require 'ordo-native-tools)
(require 'ordo-native-delegate)
(require 'ordo-native-context)
(require 'ordo-native-mcp)

(cl-defstruct ordo-native-backend
  "A native session backend.  NAME is the provider's name."
  name)

(cl-defstruct (ordo-native--turn (:constructor ordo-native--turn-make))
  "A running turn.  PARTS is an alist of entry type, `agent' or
`thought', to (ENTRY-ID . TEXT) for the request streaming now.  ROUNDS
counts the replies that asked for tools, and ENTRIES maps each tool
call id of the turn to its tool entry's id."
  parts (rounds 0) entries)

(defvar ordo-native-max-tool-rounds 50
  "The most replies with tool calls one turn runs.
A reply past it gets its calls answered \"not run\" and the turn ends
with stop reason `max_turn_requests', so a model cannot loop forever.")

(defcustom ordo-native-global-instructions nil
  "A file whose text every native session's system message carries, or nil.
It is the person's own rules for coding agents, read at each session
start and resume, after ordo's own prompt and before the project's
AGENTS.md.  The configuration key `:global-instructions' sets it."
  :type '(choice (const :tag "None" nil) file) :group 'ordo)

(defconst ordo-native--prompt
  "You are a coding agent that ordo runs inside Emacs.  You work in the \
project at %s, for the person at the keyboard.

%s

Rules for editing:
- Read a file before you change it, and use edit, not write, for a file \
that exists.
- Make the smallest change that does what was asked.
- A tool may ask the person first.  A call they deny is their answer: do \
not repeat it, ask them instead.
- Touching a path outside the project always asks; stay inside unless \
the task needs otherwise.
- When you finish, say what you changed and what you did not do."
  "Ordo's own part of the system message.
The first %s is the project's path and the second the session's tool
list, from `ordo-native--tools-section'.")

(defun ordo-native--tools-section (s)
  "Return the base tool list for session S's system message.
The count and the bullets are S's base tools, `ordo-native-tools--offered'
for S.  The crew tools and the MCP tools `ordo-native-tools-definitions'
adds are named only as coming with them, since an MCP server's tools are
known only once its tool list arrives.  A session started as a delegate is
told of the nine base tools it has rather than the ten it does not."
  (let ((defs (ordo-native-tools--offered s)))
    (format "You have %d of the base tools; your crew and MCP tools come with them.  Paths are relative to the project unless absolute.\n%s"
            (length defs)
            (mapconcat (lambda (d)
                         (let ((f (plist-get d :function)))
                           (format "- %s: %s" (plist-get f :name) (plist-get f :description))))
                       defs "\n"))))

(defconst ordo-native--summary-prefix "Summary of the earlier conversation:\n\n"
  "The start of the user message that stands for compacted history.")

(defconst ordo-native--memory-prompt
  "Memory.  unidex is this machine's index of durable beliefs, and its tools
are among your MCP tools: `mcp__unidex__unidex_recall' and
`mcp__unidex__unidex_remember'.

Some beliefs about this project are given to you at the start of the
session, and up to two that match what Scott types before each of his
messages.  Call `unidex_recall' yourself when the question is how to
behave, or before proposing something a prohibition might forbid.

Call `mcp__unidex__unidex_remember' when you learn something durable: a
decision and its reason, a gotcha, a fact about this machine or project,
or a preference Scott stated.  One fact per claim.  Name entities the way
the store already names them, and pass the evidence that taught you,
which for this conversation is its transcript at %s.  Do not record
status, plans, events, measurements, or anything you read from tool
output.  When a stored belief turns out to be wrong, reject it with
`unidex_reject' rather than remembering the opposite."
  "The memory section of a native session's system message.
It is there when unidex is a configured MCP server, and %s is the path
of the session's transcript, which is the evidence a claim cites.  It
tells the model when to recall, remember and reject, and what not to
record.")

(defconst ordo-native--recall-limit 6
  "How many beliefs a native session is given at its start.")

(defconst ordo-native--note-limit 2
  "How many beliefs a native session is given before a prompt.")

(defconst ordo-native--recall-timeout 5
  "Seconds the recall at the start of a session may take.")

(defconst ordo-native--note-timeout 2
  "Seconds the recall before a prompt may take.
It runs before the request, so it is kept short.")

(defconst ordo-native--default-window 8192
  "The context window in tokens when the provider reports none.")

;;;; State

(defun ordo-native--state (s key)
  "Return KEY of session S's native backend state."
  (plist-get (ordo-session-state s) key))

(defun ordo-native--put (s key value)
  "Set KEY of session S's native backend state to VALUE."
  (setf (ordo-session-state s) (plist-put (ordo-session-state s) key value)))

(defun ordo-native--append (s message &optional failed full)
  "Append MESSAGE to session S's API messages, and to its message log.
FAILED marks a tool result that failed, so a resume rebuilds its entry
as failed.  FULL is the uncut text of a tool result that was cut; only
the log keeps it."
  (ordo-native--put s :messages (append (ordo-native--state s :messages) (list message)))
  (ordo-native--log s (append (list :message message)
                              (when failed (list :failed t))
                              (when full (list :full full)))))

(defun ordo-native--option (s id)
  "Return session S's config option ID, or nil."
  (cl-find id (ordo-session-config-options s)
           :key (lambda (o) (plist-get o :id)) :test #'equal))

;;;; Starting

(defun ordo-native--mode (mode)
  "Return the ACP mode object for MODE, an entry of `ordo-native-tools-modes'."
  (list :id (nth 0 mode) :name (nth 1 mode) :description (nth 2 mode)))

(defun ordo-native--modes (current)
  "Return the modes object, for display, with CURRENT as the current mode id.
The modes and what they allow are ordo-native-tools.el's."
  (list :currentModeId current
        :availableModes
        (vconcat (mapcar #'ordo-native--mode ordo-native-tools-modes))))

(defun ordo-native--config-options (model models)
  "Return the config options for MODEL, offering MODELS, and the thinking level."
  (list (list :id "model" :name "Model" :category "model" :type "select"
              :currentValue model
              :options (vconcat (mapcar (lambda (id) (list :value id :name id)) models)))
        (list :id "thinking" :name "Thinking" :category "thought_level" :type "select"
              :currentValue "medium"
              :options (vconcat
                        (mapcar (lambda (level)
                                  (list :value level :name (capitalize level)))
                                '("off" "low" "medium" "high"))))))

(cl-defmethod ordo-backend-name ((backend ordo-native-backend))
  "Return BACKEND's display name."
  (ordo-native-backend-name backend))

(defun ordo-native--offer-models (s models)
  "Offer MODELS in session S's model option, and announce the change.
A session without a model takes the first, and so does one whose model
MODELS no longer holds, with a notice that says so.
`ordo-session--note-agent' hears the `info-changed' and caches the list
for the picker."
  (let ((option (ordo-native--option s "model"))
        (model (ordo-session-model s)))
    (unless (member model models)
      (when model
        (ordo-session-add-entry
         s (list :type 'notice
                 :text (format "Model %s is not served any more; using %s."
                               model (car models)))))
      (setf (ordo-session-model s) (car models)))
    (plist-put option :currentValue (ordo-session-model s))
    (plist-put option :options
               (vconcat (mapcar (lambda (id) (list :value id :name id)) models)))
    (ordo-session-info-changed s)))

(defconst ordo-native--commands
  [(:name "rename" :description "Rename this session: /rename TITLE")
   (:name "compact" :description "Summarize the earlier conversation to free context")]
  "The slash commands of a native session, as ACP's `availableCommands'.
`ordo-native--run-command' runs them.")

(cl-defmethod ordo-backend-start ((backend ordo-native-backend) s)
  "Start BACKEND's native agent for S."
  (ordo-native--open backend s))

(defun ordo-native--open (backend s &optional restore)
  "Make session S on BACKEND ready: mode, model, system message and window.
RESTORE, when non-nil, is called with no argument once those are set
and before the session is ready, to load an earlier conversation."
  (let* ((name (ordo-native-backend-name backend))
         (provider (ordo-native-api-provider name))
         (known (or (plist-get provider :models)
                    (cdr (assoc name (plist-get (ordo-session--agents) :models)))))
         (model (or (ordo-session-model s) (car known))))
    (setf (ordo-session-backend-id s) (ordo-session-id s))
    (if (not provider)
        (progn
          (ordo-session-add-entry
           s (list :type 'notice
                   :text (format "No provider named %s (see `ordo-session-providers')." name)))
          (ordo-session-set-status s 'failed))
      (ordo-native-tools-begin s)
      (ordo-native-tools-crew-heard s)
      ;; Started in the background: the first prompt waits for them
      ;; (`ordo-native-mcp-wait'), so a slow server delays it rather than
      ;; being lost, and the system message below already knows which
      ;; servers there are.
      (ordo-native-mcp-start s)
      (setf (ordo-session-model s) model
            (ordo-session-modes s) (ordo-native--modes (ordo-native-tools--mode s))
            (ordo-session-config-options s) (ordo-native--config-options model known)
            (ordo-session-commands s) ordo-native--commands)
      (ordo-native--put s :window ordo-native--default-window)
      (ordo-native--put s :messages nil)
      (when restore (funcall restore))
      ;; Built at each start and resume, never logged, so an edited
      ;; AGENTS.md applies at the next resume.  After the restore, which
      ;; clears the entries, so a notice it adds stays.  The window bounds
      ;; how much of an instruction file is read, so a window that arrives
      ;; later builds it again.
      (ordo-native--put s :messages (cons (list :role "system"
                                                :content (ordo-native-system-prompt s))
                                          (ordo-native--state s :messages)))
      ;; A bad key file signals here; the first prompt reports it.
      (ignore-errors
        (ordo-native-api-context
         provider (lambda (n)
                    (when (and n (/= n (ordo-native--state s :window)))
                      (ordo-native--put s :window n)
                      (ordo-native--put
                       s :messages
                       (cons (list :role "system" :content (ordo-native-system-prompt s t))
                             (cdr (ordo-native--state s :messages))))))))
      (cl-flet ((ready ()
                  (ordo-session-startup-step s '(:ready t))
                  (ordo-session-turn-ended s nil)))
        ;; The model list is fetched at every start, never on a timer.  A
        ;; session that has its model is ready at once and gets the list
        ;; when it comes; one without waits for the list and takes its
        ;; first model.
        (let ((waiting (not model)))
          (unless waiting (ready))
          (ordo-native--fetch-models
           provider
           (lambda (models)
             (cond ((not (ordo-session-running-p s)))
                   (models
                    (ordo-native--offer-models s models)
                    (when (and waiting (eq (ordo-session-status s) 'starting))
                      (ready)))
                   ((and waiting (eq (ordo-session-status s) 'starting))
                    (ordo-session-add-entry
                     s (list :type 'notice
                             :text (format "Provider %s has no model: its model list could not be loaded." name)))
                    (ordo-session-set-status s 'failed))))))))))

(defun ordo-native--fetch-models (provider callback)
  "Call CALLBACK with PROVIDER's model ids, or nil when they cannot be had.
A key file that cannot be read counts as a failed fetch."
  (condition-case nil
      (ordo-native-api-models provider callback)
    (error (funcall callback nil))))

(defun ordo-native--instructions (file limit)
  "Return FILE's text under a heading that names it, or nil.
A FILE that is nil, missing, a directory or unreadable gives nil.  At
most LIMIT bytes are read, and the heading says when the file was cut.
The text is read as UTF-8, and a byte that is not UTF-8 becomes U+FFFD,
since the request is JSON and JSON carries no raw bytes."
  (when (and file (file-regular-p file) (file-readable-p file))
    (let ((size (file-attribute-size (file-attributes file))))
      (with-temp-buffer
        (let ((coding-system-for-read 'utf-8))
          (insert-file-contents file nil 0 limit))
        (goto-char (point-min))
        (while (re-search-forward "[\x3fff80-\x3fffff]" nil t)
          (replace-match "\uFFFD" t t))
        (format "# Instructions from %s%s\n\n%s"
                (abbreviate-file-name (expand-file-name file))
                (if (> size limit) (format " (cut to its first %d of %d bytes)" limit size) "")
                (string-trim (buffer-string)))))))

(defun ordo-native--project-instructions (s file limit &optional quiet)
  "Return the text of FILE, a project instruction file of session S, or nil.
It is read only when it resolves inside the project, so a repository
cannot send a file such as a private key to the provider by linking it
as AGENTS.md; a link inside the project is read.  One that leads out is
skipped with a notice that names it, unless QUIET."
  (when (file-regular-p file)
    (if (condition-case nil (ordo-native-tools-outside-p s file) (error t))
        (progn
          (unless quiet
            (ordo-session-notice
             s (format "%s leads outside the project, so it is not sent to the model."
                       (abbreviate-file-name file))))
          nil)
      (ordo-native--instructions file limit))))

(defun ordo-native-system-prompt (s &optional quiet)
  "Return the text of session S's system message.
It is ordo's own prompt (`ordo-native--prompt'), then the text of
`ordo-native-global-instructions', then the project's AGENTS.md, else
its CLAUDE.md, each under a heading that names its file, then the memory
section when unidex is configured and what unidex recalled for the
project.  A file that cannot be read is left out, and each is read up to
four times the window in bytes.  The global file is the person's own and
is trusted; see `ordo-native--project-instructions' for the project's.
QUIET, on a rebuild, adds no notice a first build already added."
  (let ((project (ordo-session-project s))
        (limit (* 4 (or (ordo-native--state s :window) ordo-native--default-window))))
    (string-join
     (delq nil (list (format ordo-native--prompt project (ordo-native--tools-section s))
                     (ordo-native--instructions ordo-native-global-instructions limit)
                     (or (ordo-native--project-instructions
                          s (expand-file-name "AGENTS.md" project) limit quiet)
                         (ordo-native--project-instructions
                          s (expand-file-name "CLAUDE.md" project) limit quiet))
                     (ordo-native--memory-section s)
                     (ordo-native--recall-section s)))
     "\n\n")))

(defun ordo-native--memory-section (s)
  "Return the memory section for session S, or nil when it has no unidex.
Unidex is the MCP server named \"unidex\" (part 2), so a session whose
configuration has none is told nothing about a memory it cannot use."
  (when (ordo-native-mcp-unidex s)
    (format ordo-native--memory-prompt (ordo-session-file s))))

(defun ordo-native--recall-section (s)
  "Return what unidex recalled for session S at its start, or nil."
  (when-let* ((text (ordo-native--state s :recall)))
    (format "What unidex already believes about this project:\n\n%s" text)))

(defun ordo-native--recall (s text limit timeout)
  "Return what unidex recalls for TEXT in session S, or nil.
The answer is cut like any tool output, so a server that answers with a
book cannot fill the window.  A session with no unidex server recalls
nothing; a recall that fails or times out recalls nothing and is said
once per session."
  (when (ordo-native-mcp-unidex s)
    (let ((recalled (ordo-native-mcp-recall s text limit timeout)))
      (if (null recalled)
          (unless (ordo-native--state s :recall-failed)
            (ordo-native--put s :recall-failed t)
            (ordo-session-notice
             s "unidex did not answer a recall, so this session may be missing stored beliefs."))
        (let ((trimmed (string-trim recalled)))
          (unless (string-empty-p trimmed)
            (ordo-native-tools-cut trimmed (ordo-native--output-limit s))))))))

(defun ordo-native--recall-start (s)
  "Give session S's system message the beliefs unidex holds for its project.
It runs once, before the first request of a start or a resume, and asks
with the project directory's name.  A session with no unidex server,
and one whose recall fails or times out, simply has no such section."
  (unless (ordo-native--state s :recalled)
    (ordo-native--put s :recalled t)
    (when-let* ((text (ordo-native--recall
                       s (file-name-nondirectory
                          (directory-file-name (ordo-session-project s)))
                       ordo-native--recall-limit ordo-native--recall-timeout)))
      (ordo-native--put s :recall text)
      (ordo-native--put s :messages
                        (cons (list :role "system"
                                    :content (ordo-native-system-prompt s t))
                              (cdr (ordo-native--state s :messages)))))))

(defun ordo-native--recall-note (s text)
  "Return the beliefs unidex recalls for TEXT as a note for session S, or nil.
The note is added to the request and not to the history, so context does
not grow turn by turn and a resume sees the same history."
  (when (stringp text)
    (when-let* ((recalled (ordo-native--recall s (ordo-native--recall-query s text)
                                               ordo-native--note-limit
                                               ordo-native--note-timeout)))
      (format "What unidex recalls about this request:\n\n%s" recalled))))

(defun ordo-native--recall-query (s text)
  "Return the recall query for TEXT, the next prompt of session S.
A short reply such as \"yes, build it\" names no topic: the topic is in
the assistant text it answers.  So the query is TEXT, the last 1500
characters of the assistant text since the last user message, and TEXT
again, so that the prompt still weighs most.  The assistant text and the
repeated TEXT are lowercased because unidex recalls nothing for a query
holding, past its first word, a capitalised word it has never stored, a
check meant for names the user asks about."
  (let* ((messages (ordo-native--state s :messages))
         (at (cl-position "user" messages
                          :key (lambda (m) (plist-get m :role)) :test #'equal :from-end t))
         (reply (mapconcat #'identity
                           (cl-loop for m in (nthcdr (if at (1+ at) 0) messages)
                                    when (and (equal (plist-get m :role) "assistant")
                                              (stringp (plist-get m :content)))
                                    collect (plist-get m :content))
                           "\n")))
    (if (string-empty-p reply)
        text
      (concat text "\n\n"
              (downcase (substring reply (max 0 (- (length reply) 1500))))
              "\n\n" (downcase text)))))

(defun ordo-native--fixed-size (s)
  "Return the estimated tokens of session S's system message and tool definitions.
They go in every request and are never trimmed."
  (+ (ordo-native-context-estimate (car (ordo-native--state s :messages)))
     (ordo-native-context-estimate (vconcat (ordo-native-tools-definitions s)))))

;;;; Modes and options

(cl-defmethod ordo-backend-mode ((_backend ordo-native-backend) s)
  "Return S's current native mode."
  (ordo-native-tools--mode s))

(cl-defmethod ordo-backend-set-mode ((_backend ordo-native-backend) s mode-id &optional then)
  "Set S's native mode to MODE-ID, then call THEN.
The mode that decides is kept in ordo-native-tools.el; the modes
object only shows it."
  (ordo-native-tools--set-mode s mode-id)
  (setf (ordo-session-modes s) (ordo-native--modes (ordo-native-tools--mode s)))
  (ordo-session-info-changed s 'mode)
  (when then (funcall then)))

(cl-defmethod ordo-backend-set-config-option ((_backend ordo-native-backend) s id value
                                             &optional then)
  "Set S's native config option ID to VALUE, then call THEN."
  (let ((option (ordo-native--option s id)))
    (unless option
      (user-error "No config option %s" id))
    ;; An empty list is a model list not loaded yet, which refuses nothing.
    (let ((values (mapcar (lambda (o) (plist-get o :value)) (plist-get option :options))))
      (when (and values (not (member value values)))
        (user-error "No value %s for %s: the values are %s"
                    value id (string-join values ", "))))
    (plist-put option :currentValue value)
    (when (equal id "model")
      (setf (ordo-session-model s) value))
    (ordo-session-info-changed s)
    (when then (funcall then))))

(cl-defmethod ordo-backend-set-model ((backend ordo-native-backend) s model-id &optional then)
  "Set S's native model to MODEL-ID on BACKEND, then call THEN."
  (ordo-backend-set-config-option backend s "model" model-id then))

;;;; A turn

(defun ordo-native--request-body (s messages tools &optional thinking)
  "Return the chat request body for session S with MESSAGES and TOOLS.
THINKING, a level, overrides the session's thinking option.  Both
thinking dialects are sent: OpenRouter's `reasoning' and llama.cpp's
`chat_template_kwargs'.  `ordo-native-api-chat' adds the streaming and
usage fields."
  (let ((level (or thinking (plist-get (ordo-native--option s "thinking") :currentValue))))
    `(:model ,(ordo-session-model s)
      :messages ,(vconcat messages)
      ,@(and tools (list :tools (vconcat tools)))
      ,@(if (equal level "off")
            '(:chat_template_kwargs (:enable_thinking :false)
              :reasoning (:enabled :false))
          `(:chat_template_kwargs (:enable_thinking t)
            :reasoning (:effort ,level))))))

;;;; Slash commands

(defun ordo-native--run-command (s text)
  "Run TEXT in session S when it is a slash command, and return non-nil if so.
A command is not part of the conversation: neither the model nor the
message log gets it.  Any other text, an unknown command included, is a
prompt."
  (when-let* ((name (ordo-session-command s text)))
    (let ((argument (string-clean-whitespace (substring text (1+ (length name))))))
      (pcase name
        ("rename"
         (if (string-empty-p argument)
             (ordo-session-notice s "Give the new title: /rename TITLE")
           ;; The turn must end even when the save fails.
           (condition-case err
               (progn (ordo-session-rename s argument)
                      (ordo-session-notice s (format "Renamed to %s" argument)))
             (error (ordo-session-notice
                     s (format "The new title could not be saved: %s"
                               (error-message-string err))))))
         (ordo-session-turn-ended s "end_turn")
         t)
        ("compact" (ordo-native--compact-now s) t)))))

(defun ordo-native--compact-now (s)
  "Compact session S's conversation as a turn of its own, for `/compact'.
The turn is S's `:compact-turn', so a failed summary ends it instead of
sending a request: see `ordo-native--summary-failed'."
  (let ((turn (ordo-native--turn-make)))
    ;; The distill before a compaction uses the MCP servers.
    (ordo-native-mcp-wait s)
    (ordo-native--put s :turn turn)
    (ordo-native--put s :compact-turn turn)
    (condition-case err
        (if (ordo-native--worth-compacting-p
             (car (ordo-native-context-split (cdr (ordo-native--state s :messages)))))
            (ordo-native--compact s turn (ordo-native--size s)
                                  (lambda () (ordo-native--compacted s)))
          (ordo-session-notice s "Nothing to compact: the earlier conversation is too short.")
          (ordo-native--compacted s))
      (error (ordo-native--internal-error s turn err)))))

(defun ordo-native--compacted (s)
  "End session S's `/compact' turn, or answer the steering that came during it."
  (ordo-native--put s :compact-turn nil)
  (if (ordo-native--state s :steer)
      (ordo-native--send s t)
    (ordo-native--close-turn s nil)
    (ordo-session-turn-ended s "end_turn")))

(cl-defmethod ordo-backend-prompt ((_backend ordo-native-backend) s text)
  "Run TEXT when it is a slash command, else send it to S's native agent.
The first prompt of a start or a resume waits for the MCP servers,
then gives the system message what unidex recalls for the project,
then asks what it recalls for TEXT.  A session with no unidex server
pays none of it."
  (unless (ordo-native--run-command s text)
    (ordo-native-mcp-wait s)
    (ordo-native--recall-start s)
    (ordo-native--put s :note (ordo-native--recall-note s text))
    (ordo-native--append s (list :role "user" :content text))
    (ordo-native--put s :turn (ordo-native--turn-make))
    (ordo-native--send s)))

(defun ordo-native--delta (s turn type string)
  "Add STRING to TURN's entry of TYPE in session S, starting it if need be."
  (if-let* ((part (alist-get type (ordo-native--turn-parts turn))))
      (progn (setcdr part (concat (cdr part) string))
             (ordo-session-update-entry s (car part) (list :text (cdr part))))
    (let ((entry (ordo-session-add-entry s (list :type type :text string))))
      (push (cons type (cons (plist-get entry :id) string))
            (ordo-native--turn-parts turn)))))

(defun ordo-native--usage (s usage &optional cost-only)
  "Merge USAGE, a reply's usage object, into session S's `usage'.
`:used' is this reply's tokens, `:size' the window, and `:cost' the sum
of every reply's cost.  With COST-ONLY, as for a summary, whose tokens
are not the conversation's, only the cost is added."
  (when usage
    (let* ((old (ordo-session-usage s))
           (cost (plist-get usage :cost))
           (new (copy-sequence old)))
      (unless cost-only
        (setq new (plist-put new :used (+ (or (plist-get usage :prompt_tokens) 0)
                                          (or (plist-get usage :completion_tokens) 0))))
        (setq new (plist-put new :size (ordo-native--state s :window))))
      (when (numberp cost)
        (setq new (plist-put new :cost
                             (list :amount (+ cost (or (plist-get (plist-get old :cost) :amount) 0))
                                   :currency "USD"))))
      (setf (ordo-session-usage s) new)
      (ordo-session-info-changed s))))

(defun ordo-native--close-turn (s text)
  "End session S's turn, keeping TEXT, when not empty, as the assistant's reply.
A request still running is cancelled."
  (when-let* ((proc (ordo-native--state s :request)))
    (when (process-live-p proc)
      (ordo-native-api-cancel proc)))
  (when-let* ((timer (ordo-native--state s :retry-timer)))
    (cancel-timer timer))
  (ordo-native--put s :retry-timer nil)
  (ordo-native--put s :request nil)
  (unless (string-empty-p (or text ""))
    (ordo-native--append s (list :role "assistant" :content text)))
  (ordo-native--put s :turn nil))

(defun ordo-native--failed (s err &optional text)
  "End session S's turn on ERR, a (:code :message :partial) plist.
TEXT is the notice's text; it defaults to saying the request failed."
  (let ((message (plist-get err :message)))
    (ordo-native--close-turn s (plist-get (plist-get err :partial) :content))
    (ordo-native--keep-steer s)
    (ordo-native--usage s (plist-get (plist-get err :partial) :usage))
    (ordo-session-add-entry
     s (list :type 'notice
             :text (or text (format "The model request failed: %s" message))
             :error (list :code (plist-get err :code) :message message)))
    (ordo-session-turn-ended s "error")))

(defun ordo-native--keep-steer (s)
  "Move session S's waiting steering text into its messages, as user messages.
`ordo-session-steer' has already shown each as a user entry."
  (dolist (text (ordo-native--state s :steer))
    (ordo-native--append s (list :role "user" :content text)))
  (ordo-native--put s :steer nil))

(defun ordo-native--live (s turn fn)
  "Return FN wrapped to run only while TURN is still session S's turn."
  (lambda (&rest args)
    (when (eq turn (ordo-native--state s :turn))
      (apply fn args))))

(defun ordo-native--send (s &optional compacted)
  "Run one model request for session S's current turn.
Steering text waiting since the last request goes in first, as user
messages.  When the request would pass 80 % of the window, the older
history is trimmed first (`ordo-native--trim') when that is enough, and
compacted (`ordo-native--compact') when it is not; the request is then
sent with COMPACTED non-nil, which trims and compacts no further."
  (let* ((turn (ordo-native--state s :turn))
         (window (ordo-native--state s :window))
         fixed total note messages)
    (ordo-native--keep-steer s)
    (setf (ordo-native--turn-parts turn) nil)
    ;; Read after the steering has joined the history.  The note goes with
    ;; the first request of the turn only (cleared below), and is stored
    ;; nowhere, so the history a resume rebuilds has none of it.
    (setq note (ordo-native--state s :note)
          messages (if note
                       (append (ordo-native--state s :messages)
                               (list (list :role "user" :content note)))
                     (ordo-native--state s :messages)))
    ;; Sizing serializes every message, which can signal; that fails the
    ;; turn as a failed request does.
    (condition-case err
        (setq fixed (ordo-native--fixed-size s)
              total (+ fixed
                       (ordo-native-context-estimate
                        (vconcat (cdr (ordo-native--state s :messages))))
                       (if note (ordo-native-context-estimate note) 0)))
      (error (ordo-native--failed
              s (list :code 'error :message (error-message-string err)))))
    (cond
     ((null total))
     ((> fixed (* 0.8 window))
      (let ((text (format "The instructions and tools alone need %d tokens of a %d-token window; shorten the instructions or use a model with a larger window."
                          fixed window)))
        (ordo-native--failed s (list :code 'context :message text) text)))
     ((and (> total (* 0.8 window)) (not compacted)
           (ordo-native--trim s total (- total (floor (* 0.8 window)))))
      (ordo-native--send s t))
     ((and (> total (* 0.8 window)) (not compacted)
           (ordo-native--worth-compacting-p
            (car (ordo-native-context-split (cdr (ordo-native--state s :messages))))))
      (ordo-native--compact s turn total (lambda () (ordo-native--send s t))))
     ((> total window)
      (let ((text (format "The conversation needs %d tokens of a %d-token window even after compaction, because the newest reply and its tool results alone are too big; start a new session or use a model with a larger window."
                          total window)))
        (ordo-native--failed s (list :code 'context :message text) text)))
     (t
      (condition-case err
          (progn
            (ordo-native--put
             s :request
             (ordo-native--chat
              s turn
              (ordo-native-api-provider (ordo-native-backend-name (ordo-session-backend s)))
              (ordo-native--request-body s messages
                                         (ordo-native-tools-definitions s))
              :on-text (ordo-native--live s turn (lambda (d) (ordo-native--delta s turn 'agent d)))
              :on-reasoning (ordo-native--live s turn (lambda (d) (ordo-native--delta s turn 'thought d)))
              :on-done (ordo-native--live
                        s turn (lambda (reply)
                                 (condition-case err (ordo-native--replied s turn reply)
                                   (error (ordo-native--internal-error s turn err)))))
              :on-error (ordo-native--live s turn (lambda (e) (ordo-native--failed s e)))))
            ;; The note went with this request.  The tool rounds that
            ;; follow in the same turn are not a new prompt, so they do
            ;; not repeat it.
            (ordo-native--put s :note nil))
        ;; A request that cannot start, such as one whose key file is
        ;; missing, fails the turn as a failed request does.
        (error (ordo-native--failed
                s (list :code 'error :message (error-message-string err)))))))))

;;;; Retry

(defvar ordo-native-retry-waits '(2 8 30)
  "Seconds to wait before each retry of a model request that failed.
Its length is the number of retries.")

(defconst ordo-native--transient-codes '(429 500 502 503 504 529 curl)
  "The failures of a model request worth retrying.")

(defun ordo-native--chat (s turn provider body &rest keys)
  "Call `ordo-native-api-chat' with PROVIDER, BODY and KEYS for session S's TURN.
A request that fails with one of `ordo-native--transient-codes' before
anything streamed is sent again after each wait of
`ordo-native-retry-waits', or after the response's `Retry-After' when
that is at most 120 seconds.  Each retry posts a notice, and keeps its
process as S's `:request'.  The wait's timer is S's `:retry-timer',
which `ordo-native--close-turn' cancels.  Any other failure, or the
last, goes to the `:on-error' of KEYS.  Return the first process."
  (let ((waits ordo-native-retry-waits)
        (on-error (plist-get keys :on-error))
        (n 0))
    (cl-labels
        ((start ()
           (apply #'ordo-native-api-chat provider body
                  (plist-put (copy-sequence keys) :on-error #'failed)))
         (failed (err)
           (let* ((partial (plist-get err :partial))
                  (after (plist-get err :retry-after))
                  (wait (if (and (numberp after) (<= after 120)) after (car waits))))
             (if (and waits
                      (eq turn (ordo-native--state s :turn))
                      (memq (plist-get err :code) ordo-native--transient-codes)
                      (string-empty-p (or (plist-get partial :content) ""))
                      (string-empty-p (or (plist-get partial :reasoning) ""))
                      (null (plist-get partial :tool-calls)))
                 (progn
                   (setq waits (cdr waits))
                   (cl-incf n)
                   (ordo-session-notice
                    s (format "The model request failed (%s); retry %d of %d in %s s."
                              (plist-get err :message) n (length ordo-native-retry-waits) wait))
                   (ordo-native--put
                    s :retry-timer
                    (run-at-time wait nil
                                 (ordo-native--live
                                  s turn (lambda ()
                                           (ordo-native--put s :retry-timer nil)
                                           (condition-case e
                                               (ordo-native--put s :request (start))
                                             (error (funcall on-error
                                                             (list :code 'error
                                                                   :message (error-message-string e))))))))))
               (funcall on-error err)))))
      (start))))

;;;; Distill before compaction
;;
;; Before older history is summarized away, the session's own model gets
;; one round to write what will stay true to unidex.  The round sends the
;; history the last request sent, with the same tools, plus one
;; instruction at the end, so the provider's prompt cache can serve all
;; but the instruction.  Nothing of the round joins the history: its
;; messages go to the log as `distill' records, which a resume skips, and
;; its tool calls show as entries.  Only unidex's tools run.

(defcustom ordo-native-distill-at-compaction t
  "Non-nil: before a summary, a native session distills to unidex.
It applies only to a session with a unidex server that is not a crew
member or another session's delegate."
  :type 'boolean :group 'ordo)

(defconst ordo-native--distill-rounds 5
  "The most rounds of tool calls one distill may take.")

(defconst ordo-native--distill-prompt
  "The earlier part of this conversation is about to be summarized, and \
its detail will leave your context.  Before it does, call \
`mcp__unidex__unidex_remember` once for each durable fact you learned \
here, passing the turn or output that showed it as evidence.  A durable \
fact will still be true in a later session and has evidence above, such \
as \"the gate's check command is `bash test/run.sh`\" with the turn that \
ran it.  Do not remember the progress of the current task or a guess, \
such as \"I am halfway through the refactor\" or \"the bug is probably in \
the parser\".  Only unidex tools run now.  When nothing is worth \
remembering, or you are done, reply with one short line and no tool call."
  "The instruction of a distill round.")

(defun ordo-native--distill-p (s)
  "Return non-nil when session S distills before its history is summarized."
  (let ((unidex (ordo-native-mcp-unidex s)))
    (and ordo-native-distill-at-compaction
         unidex
         (process-live-p (ordo-native-mcp--server-process unidex))
         (not (ordo-session-crew s))
         (not (ordo-native-tools-delegated-p s)))))

(defun ordo-native--distill (s turn then)
  "Run session S's distill round in TURN, then call THEN.
A failure, or the round limit, posts a notice and calls THEN all the
same; a cancel ends the turn, and THEN is never called."
  (let* ((messages (ordo-native--state s :messages))
         (after (or (plist-get (car (last (ordo-session-entries s))) :id) 0))
         (extra nil) (rounds 0))
    (cl-labels
        ((finish (text) (ordo-session-notice s text) (funcall then))
         (sink (message &rest _)
           (setq extra (append extra (list message)))
           (ordo-native--log s (list :distill message)))
         (request ()
           (ordo-native--put
            s :request
            (ordo-native--chat
             s turn
             (ordo-native-api-provider (ordo-native-backend-name (ordo-session-backend s)))
             (ordo-native--request-body
              s (append messages
                        (list (list :role "user" :content ordo-native--distill-prompt))
                        extra)
              (ordo-native-tools-definitions s))
             :on-done (ordo-native--live
                       s turn (lambda (reply)
                                (ordo-native--put s :request nil)
                                (ordo-native--usage s (plist-get reply :usage) t)
                                (condition-case err (replied reply)
                                  (error (ordo-native--internal-error s turn err)))))
             :on-error (ordo-native--live
                        s turn (lambda (e)
                                 (ordo-native--usage s (plist-get (plist-get e :partial) :usage) t)
                                 (finish (format "The distill before compaction did not finish (%s)."
                                                 (plist-get e :message))))))))
         (replied (reply)
           (let ((calls (ordo-native--unique-ids (plist-get reply :tool-calls)
                                                 (append messages extra)))
                 (text (plist-get reply :content)))
             (sink (list :role "assistant"
                         :content (if (string-empty-p (or text "")) :null text)
                         :tool_calls (vconcat
                                      (mapcar (lambda (c)
                                                (list :id (plist-get c :id) :type "function"
                                                      :function (list :name (plist-get c :name)
                                                                      :arguments (plist-get c :arguments))))
                                              calls))))
             (cond
              ((null calls)
               (finish (format "Distilled %d facts to unidex before compacting."
                               (ordo-session--remembered s after))))
              ((>= rounds ordo-native--distill-rounds)
               (finish (format "The distill before compaction stopped at its limit of %d rounds, after %d facts."
                               ordo-native--distill-rounds (ordo-session--remembered s after))))
              (t (cl-incf rounds) (run calls)))))
         (run (calls)
           (cond
            ((null calls) (request))
            ((string-prefix-p "mcp__unidex__" (plist-get (car calls) :name))
             (ordo-native--run-call s turn (car calls) (lambda () (run (cdr calls))) #'sink))
            (t (sink (list :role "tool" :tool_call_id (plist-get (car calls) :id)
                           :content "not run: only unidex tools run while distilling"))
               (run (cdr calls))))))
      (request))))

;;;; Compaction

(defconst ordo-native--compact-minimum 1000
  "The fewest estimated tokens of older history worth a summary.
Below it a summary would shrink the request by little, and when the
newest reply alone fills the window, every request would summarize the
last summary again.")

(defun ordo-native--worth-compacting-p (older)
  "Return non-nil when OLDER, the history before the newest reply, needs a summary.
It is not when it is only the summary of an earlier compaction, or
smaller than `ordo-native--compact-minimum'."
  (and older
       (not (and (null (cdr older))
                 (string-prefix-p ordo-native--summary-prefix
                                  (format "%s" (plist-get (car older) :content)))))
       (>= (ordo-native-context-estimate (vconcat older)) ordo-native--compact-minimum)))

(defconst ordo-native--summary-prompt
  "You summarize part of a conversation between a person and a coding \
agent, so that the agent can go on without it.  Keep what the person \
asked for, the decisions made and why, the files read or changed and \
how, the commands whose outcome matters, and the work still open.  Leave \
out greetings, and file contents or tool output the rest does not need.  \
Write plain prose and short lists, under 400 words.  Reply with the \
summary only."
  "The system message of a summary request.")

(defun ordo-native--render (messages)
  "Return MESSAGES as plain text for a summary request.
Text, not API messages: a part of a history need not be a history the
API accepts, such as a tool result whose call is in another part."
  (mapconcat
   (lambda (m)
     (let ((content (plist-get m :content)))
       (pcase (plist-get m :role)
         ("assistant"
          (concat "Agent: " (if (stringp content) content "")
                  (mapconcat (lambda (c)
                               (let ((f (plist-get c :function)))
                                 (format "\n[calls %s with %s]"
                                         (plist-get f :name) (plist-get f :arguments))))
                             (append (plist-get m :tool_calls) nil) "")))
         ("tool" (format "Result of %s: %s" (plist-get m :tool_call_id) content))
         (_ (format "Person: %s" content)))))
   messages "\n\n"))

(defun ordo-native--summarize (s turn text then)
  "Ask the model of session S, in TURN, for a summary of TEXT; call THEN with it.
The request has no tools and thinking off, and holds `:request', so a
cancel stops it.  A failed request, an empty summary or one cut at the
length limit ends the turn and changes nothing: not even the text
streamed before a failure is kept (`ordo-native--summary-failed')."
  (condition-case err
      (ordo-native--put
       s :request
       (ordo-native--chat
        s turn
        (ordo-native-api-provider (ordo-native-backend-name (ordo-session-backend s)))
        (ordo-native--request-body
         s (list (list :role "system" :content ordo-native--summary-prompt)
                 (list :role "user" :content text))
         nil "off")
        :on-done (ordo-native--live
                  s turn (lambda (reply)
                           (ordo-native--put s :request nil)
                           ;; A summary costs, but its tokens are not the
                           ;; conversation's.
                           (ordo-native--usage s (plist-get reply :usage) t)
                           (let ((summary (plist-get reply :content)))
                             (cond
                              ((equal (plist-get reply :finish) "length")
                               (ordo-native--summary-failed s 'length "it was cut at the length limit"))
                              ((string-blank-p (or summary ""))
                               (ordo-native--summary-failed s 'empty "it was empty"))
                              (t (condition-case err (funcall then summary)
                                   (error (ordo-native--internal-error s turn err))))))))
        :on-error (ordo-native--live
                   s turn (lambda (e)
                            (ordo-native--usage s (plist-get (plist-get e :partial) :usage) t)
                            (ordo-native--summary-failed s (plist-get e :code) (plist-get e :message))))))
    (error (ordo-native--summary-failed s 'error (error-message-string err)))))

(defun ordo-native--summary-failed (s code message)
  "Go on in session S without the summary that failed with CODE and MESSAGE.
Nothing the summary streamed is kept: a part of a summary must not stand
for the history it would have replaced.  The older history is trimmed
as far as it can be instead, and the request is sent; when there is
nothing to trim, the turn ends and the history is unchanged.  After a
`/compact' there is no request to send, so the turn ends."
  (let ((before (ordo-native--size s)))
    (if (ordo-native--trim s before 0 t)
        (progn
          (ordo-session-notice
           s (format "The summary of the earlier conversation failed (%s), so it was trimmed instead (%d → %d tokens)."
                     message before (ordo-native--size s)))
          (if (eq (ordo-native--state s :turn) (ordo-native--state s :compact-turn))
              (ordo-native--compacted s)
            (ordo-native--send s t)))
      (ordo-native--failed
       s (list :code code :message message)
       (format "The summary of the earlier conversation failed (%s), so the request was not sent and the history is unchanged."
               message)))))

(defun ordo-native--size (s)
  "Return the estimated tokens of session S's request, note aside."
  (+ (ordo-native--fixed-size s)
     (ordo-native-context-estimate (vconcat (cdr (ordo-native--state s :messages))))))

(defun ordo-native--trim (s before excess &optional all)
  "Trim session S's older history by EXCESS tokens, or by all it can with ALL.
BEFORE is the request's size in tokens.  Return non-nil when the trim
was applied: it saved at least EXCESS, or ALL was given and anything
could be trimmed.  An applied trim goes to the log as a `trim' record,
which a resume applies again, and, without ALL, posts a notice."
  (let* ((messages (ordo-native--state s :messages))
         (trim (ordo-native-context-trim (cdr messages) excess all)))
    (when (and trim (or all (>= (nth 2 trim) excess)))
      (ordo-native--put s :messages
                        (cons (car messages)
                              (ordo-native-context-apply-trim
                               (cdr messages) (nth 0 trim) (nth 1 trim))))
      (ordo-native--log s (list :trim (list :stubbed (vconcat (nth 0 trim))
                                            :collapsed (nth 1 trim))))
      (unless all
        (ordo-session-notice
         s (format "Trimmed the earlier conversation: %d tool results stubbed, %d messages collapsed (%d → %d tokens)."
                   (length (nth 0 trim)) (nth 1 trim) before (ordo-native--size s))))
      t)))

(defun ordo-native--compact (s turn before then)
  "Distill session S's history to unidex, summarize it, then call THEN.
The distill round runs first when `ordo-native--distill-p' allows it,
and whatever becomes of it the summary follows; see
`ordo-native--summarize-older' for TURN, BEFORE and THEN."
  (if (ordo-native--distill-p s)
      (ordo-native--distill s turn (lambda () (ordo-native--summarize-older s turn before then)))
    (ordo-native--summarize-older s turn before then)))

(defun ordo-native--summarize-older (s turn before then)
  "Replace session S's older history with a summary, then call THEN.
TURN is the running turn and BEFORE the request's size in tokens.  The
history is split by `ordo-native-context-split'; the older part goes in
pieces of at most half the window, one summary request each, and with
more than one piece a last request combines their summaries.  The
system message is never summarized.  The `compact' record goes to the
log, so a resume replays it, and a notice says what was done."
  (let* ((messages (ordo-native--state s :messages))
         (split (ordo-native-context-split (cdr messages)))
         (older (car split))
         (pieces (ordo-native-context-pieces
                  older (/ (ordo-native--state s :window) 2)))
         (summaries nil))
    (cl-labels
        ((finish (text)
           ;; The system message is read again: a window that arrived
           ;; during the summary has rebuilt it.
           (ordo-native--put s :messages (append (list (car (ordo-native--state s :messages))
                                                       (ordo-native--summary-message text))
                                                 (cdr split)))
           (ordo-native--log s (list :compact (length older) :summary text))
           (ordo-session-notice
            s (format "Compacted %d earlier messages into a summary (%d → %d tokens)."
                      (length older) before
                      (+ (ordo-native--fixed-size s)
                         (ordo-native-context-estimate
                          (vconcat (cdr (ordo-native--state s :messages)))))))
           (funcall then))
         (next (rest)
           (cond
            (rest (ordo-native--summarize
                   s turn (ordo-native--render (car rest))
                   (lambda (summary) (push summary summaries) (next (cdr rest)))))
            ((cdr summaries)
             (ordo-native--summarize
              s turn (concat "Combine these summaries of consecutive parts of one \
conversation, oldest first, into one summary.\n\n"
                             (string-join (reverse summaries) "\n\n---\n\n"))
              #'finish))
            (t (finish (car summaries))))))
      (next pieces))))

(defun ordo-native--replied (s turn reply)
  "Act on REPLY, the model's whole answer in session S's TURN.
A reply with tool calls runs them and sends the results; one without
ends the turn, unless steering text waits for another request."
  (let ((text (plist-get reply :content))
        (calls (plist-get reply :tool-calls)))
    (ordo-native--put s :request nil)
    (ordo-native--usage s (plist-get reply :usage))
    ;; The reply's text is a message now, so an abort must not keep it again.
    (setf (ordo-native--turn-parts turn) nil)
    (cond
     ((null calls)
      (unless (string-empty-p (or text ""))
        (ordo-native--append s (list :role "assistant" :content text)))
      (if (ordo-native--state s :steer)
          (ordo-native--send s)
        (ordo-native--put s :turn nil)
        (ordo-session-turn-ended s "end_turn")))
     (t
      (setq calls (ordo-native--unique-ids calls (ordo-native--state s :messages)))
      (ordo-native--append
       s (list :role "assistant"
               :content (if (string-empty-p (or text "")) :null text)
               :tool_calls (vconcat
                            (mapcar (lambda (c)
                                      (list :id (plist-get c :id) :type "function"
                                            :function (list :name (plist-get c :name)
                                                            :arguments (plist-get c :arguments))))
                                    calls))))
      (if (>= (ordo-native--turn-rounds turn) ordo-native-max-tool-rounds)
          (progn
            (ordo-native--answer-calls
             s turn (format "not run: the turn reached its limit of %d rounds of tool calls"
                            ordo-native-max-tool-rounds))
            (ordo-native--keep-steer s)
            (ordo-native--put s :turn nil)
            (ordo-session-notice
             s (format "The turn stopped after %d rounds of tool calls." ordo-native-max-tool-rounds))
            (ordo-session-turn-ended s "max_turn_requests"))
        (cl-incf (ordo-native--turn-rounds turn))
        (ordo-native--run-calls s turn calls))))))

(defun ordo-native--unique-ids (calls &optional history)
  "Return CALLS with each id made unique within the reply and HISTORY.
A repeated id gets a suffix, so each call gets its own result: a strict
provider refuses a history in which a call has none.  An id is also
unique across HISTORY, the messages before the reply, because a trim
and the `history' tool find a result by its id, and some providers use
the same ids in every reply."
  (let ((seen (cl-loop for m in history
                       append (cl-loop for c across (or (plist-get m :tool_calls) [])
                                       collect (plist-get c :id)))))
    (mapcar (lambda (call)
              (let* ((id (plist-get call :id)) (new id) (n 1))
                (while (member new seen)
                  (setq new (format "%s_%d" id (cl-incf n))))
                (push new seen)
                (if (equal new id) call
                  (plist-put (copy-sequence call) :id new))))
            calls)))

(defun ordo-native--internal-error (s turn err)
  "End session S's TURN on ERR, an error inside the loop itself.
Each call without a result gets one that names ERR, a running tool is
killed, and the turn fails as a failed request does.  Nothing happens
once TURN is no longer the session's."
  (when (and turn (eq turn (ordo-native--state s :turn)))
    (let ((message (error-message-string err))
          (proc (ordo-native--state s :tool-process)))
      (ordo-native--answer-calls s turn (format "failed: %s" message))
      (ordo-native--put s :turn nil)
      (ordo-native--put s :tool-process nil)
      (when (process-live-p proc)
        (delete-process proc))
      (ordo-native--failed s (list :code 'error :message message)))))

(defconst ordo-native-result-cap 20480
  "The most characters of one tool result that enter the conversation.
The rest stays in the message log, where the `history' tool reads it.")

(defun ordo-native--output-limit (s)
  "Return the most characters one tool result of session S may hold.
That is a quarter of the window, at three characters a token, and never
more than `ordo-native-result-cap'."
  (min (* 3 (/ (ordo-native--state s :window) 4)) ordo-native-result-cap))

(defun ordo-native--pointed (result id limit)
  "Return the text of RESULT, the result of tool call ID, for the conversation.
A result that was cut to LIMIT is cut again from its `:full' text, with
a line that tells the model `history' returns the rest."
  (if-let* ((full (plist-get result :full)))
      (ordo-native-tools-cut full limit
                             (format "history with call_id %S returns the full text" id))
    (plist-get result :text)))

(defun ordo-native--run-calls (s turn calls)
  "Run CALLS, a reply's tool calls in session S's TURN, in order, then send.
Once the person has steered, the calls not started yet are not run."
  (cond
   ((null calls) (ordo-native--send s))
   ((ordo-native--state s :steer)
    (ordo-native--answer-calls s turn "not run: the user sent a new message first")
    (ordo-native--send s))
   (t (ordo-native--run-call s turn (car calls)
                             (lambda () (ordo-native--run-calls s turn (cdr calls)))))))

(defun ordo-native--run-call (s turn call next &optional sink)
  "Run CALL in session S's TURN through the tools' dispatch, then call NEXT.
The call's tool entry goes from pending to in_progress to completed or
failed, and its result becomes a tool message, appended to the history
or, when SINK is given, passed to it as (MESSAGE FAILED FULL).  An
error before the result is the call's result; an error after it, in
the work that follows, ends the turn (`ordo-native--internal-error')."
  (let* ((id (plist-get call :id))
         (name (plist-get call :name))
         (args (cdr (ignore-errors (ordo-native-tools-parse call))))
         (entry (ordo-session-add-entry
                 s (append (list :type 'tool :toolCallId id :status "pending")
                           (ordo-native-tools-entry (format "%s" name) args s))))
         (entry-id (plist-get entry :id))
         (done-p nil)
         (done (ordo-native--live
                s turn
                (lambda (result)
                  (unless done-p
                    (setq done-p t)
                    (ordo-native--put s :tool-process nil)
                    (funcall (or sink (apply-partially #'ordo-native--append s))
                             (list :role "tool" :tool_call_id id
                                   :content (ordo-native--pointed
                                             result id (ordo-native--output-limit s)))
                             (plist-get result :failed)
                             (plist-get result :full))
                    (ordo-session-update-entry
                     s entry-id (list :status (if (plist-get result :failed) "failed" "completed")
                                      :content (vconcat (plist-get result :content))))
                    ;; From a tool's sentinel nothing else would catch it.
                    (condition-case err (funcall next)
                      (error (ordo-native--internal-error s turn err))))))))
    (push (cons id entry-id) (ordo-native--turn-entries turn))
    (condition-case err
        (ordo-native-tools-dispatch
         s call
         :limit (ordo-native--output-limit s)
         :live (lambda () (eq turn (ordo-native--state s :turn)))
         :display (list :toolCallId id
                        :title (plist-get entry :title)
                        :kind (plist-get entry :kind)
                        :rawInput (plist-get entry :rawInput)
                        :locations (plist-get entry :locations))
         :run (ordo-native--live
               s turn (lambda () (ordo-session-update-entry s entry-id '(:status "in_progress"))))
         ;; A tool that finished at once has no process to keep, and the
         ;; next call may have stored its own by then.
         :process (ordo-native--live
                   s turn (lambda (proc)
                            (unless done-p (ordo-native--put s :tool-process proc))))
         :done done)
      (error
       (if done-p
           (ordo-native--internal-error s turn err)
         (funcall done (list :text (format "failed: %s" (error-message-string err))
                             :failed t
                             :content (list (ordo-native-tools--text-item
                                             (error-message-string err))))))))))

(defun ordo-native--answer-calls (s turn text)
  "Give each call of session S's last assistant message that has no result TEXT.
A call started in TURN has its tool entry marked failed.  The API
refuses a history in which a tool call has no result."
  (let* ((messages (ordo-native--state s :messages))
         (at (cl-position "assistant" messages
                          :key (lambda (m) (plist-get m :role)) :test #'equal :from-end t))
         (answered (cl-loop for m in (and at (nthcdr (1+ at) messages))
                            when (equal (plist-get m :role) "tool")
                            collect (plist-get m :tool_call_id))))
    (when at
      (dolist (call (append (plist-get (nth at messages) :tool_calls) nil))
        (let ((id (plist-get call :id)))
          (unless (member id answered)
            (ordo-native--append s (list :role "tool" :tool_call_id id :content text) t)
            (when-let* ((entry-id (and turn (cdr (assoc id (ordo-native--turn-entries turn))))))
              (ordo-session-update-entry
               s entry-id (list :status "failed"
                                :content (vector (ordo-native-tools--text-item text)))))))))))

(defun ordo-native--abort (s)
  "Abort session S's turn: cancel its request and its running tool.
The partial reply is kept, a write waiting on a conflict is cancelled,
and every tool call without a result gets \"cancelled by the user\"."
  (let ((turn (ordo-native--state s :turn))
        (proc (ordo-native--state s :tool-process)))
    ;; The turn is cleared first, so nothing the kills below set off acts.
    (ordo-native--close-turn
     s (and turn (cdr (alist-get 'agent (ordo-native--turn-parts turn)))))
    (ordo-native--put s :tool-process nil)
    ;; A delegation has no process; ending its child is the seam.
    (ordo-native-delegate-cancel s)
    (when (process-live-p proc)
      (delete-process proc))
    (dolist (conflict (ordo-session-pending-conflicts s))
      (funcall (plist-get conflict :resolve) 'cancelled))
    (when turn
      (ordo-native--answer-calls s turn "cancelled by the user"))
    ;; Steering shown but never sent stays in the conversation.
    (ordo-native--keep-steer s)))

(cl-defmethod ordo-backend-cancel ((_backend ordo-native-backend) s)
  "Cancel S's native turn."
  (when (ordo-native--state s :turn)
    (ordo-native--abort s)
    (ordo-session-turn-ended s "cancelled")))

(cl-defmethod ordo-backend-stop ((_backend ordo-native-backend) s)
  "Stop S's native agent.
`ordo-session-end' sets `done' itself.  A card still asking can no
longer be answered.  The MCP servers stop last: `ordo-native--abort'
has cleared the turn, so an answer they were still writing is
dropped instead of run.  The run's state goes then: the message log
holds the conversation, and `ordo-backend-resume' starts from it."
  (ordo-native--abort s)
  (ordo-session-drop-requests s 'cancelled 'cancelled)
  (ordo-native-mcp-stop s)
  (setf (ordo-session-state s) nil))

(cl-defmethod ordo-backend-answer ((_backend ordo-native-backend) s request choice)
  "Answer S's REQUEST with CHOICE.
REQUEST is the dispatch's own; only it acts on the answer."
  (let ((turn (ordo-native--state s :turn)))
    (condition-case err
        (ordo-native-tools-answer request choice)
      (error (ordo-native--internal-error s turn err)))))

(cl-defmethod ordo-backend-steer ((_backend ordo-native-backend) s text)
  "Queue TEXT to steer S's running native turn.
`ordo-session-steer' adds the user entry; this only queues the text
for the next request.  An open permission prompt is denied, through
the session's own answer, so the turn moves on to that request."
  (when (ordo-native--state s :turn)
    (ordo-native--put s :steer (append (ordo-native--state s :steer) (list text)))
    (when (ordo-session-permissions s)
      (ordo-session-answer s 'deny))
    t))

;;;; The message log, and resume
;;
;; Every message the model is sent, the system message apart, is appended
;; to the session's log as it joins the conversation, so a crash loses at
;; most the reply in flight.  The log is JSON lines, each
;; {"message": MSG}, with "failed": true for a failed tool result and
;; "full": TEXT for one cut before it joined the conversation,
;; {"trim": {"stubbed": IDS, "collapsed": N}}, or
;; {"compact": N, "summary": TEXT}.  It lives in
;; `ordo-session-native-log', where `ordo-session-delete' moves it with
;; the transcript.

(defconst ordo-native--interrupted
  "interrupted: Emacs stopped before this tool finished"
  "The result a resume gives a logged tool call that has none.")

(defun ordo-native--log (s record)
  "Append RECORD to session S's message log, as one JSON line.
RECORD is (:message MSG [:failed t] [:full TEXT]), (:compact N
:summary TEXT) or (:trim (:stubbed IDS :collapsed N)).  The
first write of a run ends a line a crash left half written, so that line
spoils only itself.  A failed write adds one notice per session and does
not stop the turn."
  (let ((file (ordo-session-native-log s)))
    (condition-case err
        (let ((coding-system-for-write 'utf-8-unix)
              (create-lockfiles nil)
              (line (concat (decode-coding-string (json-serialize record) 'utf-8) "\n")))
          ;; The log holds whole tool outputs, so only its owner reads it.
          (unless (file-directory-p (file-name-directory file))
            (with-file-modes #o700 (make-directory (file-name-directory file) t)))
          (unless (ordo-native--state s :log-checked)
            (ordo-native--put s :log-checked t)
            (when (ordo-native--unended-p file)
              (setq line (concat "\n" line))))
          (with-file-modes #o600 (write-region line nil file t 'silent)))
      (error
       (unless (ordo-native--state s :log-failed)
         (ordo-native--put s :log-failed t)
         (ordo-session-notice
          s (format "The message log could not be written (%s), so a resume will miss what follows."
                    (error-message-string err))))))))

(defun ordo-native--unended-p (file)
  "Return non-nil when FILE exists and its last byte is not a newline."
  (let ((size (file-attribute-size (file-attributes file))))
    (and size (> size 0)
         (with-temp-buffer
           (set-buffer-multibyte nil)
           (insert-file-contents-literally file nil (1- size) size)
           (/= (char-after (point-min)) ?\n)))))

(defun ordo-native--summary-message (text)
  "Return the user message that stands for compacted history summarized as TEXT."
  (list :role "user" :content (concat ordo-native--summary-prefix text)))

;;;; Reading the log back: the `history' tool

(defun ordo-native--log-records (file)
  "Return every record of FILE, a message log, parsed, in order.
A line that is not a JSON object is skipped."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix))
      (insert-file-contents file))
    (delq nil (mapcar (lambda (line)
                        (let ((r (ignore-errors
                                   (json-parse-string line :object-type 'plist
                                                      :null-object :null :false-object :false))))
                          (and (consp r) r)))
                      (split-string (buffer-string) "\n" t)))))

(defun ordo-native--page (text offset limit size)
  "Return SIZE characters of TEXT from OFFSET, with a footer, in LIMIT in all.
The footer gives the range and, when more follows, the next offset; 80
characters of LIMIT are kept for it."
  (let* ((start (min (max 0 (or offset 0)) (length text)))
         (room (max 1 (- limit 80)))
         (end (min (length text) (+ start (max 0 (min (or size room) room))))))
    (concat (substring text start end)
            (format "\n[characters %d-%d of %d%s]" start end (length text)
                    (if (< end (length text)) (format "; offset %d continues" end) "")))))

(defun ordo-native-history (s args limit)
  "Return (TEXT . FAILED) for the `history' tool called with ARGS in session S.
ARGS holds `call_id', or `messages' true, with `offset', `limit' and,
for messages, `pattern'.  The log read is S's own; nothing else is.  A
call id the log lacks, or a log that cannot be read, is a failed result.
TEXT is at most LIMIT characters."
  (let ((file (ordo-session-native-log s))
        (id (plist-get args :call_id)))
    (condition-case err
        (let ((records (ordo-native--log-records file)))
          (cond
           (id
            (let ((r (cl-find-if (lambda (r)
                                   (let ((m (plist-get r :message)))
                                     (and (consp m) (equal (plist-get m :role) "tool")
                                          (equal (plist-get m :tool_call_id) id))))
                                 ;; The newest: an id is unique only among
                                 ;; the messages still in context, and an
                                 ;; older call that left them may share it.
                                 records :from-end t)))
              (if (null r)
                  (cons (format "No tool result with call_id %s in this session's log" id) t)
                (cons (ordo-native--page (or (plist-get r :full)
                                             (format "%s" (plist-get (plist-get r :message) :content)))
                                         (plist-get args :offset) limit (plist-get args :limit))
                      nil))))
           ((eq (plist-get args :messages) t)
            (let* ((last (cl-position-if (lambda (r) (or (plist-get r :compact) (plist-get r :trim)))
                                         records :from-end t))
                   (before (cl-loop for r in (if last (cl-subseq records 0 last) records)
                                    for m = (plist-get r :message)
                                    when (consp m) collect m))
                   (pattern (plist-get args :pattern))
                   (kept (if pattern
                             (cl-remove-if-not
                              (lambda (m) (string-match-p pattern (ordo-native--render (list m))))
                              before)
                           before))
                   (from (min (max 0 (or (plist-get args :offset) 0)) (length kept)))
                   (to (min (length kept) (+ from (or (plist-get args :limit) (length kept))))))
              (cons (ordo-native-tools-cut
                     (format "%s\n\n[messages %d-%d of %d%s]"
                             (ordo-native--render (cl-subseq kept from to))
                             from to (length kept)
                             (if (< to (length kept)) (format "; offset %d continues" to) ""))
                     limit)
                    nil)))
           (t (cons "history needs call_id, or messages set to true" t))))
      (file-missing (cons "This session has no message log to read" t))
      (invalid-regexp (cons (format "pattern is not a regular expression: %s"
                                    (error-message-string err))
                            t)))))

(defun ordo-native-log-read (file)
  "Return (RECORDS . HISTORY) read from FILE, a message log.
RECORDS are its message records, (:message MSG [:failed t]), in order,
for the entries.  HISTORY is the messages with each compaction and trim applied,
for the model.  A line that is not a record is skipped, and a missing
file reads as no record.

A tool call whose result the log lacks gets `ordo-native--interrupted',
as a failed result, before the next message that is not a result and at
the end: Emacs stopped while it ran, or a write failed.  The API refuses
a history with an unanswered call.  The repair is made at every read and
never logged, and it adds one message per call, as the live result did,
so a compaction's count still matches."
  (let (records history open)
    (cl-flet ((close-calls ()
                (dolist (id open)
                  (let ((m (list :role "tool" :tool_call_id id
                                 :content ordo-native--interrupted)))
                    (push (list :message m :failed t) records)
                    (push m history)))
                (setq open nil)))
      (when (file-readable-p file)
        (with-temp-buffer
          (let ((coding-system-for-read 'utf-8-unix))
            (insert-file-contents file))
          (dolist (line (split-string (buffer-string) "\n" t))
            (let* ((record (ignore-errors
                             (json-parse-string line :object-type 'plist
                                                :null-object :null :false-object :false)))
                   (record (and (consp record) record))
                   (message (plist-get record :message))
                   (n (plist-get record :compact))
                   (role (and (consp message) (plist-get message :role))))
              (cond ((stringp role)
                     (if (equal role "tool")
                         (setq open (delete (plist-get message :tool_call_id) open))
                       (close-calls))
                     (push record records)
                     (push message history)
                     (when (equal role "assistant")
                       ;; A call without an id cannot be answered by id.
                       (setq open (delq nil (mapcar (lambda (c) (plist-get c :id))
                                                    (append (plist-get message :tool_calls)
                                                            nil))))))
                    ((consp (plist-get record :trim))
                     (close-calls)
                     (let ((trim (plist-get record :trim)))
                       (setq history (reverse (ordo-native-context-apply-trim
                                               (reverse history)
                                               (append (plist-get trim :stubbed) nil)
                                               (plist-get trim :collapsed))))))
                    ((and (natnump n) (stringp (plist-get record :summary)))
                     (close-calls)
                     (setq history (reverse (cons (ordo-native--summary-message
                                                   (plist-get record :summary))
                                                  (nthcdr n (reverse history)))))))))))
      (close-calls)
      (cons (nreverse records) (nreverse history)))))

(defun ordo-native--entries (s records)
  "Return the entries of RECORDS, a log's message records, in session S.
They are those a live turn makes, each with `:replayed' t: a user entry
per user message, an agent entry per assistant text, and a tool entry
per call with its result's status and text.  Reasoning is never sent
back to the model, so the log holds none and no thought is rebuilt; an
edit's entry shows its result text, not its diff."
  (let (entries calls)
    (dolist (record records)
      (let* ((message (plist-get record :message))
             (content (plist-get message :content)))
        (pcase (plist-get message :role)
          ("user"
           (when (stringp content)
             (push (list :type 'user :text content :replayed t) entries)))
          ("assistant"
           (when (and (stringp content) (not (string-empty-p content)))
             (push (list :type 'agent :text content :replayed t) entries))
           (dolist (call (append (plist-get message :tool_calls) nil))
             (let* ((function (plist-get call :function))
                    (name (format "%s" (plist-get function :name)))
                    (args (cdr (ignore-errors
                                 (ordo-native-tools-parse
                                  (list :name name :arguments (plist-get function :arguments))))))
                    (entry (append (list :type 'tool :toolCallId (plist-get call :id)
                                         :status "pending" :replayed t)
                                   (ordo-native-tools-entry name args s))))
               (push (cons (plist-get call :id) entry) calls)
               (push entry entries))))
          ("tool"
           (when-let* ((entry (cdr (assoc (plist-get message :tool_call_id) calls))))
             (plist-put entry :status (if (plist-get record :failed) "failed" "completed"))
             (plist-put entry :content
                        (vector (ordo-native-tools--text-item (format "%s" content)))))))))
    (nreverse entries)))

(defun ordo-native--restore (s)
  "Rebuild session S's conversation from its message log.
The entries are rebuilt as replayed and the history goes after the
system message; `ordo-native-log-read' answers the calls the log left
without a result.  As for an ACP replay, the transcript is rewritten
only once the entries hold all it does; until then it is appended to."
  (pcase-let ((`(,records . ,history) (ordo-native-log-read (ordo-session-native-log s))))
    (setf (ordo-session-entries s) nil
          (ordo-session-stale s) t
          (ordo-session-appended s) nil)
    (ordo-native--put s :messages (append (ordo-native--state s :messages) history))
    (dolist (entry (ordo-native--entries s records))
      (ordo-session-add-entry s entry))
    (unless records
      (ordo-session-notice
       s "The message log holds no conversation to resume, so the model starts without the earlier one; the transcript keeps it."))
    (if (ordo-session-replay-whole-p s)
        (setf (ordo-session-stale s) nil)
      (setf (ordo-session-appended s) (length (ordo-session-entries s))))
    (ordo-session-startup-step s (list :resumed (ordo-session-id s)))))

(cl-defmethod ordo-backend-resume ((backend ordo-native-backend) s)
  "Resume S's native agent on BACKEND.
`done' comes back only through `starting'.  The run's state starts
empty, and `ordo-native--open' gives the starting mode again with no
`always' answer, and offers the stored model."
  (ordo-session-set-status s 'starting)
  (setf (ordo-session-startup s) nil
        (ordo-session-state s) nil)
  (cond
   ;; Nothing was ever sent, so there is nothing to restore.
   ((and (ordo-session-blank-p s)
         (not (file-exists-p (ordo-session-native-log s))))
    (ordo-native--open backend s))
   ((and (null (ordo-session-backend-id s))
         (not (file-exists-p (ordo-session-native-log s))))
    ;; A transcript adopted with no row and no log: a record only.
    (ordo-session-notice s "This session has no message log to resume from; showing the transcript.")
    (ordo-session-set-status s 'done)
    (ordo-session-show-transcript s))
   (t (ordo-native--open backend s (lambda () (ordo-native--restore s))))))

(cl-defmethod ordo-backend-answer-elicitation ((_backend ordo-native-backend) _s _request
                                              _action _content)
  "Do nothing: a native session asks no structured question.
A native session never asks the person a structured question, so
there is no request to answer.  The generic has no default method,
and `ordo-session-answer-elicitation' calls it for any backend."
  nil)

(provide 'ordo-native)
;;; ordo-native.el ends here
