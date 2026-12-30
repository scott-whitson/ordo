;;; ordo-session.el --- what an agent session is, independent of its backend -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; A session is one conversation with one coding agent.  This file holds
;; everything about a session that does not depend on how the agent is
;; reached: its entries (what the chat buffer shows), its status, the queue
;; of prompts waiting for the agent to be free, steering with its fallback,
;; and permission requests.  The ACP backend (ordo-acp.el) and any later
;; native agent loop implement the `ordo-backend-*' generics below and call
;; back into the functions here; nothing in this file knows about ACP.
;;
;; The hook is the only window.  `ordo-session-events-functions' is called
;; with (SESSION EVENT ENTRY) for every change, and it is the one way the
;; chat buffer, the sessions pane and the crew learn what happened.  They
;; may read a session's public slots, but they never reach into `state'.
;; That slot belongs to the backend alone: agent-shell-crew read
;; `agent-shell--state' directly, and every change to agent-shell's
;; internals broke it.  Keeping the window narrow keeps both sides free
;; to change.
;;
;; Prompts that arrive while the agent is busy are queued, not sent,
;; because the agent takes one prompt per turn.  When a turn finishes, every
;; queued prompt goes out as one, joined by blank lines; as in agent-shell,
;; a turn stopped short (max_tokens, refusal, an error) keeps the queue
;; until it is resumed (`ordo-session-send-queue') or emptied.  Steering ("do
;; this instead") uses the backend's own steer when it has one.  When it
;; does not, the text goes to the front of the queue and the turn is
;; cancelled, so the steer text opens the next prompt, before the agent
;; acts again.
;;
;; A session outlives Emacs in two forms.  A row in the `sessions' table
;; is what Emacs lists and resumes from.  A markdown transcript, one file
;; per session in `ordo-session-directory', is what the indexer reads, so
;; past conversations are searchable like any other collection.  Both are
;; written when a turn ends or the session does, never while it streams,
;; and both writes are idempotent, so saving twice is harmless.
;;
;; Entries are plists, and every backend writes the same shapes, a future
;; native one included.  The shapes are ACP's own wire payloads, kept
;; as they arrive (JSON arrays are vectors) so nothing is translated twice.
;; Every entry has `:id' and `:type', both set here and never by a backend:
;;
;;   user, agent, thought, notice   :text
;;                A notice for a failed prompt also has :error, the
;;                JSON-RPC error (:code :message).
;;                A user entry replayed by `session/load' has :replayed t,
;;                one sent from the queue :queued t.
;;                A chunked entry (user, agent, thought) also has :messageId
;;                when the agent sends one, and :content once a block that
;;                is not text arrives: every block in arrival order, text
;;                chunks joined, so an image keeps its place in the text.
;;   tool         :toolCallId :title :kind :status :locations :content :rawInput
;;                :locations is a sequence of (:path PATH).  :content items
;;                are (:type "content" :content (:type "text" :text TEXT))
;;                or (:type "diff" :path PATH :oldText OLD :newText NEW).
;;   plan         :entries, a sequence of (:content TEXT :status STATUS)
;;   permission   :request :title :options :answer :toolCall
;;                :toolCall is the request's whole `toolCall' plist.
;;   elicitation  :message :schema :toolCallId :request :answer :content
;;                :schema is the ACP form schema, :request opaque.
;;   conflict     :path :incoming :answer :resolve
;;
;; Only the head of `permissions' is shown, so the person answers one
;; question at a time and the oldest first.

;;; Code:

(require 'cl-lib)
(require 'ordo-config)
(require 'ordo-db)
(require 'subr-x)

;; STALE is non-nil while ENTRIES do not hold the whole conversation: a
;; session registered from the store has none, and one being replayed has
;; had them cleared.  Saving then would overwrite the transcript with less
;; than it holds, so `ordo-session-save' leaves the file alone.
;;
;; While STALE, `ordo-session-save' appends instead: APPENDED is how many
;; of ENTRIES are already in the file, so each is written once.  It is nil
;; while ENTRIES are a replay in progress, which are not the session's own
;; and must not be appended.
(cl-defstruct (ordo-session (:constructor ordo-session--make))
  ;; MCP-SERVERS is a list of plists in the `ordo-session-mcp-servers'
  ;; format, nil meaning that defcustom.  MODEL is the agent's model id
  ;; or nil, and USAGE the `usage_update' payloads merged, newest field
  ;; winning.  MODES is the agent's `modes' object (:currentModeId
  ;; :availableModes), CONFIG-OPTIONS its list of `configOptions',
  ;; MODELS its legacy `models' object (:currentModelId :availableModels)
  ;; and COMMANDS its slash commands, the `availableCommands' array.
  ;; STOP-REASON is the `stopReason' the last turn ended with, nil while
  ;; a turn runs or when the turn ended without one.  STARTUP is what the
  ;; backend did to start the session, a list of steps in order, for a
  ;; display to show: see `ordo-session-startup-step'.  HOLD-QUEUE is
  ;; non-nil from a person's cancel that keeps the queue unsent until the
  ;; turn is over (see `ordo-session-cancel').  UPDATED is the time of the
  ;; last change, nil until the first one; `ordo-session-modified' reads
  ;; it or `created'.  ASKED-FROM is the status the session was in when it
  ;; became `needs-you', which it goes back to once nothing waits.  CREW
  ;; is t for a session ordo-crew started, which a close never distills.
  ;; DISTILLED is when a distill of the session last completed, or nil.
  ;; Both are stored with the row, so they outlive Emacs.
  id backend backend-id project title status entries queue permissions elicitations
  state created updated
  stale appended
  mcp-servers model usage modes config-options models commands stop-reason
  startup hold-queue asked-from crew distilled)

(defun ordo-session-modified (session)
  "Return when SESSION last changed, for ordering.
That is its `updated' stamp, or its `created' time while the stamp is
still nil, so a caller need not know which of the two is set."
  (or (ordo-session-updated session) (ordo-session-created session)))

(defvar ordo-session-events-functions nil
  "Abnormal hook run as (SESSION EVENT ENTRY) when a session changes.
EVENT is `created', `entry-added', `entry-updated', `status-changed',
`info-changed' or `ended'.  `info-changed' means a session's mode, commands,
model, usage or other display information changed, and its status did not.
ENTRY is the entry for the two entry events.  For `info-changed' it is
`mode' when the agent switched mode (see `ordo-session-info-changed'),
and nil otherwise.  For the other events it is nil.
This is the only way other code learns of session changes.")

(defvar ordo-session--registry (make-hash-table :test #'equal)
  "All sessions of this Emacs, keyed by id.")

(defvar ordo-session--internal-kill nil
  "Non-nil while ordo itself kills a chat buffer.
Resuming, deleting and archiving a session close its chat buffer, and
that close is ordo's, not the person's, so it must not distill the
session; see `ordo-sessions--distill-on-close'.")

(defvar ordo-session--counter 0
  "Count of sessions made, to keep ids unique within one millisecond.")

;;;; Choosing a backend
;;
;; Which agents exist and which one a project uses are settings, not code,
;; so they are defcustoms the config file can set.  They live here, after
;; `(require 'ordo-config)', because the file only supplies a variable that
;; is still unbound when its `defcustom' is evaluated.

(defcustom ordo-session-backends
  ordo-config-default-session-backends
  "Agents a session can run, as an alist of NAME to the command that starts it.
The command is a list: the program, then its arguments.  Each agent must
speak ACP on its standard input and output."
  :type '(alist :key-type string :value-type (repeat string))
  :group 'ordo)

(defcustom ordo-session-default-backend "openrouter"
  "Name of the agent a new session uses.
The name is resolved by `ordo-session-make-backend': a name in
`ordo-session-providers' is a native agent, one in `ordo-session-backends'
an ACP agent.  The default names a provider, so a fresh Emacs reaches it
only once the operator has added an `openrouter' entry to `:providers';
until then a new session refuses that name.
`ordo-session-project-backends' overrides it per project."
  :type 'string
  :group 'ordo)

(defcustom ordo-session-default-modes nil
  "Alist of backend name to the mode id a new session of it starts in.
The mode is asked for once the agent has opened the session, before the
first prompt.  Resuming applies it again, over the mode the agent stored."
  :type '(alist :key-type string :value-type string)
  :group 'ordo)

(defcustom ordo-session-providers nil
  "Model providers the native agent loop can talk to.
Each element is (NAME :url URL [:key (:file FILE :path (KEY ...))]
[:models (ID ...)] [:context N]).  URL is an OpenAI-compatible root such
as \"http://127.0.0.1:8080/v1\".  `:key' names a JSON file and the keys
down to the secret, so the secret never sits in the configuration.
`:models' lists model ids to offer, and `:context' is the window in
tokens.  Example:

  ((\"gonk\" :url \"http://127.0.0.1:8080/v1\")
   (\"or\" :url \"https://openrouter.ai/api/v1\"
    :key (:file \"/path/to/auth.json\" :path (\"openrouter\" \"key\"))
    :models (\"vendor/name\") :context 32000))"
  :type '(alist :key-type string :value-type plist)
  :group 'ordo)

(declare-function make-ordo-acp-backend "ordo-acp")
(declare-function make-ordo-native-backend "ordo-native")

(defun ordo-session-make-backend (name)
  "Return the backend called NAME.
A name in `ordo-session-providers' makes an `ordo-native-backend'; a
name in `ordo-session-backends' makes an `ordo-acp-backend'."
  (if (assoc name ordo-session-providers)
      (progn (require 'ordo-native)
             (make-ordo-native-backend :name name))
    (let ((cell (assoc name ordo-session-backends)))
      (unless cell
        (user-error "No session backend named %s (see `ordo-session-backends' and `ordo-session-providers')" name))
      (make-ordo-acp-backend :name name :command (cdr cell)))))

(defcustom ordo-session-project-backends nil
  "Alist of project root to the backend name that project's sessions use.
A root matches however it is written (`~/x', `/home/me/x/'): both sides are
expanded and given a trailing slash before they are compared."
  :type '(alist :key-type directory :value-type string)
  :group 'ordo)

;;;; Backend interface

(cl-defgeneric ordo-backend-name (backend)
  "Return BACKEND's display name as a string.")
(cl-defgeneric ordo-backend-start (backend session)
  "Start BACKEND's agent for SESSION.")
(cl-defgeneric ordo-backend-prompt (backend session text)
  "Send TEXT to BACKEND's agent as the next prompt of SESSION.")
(cl-defgeneric ordo-backend-cancel (backend session)
  "Cancel SESSION's running turn on BACKEND, and any permission request in it.")
(cl-defgeneric ordo-backend-answer (backend session request choice)
  "Answer SESSION's REQUEST on BACKEND, opaque to the model, with CHOICE.
CHOICE is allow, always or deny.")
(cl-defgeneric ordo-backend-answer-elicitation (backend session request action content)
  "Answer SESSION's elicitation REQUEST on BACKEND with ACTION and CONTENT.
REQUEST is opaque to the model.  ACTION is \"accept\", \"decline\" or
\"cancel\", and CONTENT is the accepted answers, a plist keyed by field
name, or nil.")
(cl-defgeneric ordo-backend-stop (backend session)
  "Shut down SESSION's agent on BACKEND.")
(cl-defgeneric ordo-backend-mode (backend session)
  "Return SESSION's current agent mode on BACKEND, or nil when it has none."
  (ignore backend session)
  nil)
(cl-defgeneric ordo-backend-resume (backend session)
  "Reattach SESSION to a BACKEND agent that already ran it."
  (ignore session)
  (user-error "%s cannot resume sessions" (ordo-backend-name backend)))
(cl-defgeneric ordo-backend-set-mode (backend session mode-id &optional then)
  "Ask SESSION's BACKEND agent to switch to MODE-ID.
THEN, when non-nil, is called with no argument once the agent answers,
whether it agreed or not."
  (ignore session mode-id then)
  (user-error "%s cannot set modes" (ordo-backend-name backend)))
(cl-defgeneric ordo-backend-set-model (backend session model-id &optional then)
  "Ask SESSION's BACKEND agent to switch to MODEL-ID.
THEN is as for `ordo-backend-set-mode'."
  (ignore session model-id then)
  (user-error "%s cannot set models" (ordo-backend-name backend)))
(cl-defgeneric ordo-backend-set-config-option (backend session id value &optional then)
  "Ask SESSION's BACKEND agent to set its config option ID to VALUE.
THEN is as for `ordo-backend-set-mode'."
  (ignore session id value then)
  (user-error "%s cannot set config options" (ordo-backend-name backend)))
(cl-defgeneric ordo-backend-steer (backend session text)
  "Redirect SESSION's running turn with TEXT and return non-nil.
Return nil when BACKEND cannot, so the session cancels and requeues."
  (ignore backend session text)
  nil)
(cl-defgeneric ordo-backend-auth-methods (backend session)
  "Return the auth methods SESSION's agent advertised, as ACP plists.
Each is (:id :name :type :args ...), with :_meta for the terminal
command.  Nil when the agent advertised none, or BACKEND has no
auth."
  (ignore backend session)
  nil)
(cl-defgeneric ordo-backend-login-command (backend session &optional method-id)
  "Return the command list that logs SESSION's agent in, or nil.
METHOD-ID picks an advertised method; nil picks the first terminal
one.  The command is a list for `make-process', or nil when the agent
offers no terminal login."
  (ignore backend session method-id)
  nil)

;;;; Registry and events

(defun ordo-session--run (session event &optional entry)
  "Run `ordo-session-events-functions' for SESSION, EVENT and ENTRY.
Every event but `created' is a change, so it moves SESSION's `updated'
stamp to now; a session keeps its `created' until its first change."
  (unless (eq event 'created)
    (setf (ordo-session-updated session) (float-time)))
  (run-hook-with-args 'ordo-session-events-functions session event entry))

(defun ordo-session-create (backend project title)
  "Make, register and announce a session on BACKEND for PROJECT named TITLE.
PROJECT is made absolute here, once: it goes to the agent as its working
directory, which ACP requires to be an absolute path."
  (let* ((now (float-time))
         (session (ordo-session--make
                   :id (format "s%d%d" (floor (* now 1000))
                               (cl-incf ordo-session--counter))
                   :backend backend :project (expand-file-name project) :title title
                   :status 'starting :created now)))
    (puthash (ordo-session-id session) session ordo-session--registry)
    (ordo-session--run session 'created)
    session))

(defun ordo-session-get (id)
  "Return the session with ID, or nil."
  (gethash id ordo-session--registry))

(defun ordo-session-all ()
  "Return every session, in no particular order."
  (hash-table-values ordo-session--registry))

;;;; Entries and status

(defun ordo-session-add-entry (session plist)
  "Append PLIST to SESSION's entries with a fresh `:id', and return it."
  (let ((entry (plist-put (copy-sequence plist) :id
                          (1+ (length (ordo-session-entries session))))))
    (setf (ordo-session-entries session)
          (append (ordo-session-entries session) (list entry)))
    (ordo-session--run session 'entry-added entry)
    entry))

(defun ordo-session--entry (session id)
  "Return SESSION's entry with ID."
  (cl-find id (ordo-session-entries session)
           :key (lambda (e) (plist-get e :id))))

(defun ordo-session-update-entry (session id plist)
  "Merge PLIST into SESSION's entry ID, and return the entry.
The entry is changed in place, so a reader holding it sees the update."
  (let ((entry (ordo-session--entry session id)))
    (cl-loop for (key value) on plist by #'cddr
             do (plist-put entry key value))
    (ordo-session--run session 'entry-updated entry)
    entry))

(defun ordo-session-last-entry (session type)
  "Return the newest entry of TYPE in SESSION, or nil."
  (cl-find type (reverse (ordo-session-entries session))
           :key (lambda (e) (plist-get e :type))))

(defun ordo-session-startup-step (session step)
  "Add STEP to what SESSION's backend did to start it, and say so.
STEP is a plist, one of
  (:step TEXT)                    a startup step, such as \"Initializing...\"
  (:capabilities PLIST)           the agent's `agentCapabilities'
  (:resumed ID)                   a stored session ID was loaded
  (:ready t)                      the session is ready
  (:setting WHAT :value V)        a default WHAT, \"model\" or \"session
                                  mode\", is being set to V
  (:set WHAT)                     ... and the agent applied it
  (:unapplied WHAT :value V :message M)  ... or refused it with M.
A backend that reports no steps is shown as one that started at once."
  (setf (ordo-session-startup session)
        (append (ordo-session-startup session) (list step)))
  (ordo-session-info-changed session))

(defun ordo-session-info-changed (session &optional what)
  "Run `info-changed' for SESSION: its display information changed.
The status did not, so nothing is saved.  WHAT, passed as the event's
ENTRY, is `mode' when the agent switched mode, by itself or because it
was asked, and nil otherwise."
  (ordo-session--run session 'info-changed what))

(defun ordo-session--remembered (session after)
  "Return how many `unidex_remember' calls SESSION completed after entry AFTER.
The name is matched anywhere in the call's title, since a client may
prefix it, as Claude Code's `mcp__unidex__unidex_remember'."
  (cl-count-if (lambda (entry)
                 (and (eq (plist-get entry :type) 'tool)
                      (> (plist-get entry :id) after)
                      (equal (plist-get entry :status) "completed")
                      (string-search "unidex_remember"
                                     (or (plist-get entry :title) ""))))
               (ordo-session-entries session)))

(defun ordo-session-notice (session text)
  "Add a `notice' entry with TEXT to SESSION."
  (ordo-session-add-entry session (list :type 'notice :text text)))

(defconst ordo-session--transitions
  '((starting idle working needs-you done failed)
    (idle working needs-you done failed)
    (working needs-you idle done failed)
    (needs-you working idle done failed)
    (done starting failed)
    (failed starting done))
  "The statuses a session may move to, by the status it is in.
An ended session comes back only through `starting', which a resume
does.  A session that needs the person goes back to where it asked from
\(see `ordo-session--settle'), so an answer never leaves a session
`working' with no turn to end.")

(defun ordo-session-set-status (session status)
  "Move SESSION to STATUS and run `status-changed', and return non-nil.
This is the one writer of a session's status.  A move that
`ordo-session--transitions' does not list is refused: nothing changes
and nil is returned."
  (when (memq status (cdr (assq (ordo-session-status session)
                                ordo-session--transitions)))
    (when (eq status 'needs-you)
      (setf (ordo-session-asked-from session) (ordo-session-status session)))
    (setf (ordo-session-status session) status)
    (ordo-session--run session 'status-changed)
    t))

;;;; Prompts

(defun ordo-session-send (session text &optional props)
  "Prompt SESSION with TEXT, or queue it while the agent is not free.
PROPS go on the user entry when TEXT is sent at once, and are dropped
when it is queued instead: the queue holds text, and what joins it later
is a different entry.  A `done' or `failed' session has no agent to
prompt and is refused: resuming rebuilds the entries, so whoever shows
them has to resume it, as the sessions pane does."
  (when (memq (ordo-session-status session) '(done failed))
    (user-error "Session %s has no agent; open it from the sessions pane to resume it"
                (ordo-session-title session)))
  (if (memq (ordo-session-status session) '(starting working needs-you))
      (setf (ordo-session-queue session)
            (append (ordo-session-queue session) (list text)))
    (ordo-session--prompt session text props)))

(defun ordo-session--prompt (session text props)
  "Prompt SESSION with TEXT now; PROPS go on its user entry."
  (setf (ordo-session-stop-reason session) nil)
  (ordo-session-add-entry session (append (list :type 'user :text text) props))
  (ordo-session-set-status session 'working)
  (ordo-backend-prompt (ordo-session-backend session) session text))

(defun ordo-session-command (session text)
  "Return the name of the slash command TEXT starts with, or nil.
Only one of SESSION's own `commands' is a command."
  (when (string-match "\\`/\\([^[:space:]]+\\)" text)
    (let ((name (match-string 1 text)))
      (and (cl-find name (append (ordo-session-commands session) nil)
                    :key (lambda (c) (plist-get c :name)) :test #'equal)
           name))))

(defun ordo-session-send-queue (session &optional count)
  "Send the first COUNT of SESSION's queued prompts, or all, as one prompt.
They are joined by blank lines, and the user entry has :queued t.  A
slash command is only one at the start of a prompt and takes the rest as
its argument, so it is sent alone; the end of its turn sends what
follows it.  Does nothing unless SESSION is `idle' and has a queue."
  (when-let* ((queue (ordo-session-queue session))
              ((eq (ordo-session-status session) 'idle)))
    (let* ((n (min (or count (length queue)) (length queue)))
           (command (cl-position-if (lambda (text) (ordo-session-command session text))
                                    queue)))
      (when command
        (setq n (min n (max 1 command))))
      (setf (ordo-session-queue session) (nthcdr n queue))
      (ordo-session--prompt session (string-join (take n queue) "\n\n")
                           '(:queued t)))))

(defun ordo-session-steer (session text)
  "Redirect SESSION's running turn with TEXT.
Without backend support the turn is cancelled and TEXT is queued first,
ahead of the prompts already queued, which are kept."
  (cond
   ((not (memq (ordo-session-status session) '(working needs-you)))
    (ordo-session-send session text))
   ((ordo-backend-steer (ordo-session-backend session) session text)
    (ordo-session-add-entry session (list :type 'user :text text)))
   (t
    (push text (ordo-session-queue session))
    (ordo-session--cancel-turn session))))

(defun ordo-session-turn-ended (session stop-reason)
  "Record that SESSION's turn ended with STOP-REASON, then run the queue.
Does nothing once the session is `done' or `failed': a backend's late
callback, such as a prompt reply arriving after `ordo-session-end', must
not bring a finished session back to `idle' or send its queue.
STOP-REASON is kept as the session's `stop-reason'.  Permission
requests still pending are marked `cancelled' and dropped.  Every
queued prompt is sent, as one prompt joined by blank lines, when the
turn finished (`end_turn'), when there was no turn (nil: the session
became ready) or when it was cancelled (a person's cancel empties the
queue, so only a steer's fallback leaves one).  As in agent-shell, any
other stop reason keeps the queue for the person to resume or remove."
  (unless (memq (ordo-session-status session) '(done failed))
    (setf (ordo-session-stop-reason session) stop-reason)
    ;; A request still pending when the turn is over cannot be answered
    ;; any more, so it must not outlive the turn.
    (ordo-session-drop-requests session 'cancelled 'cancelled)
    (ordo-session-set-status session 'idle)
    (unless (ordo-session-queue-held-p session)
      (ordo-session-send-queue session))
    ;; Held once, for this turn end: the next turn that finishes sends it.
    (setf (ordo-session-hold-queue session) nil)))

(defun ordo-session-queue-held-p (session)
  "Return non-nil when SESSION's queue waits for the person to resume it.
That is when it is `idle' with prompts queued and its last turn stopped
short, as `ordo-session-turn-ended' describes, or while the turn end a
person's cancel asked to hold the queue for is being handled."
  (and (ordo-session-queue session)
       (eq (ordo-session-status session) 'idle)
       (or (ordo-session-hold-queue session)
           (not (member (ordo-session-stop-reason session)
                        '(nil "end_turn" "cancelled"))))))

(defun ordo-session-drop-requests (session permission elicitation)
  "Drop SESSION's pending requests, marking the entries shown as answered.
A permission entry gets PERMISSION as its `:answer' and an elicitation
entry ELICITATION, so no display keeps a card nobody can answer.  The
backend is not told: the caller has settled, or lost, the agent's side."
  (dolist (request (ordo-session-permissions session))
    (when-let* ((id (plist-get request :entry-id)))
      (ordo-session-update-entry session id (list :answer permission))))
  (setf (ordo-session-permissions session) nil)
  (dolist (request (ordo-session-elicitations session))
    (when-let* ((id (plist-get request :entry-id)))
      (ordo-session-update-entry session id (list :answer elicitation))))
  (setf (ordo-session-elicitations session) nil))

(defun ordo-session--cancel-turn (session)
  "Cancel SESSION's turn, settling every pending request.
A permission request is denied and an elicitation cancelled.  The
backend's cancel covers the requests, so none is answered one by one.
The queue is kept: steering uses this, and its text is the queue's head.
The backend cancels before the session leaves `needs-you': one that asked
from `idle' sends its queue then, and that new turn must not be the one
cancelled."
  (ordo-session-drop-requests session 'deny 'cancel)
  (ordo-backend-cancel (ordo-session-backend session) session)
  (ordo-session--asked session))

(defun ordo-session-cancel (session &optional queue)
  "Cancel SESSION's turn on the person's say-so; QUEUE says what of its queue.
Nil drops the queued prompts: someone who cancels does not want what was
waiting behind the turn sent next.  `continue' keeps them, sent as one
prompt when the turn ends.  `hold' keeps them unsent at the turn end,
for the next turn that finishes or a resume.  Steering keeps the queue:
see `ordo-session--cancel-turn'."
  (pcase queue
    ('nil (setf (ordo-session-queue session) nil))
    ('hold (setf (ordo-session-hold-queue session) t)))
  (ordo-session--cancel-turn session))

(defun ordo-session-end (session)
  "End SESSION: stop its backend, mark it done and announce `ended'.
A pending elicitation is dropped; the `ended' event drops the rest.
`ended' is what tells every layer to let go of what it holds for
SESSION; its entries are released last, once every layer has run."
  (ordo-backend-stop (ordo-session-backend session) session)
  (setf (ordo-session-elicitations session) nil)
  (ordo-session-set-status session 'done)
  (ordo-session--run session 'ended)
  (ordo-session--release session))

(defun ordo-session-blank-p (session)
  "Return non-nil when nothing has been submitted to SESSION.
It holds no entry but notices.  Such a session is not saved.  A prompt
still queued counts as submitted.
A session loaded from storage is `stale', so it is never blank, and
neither is a crew member's, which ordo starts to give it work."
  (not (or (ordo-session-stale session)
           (ordo-session-crew session)
           (ordo-session-queue session)
           (cl-find 'notice (ordo-session-entries session)
                    :key (lambda (e) (plist-get e :type)) :test-not #'eq))))

(defun ordo-session-running-p (session)
  "Non-nil while SESSION's agent has not ended or failed.
`idle' counts: the agent is there, only between turns.  The pane uses
it to refuse a delete that would leave a process running with no session
to reach it."
  (not (memq (ordo-session-status session) '(done failed))))

;;;; Modes, models and usage

(defun ordo-session-set-mode (session mode-id &optional then)
  "Ask SESSION's agent to switch to MODE-ID.
THEN, when non-nil, is called with no argument once the agent answers,
whether it agreed or not."
  (ordo-backend-set-mode (ordo-session-backend session) session mode-id then))

(defun ordo-session-set-model (session model-id &optional then)
  "Ask SESSION's agent to switch to MODEL-ID.
THEN is as for `ordo-session-set-mode'."
  (ordo-backend-set-model (ordo-session-backend session) session model-id then))

(defun ordo-session-set-config-option (session id value &optional then)
  "Ask SESSION's agent to set its config option ID to VALUE.
THEN is as for `ordo-session-set-mode'."
  (ordo-backend-set-config-option (ordo-session-backend session) session id value then))

(defun ordo-session-set-thought-level (session value)
  "Ask SESSION's agent to set its thought level to VALUE.
The thought level is the config option whose category is `thought_level'."
  (let ((option (cl-find "thought_level" (ordo-session-config-options session)
                         :key (lambda (o) (plist-get o :category)) :test #'equal)))
    (unless option
      (user-error "This agent has no thought level"))
    (ordo-session-set-config-option session (plist-get option :id) value)))

(defun ordo-session-usage-summary (session)
  "Return SESSION's usage as (:used N :size N :cost FLOAT-OR-NIL :currency C).
By agent-shell-usage's rules: `used' is the context tokens in use and
`size' the context window, each 0 when the agent sent none.  The cost is
the `amount' of the payload's `cost' object and C its `currency', a
string or nil.  This is the one
place ordo reads a usage payload."
  (let ((usage (ordo-session-usage session)))
    (list :used (or (plist-get usage :used) 0)
          :size (or (plist-get usage :size) 0)
          :cost (plist-get (plist-get usage :cost) :amount)
          :currency (plist-get (plist-get usage :cost) :currency))))

;;;; Permissions

(defun ordo-session--show-permission (session request)
  "Add the entry for REQUEST, the head of SESSION's permissions."
  (let ((entry (ordo-session-add-entry
                session (list :type 'permission
                              :request (plist-get request :request)
                              :title (plist-get request :title)
                              :options (plist-get request :options)
                              :toolCall (plist-get request :toolCall)))))
    (plist-put request :entry-id (plist-get entry :id))))

(defun ordo-session-request-permission (session plist)
  "Queue the permission request PLIST on SESSION, and set `needs-you'.
PLIST has `:request' (opaque, handed back to the backend), `:title',
`:options' and `:toolCall', the tool call asking.  Only the head is
shown; later requests wait their turn."
  (let ((request (copy-sequence plist)))
    (setf (ordo-session-permissions session)
          (append (ordo-session-permissions session) (list request)))
    (when (eq request (car (ordo-session-permissions session)))
      (ordo-session--show-permission session request))
    (ordo-session-set-status session 'needs-you)))

(defun ordo-session-answer (session choice)
  "Answer SESSION's head permission request with CHOICE.
CHOICE is `allow', `always' or `deny'.  The next request is then shown,
or the session goes back to `working'.  With no request pending, as when
a cancel already cleared them, this does nothing.  A backend that asks
again while it handles the answer, as the native loop does when the next
tool call needs permission, has its request shown once."
  (when-let* ((request (pop (ordo-session-permissions session))))
    (ordo-session-update-entry session (plist-get request :entry-id)
                              (list :answer choice))
    (ordo-backend-answer (ordo-session-backend session) session
                        (plist-get request :request) choice)
    (if-let* ((next (car (ordo-session-permissions session))))
        (unless (plist-get next :entry-id)
          (ordo-session--show-permission session next))
      (ordo-session--settle session))))

;;;; Elicitations

;; An elicitation is an agent's structured question, asked mid-turn, that
;; the person answers in the minibuffer rather than from a menu.  It is
;; held like a permission request -- one shown at a time, oldest first,
;; the head of `elicitations' -- so both make the session `needs-you' and
;; `ordo-session--settle' counts both before going back to `working'.

(defun ordo-session--show-elicitation (session request)
  "Add the entry for REQUEST, the head of SESSION's elicitations."
  (let ((entry (ordo-session-add-entry
                session (list :type 'elicitation
                              :message (plist-get request :message)
                              :schema (plist-get request :schema)
                              :toolCallId (plist-get request :toolCallId)))))
    (plist-put request :entry-id (plist-get entry :id))))

(defun ordo-session-request-elicitation (session plist)
  "Queue the elicitation request PLIST on SESSION, and set `needs-you'.
PLIST has `:request' (opaque, handed back to the backend), `:message',
`:schema', the ACP form schema, and `:toolCallId', the tool call asking.
Only the head is shown; later requests wait their turn."
  (let ((request (copy-sequence plist)))
    (setf (ordo-session-elicitations session)
          (append (ordo-session-elicitations session) (list request)))
    (when (eq request (car (ordo-session-elicitations session)))
      (ordo-session--show-elicitation session request))
    (ordo-session-set-status session 'needs-you)))

(defun ordo-session-answer-elicitation (session action content)
  "Answer SESSION's head elicitation with ACTION and CONTENT.
ACTION is \"accept\", \"decline\" or \"cancel\".  CONTENT is the
accepted answers, a plist keyed by field name, or nil.  The next request
is then shown, or the session goes back to `working'.  With no request
pending, as when a cancel already cleared them, this does nothing."
  (when-let* ((request (pop (ordo-session-elicitations session))))
    (ordo-session-update-entry session (plist-get request :entry-id)
                              (list :answer action :content content))
    (ordo-backend-answer-elicitation (ordo-session-backend session) session
                                     (plist-get request :request) action content)
    (if-let* ((next (car (ordo-session-elicitations session))))
        (ordo-session--show-elicitation session next)
      (ordo-session--settle session))))

;;;; Conflicts

;; A conflict is an agent's write to a file whose buffer has unsaved
;; edits.  Its entry (:type conflict :path :incoming :answer :resolve) is
;; kept here only as far as the backend needs: the person picks, and the
;; entry's own `:resolve' function, set by whoever raised it, does the
;; rest.  A conflict makes the session `needs-you' just as a permission
;; does, so both are counted before the session goes back to `working'.

(defun ordo-session-pending-conflicts (session)
  "Return SESSION's `conflict' entries nobody has answered yet."
  (cl-remove-if-not (lambda (e) (and (eq (plist-get e :type) 'conflict)
                                     (null (plist-get e :answer))))
                    (ordo-session-entries session)))

(defun ordo-session--asked (session)
  "Put SESSION, if it is `needs-you', back in the status it asked from.
That is `working' for a request made in a turn.  A session that asked
while `idle' goes back to `idle', never to `working': no turn would end
to free it.  One that is no longer `needs-you', because its turn ended
meanwhile, is left as it is.  No turn end will send what was queued
while an idle session asked, so it is sent here, unless the queue is
held (`ordo-session-queue-held-p')."
  (when (eq (ordo-session-status session) 'needs-you)
    (ordo-session-set-status
     session (if (eq (ordo-session-asked-from session) 'idle) 'idle 'working))
    (when (and (eq (ordo-session-status session) 'idle)
               (not (ordo-session-queue-held-p session)))
      (ordo-session-send-queue session))))

(defun ordo-session--settle (session)
  "Take SESSION out of `needs-you' unless a request or a conflict still waits.
A conflict raised after the agent wrote the file itself
\(`:after-the-fact') holds nothing up, so it is not counted.  See
`ordo-session--asked' for where the session goes."
  (unless (or (ordo-session-permissions session)
              (ordo-session-elicitations session)
              (cl-remove-if (lambda (e) (plist-get e :after-the-fact))
                            (ordo-session-pending-conflicts session)))
    (ordo-session--asked session)))

(defun ordo-session-resolve-conflict (session entry-id choice)
  "Resolve SESSION's conflict ENTRY-ID with CHOICE: `keep', `take' or `diff'.
Does nothing for an entry already answered, as when a cancel got there
first.  `diff' leaves the conflict pending."
  (when-let* ((entry (ordo-session--entry session entry-id))
              ((eq (plist-get entry :type) 'conflict))
              ((null (plist-get entry :answer))))
    (funcall (plist-get entry :resolve) choice)
    (unless (eq choice 'diff)
      (ordo-session--settle session))))

;;;; Persistence

(defun ordo-session-file (session)
  "Return the path of SESSION's transcript."
  (expand-file-name (concat (ordo-session-id session) ".md") ordo-session-directory))

(defun ordo-session--entry-text (entry)
  "Return ENTRY as transcript markdown, or the empty string if it has none."
  (or (pcase (plist-get entry :type)
        ('user (format "## You\n\n%s\n\n" (plist-get entry :text)))
        ('agent (format "## Agent\n\n%s\n\n" (plist-get entry :text)))
        ('tool (format "- Tool: %s\n\n" (or (plist-get entry :title) "untitled"))))
      ""))

(defun ordo-session--transcript (session)
  "Return SESSION's transcript as markdown.
Thoughts are left out: they are the agent's scratch work, and would
drown the answers in search results.  A tool call is listed by title."
  (concat
   (format "# %s\n\n%s, %s, started %s\n\n"
           (ordo-session-title session) (ordo-session-project session)
           (ordo-backend-name (ordo-session-backend session))
           (format-time-string "%F %R" (ordo-session-created session)))
   (mapconcat #'ordo-session--entry-text (ordo-session-entries session) "")))

;; Reading a transcript back.  `ordo-session--entry-text' writes each
;; entry as one line of markdown, so a reader splits on those lines and
;; takes what follows.  It is the other half of that writer: change the
;; one and the other must follow.
;;
;; The boundary is the writer's own opening and no looser, so a message
;; that quotes a heading keeps its body: a `## You' or `## Agent' heading
;; is one only as a whole line with the blank line the writer puts after
;; it, not as a line that begins that way.  Two lines of a message can
;; still be mistaken for an entry, and cannot be told apart from one in a
;; format that does not escape them: a line that is exactly a heading
;; followed by a blank line, and a line that begins "- Tool: ".  Both are
;; ceilings of the reader, not of the writer.

(defconst ordo-session--transcript-entry-regexp
  "^## \\(?:You\\|Agent\\)\n\n\\|^- Tool: "
  "Regexp matching the opening of a transcript entry.
It is what `ordo-session--entry-text' writes, and no more: see the
comment above for the body lines it still cannot tell from one.")

(defconst ordo-session-transcript-tail-count 5
  "How many messages `ordo-session-transcript-tail' returns by default.")

(defun ordo-session--transcript-entry (text)
  "Return TEXT, one whole transcript entry, as an entry plist, or nil.
TEXT begins at the entry's first line.  A tool call is nil: it is not a
message.  See `ordo-session--entry-text' for the format written."
  (cond
   ((string-prefix-p "## You\n\n" text)
    (list :type 'user :text (string-remove-suffix
                            "\n\n" (substring text (length "## You\n\n")))))
   ((string-prefix-p "## Agent\n\n" text)
    (list :type 'agent :text (string-remove-suffix
                              "\n\n" (substring text (length "## Agent\n\n")))))
   (t nil)))

(defun ordo-session-transcript-tail (session &optional count)
  "Return SESSION's last COUNT messages, oldest first, as entry plists.
They come from its transcript file, which holds the conversation a
session loaded from storage no longer has in memory.  Only user and
agent messages are returned, so COUNT counts messages rather than
entries: a tool call, a thought or a notice is not one of them.  A
transcript with fewer than COUNT gives what it has, and one with none
gives none.

The entries are marked `:replayed', so a display draws them as the
history they are rather than as input typed here, and given negative
ids, which `ordo-session-add-entry' never hands out: a display keyed by
id then cannot confuse one of them with an entry of the session's own."
  (let ((file (ordo-session-file session))
        (count (or count ordo-session-transcript-tail-count))
        messages)
    (when (file-readable-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (let (starts)
          (while (re-search-forward ordo-session--transcript-entry-regexp nil t)
            ;; Where the match starts, not where it ends: a heading's
            ;; match carries the blank line after it.
            (push (match-beginning 0) starts))
          (setq starts (nreverse starts))
          (while starts
            (when-let* ((entry (ordo-session--transcript-entry
                                (buffer-substring-no-properties
                                 (car starts) (or (cadr starts) (point-max))))))
              (push (plist-put entry :replayed t) messages))
            (setq starts (cdr starts))))))
    (cl-loop for entry in (last (nreverse messages) count)
             for id from 1
             collect (plist-put entry :id (- id)))))

(defun ordo-session-show-transcript (session)
  "Open SESSION's stored transcript read-only, for a session that cannot resume."
  (let ((file (ordo-session-file session)))
    (if (file-exists-p file)
        (with-current-buffer (find-file-noselect file)
          (view-mode 1)
          (pop-to-buffer (current-buffer)))
      (ordo-session-notice session "There is no stored transcript either."))))

(defun ordo-session-replay-whole-p (session)
  "Return non-nil when SESSION's replayed entries hold all its transcript does.
That is some conversation, and at least as many user and agent messages
as the stored file.  Until then a resume must not rewrite the
transcript: a replay may hold less than the file, which would shrink it."
  (let ((entries (ordo-session-entries session)))
    (and (cl-some (lambda (e) (memq (plist-get e :type) '(user agent thought tool plan)))
                  entries)
         (>= (cl-count-if (lambda (e) (memq (plist-get e :type) '(user agent))) entries)
             (length (ordo-session-transcript-tail session most-positive-fixnum))))))

(defun ordo-session--append-transcript (session)
  "Append SESSION's entries not yet in its transcript file to it.
Used while the session is stale: the file holds the earlier conversation,
which memory does not, so it is added to and never rewritten."
  (let* ((entries (ordo-session-entries session))
         (new (nthcdr (ordo-session-appended session) entries))
         (coding-system-for-write 'utf-8-unix))
    (when new
      (write-region (mapconcat #'ordo-session--entry-text new "") nil
                    (ordo-session-file session) t 'silent)
      (setf (ordo-session-appended session) (length entries)))))

(defun ordo-session--write-file (file text)
  "Write TEXT to FILE whole, so a crash never leaves half of one.
The text goes to a dotted temporary file in FILE's directory, which the
indexer ignores, and is then renamed over FILE: a rename within one
directory is atomic."
  (make-directory (file-name-directory file) t)
  (let ((coding-system-for-write 'utf-8-unix)
        (tmp (make-temp-file
              (expand-file-name ".transcript-" (file-name-directory file)) nil ".tmp")))
    (condition-case err
        (progn (write-region text nil tmp nil 'silent)
               (rename-file tmp file t))
      (error (ignore-errors (delete-file tmp)) (signal (car err) (cdr err))))))

(defun ordo-session--write-transcript (session)
  "Write SESSION's transcript whole, so a crash never leaves half of one.
See `ordo-session--write-file' for how."
  (ordo-session--write-file (ordo-session-file session)
                            (ordo-session--transcript session)))

(defvar ordo-session--checked-db nil
  "The database handle whose `sessions' table is known to have every column.")

(defun ordo-session-db ()
  "Return `ordo-db', with the `sessions' columns made sure of once.
The migration adds them when the database opens, but an Emacs that
reloads this file in place keeps a handle opened before they existed,
and every save on it would fail."
  (let ((db (ordo-db)))
    (unless (eq db ordo-session--checked-db)
      (ordo--ensure-column db "sessions" "model" "TEXT")
      (ordo--ensure-column db "sessions" "crew" "INTEGER")
      (ordo--ensure-column db "sessions" "distilled" "REAL")
      (setq ordo-session--checked-db db))
    db))

(defun ordo-session-save (session)
  "Rewrite SESSION's transcript and upsert its row.
`created' is kept on an update; everything else is current.  The
transcript is not rewritten while the session is `stale': the file then
holds more than memory does, so only the session's new entries are added.
The transcript goes first, so a row that cannot be written loses no text."
  (cond ((not (ordo-session-stale session))
         (ordo-session--write-transcript session))
        ((and (ordo-session-appended session)
              (file-exists-p (ordo-session-file session)))
         (ordo-session--append-transcript session)))
  (sqlite-execute
   (ordo-session-db)
   (format "INSERT INTO sessions (id, backend, backend_id, project, title, status, created, updated, model, crew, distilled)
VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
ON CONFLICT (id) DO UPDATE SET backend = excluded.backend,
                               backend_id = excluded.backend_id,
                               project = excluded.project,
                               title = excluded.title,
                               status = excluded.status,
                               updated = excluded.updated,
                               model = excluded.model,
                               crew = excluded.crew,
                               distilled = excluded.distilled;"
           (ordo--sql-quote (ordo-session-id session))
           (ordo--sql-quote (ordo-backend-name (ordo-session-backend session)))
           (ordo--sql-quote (ordo-session-backend-id session))
           (ordo--sql-quote (ordo-session-project session))
           (ordo--sql-quote (ordo-session-title session))
           (ordo--sql-quote (ordo-session-status session))
           (ordo-session-created session) (ordo-session-modified session)
           (let ((model (ordo-session-model session)))
             (ordo--sql-quote (and (stringp model) model)))
           (if (ordo-session-crew session) 1 "NULL")
           (or (ordo-session-distilled session) "NULL"))))

(defun ordo-session--save-safely (session)
  "Save SESSION unless it is blank, reporting a failure instead of signalling it.
A full disk must not break the session itself."
  (condition-case err
      (unless (ordo-session-blank-p session)
        (ordo-session-save session))
    (error (message "ordo-session: could not save %s: %s"
                    (ordo-session-id session) (error-message-string err)))))

(defun ordo-session--retitle-transcript (session)
  "Rewrite the first line of SESSION's transcript with its current title.
`ordo-session-save' rewrites a live session's transcript whole, so only
a `stale' one -- loaded from storage and appended to instead -- needs
this; its title line would otherwise be stale."
  (when (ordo-session-stale session)
    (let ((file (ordo-session-file session)))
      (when (file-readable-p file)
        (with-temp-buffer
          (insert-file-contents file)
          (goto-char (point-min))
          (when (looking-at "^# .*$")
            (replace-match (concat "# " (ordo-session-title session)) t t)
            (ordo-session--write-file file (buffer-string))))))))

(defun ordo-session-rename (session title)
  "Rename SESSION to TITLE, in its row, its transcript and its viewers.
Returns TITLE.  Both the stored row and the transcript's first line
carry the title, so both are written here; a session loaded from
storage is appended to, and so has that line rewritten in place.  A
blank session is not saved; its first prompt saves it with the title."
  (unless (equal title (ordo-session-title session))
    (setf (ordo-session-title session) title)
    (ordo-session--retitle-transcript session)
    (unless (ordo-session-blank-p session)
      (ordo-session-save session))
    (ordo-session-info-changed session))
  title)

;;;; Naming a session after its first prompt
;;
;; A title starts as the project directory's name and changes when the
;; agent names the session, which is ACP's `session_info_update': Claude
;; sends one, but an agent may never name the session at all.  A
;; session nothing names is therefore called after its directory, and
;; every session of one project shares that name, which says nothing in
;; the pane.  The first prompt names it instead, unless the title is
;; already someone's choice.

(defconst ordo-session-name-length 48
  "The most characters a session name taken from a prompt may hold.
Long enough for a sentence's gist and short enough for the pane.")

(defconst ordo-session--name-markers "[[:space:]>#*+`-]"
  "Leading markdown and list markers a name taken from a prompt drops.")

(defconst ordo-session--name-number "\\`[0-9]+[.)][[:space:]]+"
  "A numbered list marker a name taken from a prompt drops.")

(defun ordo-session--name-cut (text)
  "Return TEXT cut to `ordo-session-name-length', at a word boundary."
  (if (<= (length text) ordo-session-name-length)
      text
    (let* ((cut (substring text 0 ordo-session-name-length))
           (trimmed (string-trim-right cut "[[:space:]]")))
      (cond
       ;; The cut landed on a space, so the last whole word fits.
       ((< (length trimmed) (length cut)) trimmed)
       ;; Otherwise drop the word the cut ran into.
       ((string-match "[[:space:]][^[:space:]]*\\'" trimmed)
        (string-trim-right (substring trimmed 0 (match-beginning 0)) "[[:space:]]"))
       ;; A first word longer than the whole name has no boundary to cut at.
       (t trimmed)))))

(defun ordo-session--name-from-text (text)
  "Return TEXT as a session name, or nil when it has nothing to name.
The name is TEXT's first line that has anything on it once leading
markdown and list markers are gone, with its runs of whitespace closed
to one space and cut to `ordo-session-name-length' at a word boundary.
A prompt that is blank, or nothing but markers, gives nil."
  (when (stringp text)
    (cl-loop for line in (split-string text "\n")
             for cleaned = (string-trim
                            (replace-regexp-in-string
                             ordo-session--name-number ""
                             (replace-regexp-in-string
                              (concat "\\`" ordo-session--name-markers "+") ""
                              (string-trim line))))
             when (not (string-empty-p cleaned))
             return (ordo-session--name-cut
                     (replace-regexp-in-string "[[:space:]]+" " " cleaned)))))

(defun ordo-session--bare-command-p (session entry)
  "Return non-nil when ENTRY of SESSION is a slash command and no more."
  (when-let* ((text (plist-get entry :text))
              (name (ordo-session-command session text)))
    (equal (string-trim text) (concat "/" name))))

(defun ordo-session--name-from-prompt (session event entry)
  "Hook function: name SESSION after its first prompt, when nothing else has.
The title starts as the project directory's name and stays that until an
agent names the session, which an agent may never do.  A session
nothing names is called after its directory, so every session of one
project shares a name and the pane says nothing.  This takes the prompt
instead.  Three things leave the title alone: a title that is not the
directory's name, which is already someone's choice, the agent's or the
person's; a prompt ordo sent itself, which is not the person speaking,
and a slash command with no argument, which says nothing about the work;
and any prompt but the session's first, so the name is chosen once and a
later prompt never replaces it.  EVENT is the session event and ENTRY the
entry it carries."
  (when (and (eq event 'entry-added)
             (eq (plist-get entry :type) 'user)
             (not (plist-get entry :distill))
             ;; A `starting' session's user entries are its replay, whose
             ;; transcript already carries whatever name it has.
             (not (eq (ordo-session-status session) 'starting))
             (not (ordo-session--bare-command-p session entry))
             (eq 1 (cl-count-if (lambda (e)
                                  (and (eq (plist-get e :type) 'user)
                                       (not (ordo-session--bare-command-p session e))))
                                (ordo-session-entries session))))
    (when (equal (ordo-session-title session)
                 (file-name-nondirectory
                  (directory-file-name (ordo-session-project session))))
      (when-let* ((name (ordo-session--name-from-text (plist-get entry :text))))
        ;; Naming must not take the prompt down with it: a full disk is
        ;; what `ordo-session--save-safely' exists for, and this save is
        ;; not one the person asked for.
        (condition-case err
            (ordo-session-rename session name)
          (error (message "ordo-session: could not name %s: %s"
                          (ordo-session-id session) (error-message-string err))))))))

(defconst ordo-session-trash-directory ".trash"
  "Dotted directory under `ordo-session-directory' holding deleted transcripts.
Dotted, so the walker that indexes the `sessions' collection never sees
what was deleted, and dated beneath, so a wrong delete is recoverable
by hand.")

(defconst ordo-session-archive-directory ".archive"
  "Directory under `ordo-session-directory' holding distilled transcripts.
`ordo-session-distill' moves a transcript here and never deletes it, so
the evidence path of each memory it recorded keeps resolving.  Dotted,
as the trash is, so neither the pane nor the walker that indexes the
`sessions' collection lists it.")

(defconst ordo-session-native-directory ".native"
  "Dotted directory under `ordo-session-directory' holding native message logs.
A native session keeps the API messages it sent beside its transcript,
so it can resume.  Dotted, so neither the pane nor the walker that
indexes the `sessions' collection reads a log.")

(defun ordo-session-native-log (session &optional dir)
  "Return the path of SESSION's native message log under DIR.
DIR defaults to `ordo-session-directory'.  The log is named after the
session's id, which a native session's `backend-id' equals, so a
transcript adopted without its row still finds its log.  Only
ordo-native.el writes one; this file moves it with the transcript."
  (expand-file-name (format "%s/%s.jsonl" ordo-session-native-directory
                            (ordo-session-id session))
                    (or dir ordo-session-directory)))

(defun ordo-session--move-file (file dir &optional overwrite)
  "Move FILE into DIR, made if it is missing, and return where it landed.
A file already there is replaced only when OVERWRITE is non-nil;
otherwise `file-already-exists' is signalled and FILE stays."
  (make-directory dir t)
  (let ((target (expand-file-name (file-name-nondirectory file) dir)))
    (rename-file file target overwrite)
    target))

(defun ordo-session-delete (session &optional dir)
  "Delete SESSION: its transcript to DIR, then its rows and record.
DIR defaults to today's trash under `ordo-session-trash-directory',
where a transcript of the same name is replaced.  In any other DIR it
never is: the move signals `file-already-exists' before a row goes.
A native session's message log moves with the transcript, into
`ordo-session-native-directory' under DIR, by the same rule.  It moves
first, and goes back if the transcript then cannot follow, so a failed
move leaves both files, the rows and the record where they were; if
moving the log back fails too, that is reported as a message and the
first error is the one signalled.
The corpus rows for the transcript's old path go too, so the `sessions'
collection does not keep reporting a file that is no longer there.  The
caller asks the person first, and never calls this while the agent still
runs: see `ordo-session-running-p'."
  (let* ((file (ordo-session-file session))
         (log (ordo-session-native-log session))
         (id (ordo-session-id session))
         (overwrite (null dir))
         (dir (or dir (expand-file-name
                       (format "%s/%s/" ordo-session-trash-directory
                               (format-time-string "%F"))
                       ordo-session-directory))))
    (let ((moved (and (file-exists-p log)
                      (ordo-session--move-file
                       log (expand-file-name ordo-session-native-directory dir) overwrite))))
      (condition-case err
          (when (file-exists-p file)
            (ordo-session--move-file file dir overwrite))
        ;; C-g between the two moves still brings the log back, and a
        ;; failed move back is reported without hiding why the delete failed.
        ((error quit)
         (when moved
           (condition-case back (rename-file moved log)
             (error (message "ordo-session: could not move %s back to %s: %s"
                             moved log (error-message-string back)))))
         (signal (car err) (cdr err)))))
    (when-let* ((source (ordo-source-by-path file)))
      (ordo-source-delete (plist-get source :id))
      ;; This Emacs changed the corpus, so a cached count is stale.
      (when (fboundp 'ordo-index--bump-write-generation)
        (ordo-index--bump-write-generation)))
    (remhash id ordo-session--registry)
    (sqlite-execute (ordo-db) (format "DELETE FROM sessions WHERE id = %s;"
                                      (ordo--sql-quote id)))
    nil))

(defun ordo-session--release (session)
  "Save SESSION, which ended, and drop its entries once they are on disk.
A finished session then costs what one `ordo-session-load-stored'
registers does, and has that shape: stale, nothing appended, no entries.
Opening it reads the transcript, and a resume rebuilds the entries.  A
save that fails keeps them, so nothing is dropped that is not on disk.
A request still pending is marked cancelled first: its entry is going.
A blank session is not saved, so it keeps its entries."
  (when (and (ordo-session-entries session)
             (not (ordo-session-blank-p session)))
    (ordo-session-drop-requests session 'cancelled 'cancelled)
    (condition-case err
        (progn
          (ordo-session-save session)
          (setf (ordo-session-entries session) nil
                (ordo-session-stale session) t
                (ordo-session-appended session) 0))
      (error (message "ordo-session: keeping the entries of %s: %s"
                      (ordo-session-id session) (error-message-string err))))))

(defun ordo-session--persist (session event entry)
  "Hook function: save SESSION when EVENT leaves it at rest or adds a prompt.
A prompt is saved as it is sent, not only at the turn's end: a crash
mid-turn then loses the answer being streamed and not the prompt that
asked for it.  A `starting' session's user entries are a replay, which
is saved when it is whole.  EVENT is the session event and ENTRY the
entry it carries."
  (when (pcase event
          ('status-changed (memq (ordo-session-status session) '(idle done failed)))
          ('entry-added (and (eq (plist-get entry :type) 'user)
                             (not (eq (ordo-session-status session) 'starting)))))
    (ordo-session--save-safely session)))

;; `add-hook' puts a function at the front, so the naming one is added
;; last and runs before `ordo-session--persist': the first save of a
;; session then already carries the name its prompt gave it.
(add-hook 'ordo-session-events-functions #'ordo-session--persist)
(add-hook 'ordo-session-events-functions #'ordo-session--name-from-prompt)

;; A kill at exit changes no status, so nothing above would save what a
;; turn still running has streamed.  This runs before any backend's own
;; exit hook kills its agents.
(defun ordo-session--save-running ()
  "Save every session whose agent still runs.  Runs from `kill-emacs-hook'."
  (dolist (session (ordo-session-all))
    (when (ordo-session-running-p session)
      (ordo-session--save-safely session))))

(add-hook 'kill-emacs-hook #'ordo-session--save-running -90)

;;;; The agent cache
;;
;; An agent names its models only once a session of it has started, so
;; every session that reports them, crew and self ones too, adds them to a
;; cache that `ordo-session-new''s C-u picker offers.  The cache also holds
;; the agent and model used last, which a plain `ordo-session-new' repeats.
;; It lives here, not in ordo-sessions.el, so that an Emacs running only
;; the crew still feeds it.  It is one plist in `ordo-session--agents-file':
;;
;;   (:models ((AGENT MODEL ...) ...) :last (AGENT . MODEL-OR-NIL))
;;
;; Two Emacs processes (a desktop and the ordo daemon) share the file, so
;; nothing is kept in memory: each read goes to the file, and each write
;; re-reads it and changes one key.  The cache is a convenience, so a bad
;; file reads as empty and a failed write is only a message.

(defvar ordo-session--started (make-hash-table :test #'eq :weakness 'key)
  "Sessions `ordo-session-new' started, each to the model it last had.
Only these set the last-used agent: crew and resumed sessions do not.")

(defvar ordo-session--agents-warned nil
  "Non-nil once a malformed agent cache has been reported.")

(defun ordo-session--agents-file ()
  "Return the agent cache's file.
It is dotted, so the indexer of `ordo-session-directory' skips it."
  (expand-file-name ".agents.eld" ordo-session-directory))

(defun ordo-session--strings-p (x)
  "Return non-nil when X is a proper list of strings."
  (and (proper-list-p x) (cl-every #'stringp x)))

(defun ordo-session--agents-valid-p (agents)
  "Return non-nil when AGENTS has the agent cache's shape."
  (and (proper-list-p agents)
       (cl-evenp (length agents))
       (cl-loop for (key value) on agents by #'cddr
                always (pcase key
                         (:last (and (consp value) (stringp (car value))
                                     (or (null (cdr value)) (stringp (cdr value)))))
                         (:models (and (proper-list-p value)
                                       (cl-every (lambda (cell)
                                                   (and (consp cell) (stringp (car cell))
                                                        (ordo-session--strings-p (cdr cell))))
                                                 value)))
                         (_ t)))))

(defun ordo-session--agents ()
  "Return the agent cache, read from its file.
A missing, unreadable or malformed file is an empty cache; a malformed
one is reported once."
  (let ((agents (ignore-errors
                  (with-temp-buffer
                    (insert-file-contents (ordo-session--agents-file))
                    (read (current-buffer))))))
    (if (ordo-session--agents-valid-p agents)
        agents
      (unless ordo-session--agents-warned
        (setq ordo-session--agents-warned t)
        (message "ordo-session: ignoring malformed %s" (ordo-session--agents-file)))
      nil)))

(defun ordo-session--agents-put (key value)
  "Set KEY of the agent cache's file to VALUE, keeping its other keys.
The file is read afresh, so another Emacs's keys survive, and written to
a temporary file renamed over it, so a crash never leaves half of one.
A failed write is reported and swallowed."
  (with-demoted-errors "ordo-session: could not write the agent cache: %S"
    (let ((agents (ordo-session--agents)))
      (unless (equal (plist-get agents key) value)
        (make-directory ordo-session-directory t)
        (let ((tmp (make-temp-file (expand-file-name ".agents-" ordo-session-directory)
                                   nil ".tmp"))
              (print-length nil) (print-level nil))
          (condition-case err
              (progn (with-temp-file tmp
                       (prin1 (plist-put (copy-sequence agents) key value) (current-buffer)))
                     (rename-file tmp (ordo-session--agents-file) t))
            (error (ignore-errors (delete-file tmp)) (signal (car err) (cdr err)))))))))

(defun ordo-session-model-option (options)
  "Return the model option in OPTIONS, a `configOptions' sequence, or nil.
As in agent-shell, it is the option whose category is \"model\".  An
agent may send no categories, so the option with id \"model\" is next."
  (or (cl-find "model" options :key (lambda (o) (plist-get o :category)) :test #'equal)
      (cl-find "model" options :key (lambda (o) (plist-get o :id)) :test #'equal)))

(defun ordo-session--model-values (session)
  "Return the model ids SESSION's agent offers.
They come from the config option whose category is \"model\", else whose
id is \"model\", with groups flattened; an agent without one may send the
legacy `models' object instead."
  (let ((option (ordo-session-model-option (ordo-session-config-options session))))
    (delq nil
          (if option
              (apply #'append
                     (mapcar (lambda (entry)
                               (if (plist-get entry :group)
                                   (mapcar (lambda (v) (plist-get v :value))
                                           (plist-get entry :options))
                                 (list (plist-get entry :value))))
                             (plist-get option :options)))
            (mapcar (lambda (m) (plist-get m :modelId))
                    (plist-get (ordo-session-models session) :availableModels))))))

(defun ordo-session--note-agent (session event _entry)
  "Cache the models SESSION's agent offers, on its `info-changed' EVENT.
When `ordo-session-new' started SESSION and its model changed, that agent
and model become the last used."
  (when (eq event 'info-changed)
    (with-demoted-errors "ordo-session: agent cache: %S"
      (let ((name (ordo-backend-name (ordo-session-backend session)))
            (models (ordo-session--model-values session))
            (model (ordo-session-model session)))
        (when (and models (cl-every #'stringp models))
          (let ((cache (plist-get (ordo-session--agents) :models)))
            (unless (equal (cdr (assoc name cache)) models)
              (ordo-session--agents-put
               :models (cons (cons name models)
                             (cl-remove name cache :key #'car :test #'equal))))))
        (let ((seen (gethash session ordo-session--started :absent)))
          (unless (or (eq seen :absent) (equal seen model))
            (puthash session model ordo-session--started)
            (when (or (null model) (stringp model))
              (ordo-session--agents-put :last (cons name model)))))))))

(add-hook 'ordo-session-events-functions #'ordo-session--note-agent)

(defun ordo-session-load-stored ()
  "Register every stored session that is not registered yet.
Each is `done' and has no process: it is a record until it is resumed
with `ordo-backend-resume'.  A row whose backend is no longer configured
is skipped."
  (pcase-dolist (`(,id ,backend ,backend-id ,project ,title ,created ,updated ,model
                   ,crew ,distilled)
                 (sqlite-select (ordo-session-db) "SELECT id, backend, backend_id, project, title, created, updated, model,
crew, distilled
FROM sessions;"))
    (unless (ordo-session-get id)
      (condition-case err
          (let ((session (ordo-session--make
                          :id id :backend (ordo-session-make-backend backend)
                          :backend-id backend-id :project project :title title
                          :status 'done :created created :updated updated
                          :model model :stale t :appended 0
                          :crew (and crew t) :distilled distilled)))
            (puthash id session ordo-session--registry)
            (ordo-session--run session 'created))
        (error (message "ordo-session: skipping stored session %s: %s"
                        id (error-message-string err)))))))

;;;; Transcripts the database does not know
;;
;; A transcript is a session even when no row points at it: one written
;; by an older ordo, or copied into the directory by hand.  Its header
;; carries everything a record needs, so the pane can show it, and the
;; shape it is registered in is the one `ordo-session-load-stored' gives
;; a session the database does know -- `done', stale, no entries.  The
;; directory is read, never written: picking a transcript up must not
;; change the database, so a rename or an end is what adopts it.
;;
;; A redraw happens on an idle timer after every event burst, so a file
;; that is not a transcript must cost nothing after the first look at
;; it: what was refused is remembered with the stamp it was refused at,
;; and a file whose stamp has not moved is neither read nor reported
;; again.  One that has moved is read afresh, so a rename or an edit
;; that makes it a transcript still brings it in.

(defconst ordo-session--transcript-header-regexp
  "\\`# \\(.*\\)\n\n\\(.*\\), \\([^,]*\\), started \\(.*\\)\n"
  "Regexp matching the header `ordo-session--transcript' writes.
Group 1 is the title, 2 the project, 3 the backend, 4 the start time.")

(defconst ordo-session--transcript-header-length 512
  "How many bytes of a transcript `ordo-session--transcript-header' reads.
The header is the file's first two lines, so a long conversation costs
no more to read than a short one.")

(defun ordo-session--transcript-header (file)
  "Return FILE's header as (TITLE PROJECT BACKEND CREATED), or nil.
CREATED is the start time the header names, as `float-time'.  A file
that does not begin with the header `ordo-session--transcript' writes,
whose start time is not a time, or that is empty or written half way,
gives nil: it is not a transcript."
  (with-temp-buffer
    (insert-file-contents file nil 0 ordo-session--transcript-header-length)
    (goto-char (point-min))
    (when (looking-at ordo-session--transcript-header-regexp)
      (when-let* ((time (ignore-errors
                          (encode-time
                           (parse-time-string (match-string 4))))))
        (list (match-string 1) (match-string 2) (match-string 3)
              (float-time time))))))

(defun ordo-session--adopt-transcript (file)
  "Register transcript FILE as a session, or return nil.
FILE is a file in `ordo-session-directory' whose session is not
registered; see `ordo-session-adopt-transcripts'."
  (when-let* ((header (ordo-session--transcript-header file)))
    (condition-case err
        (let ((session (ordo-session--make
                        :id (file-name-base file)
                        :backend (ordo-session-make-backend (nth 2 header))
                        :project (nth 1 header) :title (nth 0 header)
                        :status 'done :created (nth 3 header)
                        :stale t :appended 0)))
          (puthash (ordo-session-id session) session ordo-session--registry)
          (ordo-session--run session 'created)
          session)
      (error (message "ordo-session: skipping transcript %s: %s"
                      file (error-message-string err))
             nil))))

(defvar ordo-session--refused (make-hash-table :test #'equal)
  "Files `ordo-session-adopt-transcripts' read and would not take, by path.
Each value is the `ordo-session--stamp' the file had when it was
refused.  It is what keeps a redraw from reading, and reporting, a file
that is not a transcript over and over; it is memory only, never
written anywhere.")

(defun ordo-session--stamp (file)
  "Return FILE's modification time and size, or nil when it is gone.
They are what tell a file from the same file before it changed, without
reading it."
  (when-let* ((attributes (file-attributes file)))
    (cons (file-attribute-modification-time attributes)
          (file-attribute-size attributes))))

(defun ordo-session-adopt-transcripts ()
  "Register every transcript of `ordo-session-directory' with no record.
Returns how many were adopted.  Only the directory's own `*.md' files
are read, and never a subdirectory: the dotted trash, an images
directory and anything else below the store hold no session.  A file
already registered is left alone, and one this refused is left alone
until it changes, so a redraw costs a listing and a stamp per file and
reads nothing again; see `ordo-session--refused'.  Nothing is written
to the database at all."
  (let ((files (ignore-errors (directory-files ordo-session-directory t)))
        (adopted 0))
    (dolist (file files)
      (when (and (string-suffix-p ".md" file)
                 (not (string-prefix-p "." (file-name-nondirectory file)))
                 (file-regular-p file)
                 (not (ordo-session-get (file-name-base file))))
        (let ((stamp (ordo-session--stamp file)))
          (unless (equal (gethash file ordo-session--refused) stamp)
            (if (ordo-session--adopt-transcript file)
                (progn (remhash file ordo-session--refused)
                       (cl-incf adopted))
              (puthash file stamp ordo-session--refused))))))
    adopted))

(provide 'ordo-session)
;;; ordo-session.el ends here
