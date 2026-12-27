;;; ordo-chat.el --- one buffer per agent session, on ordo-shell -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; The chat buffer is a view of one `ordo-session'.  It reads the session's
;; public slots and subscribes to `ordo-session-events-functions'; it never
;; calls a backend and never reads the session's `state'.  Actions go
;; through `ordo-session-send', `-cancel', `-steer' and `-answer', so the
;; buffer works the same on any backend.
;;
;; The buffer is an `ordo-shell' buffer, as agent-shell's is a shell-maker
;; one: `ordo-chat-mode' comes from `ordo-shell-define-major-mode', and the
;; prompt, its input ring and history search are ordo-shell's.  The prompt
;; is the backend's name, as agent-shell's is: "Claude> ", "Openrouter> ".
;;
;; The session owns the turn.  Many `user' entries never pass through the
;; prompt: crew sends and steers, queued prompts sent when a turn ends, and
;; `session/load' replay.  So RET only hands the typed text to
;; `ordo-session-send' and draws nothing, and the event wiring draws every
;; `user' entry, whatever sent it, the way comint's echo looks: the prompt
;; string, the input, and ordo-shell's hidden end-of-prompt marker.
;; ordo-shell's busy flag follows the session's status, and ordo-shell's own
;; request ids and finish callbacks are not used.
;;
;; The prompt stays at the end of the buffer for the whole turn, as with
;; agent-shell's persistent prompt.  Every entry is drawn above it, so text
;; typed there while a reply streams stays where it is.
;;
;; Every other entry is drawn as agent-shell draws the ACP updates it was
;; made from (`agent-shell--on-notification'): `ordo-ui' fragments with
;; agent-shell's block ids, labels, faces and fold defaults, bodies
;; rendered by `ordo-markdown', tool calls, thoughts and permission
;; requests gathered in activity groups.  An entry holds every update
;; merged, so the chat keeps what agent-shell keeps per notification: how
;; much of a message it has drawn, and the tool calls it has seen.
;; Streamed text is batched as agent-shell batches it.  Conflict entries
;; are ordo's own; they are drawn in the permission card's style with
;; ordo's keys.
;;
;; While the session starts, the chat shows agent-shell's bootstrap block.
;; Entries added meanwhile, a `session/load' replay among them, are drawn
;; once the session is ready, below that block, as agent-shell draws a
;; replay once the load is done.
;;
;; The subscriber runs unprotected inside the session's own transitions, so
;; a drawing error here must not escape: it is reported with `message' and
;; the session carries on.

;;; Code:

(require 'cl-lib)
(require 'comint)
;; `image-supported-file-p' is autoloaded only in a build with image
;; support, so a batch compile on one without it reports it as not known to
;; be defined.
(require 'image)
(require 'json)
(require 'map)
(require 'seq)
(require 'subr-x)
(require 'ordo-faces)
(require 'ordo-chat-completion)
(require 'ordo-chat-diff)
(require 'ordo-chat-elicit)
(require 'ordo-chat-motion)
(require 'ordo-chat-permission)
(require 'ordo-chat-queue)
(require 'ordo-chat-usage)
(require 'ordo-markdown)
(require 'ordo-session)
(require 'ordo-shell)
(require 'ordo-styles)
(require 'ordo-ui)

(defvar-local ordo-chat--session nil "The session this buffer shows.")
(defvar-local ordo-chat--subscriber nil "This buffer's function on the events hook.")
(defvar-local ordo-chat--starts nil
  "Hash table from `user' entry id to a marker at the start of its drawing.")
(defvar-local ordo-chat--drawn nil
  "Hash table from entry id to what is drawn of it, a plist.
`:namespace' and `:block' name its fragment and `:text' is the
message text the fragment holds.")
(defvar-local ordo-chat--turn 0
  "The namespace of the fragments drawn now: one per `user' entry.
As agent-shell's request count.")
(defvar-local ordo-chat--last-type nil
  "The ACP update type the last drawn entry stands for, or nil.
As agent-shell's `:last-entry-type'.")
(defvar-local ordo-chat--chunk-count 0 "As agent-shell's `:chunked-group-count'.")
(defvar-local ordo-chat--group-count 0 "As agent-shell's `:activity-group-count'.")
(defvar-local ordo-chat--tool-calls nil
  "Alist from tool call id to the tool call, as agent-shell's `:tool-calls'.")
(defvar-local ordo-chat--thoughts nil
  "Alist from activity group id to its number of thoughts.")
(defvar-local ordo-chat--expanded-group nil
  "The activity group left expanded, (NAMESPACE . GROUP-ID), or nil.")
(defvar-local ordo-chat--stream-pending nil
  "Streamed text not drawn yet: (NAMESPACE BLOCK-ID BODY CREATE-NEW).")
(defvar-local ordo-chat--stream-timer nil "Timer that draws `ordo-chat--stream-pending'.")
(defvar-local ordo-chat--render-cost nil
  "The last markdown render of a streamed body: (KEY END-TIME SECONDS).
KEY is (NAMESPACE . BLOCK-ID).  See `ordo-chat--render-throttled-p'.")
(defvar-local ordo-chat--stale-bodies nil
  "Keys, (NAMESPACE . BLOCK-ID), of bodies holding streamed text not rendered yet.")
(defvar-local ordo-chat--stale-timer nil
  "Timer that renders `ordo-chat--stale-bodies' if the stream goes quiet.")
(defvar-local ordo-chat--settled nil
  "Marker: bodies above it have had `ordo-chat--render-deferred-markup'.")
(defvar-local ordo-chat--bootstrapped nil
  "Non-nil once the session left `starting': entries are drawn as they come.")
(defvar-local ordo-chat--ready nil "Non-nil once the bootstrap block says Ready.")
(defvar-local ordo-chat--startup-drawn 0
  "How many of the session's `startup' steps are drawn.")
(defvar-local ordo-chat--starting-drawn nil
  "Non-nil once the \"Starting agent\" block is drawn.")

(defvar ordo-chat-mode-map)

(defvar ordo-chat-before-send-hook nil
  "Hook run in the chat buffer before its prompt text is sent or steered.")

(defcustom ordo-chat-session-restore-verbosity 'minimal
  "How much of a resumed session's conversation the chat shows.
As `agent-shell-session-restore-verbosity', with the same values:

  `minimal'    none, when the agent can resume a session without
               replaying it; else as `first-last', with a warning.
  `last'       the last prompt turn, after a truncated-history note
               when earlier turns exist.
  `first-last' the first and last prompt turns, with a note between
               them when more than two turns exist.
  `full'       every turn.

ordo always loads the whole conversation, so the session keeps it;
this only chooses what is drawn."
  :type '(choice (const :tag "Title only (minimal)" minimal)
                 (const :tag "Last response (last)" last)
                 (const :tag "First prompt + last response (first-last)" first-last)
                 (const :tag "Full replay" full))
  :group 'ordo)

(defvar ordo-chat--render-throttle-factor 10
  "A streamed body waits this many times its last render before the next.
A render that re-lays out a whole table, or re-frames a body with no
blank line in it, costs the body so far.  Spacing renders by their own
cost keeps them to a fixed share of the time a stream takes, however
long the body grows.")

(defvar ordo-chat--stream-render-interval 0.05
  "Seconds to gather streamed chunks before drawing them, or nil.
As `agent-shell--stream-render-interval'.  Nil draws every chunk at once.")

(defconst ordo-chat--thought-process-icon "✶"
  "The icon of a thought, as `agent-shell-thought-process-icon'.")

(defconst ordo-chat--permission-icon "⚠"
  "The icon of a permission card, as `agent-shell-permission-icon'.")

(defconst ordo-chat--activity-group-label "Activity"
  "Placeholder heading of an activity group before it has members.")

(defconst ordo-chat--activity-run-types
  '("tool_call" "tool_call_update" "session/request_permission"
    "agent_thought_chunk")
  "Entry types that keep the current activity run open.")

(defconst ordo-chat--tool-output-max-line-length 32768
  "Longest tool output line drawn whole.")

(defconst ordo-chat--tool-output-context-length 200
  "Characters kept at each end of a cut tool output line.")

;;;; Small helpers, as agent-shell's

(defun ordo-chat--image-directory ()
  "Return the image cache directory, creating it.
Images an agent sends are written here, and `ordo-markdown' keeps the
remote images it fetches here."
  (let ((dir (expand-file-name "images/" ordo-session-directory)))
    (make-directory dir t)
    dir))

(defun ordo-chat--plist-p (value)
  "Return non-nil when VALUE is one JSON object, a plist."
  (and (consp value) (keywordp (car value))))

(defun ordo-chat--items (value)
  "Return VALUE, a JSON array or one object, as a list of objects."
  (cond ((null value) nil)
        ((ordo-chat--plist-p value) (list value))
        ((sequencep value) (append value nil))))

(defun ordo-chat--command-string (command)
  "Return COMMAND, a string or an argv vector, as a display string."
  (cond ((stringp command) command)
        ((vectorp command) (combine-and-quote-strings (append command nil)))))

(defun ordo-chat--raw-input-command (raw-input)
  "Return the command in RAW-INPUT as a display string, or nil."
  (ordo-chat--command-string (or (plist-get raw-input :command)
                                (plist-get raw-input :command_line))))

(defun ordo-chat--raw-input-file-path (raw-input)
  "Return the first non-empty file path in RAW-INPUT, or nil."
  (seq-find (lambda (path) (and (stringp path) (not (string-empty-p path))))
            (mapcar (lambda (key) (plist-get raw-input key))
                    '(:filepath :fileName :path :file_path))))

(defun ordo-chat--shorten-paths (text)
  "Return TEXT with paths inside the session's project made relative."
  (when text
    (let ((cwd (string-remove-suffix "/" (ordo-session-project ordo-chat--session))))
      (replace-regexp-in-string (concat (regexp-quote cwd) "/") "" text))))

(defun ordo-chat--status-kind-label (status &optional kind)
  "Return the label of STATUS and KIND."
  (ordo--icon-and-kind-status-kind-label status kind))

(defun ordo-chat--align (rows separator joiner)
  "Return ROWS, lists of cells, aligned in columns.
Cells are joined by SEPARATOR and rows by JOINER, as
`agent-shell--align-alist'."
  (let ((widths (seq-reduce (lambda (acc row)
                              (seq-mapn #'max acc (mapcar (lambda (c) (length (or c ""))) row)))
                            rows
                            (make-list (length (car rows)) 0))))
    (mapconcat (lambda (row)
                 (string-trim-right
                  (string-join (seq-mapn (lambda (cell width)
                                           (format (format "%%-%ds" width) (or cell "")))
                                         row widths)
                               separator)))
               rows joiner)))

(cl-defun ordo-chat--make-button (&key text help action keymap kind properties (boxed t))
  "Return TEXT acting as a button: RET or a mouse click calls ACTION.
HELP is its help echo, KIND its `button' property and PROPERTIES more
text properties.  KEYMAP is the parent of its keys.  BOXED draws it as
a button; nil leaves TEXT verbatim, as for a link whose text is also
prompt content.  As `agent-shell--make-button'."
  (let ((map (make-sparse-keymap)))
    (define-key map [mouse-1] action)
    (define-key map (kbd "RET") action)
    (define-key map [remap self-insert-command] 'ignore)
    (when keymap
      (set-keymap-parent map keymap))
    (apply #'ordo--add-text-properties
           (apply #'ordo--add-text-properties
                  (cond ((not boxed) text)
                        ((display-graphic-p) (format " %s " text))
                        (t (format "[ %s ]" text)))
                  (append (when boxed (list 'font-lock-face '(:box t) 'face '(:box t)))
                          (list 'help-echo help 'pointer 'hand 'keymap map
                                'button kind 'rear-nonsticky t)))
           properties)))

;;;; Content as markdown

(defun ordo-chat--data-to-cache-file (data extension)
  "Write base64 DATA to the image cache as md5.EXTENSION; return its path.
Nil when DATA is not a string or EXTENSION not plain alphanumeric."
  (when-let* (((stringp data))
              ((stringp extension))
              ((string-match-p "\\`[a-z0-9]+\\'" extension))
              (file (expand-file-name (format "%s.%s" (md5 data) extension)
                                      (ordo-chat--image-directory))))
    (unless (file-exists-p file)
      (let ((coding-system-for-write 'binary))
        (write-region (base64-decode-string data) nil file nil 'silent)))
    file))

(defun ordo-chat--content-extension (mime-type)
  "Return a plain file extension for MIME-TYPE, or nil."
  (when-let* (((stringp mime-type))
              (extension (downcase (car (last (split-string mime-type "/")))))
              ((string-match-p "\\`[a-z0-9]+\\'" extension)))
    extension))

(defun ordo-chat--image-data-to-file (data mime-type)
  "Write base64 image DATA of MIME-TYPE to the image cache; return its path."
  (when-let* (((stringp mime-type))
              (extension (pcase mime-type
                           ("image/svg+xml" "svg")
                           (_ (string-remove-prefix "image/" mime-type))))
              ((seq-contains-p image-file-name-extensions extension)))
    (ordo-chat--data-to-cache-file data extension)))

(defun ordo-chat--content-to-markdown (block)
  "Return markdown for the ACP content BLOCK, a plist.
As `agent-shell--content-block-to-markdown'."
  (pcase (plist-get block :type)
    ("text" (or (plist-get block :text) ""))
    ("image"
     (if-let* ((source (or (plist-get block :uri)
                           (ordo-chat--image-data-to-file (plist-get block :data)
                                                         (plist-get block :mimeType)))))
         (format "\n\n![%s](%s)\n\n" (or (plist-get block :name) "image") source)
       ""))
    ("resource_link"
     (if-let* ((uri (plist-get block :uri)))
         (format "\n\n[%s](%s)\n\n" (or (plist-get block :name) uri) uri)
       (or (plist-get block :name) "")))
    ("audio"
     (if-let* ((extension (or (ordo-chat--content-extension (plist-get block :mimeType)) "bin"))
               (file (ordo-chat--data-to-cache-file (plist-get block :data) extension)))
         (format "\n\n[audio (%s)](%s)\n\n" extension file)
       ""))
    ("resource"
     (let ((resource (plist-get block :resource)))
       (if-let* ((text (plist-get resource :text)))
           (concat "\n\n" (mapconcat (lambda (line) (concat "> " line))
                                     (split-string text "\n") "\n")
                   "\n\n")
         (if-let* ((file (ordo-chat--data-to-cache-file
                          (plist-get resource :blob)
                          (or (ordo-chat--content-extension (plist-get resource :mimeType))
                              "bin"))))
             (format "\n\n[%s](%s)\n\n"
                     (if-let* ((uri (plist-get resource :uri)))
                         (file-name-nondirectory uri)
                       "resource")
                     file)
           (format "[unsupported content: %s]" (or (plist-get block :type) "resource"))))))
    (type (format "[unsupported content: %s]" (or type "unknown")))))

(defun ordo-chat--entry-markdown (entry)
  "Return the markdown of chunked ENTRY: its blocks, else its text."
  (if-let* ((content (plist-get entry :content)))
      (mapconcat #'ordo-chat--content-to-markdown content "")
    (or (plist-get entry :text) "")))

;;;; Fragments

(defun ordo-chat--live-prompt-p ()
  "Return non-nil when the last prompt is live: only input follows it.
As `agent-shell--live-input-prompt-p': output after it would make it a
stale prompt, and the next one has to be printed."
  (when-let* ((prompt comint-last-prompt)
              (start (marker-position (car prompt)))
              (end (marker-position (cdr prompt)))
              ((< start end))
              ((<= end (point-max))))
    (not (text-property-any end (point-max) 'field 'output))))

(defun ordo-chat--prompt-start ()
  "Return the live prompt's start marker, or nil.
Nil too when the buffer is already narrowed above it."
  (when-let* ((prompt comint-last-prompt)
              ((< (marker-position (car prompt)) (point-max)))
              ((ordo-chat--live-prompt-p)))
    (car prompt)))

(defmacro ordo-chat--above-prompt (&rest body)
  "Run BODY narrowed to the text above the live prompt.
As `agent-shell--with-buffer-narrowed-to': what BODY appends lands above
the prompt, and the prompt and any input typed after it move down.
Point keeps its place in the text."
  (declare (indent 0) (debug t))
  (let ((start (gensym "start")) (type (gensym "type")) (here (gensym "here")))
    `(let* ((,start (ordo-chat--prompt-start))
            (,type (and ,start (marker-insertion-type ,start)))
            (,here (and ,start (copy-marker (point)))))
       (when ,start (set-marker-insertion-type ,start t))
       (unwind-protect
           (save-restriction
             (when ,start (narrow-to-region (point-min) (marker-position ,start)))
             ,@body)
         (when ,start (set-marker-insertion-type ,start ,type))
         (when ,here
           (goto-char ,here)
           (set-marker ,here nil))))))

(cl-defun ordo-chat--render-markdown (&key (render-images t) (external-renderers t) complete)
  "Render markdown in the narrowed buffer, as `agent-shell--render-markdown'.
RENDER-IMAGES and COMPLETE are passed to `ordo-markdown-replace-markup';
EXTERNAL-RENDERERS enables the registered render functions."
  (let ((ordo-markdown-render-functions (when external-renderers
                                         ordo-markdown-render-functions)))
    (ordo-markdown-replace-markup :render-images render-images
                                 :highlight-blocks t
                                 :complete complete
                                 :image-cache-directory (ordo-chat--image-directory))))

(defun ordo-chat--tag-untagged-output (start end)
  "Mark the text from START to END as `field' `output', where it is not."
  (when-let* ((untagged (text-property-not-all start end 'field 'output)))
    (add-text-properties untagged end '(field output))))

(cl-defun ordo-chat--update-fragment (&key namespace-id block-id label-left label-right
                                          body append create-new navigation expanded
                                          group-id group-label (group-expanded t)
                                          (markdown t) throttle)
  "Draw or update fragment BLOCK-ID above the prompt.
As `agent-shell--update-fragment', in the persistent prompt's buffer.
NAMESPACE-ID defaults to `ordo-chat--turn'.  MARKDOWN nil leaves the
body as it is, for ordo's own blocks whose text carries their keys.
THROTTLE, for streamed text, skips a body render that comes too soon
after a costly one; see `ordo-chat--render-throttled-p'."
  (ordo-chat--flush-stream)
  (ordo-chat--render-stale-bodies (cons (or namespace-id ordo-chat--turn) block-id))
  (when label-right
    (setq label-right (string-trim label-right)))
  ;; A multiline single-backtick span becomes a fence the renderer knows.
  (when (and label-right
             (not (string-match-p (rx "```") label-right))
             (string-match-p (rx "`" (* (not (any "\n`"))) "\n") label-right))
    (setq label-right
          (replace-regexp-in-string
           (rx "`" (group (* (not (any "\n`"))) "\n"
                          (*? (seq (* (not (any "\n"))) "\n"))
                          (* (not (any "\n`"))))
               "`")
           "Snippet\n\n```\n\\1\n```\n"
           label-right)))
  (let ((buffer-undo-list t))
    (ordo-chat--above-prompt
      (ordo-shell-with-auto-scroll-edit
       (when-let* ((range (ordo-ui-update-fragment
                           (ordo-ui-make-fragment-model
                            :namespace-id (or namespace-id ordo-chat--turn)
                            :block-id block-id
                            :label-left label-left
                            :label-right label-right
                            :body body
                            :group-id group-id
                            :group-label group-label
                            :group-expanded group-expanded)
                           :navigation navigation
                           :append append
                           :create-new create-new
                           :expanded expanded
                           :no-undo t)))
         (save-restriction
           (let ((inhibit-read-only t)
                 (key (cons (or namespace-id ordo-chat--turn) block-id)))
             ;; A block changed above the settled mark is due the turn
             ;; end's pass again.
             (when-let* ((settled ordo-chat--settled)
                         (start (map-nested-elt range '(:block :start)))
                         ((< start settled)))
               (set-marker settled start))
             (ordo-chat--tag-untagged-output
              (or (map-nested-elt range '(:padding :start))
                  (map-nested-elt range '(:block :start)))
              (or (map-nested-elt range '(:padding :end))
                  (map-nested-elt range '(:block :end))))
             (when (map-elt range :group-header)
               (ordo-chat--tag-untagged-output
                (map-nested-elt range '(:group-header :start))
                (map-nested-elt range '(:group-header :end))))
             (when-let* ((markdown)
                         (body-start (map-nested-elt range '(:body :start)))
                         (body-end (map-nested-elt range '(:body :end))))
               (narrow-to-region body-start body-end)
               ;; A folded body is rendered when it is unfolded.
               (unless (ordo-ui--body-invisible-p (point-min) (point-max))
                 (if (and throttle (ordo-chat--render-throttled-p key))
                     (progn
                       (cl-pushnew key ordo-chat--stale-bodies :test #'equal)
                       (ordo-chat--arm-stale-timer))
                   (let ((start (float-time)))
                     (ordo-chat--render-markdown)
                     (setq ordo-chat--stale-bodies
                           (delete key ordo-chat--stale-bodies))
                     (ordo-chat--cancel-stale-timer)
                     (when throttle
                       (let ((end (float-time)))
                         (setq ordo-chat--render-cost
                               (list key end (- end start))))))))
               (widen))
             (when-let* ((start (map-nested-elt range '(:label-right :start)))
                         (end (map-nested-elt range '(:label-right :end))))
               (narrow-to-region start end)
               (ordo-chat--render-markdown :render-images nil
                                          :external-renderers nil
                                          :complete t)
               (widen))))))))
  (ordo-chat--reset-undo-history))

(defun ordo-chat--delete-fragment (namespace-id block-id)
  "Delete fragment BLOCK-ID of NAMESPACE-ID."
  (let ((buffer-undo-list t))
    (ordo-ui-delete-fragment :namespace-id namespace-id :block-id block-id :no-undo t))
  (ordo-chat--reset-undo-history))

;;;; Streaming

(defun ordo-chat--render-throttled-p (key)
  "Return non-nil when streamed body KEY was rendered too recently.
That is within `ordo-chat--render-throttle-factor' times what its last
render took.  The text is inserted either way; a skipped render is
caught up by the next one, by `ordo-chat--render-stale-bodies' when
another block is drawn, or at the turn's end."
  (pcase ordo-chat--render-cost
    (`(,(pred (equal key)) ,end ,seconds)
     ;; A render under 10ms is never held back: at the stream's 50ms
     ;; batches it is a fifth of the time at most, and ordinary prose
     ;; keeps rendering on every batch.
     (and (>= seconds 0.01)
          (< (- (float-time) end) (* ordo-chat--render-throttle-factor seconds))))))

(defun ordo-chat--cancel-stale-timer ()
  "Cancel the stale-body timer once no body is stale."
  (when (and ordo-chat--stale-timer (not ordo-chat--stale-bodies))
    (cancel-timer ordo-chat--stale-timer)
    (setq ordo-chat--stale-timer nil)))

(defun ordo-chat--arm-stale-timer ()
  "Render the stale bodies when the throttle window ends, unless drawn sooner.
A stream that pauses mid-turn would otherwise leave its raw tail on
screen until the next event.  One batch interval is added, so a stream
still running renders through its own flush and cancels this."
  (unless ordo-chat--stale-timer
    (pcase-let ((`(,_ ,end ,seconds) ordo-chat--render-cost)
                (buffer (current-buffer)))
      (setq ordo-chat--stale-timer
            (run-at-time
             (max 0 (+ (- (+ end (* ordo-chat--render-throttle-factor seconds))
                          (float-time))
                       (or ordo-chat--stream-render-interval 0)))
             nil
             (lambda ()
               (when (buffer-live-p buffer)
                 (with-current-buffer buffer
                   (setq ordo-chat--stale-timer nil)
                   (condition-case err
                       (ordo-chat--render-stale-bodies)
                     (error (message "ordo-chat: %s"
                                     (error-message-string err))))))))))))

(defun ordo-chat--body-range (key)
  "Return the body range, (:start :end), of the fragment KEY, or nil.
KEY is (NAMESPACE . BLOCK-ID)."
  (save-excursion
    (goto-char (point-max))
    (when-let* ((qualified (format "%s-%s" (car key) (cdr key)))
                (match (text-property-search-backward
                        'ordo-ui-state nil
                        (lambda (_ state)
                          (equal (map-elt state :qualified-id) qualified))
                        t))
                (block (ordo-ui--block-range :position (prop-match-beginning match))))
      (ordo-ui--nearest-range-matching-property
       :property 'ordo-ui-section :value 'body
       :from (map-elt block :start) :to (map-elt block :end)))))

(defun ordo-chat--render-stale-bodies (&optional except)
  "Render the streamed bodies whose last render was skipped.
The body with key EXCEPT is left for the update about to draw it."
  (dolist (key ordo-chat--stale-bodies)
    (unless (equal key except)
      (setq ordo-chat--stale-bodies (delete key ordo-chat--stale-bodies))
      (when-let* ((body (ordo-chat--body-range key)))
        (let ((inhibit-read-only t)
              (buffer-undo-list t))
          (save-excursion
            (save-restriction
              (narrow-to-region (map-elt body :start) (map-elt body :end))
              ;; A folded body is rendered when it is unfolded.
              (unless (ordo-ui--body-invisible-p (point-min) (point-max))
                (ordo-chat--render-markdown))))))))
  (ordo-chat--cancel-stale-timer))

(defun ordo-chat--render-chunk (chunk)
  "Append CHUNK, (NAMESPACE BLOCK-ID BODY CREATE-NEW), to its fragment.
A chunk that fails to draw is forgotten as drawn, so the next change to
its message draws the whole text rather than only what follows the gap."
  (pcase-let ((`(,namespace ,block-id ,body ,create-new) chunk))
    (condition-case err
        (ordo-chat--update-fragment :namespace-id namespace :block-id block-id
                                   :body body :append t :create-new create-new
                                   :navigation 'never
                                   ;; Text drawn at once is rendered at once.
                                   :throttle (and ordo-chat--stream-render-interval t))
      (error
       (ordo-chat--forget-drawn-text namespace block-id)
       (signal (car err) (cdr err))))))

(defun ordo-chat--forget-drawn-text (namespace block-id)
  "Mark the message drawn as BLOCK-ID of NAMESPACE as not matching its text.
`ordo-chat--draw-text' then draws its whole body again."
  (maphash (lambda (id drawn)
             (when (and (equal (plist-get drawn :namespace) namespace)
                        (equal (plist-get drawn :block) block-id))
               (puthash id (plist-put drawn :stale t) ordo-chat--drawn)))
           ordo-chat--drawn))

(defun ordo-chat--flush-stream ()
  "Draw the streamed text not drawn yet."
  (when-let* ((pending ordo-chat--stream-pending))
    (setq ordo-chat--stream-pending nil)
    (when ordo-chat--stream-timer
      (cancel-timer ordo-chat--stream-timer)
      (setq ordo-chat--stream-timer nil))
    (ordo-chat--render-chunk pending)))

(defun ordo-chat--stream (namespace block-id body create-new)
  "Append BODY to streamed fragment BLOCK-ID of NAMESPACE, batched.
As `agent-shell--update-streamed-fragment': chunks for one fragment are
gathered for `ordo-chat--stream-render-interval' and drawn together."
  (let ((pending ordo-chat--stream-pending))
    (cond
     ((not ordo-chat--stream-render-interval)
      (ordo-chat--render-chunk (list namespace block-id body create-new)))
     ((and pending (not create-new)
             (equal (nth 0 pending) namespace)
             (equal (nth 1 pending) block-id))
      (setf (nth 2 pending) (concat (nth 2 pending) body)))
     (t
      (ordo-chat--flush-stream)
      (setq ordo-chat--stream-pending (list namespace block-id body create-new))
      (let ((buffer (current-buffer)))
        (setq ordo-chat--stream-timer
              (run-at-time ordo-chat--stream-render-interval nil
                           (lambda ()
                             (when (buffer-live-p buffer)
                               (with-current-buffer buffer
                                 (setq ordo-chat--stream-timer nil)
                                 (condition-case err
                                     (ordo-chat--flush-stream)
                                   (error (message "ordo-chat: %s"
                                                   (error-message-string err))))))))))))))

;;;; Activity groups

(defun ordo-chat--group-current-id ()
  "Return the current activity group id, starting a new run when due."
  (unless (member ordo-chat--last-type ordo-chat--activity-run-types)
    (cl-incf ordo-chat--group-count))
  (ordo-chat--group-latest-id))

(defun ordo-chat--group-latest-id ()
  "Return the id of the newest activity group."
  (format "activity-%s" ordo-chat--group-count))

(defun ordo-chat--save-tool-call (id fields)
  "Merge the non-nil FIELDS, an alist, into the tool call ID."
  (let ((old (alist-get id ordo-chat--tool-calls nil nil #'equal))
        (new (seq-filter #'cdr fields)))
    (setf (alist-get id ordo-chat--tool-calls nil nil #'equal)
          (if old
              (map-merge 'alist old new)
            ;; Its blocks are drawn in the turn that first saw it, and
            ;; an update that comes after a later prompt finds them there.
            (cons (cons :namespace ordo-chat--turn) new)))))

(defun ordo-chat--tool-namespace (id)
  "Return the namespace of tool call ID's blocks: the turn that first saw it."
  (or (map-elt (ordo-chat--tool-call id) :namespace) ordo-chat--turn))

(defun ordo-chat--tool-call (id)
  "Return the tool call ID."
  (alist-get id ordo-chat--tool-calls nil nil #'equal))

(defun ordo-chat--tool-group-id (id)
  "Return tool call ID's activity group, assigning it on first sight."
  (or (map-elt (ordo-chat--tool-call id) :group-id)
      (let ((group-id (ordo-chat--group-current-id)))
        (ordo-chat--save-tool-call id (list (cons :group-id group-id)))
        group-id)))

(defun ordo-chat--group-members (group-id)
  "Return (ID . TOOL-CALL) pairs of GROUP-ID, in call order."
  (reverse (seq-filter (lambda (pair) (equal (map-elt (cdr pair) :group-id) group-id))
                       ordo-chat--tool-calls)))

(defconst ordo-chat--kind-phrases
  '(("execute" . ((:past . "ran") (:present . "run")
                  (:singular . "command") (:plural . "commands")))
    ("read" . ((:past . "read") (:present . "read")
               (:singular . "file") (:plural . "files")))
    ("edit" . ((:past . "edited") (:present . "edit")
               (:singular . "file") (:plural . "files")))
    ("delete" . ((:past . "deleted") (:present . "delete")
                 (:singular . "file") (:plural . "files")))
    ("move" . ((:past . "moved") (:present . "move")
               (:singular . "file") (:plural . "files")))
    ("search" . ((:past . "ran") (:present . "run")
                 (:singular . "search") (:plural . "searches")))
    ("fetch" . ((:past . "fetched") (:present . "fetch")
                (:singular . "resource") (:plural . "resources"))))
  "Per-kind phrasing of activity group headers.")

(defconst ordo-chat--kind-phrase-default
  '((:past . "ran") (:present . "run")
    (:singular . "tool call") (:plural . "tool calls"))
  "Phrasing for kinds not in `ordo-chat--kind-phrases'.")

(defun ordo-chat--kind-phrase (kind count unfinished)
  "Return the phrase for COUNT calls of KIND, present tense when UNFINISHED."
  (let ((phrase (or (assoc-default kind ordo-chat--kind-phrases)
                    ordo-chat--kind-phrase-default)))
    (format "%s %s %s"
            (map-elt phrase (if unfinished :present :past))
            (if (= count 1) "a" (number-to-string count))
            (map-elt phrase (if (= count 1) :singular :plural)))))

(defun ordo-chat--tool-call-file-paths (tool-call)
  "Return the file paths TOOL-CALL reports, or nil."
  (let ((valid (lambda (path) (and (stringp path) (not (string-empty-p path))))))
    (or (seq-filter valid (mapcar (lambda (diff) (map-elt diff :file))
                                  (map-elt tool-call :diffs)))
        (seq-filter valid (mapcar (lambda (location) (plist-get location :path))
                                  (ordo-chat--items (map-elt tool-call :locations))))
        (when-let* ((path (ordo-chat--raw-input-file-path (map-elt tool-call :raw-input))))
          (list path)))))

(defun ordo-chat--group-descriptive-text (members thought)
  "Return the summary of MEMBERS, led by \"thought\" when THOUGHT.
As `agent-shell--activity-group-descriptive-text'."
  (let* ((member-kind (lambda (m) (or (map-elt (cdr m) :kind) "other")))
         (think-p (lambda (m) (equal (funcall member-kind m) "think")))
         (thought (or thought (seq-some think-p members)))
         (tools (seq-remove think-p members))
         (phrases
          (mapcar
           (lambda (kind)
             (let* ((of-kind (seq-filter (lambda (m) (equal (funcall member-kind m) kind)) tools))
                    (unfinished (seq-some (lambda (m) (member (map-elt (cdr m) :status)
                                                              '("pending" "in_progress")))
                                          of-kind))
                    (paths (when (member kind '("read" "edit" "delete"))
                             (mapcar (lambda (m) (ordo-chat--tool-call-file-paths (cdr m)))
                                     of-kind))))
               (ordo-chat--kind-phrase
                kind
                (if (and paths (not (memq nil paths)))
                    (length (seq-uniq (apply #'append paths)))
                  (length of-kind))
                unfinished)))
           (seq-uniq (mapcar member-kind tools))))
         (summary (string-join (if thought (cons "thought" phrases) phrases) ", ")))
    (if (string-empty-p summary)
        summary
      (concat (upcase (substring summary 0 1)) (substring summary 1)))))

(defun ordo-chat--group-label (group-id)
  "Return GROUP-ID's header label, or nil while it is empty.
As `agent-shell-activity-group-descriptive-label', the default."
  (let ((members (ordo-chat--group-members group-id))
        (thought (> (alist-get group-id ordo-chat--thoughts 0 nil #'equal) 0)))
    (cond
     ((and (= (length members) 1) (not thought)
           (member (map-elt (cdar members) :kind) '(nil "other")))
      (map-elt (ordo-chat--tool-call-label (caar members)) :title))
     ((or members thought)
      (propertize (ordo-chat--group-descriptive-text members thought)
                  'font-lock-face 'ordo-secondary)))))

(defun ordo-chat--refresh-group-header (group-id &optional namespace-id)
  "Relabel GROUP-ID's header from its members.
NAMESPACE-ID is its namespace."
  (when-let* ((label (ordo-chat--group-label group-id)))
    (ordo-chat--update-fragment :namespace-id namespace-id :block-id group-id
                               :label-left label)))

(defun ordo-chat--collapse-expanded-group ()
  "Fold the activity group left expanded, if any."
  (when-let* ((group ordo-chat--expanded-group))
    (let ((buffer-undo-list t))
      (ordo-chat--above-prompt
        (ordo-ui-set-group-collapsed-by-id :namespace-id (car group) :block-id (cdr group)
                                          :collapsed t :no-undo t)))
    (setq ordo-chat--expanded-group nil)))

(defun ordo-chat--sync-group-fold (group-id &optional namespace-id)
  "Leave GROUP-ID, when it is the newest, the only expanded activity group.
As agent-shell's `latest' default.  NAMESPACE-ID is its namespace."
  (when (and (equal group-id (ordo-chat--group-latest-id))
             (not (equal group-id (cdr ordo-chat--expanded-group))))
    (ordo-chat--collapse-expanded-group)
    (setq ordo-chat--expanded-group (cons (or namespace-id ordo-chat--turn) group-id))))

;;;; Tool calls

(defun ordo-chat--diff-items (tool-call)
  "Return the diff items, plists with :oldText :newText :path, of TOOL-CALL.
TOOL-CALL is an ACP tool call plist.  As `agent-shell--diff-items'."
  (let ((content (plist-get tool-call :content))
        (raw (plist-get tool-call :rawInput)))
    (cond
     ((and (ordo-chat--plist-p content) (equal (plist-get content :type) "diff"))
      (list content))
     ((and content (not (ordo-chat--plist-p content)) (sequencep content))
      (seq-filter (lambda (item) (equal (plist-get item :type) "diff")) content))
     ((and raw (plist-get raw :new_str))
      (list (list :oldText (or (plist-get raw :old_str) "")
                  :newText (plist-get raw :new_str)
                  :path (plist-get raw :path))))
     ;; ponytail: agent-shell also parses a unified diff in rawInput
     ;; (Copilot's `diff'); port `agent-shell--parse-unified-diff' when
     ;; an ordo backend sends one.
     ((and raw (plist-get raw :before))
      (list (list :oldText (or (plist-get raw :before) "")
                  :newText (plist-get raw :after)
                  :path (plist-get raw :path)))))))

(defun ordo-chat--diff-infos (tool-call)
  "Return TOOL-CALL's diffs as agent-shell's diff infos, alists.
Each has :old, :new, :file and, when known, :line."
  (let ((locations (ordo-chat--items (plist-get tool-call :locations))))
    (seq-keep
     (lambda (item)
       (when-let* ((new (plist-get item :newText))
                   ((stringp new))
                   (file (plist-get item :path)))
         (let ((old (plist-get item :oldText)))
           (append (list (cons :old (if (stringp old) old ""))
                         (cons :new new)
                         (cons :file file))
                   (when-let* ((line (or (plist-get item :line)
                                         (plist-get (seq-find (lambda (l) (equal (plist-get l :path) file))
                                                              locations)
                                                    :line))))
                     (list (cons :line line)))))))
     (ordo-chat--diff-items tool-call))))

(defmacro ordo-chat--with-diff (diff args &rest body)
  "Run BODY in a work buffer holding `diff-command' ARGS on DIFF's texts."
  (declare (indent 2))
  `(let ((old-file (make-temp-file "ordo-old"))
         (new-file (make-temp-file "ordo-new")))
     (unwind-protect
         (progn
           (with-temp-file old-file (insert (or (map-elt ,diff :old) "")))
           (with-temp-file new-file (insert (or (map-elt ,diff :new) "")))
           (ordo-with-work-buffer
             (apply #'call-process diff-command nil t nil (append ,args (list old-file new-file)))
             (goto-char (point-min))
             ,@body))
       (delete-file old-file)
       (delete-file new-file))))

(defun ordo-chat--format-diff (diff)
  "Return DIFF as `diff -U3' text with faces, as agent-shell's."
  (ordo-chat--with-diff diff '("-U3")
    (when (looking-at "^---")
      (delete-region (point) (progn (forward-line 1) (point))))
    (when (looking-at "^\\+\\+\\+")
      (delete-region (point) (progn (forward-line 1) (point))))
    (goto-char (point-min))
    (while (not (eobp))
      (let ((face (cond ((looking-at "^-") 'diff-removed)
                        ((looking-at "^\\+") 'diff-added)
                        ((looking-at "^@@") 'diff-hunk-header))))
        (when face
          (add-text-properties (point) (line-end-position) (list 'font-lock-face face))))
      (forward-line 1))
    ;; Already rendered, so the markdown renderer leaves its lines alone.
    (add-text-properties (point-min) (point-max)
                         '(ordo-markdown-frozen t rear-nonsticky (ordo-markdown-frozen)))
    (buffer-string)))

(defun ordo-chat--diff-box (label)
  "Return LABEL framed in a box, as `agent-shell--diff-box'."
  (let* ((text (concat " " label " "))
         (line (make-string (length text) ?─)))
    (concat "╭" line "╮\n" "│" text "│\n" "╰" line "╯")))

(defun ordo-chat--format-diffs (diffs)
  "Return DIFFS as text, each under a box naming its file, or nil."
  (when-let* ((sections
               (seq-keep (lambda (diff)
                           (when-let* ((text (ordo-chat--format-diff diff)))
                             (concat (ordo-chat--diff-box
                                      (if-let* ((file (map-elt diff :file)))
                                          (ordo-chat--shorten-paths file)
                                        "changes"))
                                     "\n\n" text)))
                         diffs)))
    (string-join sections "\n\n")))

(defun ordo-chat--diffs-line-stats (diffs)
  "Return \"+N -M\" with faces for DIFFS, or nil when nothing changed."
  (when diffs
    (let ((added 0) (removed 0))
      (dolist (diff diffs)
        (ordo-chat--with-diff diff '("-U0")
          (while (not (eobp))
            (cond ((looking-at "^\\+\\+\\+"))
                  ((looking-at "^---"))
                  ((looking-at "^\\+") (cl-incf added))
                  ((looking-at "^-") (cl-incf removed)))
            (forward-line 1))))
      (when (or (> added 0) (> removed 0))
        (string-join
         (delq nil (list (when (> added 0)
                           (propertize (format "+%d" added) 'font-lock-face 'diff-added))
                         (when (> removed 0)
                           (propertize (format "-%d" removed) 'font-lock-face 'diff-removed))))
         " ")))))

(defun ordo-chat--truncate-tool-output (output)
  "Return OUTPUT with lines over the cap cut, keeping each end."
  (if (<= (length output) ordo-chat--tool-output-max-line-length)
      output
    (mapconcat (lambda (line)
                 (if (<= (length line) ordo-chat--tool-output-max-line-length)
                     line
                   (format "%s ... [%d characters omitted] ... %s"
                           (substring line 0 ordo-chat--tool-output-context-length)
                           (- (length line) (* 2 ordo-chat--tool-output-context-length))
                           (substring line (- ordo-chat--tool-output-context-length)))))
               (split-string output "\n")
               "\n")))

(defun ordo-chat--tool-output-markdown (tool)
  "Return the output of TOOL, an ACP tool call plist, as markdown."
  (let ((content (mapconcat #'ordo-chat--content-to-markdown
                            (seq-keep (lambda (item) (plist-get item :content))
                                      (ordo-chat--items (plist-get tool :content)))
                            "\n\n"))
        (raw-output (plist-get (plist-get tool :rawOutput) :formatted_output)))
    (cond ((not (string-empty-p content)) content)
          ((stringp raw-output) raw-output)
          (t ""))))

(defun ordo-chat--format-tool-input (raw-input)
  "Return RAW-INPUT fenced: one string value bare, else as JSON."
  (if-let* (((= (length raw-input) 2))
            (value (cadr raw-input))
            ((and (stringp value) (not (string-empty-p value)))))
      (format "```\n%s\n```" value)
    (format "```json\n%s\n```"
            (ordo-with-work-buffer
              (insert (json-encode raw-input))
              (json-pretty-print-buffer)
              (buffer-string)))))

(defun ordo-chat--questionnaire-p (raw-input)
  "Return non-nil when RAW-INPUT is an ask-the-user questionnaire."
  (when-let* ((questions (plist-get raw-input :questions)))
    (not (seq-empty-p questions))))

(defun ordo-chat--first-line (text)
  "Return TEXT's first line, with an ellipsis when more follow."
  (when-let* ((text (string-trim-right (or text "")))
              ((not (string-empty-p text))))
    (concat (car (split-string text "\n"))
            (when (string-search "\n" text) "…"))))

(defun ordo-chat--fit-to-window-line (text reserved)
  "Return TEXT cut to fit one line of this buffer's window less RESERVED."
  (when-let* ((text)
              (available (- (window-body-width
                             (or (get-buffer-window (current-buffer) t)
                                 (frame-first-window)))
                            reserved)))
    (if (> (string-width text) available)
        (truncate-string-to-width text (max available 1) nil nil "…")
      text)))

(defun ordo-chat--propertize-title (title kind)
  "Return TITLE faced `default'; when KIND is read, its line range is dimmed."
  (let ((title (propertize title 'font-lock-face 'default)))
    (when (and (equal kind "read")
               (string-match "([0-9]+ *- *[0-9]+)\\s-*\\'" title))
      (put-text-property (match-beginning 0) (match-end 0)
                         'font-lock-face 'ordo-section-annotation title))
    title))

(defun ordo-chat--tool-call-label (id)
  "Return the labels of tool call ID: an alist of :status and :title.
As `agent-shell-make-tool-call-label'."
  (when-let* ((tool-call (ordo-chat--tool-call id)))
    (let* ((kind (map-elt tool-call :kind))
           (status (ordo-chat--status-kind-label
                    (map-elt tool-call :status)
                    (if (ordo-chat--questionnaire-p (map-elt tool-call :raw-input))
                        "question"
                      kind)))
           (title (when-let* ((text (ordo-chat--shorten-paths (map-elt tool-call :title)))
                              ((not (equal kind "execute"))))
                    (if (and kind
                             (string-match-p (concat "\\`" (regexp-quote kind) " ")
                                             (downcase text)))
                        (string-trim-left (substring text (length kind)))
                      text)))
           (description (or (ordo-chat--shorten-paths (map-elt tool-call :description))
                            (when (equal kind "execute")
                              (ordo-chat--fit-to-window-line
                               (ordo-chat--first-line (map-elt tool-call :title))
                               (+ (string-width (or status "")) 5)))))
           (stats (ordo-chat--diffs-line-stats (map-elt tool-call :diffs)))
           (unquote (lambda (s) (string-remove-prefix "`" (string-remove-suffix "`" (string-trim s)))))
           (label (cond ((and title description
                              (not (equal (funcall unquote title) (funcall unquote description))))
                         (concat (ordo-chat--propertize-title title kind) " "
                                 (propertize description 'font-lock-face 'ordo-section-annotation)))
                        (title (ordo-chat--propertize-title title kind))
                        (description (propertize description 'font-lock-face 'default)))))
      (list (cons :status status)
            (cons :title (if (and label stats) (concat label " " stats) (or label stats)))))))

(defun ordo-chat--tool-fields (tool)
  "Return the tool call fields of TOOL, an ACP tool call plist, as an alist."
  (let ((raw (plist-get tool :rawInput))
        (title (plist-get tool :title)))
    (append
     (list (cons :title (if (and (equal title "Skill") (plist-get raw :command))
                            (format "Skill: %s" (ordo-chat--command-string (plist-get raw :command)))
                          title))
           (cons :status (plist-get tool :status))
           (cons :kind (plist-get tool :kind))
           (cons :command (ordo-chat--raw-input-command raw))
           (cons :description (ordo-chat--command-string (plist-get raw :description)))
           (cons :content (plist-get tool :content))
           (cons :locations (plist-get tool :locations))
           (cons :raw-input raw))
     (when-let* ((diffs (ordo-chat--diff-infos tool)))
       (list (cons :diffs diffs))))))

(defun ordo-chat--format-plan (entries)
  "Return plan ENTRIES as aligned status and step lines."
  (if (stringp entries)
      entries
    (ordo-chat--align
     (mapcar (lambda (entry)
               (list (ordo-chat--status-kind-label (plist-get entry :status))
                     (or (plist-get entry :content) (plist-get entry :step))))
             (append entries nil))
     " " "\n")))

(defun ordo-chat--draw-tool-call (entry)
  "Draw tool ENTRY's first sight, as agent-shell's `tool_call'."
  (let* ((id (plist-get entry :toolCallId))
         (_ (ordo-chat--save-tool-call id (ordo-chat--tool-fields entry)))
         (labels (ordo-chat--tool-call-label id))
         (group-id (ordo-chat--tool-group-id id))
         (namespace (ordo-chat--tool-namespace id)))
    (ordo-chat--update-fragment :namespace-id namespace
                               :block-id id
                               :label-left (map-elt labels :status)
                               :label-right (map-elt labels :title)
                               :group-id group-id
                               :group-label ordo-chat--activity-group-label
                               :group-expanded t)
    (ordo-chat--refresh-group-header group-id namespace)
    (ordo-chat--sync-group-fold group-id namespace)
    (when-let* ((plan (plist-get (plist-get entry :rawInput) :plan)))
      (ordo-chat--update-fragment :namespace-id namespace
                                 :block-id (concat id "-plan")
                                 :label-left (propertize "Proposed plan" 'font-lock-face
                                                         'ordo-section-heading)
                                 :body (ordo-chat--format-plan plan)
                                 :expanded t))
    (setq ordo-chat--last-type "tool_call")))

(defun ordo-chat--draw-tool-update (entry)
  "Draw tool ENTRY's latest state, as agent-shell's `tool_call_update'."
  (let* ((id (plist-get entry :toolCallId))
         (newly-grouped (not (map-elt (ordo-chat--tool-call id) :group-id))))
    (ordo-chat--save-tool-call id (ordo-chat--tool-fields entry))
    (when (map-elt (ordo-chat--tool-call id) :permission)
      (ordo-chat--draw-permission-card id))
    (when (member (plist-get entry :status) '("completed" "failed"))
      (ordo-chat--delete-fragment (ordo-chat--tool-namespace id)
                                 (format "permission-%s" id)))
    (let* ((tool-call (ordo-chat--tool-call id))
           (namespace (ordo-chat--tool-namespace id))
           (output (concat "\n\n" (ordo-chat--tool-output-markdown entry) "\n\n"))
           (diff-text (ordo-chat--format-diffs (map-elt tool-call :diffs)))
           (body-text (ordo-chat--truncate-tool-output
                       (if diff-text (concat output "\n\n" diff-text) output)))
           (labels (ordo-chat--tool-call-label id))
           (group-id (ordo-chat--tool-group-id id))
           (command (map-elt tool-call :command))
           (kind (map-elt tool-call :kind))
           (input (map-elt tool-call :raw-input))
           (input-block (when (and (member kind '(nil "other")) input (not command)
                                   (not (ordo-chat--questionnaire-p input)))
                          (ordo-chat--format-tool-input input))))
      (ordo-chat--update-fragment
       :namespace-id namespace
       :block-id id
       :label-left (map-elt labels :status)
       :label-right (map-elt labels :title)
       :group-id group-id
       :group-label ordo-chat--activity-group-label
       :group-expanded t
       :body (cond (command (concat "```console\n" command "\n```\n\n"
                                    (string-trim body-text)))
                   (input-block (concat input-block "\n\n" (string-trim body-text)))
                   (t (string-trim body-text))))
      (ordo-chat--refresh-group-header group-id namespace)
      (ordo-chat--sync-group-fold group-id namespace))
    (when newly-grouped
      (setq ordo-chat--last-type "tool_call_update"))))

;;;; Permission requests

(defun ordo-chat--permission-actions (options)
  "Return the actions of permission OPTIONS, in agent-shell's order.
Each is an alist of :label, :option, :char, :kind and :command."
  (let* ((order '("allow_once" "reject_once" "allow_always" "reject_always"))
         (reject (or (ignore-errors
                       (key-description (where-is-internal 'ordo-chat-cancel ordo-chat-mode-map t)))
                     "n"))
         (chars `(("allow_always" . "!") ("allow_once" . "y") ("reject_once" . ,reject)))
         (commands '(("allow_once" . ordo-chat-allow) ("allow_always" . ordo-chat-always)
                     ("reject_once" . ordo-chat-deny) ("reject_always" . ordo-chat-deny)))
         seen actions)
    (dolist (option (append options nil))
      (let* ((kind (plist-get option :kind))
             (char (unless (member kind seen) (cdr (assoc kind chars))))
             (name (plist-get option :name)))
        (when (assoc kind chars)
          (push (list (cons :label (if char (format "%s (%s)" name char) name))
                      (cons :option name)
                      (cons :char char)
                      (cons :kind kind)
                      (cons :command (cdr (assoc kind commands))))
                actions))
        (push kind seen)))
    (seq-sort-by (lambda (a) (or (seq-position order (map-elt a :kind)) (length order)))
                 #'< (nreverse actions))))

(defun ordo-chat--append-title-detail (text detail)
  "Return TEXT with \" (DETAIL)\" appended, or DETAIL when TEXT is nil.
TEXT ending in a fence is returned as it is."
  (cond ((null text) detail)
        ((string-match-p "```[[:space:]]*\\'" text) text)
        (t (format "%s (%s)" text detail))))

(defun ordo-chat--permission-title (tool-call)
  "Return the permission card's title for TOOL-CALL.
As `agent-shell--permission-title'."
  (let* ((title (map-elt tool-call :title))
         (raw-input (map-elt tool-call :raw-input))
         (command (ordo-chat--raw-input-command raw-input))
         (filepath (ordo-chat--raw-input-file-path raw-input))
         (url (seq-find #'stringp (list (plist-get raw-input :url))))
         (content-texts
          (delq nil (mapcar (lambda (item)
                              (when-let* ((text (plist-get (plist-get item :content) :text))
                                          ((stringp text))
                                          ((not (string-empty-p text))))
                                text))
                            (ordo-chat--items (map-elt tool-call :content)))))
         (paths (delq nil (mapcar (lambda (loc)
                                    (when-let* ((path (plist-get loc :path))
                                                ((stringp path))
                                                ((not (string-empty-p path))))
                                      path))
                                  (ordo-chat--items (map-elt tool-call :locations)))))
         (text (if (and (stringp title) (stringp command) (not (string-empty-p command))
                        (string-match-p (regexp-quote command) title))
                   title
                 (or command title))))
    (when-let* ((filename (and filepath (file-name-nondirectory filepath)))
                ((not (string-empty-p filename)))
                ((or (not text) (not (string-match-p (regexp-quote filename) text)))))
      (setq text (ordo-chat--append-title-detail text filename)))
    (when-let* ((url)
                ((not (string-empty-p url)))
                ((or (not text) (not (string-match-p (regexp-quote url) text)))))
      (setq text (ordo-chat--append-title-detail text url)))
    (when (and text (equal text command) (equal (map-elt tool-call :kind) "execute"))
      (setq text (concat "```console\n" text "\n```")))
    (when-let* (((member (map-elt tool-call :kind) '(nil "other")))
                ((null command))
                ((null filepath))
                ((= (length raw-input) 2))
                (value (cadr raw-input))
                ((stringp value))
                ((not (string-empty-p value)))
                ((or (not text) (not (string-match-p (regexp-quote value) text))))
                ((not (seq-find (lambda (c) (string-match-p (regexp-quote value) c))
                                content-texts))))
      (let ((fenced (ordo-chat--format-tool-input raw-input)))
        (setq text (if text (concat text "\n\n" fenced) fenced))))
    (dolist (content-text content-texts)
      (unless (and text (string-match-p (regexp-quote content-text) text))
        (setq text (if text (concat text "\n\n" content-text) content-text))))
    (dolist (path paths)
      (when-let* ((basename (file-name-nondirectory path))
                  ((or (not text) (not (string-match-p (regexp-quote path) text))))
                  ((or (not text) (equal basename path) (string-empty-p basename)
                       (not (string-match-p (regexp-quote basename) text)))))
        (setq text (ordo-chat--append-title-detail text path))))
    text))

(defun ordo-chat--permission-button (action keymap)
  "Return the button of permission ACTION, its keys under KEYMAP."
  (let* ((char (map-elt action :char))
         (option (map-elt action :option))
         (button (ordo-chat--make-button :text (map-elt action :label)
                                        :help (map-elt action :label)
                                        :kind 'permission
                                        :keymap keymap
                                        :action (map-elt action :command)))
         (trailing (if (display-graphic-p) 2 3))
         (from (- (length button) (+ trailing 1)))
         (to (- (length button) trailing)))
    ;; The button's own character is where point lands, as agent-shell's.
    (put-text-property from to 'ordo-chat-permission-button t button)
    (put-text-property from to 'cursor-sensor-functions
                       (list (lambda (_window _old action)
                               (when (eq action 'entered)
                                 (if char
                                     (message "Press RET or %s to %s" char option)
                                   (message "Press RET to %s" option)))))
                       button)
    button))

(defun ordo-chat--permission-text (tool-call)
  "Return the permission card for TOOL-CALL, as agent-shell draws it."
  (let* ((actions (map-elt tool-call :permission-actions))
         (diffs (map-elt tool-call :diffs))
         (keymap (let ((map (make-sparse-keymap)))
                   (dolist (action actions)
                     (when-let* ((char (map-elt action :char)))
                       (define-key map (kbd char) (map-elt action :command))))
                   (when diffs
                     (define-key map "v" #'ordo-chat-diff-view))
                   (define-key map (kbd "C-c C-c") #'ordo-chat-deny)
                   map))
         (title (ordo-chat--permission-title tool-call))
         (view (when diffs
                 (ordo-chat--permission-button
                  '((:label . "View (v)") (:option . "view diff") (:char . "v")
                    (:command . ordo-chat-diff-view))
                  keymap))))
    ;; With the permission menu on, its menu replaces the buttons.
    (format "╭─

    %s %s %s%s%s


╰─"
            (propertize ordo-chat--permission-icon 'font-lock-face 'ordo-warning)
            (propertize "Tool Permission" 'font-lock-face 'ordo-permission-title)
            (propertize ordo-chat--permission-icon 'font-lock-face 'ordo-warning)
            (if title
                (propertize (format "\n\n\n    %s" title) 'font-lock-face 'ordo-input)
              "")
            (if ordo-chat-permission-mode
                ""
              (concat "\n\n\n    "
                      (if view (concat view " ") "")
                      (mapconcat (lambda (action) (ordo-chat--permission-button action keymap))
                                 actions " "))))))

(defun ordo-chat--draw-permission-card (id)
  "Draw or redraw the permission card of tool call ID."
  (let ((call (ordo-chat--tool-call id)))
    (ordo-chat--update-fragment
     :namespace-id (ordo-chat--tool-namespace id)
     :block-id (format "permission-%s" id)
     :body (ordo-chat--permission-text call)
     :expanded t
     :navigation 'never)))

(defun ordo-chat--draw-permission (entry)
  "Draw permission ENTRY: its card while it is unanswered.
As agent-shell's `session/request_permission'.  The answered card is
deleted, as agent-shell deletes it."
  (let* ((tool (plist-get entry :toolCall))
         (id (or (plist-get tool :toolCallId) (format "entry-%s" (plist-get entry :id)))))
    (if (plist-get entry :answer)
        (progn
          (when-let* ((call (ordo-chat--tool-call id)))
            (setf (alist-get :permission call) nil)
            ;; As agent-shell: a diff opened for the request goes with it.
            (ordo-diff-kill-buffer (map-elt call :diff-buffer)))
          (ordo-chat--delete-fragment (ordo-chat--tool-namespace id)
                                     (format "permission-%s" id))
          ;; As agent-shell after an answer: to the next buttons, or the end.
          (when (ordo-chat--jump-to-permission-p)
            (or (ordo-chat-jump-to-latest-permission-button-row)
                (goto-char (point-max)))))
      (ordo-chat--save-tool-call
       id (append (list (cons :title (or (plist-get tool :title) (plist-get entry :title)))
                        (cons :status (plist-get tool :status))
                        (cons :kind (plist-get tool :kind))
                        (cons :permission (plist-get entry :id))
                        (cons :permission-actions
                              (ordo-chat--permission-actions (plist-get entry :options))))
                  (when-let* ((raw (plist-get tool :rawInput))) (list (cons :raw-input raw)))
                  (when-let* ((content (plist-get tool :content))) (list (cons :content content)))
                  (when-let* ((locations (plist-get tool :locations)))
                    (list (cons :locations locations)))
                  (when-let* ((diffs (ordo-chat--diff-infos tool))) (list (cons :diffs diffs)))))
      (when-let* ((plan (plist-get (plist-get tool :rawInput) :plan)))
        (ordo-chat--update-fragment :namespace-id (ordo-chat--tool-namespace id)
                                   :block-id (concat id "-plan")
                                   :label-left (propertize "Proposed plan" 'font-lock-face
                                                           'ordo-section-heading)
                                   :body (ordo-chat--format-plan plan)
                                   :expanded t))
      (ordo-chat--draw-permission-card id)
      (when (ordo-chat--jump-to-permission-p)
        (ordo-chat-jump-to-latest-permission-button-row))
      (setq ordo-chat--last-type "session/request_permission"))))

(defun ordo-chat--jump-to-permission-p ()
  "Return non-nil when point should go to the permission buttons.
Ruling R10: as agent-shell, but only where the selected window shows
this buffer, and not while `ordo-chat-permission-mode' owns the answer."
  (and (not ordo-chat-permission-mode)
       (eq (window-buffer (selected-window)) (current-buffer))))

;;;; Elicitations

(defun ordo-chat--elicitation-value (value)
  "Return VALUE, an elicitation answer field, as display text.
A JSON boolean reads as yes or no, not as the symbol, and an array of
picks joins with commas."
  (cond ((or (eq value t) (eq value :json-true)) "yes")
        ((eq value :json-false) "no")
        ((vectorp value)
         (string-join (mapcar #'ordo-chat--elicitation-value (append value nil)) ", "))
        (t (format "%s" value))))

(defun ordo-chat--elicitation-answer-text (entry)
  "Return ENTRY's answer as one line, or nil while it is unanswered.
Each question shows its pick and its typed `_custom' answer, either of
which may be the only one given."
  (let ((answer (plist-get entry :answer))
        (content (plist-get entry :content))
        (questions (ordo-chat-elicit--questions (plist-get entry :schema))))
    (pcase answer
      ((or 'cancelled 'cancel) "Question cancelled.")
      ((or 'decline "decline") "Question declined.")
      ((or 'accept "accept")
       (let ((parts
              (cl-loop for question in questions
                       for name = (plist-get question :name)
                       for value = (plist-get content (intern (concat ":" name)))
                       for custom = (plist-get content (intern (concat ":" name "_custom")))
                       for shown = (delq nil
                                         (list (when value (ordo-chat--elicitation-value value))
                                               (when custom (format "%s" custom))))
                       when shown
                       collect (format "%s: %s"
                                       (or (plist-get question :title) name)
                                       (string-join shown ", ")))))
         (if parts (concat "Answer: " (string-join parts "; ")) "Answered.")))
      (_ nil))))

(defun ordo-chat--elicitation-text (entry)
  "Return the card for elicitation ENTRY: message, options and answer."
  (let* ((message (plist-get entry :message))
         (questions (ordo-chat-elicit--questions (plist-get entry :schema)))
         (body (string-join
                (delq nil (append (list message)
                                  (mapcar #'ordo-chat-elicit--render-question questions)
                                  (list (ordo-chat--elicitation-answer-text entry))))
                "\n\n")))
    (ordo-chat--card "Question" body "")))

(defun ordo-chat--draw-elicitation (entry)
  "Draw elicitation ENTRY as its card, redrawn once answered."
  (ordo-chat--update-fragment
   :block-id (format "elicit-%s" (plist-get entry :id))
   :body (ordo-chat--elicitation-text entry)
   :expanded t
   :navigation 'never))

;;;; ordo's own blocks

(defun ordo-chat--card (title text keys)
  "Return a card in the permission card's style.
TITLE goes between the icons, TEXT below it and KEYS, a string, last."
  (format "╭─

    %s %s %s


    %s


    %s


╰─"
          (propertize ordo-chat--permission-icon 'font-lock-face 'ordo-warning)
          (propertize title 'font-lock-face 'ordo-permission-title)
          (propertize ordo-chat--permission-icon 'font-lock-face 'ordo-warning)
          (propertize text 'font-lock-face 'ordo-input)
          keys))

(defvar ordo-chat--conflict-map
  (define-keymap
    "k" #'ordo-chat-conflict-keep
    "t" #'ordo-chat-conflict-take
    "d" #'ordo-chat-conflict-diff)
  "Keys of a pending conflict entry, attached to its text.")

(defun ordo-chat--draw-conflict (entry)
  "Draw conflict ENTRY: a card with ordo's keys while it is open."
  (let* ((id (plist-get entry :id))
         (path (or (plist-get entry :path) ""))
         (answer (plist-get entry :answer))
         (body (if answer
                   (propertize (format "✓ %s (%s)" path answer)
                               'font-lock-face 'ordo-section-annotation)
                 (propertize
                  (ordo-chat--card
                   "File Conflict"
                   (if (plist-get entry :after-the-fact)
                       (format "The agent wrote %s, which has your unsaved edits." path)
                     (format "The agent wants to write %s, which has unsaved edits or changed on disk."
                             path))
                   (mapconcat (lambda (key)
                                (ordo-chat--make-button :text (car key) :help (car key)
                                                       :kind 'conflict
                                                       :keymap ordo-chat--conflict-map
                                                       :action (cdr key)))
                              '(("Keep mine (k)" . ordo-chat-conflict-keep)
                                ("Take theirs (t)" . ordo-chat-conflict-take)
                                ("Diff (d)" . ordo-chat-conflict-diff))
                              " "))
                  'keymap ordo-chat--conflict-map))))
    (ordo-chat--update-fragment :block-id (format "conflict-%s" id)
                               :body (propertize body 'ordo-entry-id id)
                               :expanded t :navigation 'never :markdown nil)))

;;;; Logging in

(defun ordo-chat--login-available-p (session)
  "Return non-nil when SESSION's agent offers a terminal login."
  (and session
       (ignore-errors
         (ordo-backend-login-command (ordo-session-backend session) session))))

(defun ordo-chat--restart-session (session old-buffer)
  "End SESSION and resume it so a fresh agent reads the new login.
OLD-BUFFER, the chat buffer drawn before, is killed first: the resume
replays the conversation, and a replay onto drawn entries would
collide.  Returns the new chat buffer."
  (let ((ordo-session--internal-kill t))
    (when (buffer-live-p old-buffer) (kill-buffer old-buffer)))
  (when (ordo-session-running-p session)
    (ordo-session-end session))
  (condition-case err
      (ordo-backend-resume (ordo-session-backend session) session)
    (error (ordo-session-add-entry session
                                   (list :type 'notice :text (error-message-string err)))
           (ordo-session-set-status session 'failed)))
  (ordo-chat-open session))

(defun ordo-chat-login (&optional pick)
  "Log the session's agent in by running its own terminal login.
ACP's claude-agent-acp offers no login request: its login methods are
terminal commands, advertised when the client asks for terminal auth
\(which ordo does).  The command runs in a comint buffer, so the
browser opens and the pasted code is typed there.  When it exits 0, the
session's agent is restarted so it reads the new credential, and the
chat buffer is reopened.

With prefix argument PICK, ask which of the agent's login methods to run."
  (interactive "P")
  (let* ((session ordo-chat--session)
         (chat (current-buffer))
         (backend (and session (ordo-session-backend session)))
         (methods (and session (ordo-backend-auth-methods backend session)))
         (terminal (cl-remove-if-not (lambda (m) (equal (plist-get m :type) "terminal"))
                                     methods))
         (choices (mapcar (lambda (m)
                            (cons (or (plist-get m :name) (plist-get m :id))
                                  (plist-get m :id)))
                          terminal))
         (method-id (when (and pick (> (length choices) 1))
                      (cdr (assoc (completing-read "Login method: " choices nil t)
                                  choices))))
         (command (and session (ordo-backend-login-command backend session method-id))))
    (unless command
      (user-error "%s offers no terminal login; set it up in a terminal"
                  (if backend (ordo-backend-name backend) "This session")))
    (let* ((name (format "ordo-login-%s" (ordo-backend-name backend)))
           (buffer (get-buffer-create (format "*%s*" name)))
           (proc nil))
      ;; `make-comint-in-buffer' returns the buffer, not the process.
      (apply #'make-comint-in-buffer name buffer (car command) nil (cdr command))
      (setq proc (get-buffer-process buffer))
      (with-current-buffer buffer
        (goto-char (point-max))
        (insert (propertize (format "Signing in to %s...\n" (ordo-backend-name backend))
                            'font-lock-face 'ordo-section-heading)))
      (set-process-sentinel
       proc
       (lambda (proc event)
         (when (memq (process-status proc) '(exit signal))
           (let* ((ok (and (eq (process-status proc) 'exit)
                           (eql (process-exit-status proc) 0)))
                  (buf (process-buffer proc))
                  (was-open (buffer-live-p chat)))
             (when (buffer-live-p buf)
               (with-current-buffer buf
                 (goto-char (point-max))
                 (insert (propertize
                          (if ok "\nLogged in. Restarting the agent...\n"
                            (format "\nLogin failed (%s). Fix it here, then \
retry in the chat with C-c C-l.\n"
                                    (string-trim event)))
                          'font-lock-face (if ok 'success 'error)))))
             (when ok
               (let ((new (ordo-chat--restart-session session chat)))
                 (when (and was-open (buffer-live-p new))
                   (pop-to-buffer new))))))))
      (pop-to-buffer buffer))))

;;;; Notices and errors

(defun ordo-chat--error-text (code message raw &optional login)
  "Return agent-shell's error box for CODE and MESSAGE.
Its Details button shows RAW, the error as received.  When LOGIN, a
Log in button runs `ordo-chat-login'."
  (format "╭─

  %s Error (%s) %s

  %s

  %s

╰─"
          (propertize "⚠" 'font-lock-face 'ordo-error)
          (or code "?")
          (propertize "⚠" 'font-lock-face 'ordo-error)
          (or message "¯\\_ (ツ)_/¯")
          (concat
           (ordo-chat--make-button
            :text "Details" :help "Details" :kind 'error
            :action (lambda ()
                      (interactive)
                      (let ((buffer (get-buffer-create "*acp error*")))
                        (with-current-buffer buffer
                          (let ((inhibit-read-only t))
                            (erase-buffer)
                            (pp raw (current-buffer)))
                          (read-only-mode 1))
                        (display-buffer buffer))))
           (when login
             (concat
              " "
              (ordo-chat--make-button
               :text "Log in" :kind 'login
               :help "Log the agent in, in a terminal buffer (ordo-chat-login)"
               :action #'ordo-chat-login))))))

(defun ordo-chat--draw-notice (entry)
  "Draw notice ENTRY: agent-shell's error box for an error, else its text."
  (if-let* ((err (plist-get entry :error)))
      (progn
        (ordo-chat--collapse-expanded-group)
        (ordo-chat--update-fragment
         :block-id (format "failed-%s-id:?-code:%s" ordo-chat--turn
                           (or (plist-get err :code) "?"))
         :body (ordo-chat--error-text
                (plist-get err :code) (plist-get err :message) err
                (and (eql (plist-get err :code) -32000)
                     (ordo-chat--login-available-p ordo-chat--session)))
         :create-new t))
    (ordo-chat--update-fragment
     :block-id (format "notice-%s" (plist-get entry :id))
     :body (propertize (or (plist-get entry :text) "")
                       'font-lock-face 'ordo-section-annotation))))

;;;; Messages and thoughts

(defun ordo-chat--draw-text (drawn markdown wrap)
  "Draw MARKDOWN, a message's text so far, in DRAWN's fragment.
DRAWN is the message's plist in `ordo-chat--drawn'.  Text that extends
what is drawn is streamed; text that changed otherwise, or whose last
chunk failed to draw (`:stale'), replaces the body.  WRAP returns the
text to draw from markdown.  Return DRAWN updated."
  (let ((old (or (plist-get drawn :text) ""))
        (namespace (plist-get drawn :namespace))
        (block (plist-get drawn :block)))
    (cond ((and (equal markdown old) (not (plist-get drawn :stale))))
          ((and (string-prefix-p old markdown) (not (plist-get drawn :stale)))
           (ordo-chat--stream namespace block (funcall wrap (substring markdown (length old)))
                             (plist-get drawn :fresh)))
          (t (ordo-chat--update-fragment :namespace-id namespace :block-id block
                                        :body (funcall wrap markdown) :navigation 'never)))
    (plist-put (plist-put (plist-put drawn :text markdown) :fresh nil) :stale nil)))

(defun ordo-chat--draw-chunks (entry fresh)
  "Draw agent ENTRY's text not drawn yet; FRESH when ENTRY is new here."
  (let ((drawn (gethash (plist-get entry :id) ordo-chat--drawn)))
    ;; Moving on to an answer ends the activity run.
    (ordo-chat--collapse-expanded-group)
    (when fresh
      (cl-incf ordo-chat--chunk-count)
      (setq drawn (list :namespace ordo-chat--turn
                        :block (format "%s-agent_message_chunk"
                                       (or (plist-get entry :messageId) ordo-chat--chunk-count))
                        :fresh t)))
    (puthash (plist-get entry :id)
             (ordo-chat--draw-text drawn (ordo-chat--entry-markdown entry) #'identity)
             ordo-chat--drawn)
    (setq ordo-chat--last-type "agent_message_chunk")))

(defun ordo-chat--thought-body (text)
  "Return thought TEXT with the thought body face on both properties."
  (ordo--add-text-properties text 'face 'ordo-thought-body 'font-lock-face 'ordo-thought-body))

(defun ordo-chat--draw-thought (entry fresh)
  "Draw thought ENTRY's text not drawn yet; FRESH when ENTRY is new here.
Only the first draw makes the block with its labels and group; the rest
stream, as agent-shell draws a thought's later chunks."
  (let ((markdown (ordo-chat--entry-markdown entry))
        (drawn (gethash (plist-get entry :id) ordo-chat--drawn)))
    (if (not fresh)
        (setq drawn (ordo-chat--draw-text drawn markdown #'ordo-chat--thought-body))
      (let ((group-id (ordo-chat--group-current-id))
            (icon (if (char-displayable-p (string-to-char ordo-chat--thought-process-icon))
                      ordo-chat--thought-process-icon
                    "◇")))
        (cl-incf ordo-chat--chunk-count)
        (setq drawn (list :namespace ordo-chat--turn
                          :block (format "%s-agent_thought_chunk" ordo-chat--chunk-count)
                          :text markdown))
        (ordo-chat--update-fragment
         :block-id (plist-get drawn :block)
         :label-left (concat icon " " (propertize "Thinking" 'font-lock-face 'ordo-section-heading))
         :body (ordo-chat--thought-body markdown)
         :group-id group-id
         :group-label ordo-chat--activity-group-label
         :group-expanded t)
        (setf (alist-get group-id ordo-chat--thoughts 0 nil #'equal)
              (1+ (alist-get group-id ordo-chat--thoughts 0 nil #'equal)))
        (ordo-chat--refresh-group-header group-id)
        (ordo-chat--sync-group-fold group-id)))
    (puthash (plist-get entry :id) drawn ordo-chat--drawn)
    (setq ordo-chat--last-type "agent_thought_chunk")))

;;;; User entries

(defun ordo-chat--insert-user (entry)
  "Insert user ENTRY as comint echoes a submitted input.
That is the prompt, the input, a newline, ordo-shell's hidden
end-of-prompt marker and another newline, as ordo-shell leaves them."
  (insert (propertize (ordo-shell-prompt ordo-shell--config)
                      'font-lock-face '(comint-highlight-prompt comint-highlight-prompt)
                      'field 'output)
          (propertize (or (plist-get entry :text) "")
                      'font-lock-face 'comint-highlight-input)
          "\n"
          (propertize "<ordo-shell-end-of-prompt>"
                      'ordo-shell--marker t
                      'invisible (not ordo-shell--show-invisible-markers)
                      'field 'output)
          (propertize "\n" 'field 'output)))

(defun ordo-chat--draw-user (entry)
  "Draw user ENTRY above the prompt, or redraw it in place.
Text typed at the prompt is left alone, and point keeps its place."
  (let* ((id (plist-get entry :id))
         (start (gethash id ordo-chat--starts))
         (prompt (car comint-last-prompt))
         (type (marker-insertion-type prompt))
         (inhibit-read-only t))
    (unless start
      ;; A new prompt starts a new turn, as agent-shell's request count.
      (ordo-chat--flush-stream)
      (cl-incf ordo-chat--turn)
      (setq ordo-chat--last-type nil))
    (save-restriction
      (widen)
      (let* ((from (if start (marker-position start) (marker-position prompt)))
             (to (if start
                     (next-single-property-change from 'ordo-entry-id nil
                                                  (marker-position prompt))
                   from))
             (offset (and (<= from (point)) (< (point) to) (- (point) from)))
             (here (copy-marker (point) (>= (point) to)))
             (buffer-undo-list t))
        (set-marker-insertion-type prompt t)
        (unwind-protect
            (progn
              (delete-region from to)
              (goto-char from)
              (ordo-chat--insert-user entry)
              (add-text-properties from (point) `(ordo-entry-id ,id read-only t
                                                  front-sticky (read-only)
                                                  rear-nonsticky t))
              (if start
                  (set-marker start from)
                (puthash id (copy-marker from t) ordo-chat--starts)))
          (set-marker-insertion-type prompt type)
          (goto-char (if offset (min (+ from offset) (point)) here))
          (set-marker here nil))))
    (ordo-chat--reset-undo-history)))

;;;; Replayed prompts

(defun ordo-chat--update-text (namespace block-id text create-new)
  "Draw plain TEXT as BLOCK-ID of NAMESPACE above the prompt.
As `agent-shell--update-text'; CREATE-NEW makes a new block."
  (ordo-chat--flush-stream)
  (let ((buffer-undo-list t))
    (ordo-chat--above-prompt
      (ordo-shell-with-auto-scroll-edit
       (ordo-ui-update-text :namespace-id namespace :block-id block-id :text text
                           :create-new create-new :no-undo t))))
  (ordo-chat--reset-undo-history))

(defun ordo-chat--draw-replayed-user (entry fresh)
  "Draw user ENTRY, which `session/load' replayed, as agent-shell draws one.
That is the prompt and the text, without comint's echo; the hidden
end-of-prompt marker comes with what follows, from
`ordo-chat--close-replayed-prompt'.  FRESH when ENTRY is new here."
  (let ((drawn (gethash (plist-get entry :id) ordo-chat--drawn)))
    (when fresh
      (ordo-chat--flush-stream)
      (cl-incf ordo-chat--turn)
      (cl-incf ordo-chat--chunk-count)
      (setq drawn (list :namespace ordo-chat--turn
                        :block (format "%s-user_message_chunk" ordo-chat--chunk-count))))
    (ordo-chat--update-text (plist-get drawn :namespace) (plist-get drawn :block)
                           (concat (propertize (ordo-shell-prompt ordo-shell--config)
                                               'font-lock-face '(ordo-prompt comint-highlight-prompt)
                                               'field 'output)
                                   (propertize (or (plist-get entry :text) "")
                                               'font-lock-face 'ordo-input))
                           fresh)
    (puthash (plist-get entry :id) drawn ordo-chat--drawn)
    (setq ordo-chat--last-type "user_message_chunk")))

(defun ordo-chat--close-replayed-prompt (&optional last)
  "Put the end-of-prompt marker after a replayed prompt just drawn.
As agent-shell, which adds it with the next update.  LAST, when the
replay ends on the prompt, adds the blank line agent-shell adds then."
  (when (equal ordo-chat--last-type "user_message_chunk")
    (let ((buffer-undo-list t)
          (inhibit-read-only t))
      (ordo-chat--above-prompt
        (ordo-shell-insert-end-of-prompt-marker)
        (when last
          (goto-char (point-max))
          (insert (propertize "\n\n" 'field 'output 'read-only t
                              'front-sticky '(read-only)
                              'rear-nonsticky '(field read-only))))))
    (setq ordo-chat--last-type nil)
    (ordo-chat--reset-undo-history)))

;;;; Drawing an entry

(defun ordo-chat--reset-undo-history ()
  "Reset `buffer-undo-list' to undo the prompt's input only.
As `agent-shell--reset-undo-history': undo entries hold positions that
text drawn above the prompt makes stale, and everything but the input is
output, so the history becomes one insertion of the whole input, or
nothing when the input is empty.  No-op where undo is disabled."
  (unless (eq buffer-undo-list t)
    (setq buffer-undo-list
          (when-let* (((ordo-chat--live-prompt-p))
                      (input-start (ordo-chat--input-start))
                      ((< input-start (point-max))))
            (list (cons input-start (point-max)))))))

(defun ordo-chat--draw (entry fresh)
  "Draw ENTRY, by type; FRESH when it is not drawn here yet.
A fresh tool entry that already has an outcome is drawn as its call
and then its update, as a replay of both would draw it."
  (pcase (plist-get entry :type)
    ('user (if (plist-get entry :replayed)
               (ordo-chat--draw-replayed-user entry fresh)
             (ordo-chat--draw-user entry)))
    ('agent (ordo-chat--draw-chunks entry fresh))
    ('thought (ordo-chat--draw-thought entry fresh))
    ('tool
     (if (not fresh)
         (ordo-chat--draw-tool-update entry)
       (ordo-chat--draw-tool-call entry)
       (when (and (eq fresh 'whole)
                  (or (member (plist-get entry :status) '("completed" "failed"))
                      (plist-get entry :content)))
         (ordo-chat--draw-tool-update entry))))
    ('plan
     (ordo-chat--update-fragment
      :block-id "plan"
      :label-left (propertize "Plan" 'font-lock-face 'ordo-section-heading)
      :body (ordo-chat--format-plan (plist-get entry :entries))
      :expanded t)
     (setq ordo-chat--last-type "plan"))
    ('permission (ordo-chat--draw-permission entry))
    ('elicitation (ordo-chat--draw-elicitation entry))
    ('notice (ordo-chat--draw-notice entry))
    ('conflict (ordo-chat--draw-conflict entry))))

(defun ordo-chat--render (entry &optional whole)
  "Draw ENTRY, or the change to it, above the prompt.
WHOLE draws an entry not seen here yet with all it holds, as for one
that was added before this buffer saw it.  Nothing is drawn while the
session starts: `ordo-chat--bootstrap-done' draws those entries after
the bootstrap block, as agent-shell draws a replay after its load."
  (when (and ordo-chat--bootstrapped
             ;; A replayed entry the restore verbosity leaves out.
             (not (plist-get (gethash (plist-get entry :id) ordo-chat--drawn) :skipped)))
    (let* ((id (plist-get entry :id))
           (fresh (unless (or (gethash id ordo-chat--drawn) (gethash id ordo-chat--starts))
                    (if whole 'whole t))))
      (when fresh
        (puthash id (list :fresh t) ordo-chat--drawn))
      (unless (eq (plist-get entry :type) 'user)
        (ordo-chat--close-replayed-prompt))
      (ordo-chat--draw entry (and fresh (if (memq (plist-get entry :type) '(agent thought))
                                           t
                                         fresh))))))

(defun ordo-chat--render-deferred-markup ()
  "Render the markup streaming held back, the turn being over.
As `agent-shell--render-deferred-markup'."
  (save-excursion
    ;; Bodies above the settled mark had this pass at an earlier turn's end.
    (goto-char (or (and ordo-chat--settled (marker-position ordo-chat--settled))
                   (point-min)))
    (let ((inhibit-read-only t)
          (buffer-undo-list t)
          (regexp (ordo-markdown--link-markup-regexp :as-image? t))
          (match nil))
      (while (setq match (text-property-search-forward 'ordo-ui-section 'body #'eq))
        (save-restriction
          (narrow-to-region (prop-match-beginning match) (prop-match-end match))
          (when (or (save-excursion
                      (goto-char (point-min))
                      (re-search-forward regexp nil t))
                    (save-excursion
                      (goto-char (point-max))
                      (beginning-of-line)
                      (and (looking-at ordo-markdown--list-item-last-line-regexp)
                           (not (get-text-property (point) 'ordo-markdown-list-rendered))
                           (not (ordo-markdown--rendered-list-marker-p
                                 (match-beginning 2) (match-end 2)))))
                    (save-excursion
                      (goto-char (point-max))
                      (beginning-of-line)
                      (or (and (looking-at-p ordo-markdown--blockquote-last-line-regexp)
                               (not (get-text-property (point) 'ordo-markdown-frozen)))
                          (looking-at-p ordo-markdown--header-last-line-regexp)))
                    (save-excursion
                      (goto-char (point-max))
                      (beginning-of-line)
                      (or (looking-at-p ordo-markdown--table-line-regexp)
                          (and (get-text-property (point) 'ordo-markdown-table-source)
                               (not (get-text-property (1- (point-max))
                                                       'ordo-markdown-table-source))))))
            (ordo-chat--render-markdown :complete t))))))
  (unless ordo-chat--settled
    (setq ordo-chat--settled (make-marker)))
  (set-marker ordo-chat--settled (or (ordo-chat--prompt-start) (point-max)))
  (ordo-chat--reset-undo-history))

(defun ordo-chat--turn-over ()
  "Tidy up once nothing runs: as agent-shell at the end of a turn.
Streamed text is drawn, a replay ending on a prompt is closed, finished
tool calls are forgotten, the expanded activity group folds and
held-back markup renders."
  (ordo-chat--flush-stream)
  (ordo-chat--render-stale-bodies)
  (ordo-chat--close-replayed-prompt t)
  (setq ordo-chat--tool-calls
        (let ((unfinished (seq-filter (lambda (pair) (member (map-elt (cdr pair) :status)
                                                             '("pending" "in_progress")))
                                      ordo-chat--tool-calls)))
          (seq-filter (lambda (pair)
                        (or (memq pair unfinished)
                            (when-let* ((group (map-elt (cdr pair) :group-id)))
                              (seq-find (lambda (o) (equal (map-elt (cdr o) :group-id) group))
                                        unfinished))))
                      ordo-chat--tool-calls)))
  (ordo-chat--collapse-expanded-group)
  (ordo-chat--draw-stop-reason)
  (ordo-chat--render-deferred-markup))

(defun ordo-chat--stop-reason-description (stop-reason)
  "Return agent-shell's text for STOP-REASON."
  (pcase stop-reason
    ("end_turn" "Finished")
    ("max_tokens" "Max token limit reached")
    ("max_turn_requests" "Exceeded request limit")
    ("refusal" "Refused")
    ("cancelled" "Cancelled")
    (_ (format "Stop for unknown reason: %s" stop-reason))))

(defun ordo-chat--draw-stop-reason ()
  "Draw the line for a turn that did not end with `end_turn', as agent-shell.
A turn that failed has its error box instead, and one with no stop
reason (a session made ready, a replay) draws nothing.  Drawn again in
place, so a second status change after the turn adds nothing."
  (when-let* ((reason (ordo-session-stop-reason ordo-chat--session))
              ((not (member reason '("end_turn" "error")))))
    (ordo-chat--update-fragment :block-id (format "%s-stop-reason" ordo-chat--turn)
                               :body (ordo-chat--stop-reason-description reason))))

;;;; The bootstrap block

(defconst ordo-chat--bootstrap-steps
  '("Creating client..." "Subscribing..." "Initializing..." "Creating session...")
  "The steps agent-shell lists for a new session before Ready.
Shown at once for a backend that reports no steps of its own.")

(defun ordo-chat--bootstrap-label (status)
  "Return the \"Starting agent\" label with STATUS."
  (format "%s %s" (ordo-chat--status-kind-label status)
          (propertize "Starting agent" 'font-lock-face 'ordo-section-heading)))

(defun ordo-chat--bootstrap-fragment (&rest args)
  "Call `ordo-chat--update-fragment' with ARGS in the bootstrap namespace."
  (apply #'ordo-chat--update-fragment :namespace-id "bootstrapping" args))

(defun ordo-chat--boxed-message (text)
  "Return TEXT framed in a rounded box, as `agent-shell--make-boxed-message'."
  (let* ((lines (split-string text "\n"))
         (width (apply #'max 1 (mapcar #'string-width lines)))
         (rule (make-string (+ width 2) ?─)))
    (concat "╭" rule "╮\n"
            (mapconcat (lambda (line)
                         (concat "│ " line (make-string (- width (string-width line)) ?\s) " │"))
                       lines "\n")
            "\n╰" rule "╯")))

(defun ordo-chat--split-camel (name)
  "Return NAME, a camelCase key, as words: \"loadSession\" gives \"load Session\"."
  (let ((case-fold-search nil))
    (replace-regexp-in-string "\\([a-z]\\)\\([A-Z]\\)" "\\1 \\2" name)))

(defun ordo-chat--format-capabilities (capabilities)
  "Return the agent's CAPABILITIES, a plist, as agent-shell lists them.
As `agent-shell--format-agent-capabilities': a group lists what it
enables, and a top-level capability is named alone."
  (let ((rows nil))
    (cl-loop
     for (key value) on capabilities by #'cddr
     do (let ((group (downcase (replace-regexp-in-string
                                " Capabilities$" ""
                                (ordo-chat--split-camel (substring (symbol-name key) 1))))))
          (if (ordo-chat--plist-p value)
              (when-let* ((items (cl-loop for (k v) on value by #'cddr
                                          when (or (eq v t) (null v))
                                          collect (downcase (ordo-chat--split-camel
                                                             (substring (symbol-name k) 1))))))
                (push (list (propertize group 'font-lock-face 'ordo-list-name)
                            (propertize (if (= (length items) 1)
                                            (car items)
                                          (concat (string-join (butlast items) ", ")
                                                  " and " (car (last items))))
                                        'font-lock-face 'ordo-secondary))
                      rows))
            (push (list (propertize group 'font-lock-face 'ordo-list-name) nil) rows))))
    ;; ponytail: agent-shell also lists steering, from the initialize
    ;; reply's `_meta'; ordo keeps no such flag yet.
    (ordo-chat--align (nreverse rows) "  " "\n")))

(defun ordo-chat--setting-block (what)
  "Return the block id and label of setting a default WHAT."
  (if (equal what "model")
      '("set-model" "Setting model")
    '("set-session-mode" "Setting session mode")))

(defun ordo-chat--draw-startup-step (step)
  "Draw STEP, one of the session's `startup' steps, as agent-shell draws it."
  (pcase step
    (`(:step ,text)
     (ordo-chat--bootstrap-fragment :block-id "starting"
                                   :label-left (ordo-chat--bootstrap-label "in_progress")
                                   :body (if ordo-chat--starting-drawn (concat "\n\n" text) text)
                                   :append ordo-chat--starting-drawn
                                   :create-new (not ordo-chat--starting-drawn))
     (setq ordo-chat--starting-drawn t))
    (`(:capabilities ,capabilities)
     (ordo-chat--bootstrap-fragment :block-id "agent_capabilities"
                                   :label-left (propertize "Agent capabilities"
                                                           'font-lock-face 'ordo-section-heading)
                                   :body (ordo-chat--format-capabilities capabilities)))
    (`(:loading ,id)
     (ordo-chat--draw-startup-step (list :step (format "Loading session %s..." id)))
     (let ((effective (ordo-chat--effective-restore-verbosity)))
       (unless (eq effective ordo-chat-session-restore-verbosity)
         (ordo-chat--bootstrap-fragment
          :block-id "restore_fallback"
          :body (ordo-chat--boxed-message
                 (format "Warning: %s unsupported. Using %s loading"
                         ordo-chat-session-restore-verbosity effective))))))
    (`(:resumed ,id)
     (ordo-chat--bootstrap-fragment :block-id "resumed_session"
                                   :label-left (format "%s %s"
                                                       (ordo-chat--status-kind-label "completed")
                                                       (propertize "Resuming session"
                                                                   'font-lock-face
                                                                   'ordo-section-heading))
                                   :expanded t
                                   :body (or id "")))
    (`(:ready . ,_) (ordo-chat--draw-ready))
    (`(:setting ,what :value ,value)
     (pcase-let ((`(,id ,label) (ordo-chat--setting-block what)))
       (ordo-chat--bootstrap-fragment :block-id id
                                     :label-left (propertize label 'font-lock-face
                                                             'ordo-section-heading)
                                     :body (format "Requesting %s..." value))))
    (`(:set ,what)
     (ordo-chat--bootstrap-fragment :block-id (car (ordo-chat--setting-block what))
                                   :body "\n\nDone" :append t))
    (`(:unapplied ,what :value ,value :message ,message)
     (ordo-chat--bootstrap-fragment
      :block-id (concat (car (ordo-chat--setting-block what)) "-unapplied")
      :body (ordo-chat--boxed-message
             (format "Warning: Could not set %s to %s: %s" what value
                     (or message "agent gave no reason")))))))

(defun ordo-chat--draw-startup ()
  "Draw the session's `startup' steps not drawn yet."
  (let ((steps (ordo-session-startup ordo-chat--session)))
    ;; A new start, as a resume, begins the list again.
    (when (< (length steps) ordo-chat--startup-drawn)
      (setq ordo-chat--startup-drawn 0))
    (dolist (step (nthcdr ordo-chat--startup-drawn steps))
      (cl-incf ordo-chat--startup-drawn)
      (ordo-chat--draw-startup-step step))))

(defun ordo-chat--format-modes (modes)
  "Return MODES, alists of :id :name :description, as agent-shell lists them."
  (mapconcat (lambda (mode)
               (let ((name (when (map-elt mode :name)
                             (propertize (format "%s (id: %s)" (map-elt mode :name)
                                                 (map-elt mode :id))
                                         'font-lock-face 'ordo-list-name)))
                     (desc (when (map-elt mode :description)
                             (propertize (map-elt mode :description)
                                         'font-lock-face 'ordo-secondary))))
                 (if desc (concat name "\n" desc) name)))
             modes
             "\n\n"))

(defun ordo-chat--format-commands (commands)
  "Return COMMANDS, ACP command plists, as agent-shell lists them."
  (mapconcat (lambda (command)
               (concat (propertize (concat "/" (plist-get command :name))
                                   'font-lock-face 'ordo-list-name)
                       "\n"
                       (propertize (or (plist-get command :description) "")
                                   'font-lock-face 'ordo-secondary)))
             (append commands nil)
             "\n\n"))

(defun ordo-chat--draw-commands ()
  "Draw the session's slash commands, as agent-shell's bootstrap block."
  (let ((commands (ordo-session-commands ordo-chat--session)))
    (ordo-chat--update-fragment :namespace-id "bootstrapping"
                               :block-id "available_commands_update"
                               :label-left (propertize "Available /commands"
                                                       'font-lock-face 'ordo-section-heading)
                               :body (and (not (seq-empty-p commands))
                                          (ordo-chat--format-commands commands)))))

(defun ordo-chat--config-options ()
  "Return the session's config options as agent-shell keeps them.
Alists of :id :name :description :category :type :current-value and
:options, each value an alist of :value :name :description and, from a
group, :group.  As `agent-shell--normalize-config-options'."
  (mapcar
   (lambda (option)
     `((:id . ,(plist-get option :id))
       (:name . ,(plist-get option :name))
       (:description . ,(plist-get option :description))
       (:category . ,(plist-get option :category))
       (:type . ,(plist-get option :type))
       (:current-value . ,(plist-get option :currentValue))
       (:options . ,(seq-mapcat
                     (lambda (entry)
                       (if (plist-get entry :group)
                           (mapcar (lambda (value)
                                     `((:value . ,(plist-get value :value))
                                       (:name . ,(plist-get value :name))
                                       (:description . ,(plist-get value :description))
                                       (:group . ,(plist-get entry :name))))
                                   (append (plist-get entry :options) nil))
                         (list `((:value . ,(plist-get entry :value))
                                 (:name . ,(plist-get entry :name))
                                 (:description . ,(plist-get entry :description))))))
                     (append (plist-get option :options) nil)))))
   (ordo-session-config-options ordo-chat--session)))

(defun ordo-chat--config-option-by-category (options category)
  "Return the option of OPTIONS in CATEGORY, preferring one whose id is CATEGORY."
  (let ((matches (seq-filter (lambda (o) (equal category (map-elt o :category))) options)))
    (or (seq-find (lambda (o) (equal category (map-elt o :id))) matches)
        (car matches))))

(defun ordo-chat--option-values (option keys)
  "Return OPTION's values as alists of KEYS, (ID-KEY NAME-KEY DESCRIPTION-KEY)."
  (mapcar (lambda (value)
            (list (cons (nth 0 keys) (map-elt value :value))
                  (cons (nth 1 keys) (map-elt value :name))
                  (cons (nth 2 keys) (map-elt value :description))))
          (map-elt option :options)))

(defun ordo-chat--value-label (name id)
  "Return NAME annotated with ID, or ID alone when NAME adds nothing."
  (if (and name (not (equal name id)))
      (format "%s (id: %s)" name id)
    (format "%s" id)))

(defun ordo-chat--format-config-options (options)
  "Return config OPTIONS as agent-shell lists them."
  (mapconcat
   (lambda (option)
     (let* ((prefix "values: ")
            (current (map-elt option :current-value))
            (name (concat (propertize (format "%s (id: %s)" (map-elt option :name)
                                              (map-elt option :id))
                                      'font-lock-face 'ordo-list-name)
                          (when (map-elt option :description)
                            (concat ": " (map-elt option :description)))))
            (current-line
             (concat (propertize "current: " 'font-lock-face 'ordo-secondary)
                     (ordo-chat--value-label
                      (or (map-elt (seq-find (lambda (v) (equal current (map-elt v :value)))
                                             (map-elt option :options))
                                   :name)
                          current)
                      current)))
            (values (when-let* ((values (map-elt option :options)))
                      (concat (propertize prefix 'font-lock-face 'ordo-secondary)
                              (mapconcat (lambda (v) (ordo-chat--value-label (map-elt v :name)
                                                                            (map-elt v :value)))
                                         values
                                         (concat "\n" (make-string (length prefix) ?\s)))))))
       (string-join (delq nil (list name current-line values)) "\n")))
   options "\n\n"))

(defun ordo-chat--format-models (models)
  "Return MODELS as agent-shell lists them.
Each is an alist of :model-id, :name and :description."
  (mapconcat (lambda (model)
               (let ((name (concat (when (map-elt model :name)
                                     (propertize (map-elt model :name)
                                                 'font-lock-face 'ordo-list-name))
                                   (when (map-elt model :model-id)
                                     (propertize (format " (id: %s)" (map-elt model :model-id))
                                                 'font-lock-face 'ordo-list-name))))
                     (desc (when (map-elt model :description)
                             (propertize (map-elt model :description)
                                         'font-lock-face 'ordo-secondary))))
                 (if desc (concat name "\n" desc) name)))
             models "\n\n"))

(defun ordo-chat--draw-session-options ()
  "Draw the agent's config options, models and modes.
As `agent-shell--display-session-options': models and modes come from
the config options of their category when there is one."
  (let ((options (ordo-chat--config-options))
        (models (ordo-chat--available-models))
        (modes (ordo-chat--available-modes)))
    (dolist (block `(("available_config_options" "Available config options"
                      ,options ordo-chat--format-config-options)
                     ("available_models" "Available models" ,models ordo-chat--format-models)
                     ("available_modes" "Available modes" ,modes ordo-chat--format-modes)))
      (pcase-let ((`(,id ,label ,items ,format) block))
        (when items
          (ordo-chat--update-fragment :namespace-id "bootstrapping" :block-id id
                                     :label-left (propertize label 'font-lock-face
                                                             'ordo-section-heading)
                                     :body (funcall format items)))))))

(defun ordo-chat--draw-ready ()
  "Say Ready in the bootstrap block, then list the agent's options.
As agent-shell once its session is ready, with the slash commands'
block, which later commands fill in place.  A backend that reported no
steps gets agent-shell's new-session steps first."
  (unless ordo-chat--ready
    (setq ordo-chat--ready t)
    (unless ordo-chat--starting-drawn
      (dolist (step ordo-chat--bootstrap-steps)
        (ordo-chat--draw-startup-step (list :step step))))
    (ordo-chat--bootstrap-fragment :block-id "starting"
                                  :label-left (ordo-chat--bootstrap-label "completed")
                                  :body "\n\nReady"
                                  :append t)
    (ordo-chat--draw-session-options)
    (ordo-chat--draw-commands)))

(defun ordo-chat--effective-restore-verbosity ()
  "Return the restore verbosity that applies to this agent.
As `agent-shell--effective-restore-verbosity': `minimal' needs an agent
that resumes without a replay, and the others one that loads."
  (let* ((capabilities (plist-get (seq-find (lambda (step) (eq (car step) :capabilities))
                                            (ordo-session-startup ordo-chat--session))
                                  :capabilities))
         (resume (plist-member (plist-get capabilities :sessionCapabilities) :resume))
         (load (eq (plist-get capabilities :loadSession) t)))
    (cond ((and (eq ordo-chat-session-restore-verbosity 'minimal) (not resume) load)
           'first-last)
          ((and (memq ordo-chat-session-restore-verbosity '(last first-last full)) (not load))
           'minimal)
          (t ordo-chat-session-restore-verbosity))))

(defun ordo-chat--replay-turns (entries)
  "Return replayed ENTRIES as prompt turns, lists of entries in order.
A user entry after the agent's activity begins a turn, as agent-shell
groups a replay."
  (let ((turns (list nil)) (answering nil))
    (dolist (entry entries)
      (pcase (plist-get entry :type)
        ('user (when answering (push nil turns) (setq answering nil)))
        ((or 'agent 'thought 'tool 'plan) (setq answering t)))
      (push entry (car turns)))
    (seq-filter #'identity (nreverse (mapcar #'reverse turns)))))

(defun ordo-chat--draw-replay (entries)
  "Draw replayed ENTRIES as `ordo-chat-session-restore-verbosity' says.
As `agent-shell--render-pending-restore'.  Entries left out are noted as
drawn, so nothing draws them later."
  (let* ((turns (ordo-chat--replay-turns entries))
         (count (length turns))
         (note (lambda (text)
                 (ordo-chat--bootstrap-fragment :block-id "restore_truncated_history"
                                               :body (ordo-chat--boxed-message text))))
         (draw (lambda (turn) (dolist (entry turn) (ordo-chat--render entry t)))))
    (pcase (ordo-chat--effective-restore-verbosity)
      ('last
       (when (> count 1) (funcall note "Note: truncated history (last only)"))
       (funcall draw (car (last turns))))
      ('first-last
       (funcall draw (car turns))
       (when (> count 2) (funcall note "Note: truncated history (first and last only)"))
       (when (> count 1) (funcall draw (car (last turns)))))
      ('full (mapc draw turns)))
    (dolist (entry entries)
      (unless (gethash (plist-get entry :id) ordo-chat--drawn)
        (puthash (plist-get entry :id) '(:skipped t) ordo-chat--drawn)))))

(defun ordo-chat--shows-conversation-p ()
  "Return non-nil when this buffer shows the session's own conversation.
A replayed entry the restore verbosity left out is marked as drawn and
skipped, and does not count.  One that is not a replay is drawn after
this, and does."
  (cl-some (lambda (entry)
             (and (memq (plist-get entry :type) '(user agent))
                  (or (not (plist-get entry :replayed))
                      (let ((drawn (gethash (plist-get entry :id) ordo-chat--drawn)))
                        (and drawn (not (plist-get drawn :skipped)))))))
           (ordo-session-entries ordo-chat--session)))

(defun ordo-chat--draw-transcript-tail ()
  "Draw where the conversation left off, for a buffer that shows none of it.
A session loaded from storage holds no entries, and one whose agent
replayed a conversation the restore verbosity leaves out draws none of
it.  Either way the last messages come from the durable transcript, so
opening the session shows where the conversation left off."
  (unless (ordo-chat--shows-conversation-p)
    (dolist (entry (ordo-session-transcript-tail ordo-chat--session))
      (ordo-chat--render entry t))))

(defun ordo-chat--bootstrap-done (status)
  "Finish the bootstrap block for STATUS, then draw the entries held back.
A session that is `idle', `working' or `needs-you' started, so the
block says Ready if its backend has not said so.  One that `failed' or
is `done' did not: as agent-shell's, the block stops at the step it
reached.  Either way, entries added meanwhile are drawn, below it."
  (when (memq status '(idle working needs-you))
    (ordo-chat--draw-ready))
  (unless ordo-chat--bootstrapped
    (setq ordo-chat--bootstrapped t)
    (let ((entries (ordo-session-entries ordo-chat--session)))
      (ordo-chat--draw-replay (seq-filter (lambda (e) (plist-get e :replayed)) entries))
      (ordo-chat--draw-transcript-tail)
      (dolist (entry entries)
        (unless (plist-get entry :replayed)
          (ordo-chat--render entry t))))))

;;;; Session settings
;;
;; As agent-shell-config.el reads them: the model, mode and thought level
;; are those of the config option in their category when the agent sends
;; one, else the legacy `models' and `modes' objects.

(defun ordo-chat--option (category)
  "Return the session's config option in CATEGORY, or nil.
As `agent-shell--config-option-by-category'."
  (ordo-chat--config-option-by-category (ordo-chat--config-options) category))

(defun ordo-chat--current-model-id ()
  "Return the session's model id, as `agent-shell--current-model-id'."
  (or (map-elt (ordo-chat--option "model") :current-value)
      (ordo-session-model ordo-chat--session)
      (plist-get (ordo-session-models ordo-chat--session) :currentModelId)))

(defun ordo-chat--current-mode-id ()
  "Return the session's mode id, as `agent-shell--current-mode-id'."
  (or (map-elt (ordo-chat--option "mode") :current-value)
      (plist-get (ordo-session-modes ordo-chat--session) :currentModeId)))

(defun ordo-chat--current-thought-level-id ()
  "Return the session's thought level, as `agent-shell--current-thought-level-id'."
  (map-elt (ordo-chat--option "thought_level") :current-value))

(defun ordo-chat--available-models ()
  "Return the models, alists of :model-id, :name and :description.
As `agent-shell--get-available-models'."
  (if-let* ((option (ordo-chat--option "model")))
      (ordo-chat--option-values option '(:model-id :name :description))
    (mapcar (lambda (m) `((:model-id . ,(plist-get m :modelId))
                          (:name . ,(plist-get m :name))
                          (:description . ,(plist-get m :description))))
            (plist-get (ordo-session-models ordo-chat--session) :availableModels))))

(defun ordo-chat--available-modes ()
  "Return the modes, alists of :id, :name and :description.
As `agent-shell--get-available-modes'."
  (if-let* ((option (ordo-chat--option "mode")))
      (ordo-chat--option-values option '(:id :name :description))
    (mapcar (lambda (m) `((:id . ,(plist-get m :id))
                          (:name . ,(plist-get m :name))
                          (:description . ,(plist-get m :description))))
            (plist-get (ordo-session-modes ordo-chat--session) :availableModes))))

(defun ordo-chat--available-thought-levels ()
  "Return the thought level option's values, as agent-shell's."
  (map-elt (ordo-chat--option "thought_level") :options))

(defun ordo-chat--select-config-options ()
  "Return the `select' config options, as `agent-shell--select-config-options'."
  (seq-filter (lambda (option) (equal (map-elt option :type) "select"))
              (ordo-chat--config-options)))

(defun ordo-chat--more-config-options ()
  "Return the `select' options the header has no segment for.
As `agent-shell--more-config-options'."
  (let ((shown (mapcar (lambda (option) (map-elt option :id))
                       (delq nil (mapcar #'ordo-chat--option
                                         '("model" "thought_level" "mode"))))))
    (seq-remove (lambda (option) (member (map-elt option :id) shown))
                (ordo-chat--select-config-options))))

(defun ordo-chat--config-option-value-name (option value)
  "Return the name of VALUE in OPTION, or VALUE itself.
As `agent-shell--config-option-value-name'."
  (or (map-elt (seq-find (lambda (candidate) (equal value (map-elt candidate :value)))
                         (map-elt option :options))
               :name)
      value))

(defun ordo-chat--config-option-value-choices (option)
  "Return (LABEL . VALUE) choices for OPTION's values.
As `agent-shell--config-option-value-choices': a name that two values
share is qualified with each one's group."
  (mapcar (lambda (value)
            (cons (if (and (map-elt value :group)
                           (< 1 (seq-count (lambda (other)
                                             (equal (map-elt other :name)
                                                    (map-elt value :name)))
                                           (map-elt option :options))))
                      (format "%s (%s)" (map-elt value :name) (map-elt value :group))
                    (map-elt value :name))
                  value))
          (map-elt option :options)))

(defun ordo-chat--model-name ()
  "Return the model's name, or its id, or nil, as `agent-shell-get-model-name'."
  (let ((id (ordo-chat--current-model-id)))
    (or (map-elt (seq-find (lambda (model) (equal (map-elt model :model-id) id))
                           (ordo-chat--available-models))
                 :name)
        id)))

(defun ordo-chat--mode-name (&optional mode-id)
  "Return the name of MODE-ID, default the current mode, or the id itself.
As `agent-shell-get-mode-name'."
  (when-let* ((id (or mode-id (ordo-chat--current-mode-id))))
    (or (map-elt (seq-find (lambda (mode) (equal (map-elt mode :id) id))
                           (ordo-chat--available-modes))
                 :name)
        id)))

(defun ordo-chat--thought-level-name ()
  "Return the thought level's name, as `agent-shell-get-thought-level-name'."
  (when-let* ((option (ordo-chat--option "thought_level"))
              (current (map-elt option :current-value)))
    (ordo-chat--config-option-value-name option current)))

(defun ordo-chat--echo-when-set (check text)
  "Return a function echoing TEXT if CHECK, called in this buffer, holds.
For a setter's THEN, which runs whether the agent agreed or not: CHECK
reads the session to tell, so only a set the agent agreed to echoes, as
in agent-shell."
  (let ((buffer (current-buffer)))
    (lambda ()
      (when (and (buffer-live-p buffer)
                 (with-current-buffer buffer (funcall check)))
        (message "%s" text)))))

(defun ordo-chat--option-by-id (id)
  "Return the session's config option ID, or nil."
  (seq-find (lambda (option) (equal (map-elt option :id) id)) (ordo-chat--config-options)))

(defun ordo-chat--set-model-id (model-id)
  "Ask the agent for MODEL-ID, as `agent-shell--config-option-set-model-id'.
\"Model: NAME\" is echoed once the agent agrees."
  (ordo-session-set-model
   ordo-chat--session model-id
   (ordo-chat--echo-when-set
    (lambda () (equal (ordo-chat--current-model-id) model-id))
    (format "Model: %s"
            (or (map-elt (seq-find (lambda (model) (equal (map-elt model :model-id) model-id))
                                   (ordo-chat--available-models))
                         :name)
                model-id)))))

(defun ordo-chat--set-mode-id (mode-id)
  "Ask the agent for MODE-ID, as `agent-shell--config-option-set-mode-id'.
Through the mode config option when the agent has one.  \"Session mode:
NAME\" is echoed once the agent agrees: here for the config option, and
by `ordo-chat--handle' for `session/set_mode', whose success the session
reports as a mode switch."
  (if-let* ((option (ordo-chat--option "mode")))
      (ordo-session-set-config-option
       ordo-chat--session (map-elt option :id) mode-id
       (ordo-chat--echo-when-set
        (lambda () (equal (ordo-chat--current-mode-id) mode-id))
        (format "Session mode: %s" (ordo-chat--mode-name mode-id))))
    (ordo-session-set-mode ordo-chat--session mode-id)))

(defun ordo-chat--set-thought-level-id (id)
  "Ask the agent for thought level ID.
As `agent-shell--config-option-set-thought-level-id': \"Thought level:
NAME\" is echoed once the agent agrees."
  (if-let* ((option (ordo-chat--option "thought_level")))
      (ordo-session-set-config-option
       ordo-chat--session (map-elt option :id) id
       (ordo-chat--echo-when-set
        (lambda () (equal (ordo-chat--current-thought-level-id) id))
        (format "Thought level: %s" (ordo-chat--config-option-value-name option id))))
    (user-error "Agent does not advertise a thought level option for this session")))

(defun ordo-chat--check-session ()
  "Signal a `user-error' unless this is a chat with a started session."
  (unless (derived-mode-p 'ordo-chat-mode)
    (user-error "Not in an ordo chat buffer"))
  (unless (ordo-session-backend-id ordo-chat--session)
    (user-error "No active session")))

(defun ordo-chat-cycle-mode ()
  "Switch the session to its next mode, as `agent-shell-cycle-session-mode'."
  (interactive nil ordo-chat-mode)
  (ordo-chat--check-session)
  (unless (ordo-chat--available-modes)
    (user-error "No session modes available"))
  (let* ((ids (mapcar (lambda (mode) (map-elt mode :id)) (ordo-chat--available-modes)))
         (index (or (seq-position ids (ordo-chat--current-mode-id)) -1)))
    (ordo-chat--set-mode-id (nth (mod (1+ index) (length ids)) ids))))

(defun ordo-chat-set-mode ()
  "Read a mode and switch the session to it, as `agent-shell-set-session-mode'."
  (interactive nil ordo-chat-mode)
  (ordo-chat--check-session)
  (unless (ordo-chat--available-modes)
    (user-error "No session modes available"))
  (let* ((current (ordo-chat--current-mode-id))
         (choices (mapcar (lambda (mode) (cons (map-elt mode :name) (map-elt mode :id)))
                          (ordo-chat--available-modes)))
         (selection (completing-read "Set session mode: " (mapcar #'car choices) nil t nil nil
                                     (and current (ordo-chat--mode-name current))))
         (selected (cdr (assoc selection choices))))
    (unless selected
      (user-error "Unknown session mode: %s" selection))
    (when (equal selected current)
      (error "Session mode already %s" selection))
    (ordo-chat--set-mode-id selected)))

(defun ordo-chat-set-model ()
  "Read a model and switch the session to it, as `agent-shell-set-session-model'."
  (interactive nil ordo-chat-mode)
  (ordo-chat--check-session)
  (unless (ordo-chat--available-models)
    (user-error "No session models available"))
  (let* ((current (ordo-chat--current-model-id))
         (models (ordo-chat--available-models))
         (current-name (map-elt (seq-find (lambda (m) (equal (map-elt m :model-id) current))
                                          models)
                                :name))
         (choices (seq-mapn (lambda (title model) (cons title (map-elt model :model-id)))
                            (split-string
                             (ordo-chat--align
                              (mapcar (lambda (m) (list (map-elt m :name)
                                                        (format "(%s)" (map-elt m :model-id))))
                                      models)
                              "  " "\n")
                             "\n")
                            models))
         (selection (completing-read "Set model: " (mapcar #'car choices) nil t nil nil
                                     (and current-name
                                          (car (seq-find (lambda (choice)
                                                           (string-prefix-p current-name (car choice)))
                                                         choices)))))
         (selected (cdr (assoc selection choices))))
    (unless selected
      (user-error "Unknown model: %s" selection))
    (when (equal selected current)
      (error "Session model already %s"
             (map-elt (seq-find (lambda (m) (equal (map-elt m :model-id) selected)) models)
                      :name)))
    (ordo-chat--set-model-id selected)))

(defun ordo-chat-set-thought-level ()
  "Read a thought level and set it, as `agent-shell-set-session-thought-level'."
  (interactive nil ordo-chat-mode)
  (ordo-chat--check-session)
  (unless (ordo-chat--available-thought-levels)
    (user-error "Agent does not advertise a thought level option for this session"))
  (let* ((current (ordo-chat--current-thought-level-id))
         (option (ordo-chat--option "thought_level"))
         (choices (mapcar (lambda (value) (cons (map-elt value :name) (map-elt value :value)))
                          (ordo-chat--available-thought-levels)))
         (selection (completing-read "Set thought level: " (mapcar #'car choices) nil t nil nil
                                     (and current
                                          (ordo-chat--config-option-value-name option current))))
         (selected (cdr (assoc selection choices))))
    (unless selected
      (user-error "Unknown thought level: %s" selection))
    (when (equal selected current)
      (error "Thought level already %s" selection))
    (ordo-chat--set-thought-level-id selected)))

(defun ordo-chat-set-config-option ()
  "Read a `select' config option and a value, and set it.
As `agent-shell-set-session-config-option'."
  (interactive nil ordo-chat-mode)
  (ordo-chat--check-session)
  (unless (ordo-chat--select-config-options)
    (user-error "No session config options available"))
  (let* ((options (mapcar (lambda (option) (cons (map-elt option :name) option))
                          (ordo-chat--select-config-options)))
         (name (completing-read
                "Set session option: "
                (lambda (string pred action)
                  (if (eq action 'metadata)
                      `(metadata
                        (annotation-function
                         . ,(lambda (name)
                              (when-let* ((option (map-elt options name)))
                                (concat "  (current: "
                                        (or (ordo-chat--config-option-value-name
                                             option (map-elt option :current-value))
                                            "")
                                        ") "
                                        (or (map-elt option :description) "")))))
                        (eager-display . t))
                    (complete-with-action action options string pred)))
                nil t))
         (option (or (cdr (assoc name options))
                     (user-error "Unknown session config option: %s" name)))
         (choices (ordo-chat--config-option-value-choices option))
         (current (map-elt option :current-value))
         (value-name
          (completing-read
           "Set value: "
           (lambda (string pred action)
             (if (eq action 'metadata)
                 `(metadata
                   (annotation-function
                    . ,(lambda (label)
                         (when-let* ((value (map-elt choices label)))
                           (concat (if (equal (map-elt value :value) current)
                                       "  [current]"
                                     "   ")
                                   (when-let* ((description (map-elt value :description)))
                                     (concat " " description))))))
                   (eager-display . t))
               (complete-with-action action choices string pred)))
           nil t nil nil (car (seq-find (lambda (choice)
                                          (equal (map-elt (cdr choice) :value) current))
                                        choices))))
         (value (or (map-elt (cdr (assoc value-name choices)) :value)
                    (user-error "Unknown session config value: %s" value-name))))
    (when (equal value current)
      (error "%s already %s" name value-name))
    (let ((id (map-elt option :id)))
      (ordo-session-set-config-option
       ordo-chat--session id value
       (ordo-chat--echo-when-set
        (lambda () (equal (map-elt (ordo-chat--option-by-id id) :current-value) value))
        (format "%s: %s" name value-name))))))

(defun ordo-chat--model-menu ()
  "Return the header's model menu, as `agent-shell--mode-line-model-menu'."
  (let ((menu (make-sparse-keymap "LLM model"))
        (buffer (current-buffer))
        (current (ordo-chat--current-model-id)))
    (dolist (model (reverse (ordo-chat--available-models)))
      (let ((id (map-elt model :model-id)))
        (define-key menu (vector (intern (concat "model-" id)))
                    `(menu-item ,(map-elt model :name)
                                ,(lambda () (interactive)
                                   (with-current-buffer buffer (ordo-chat--set-model-id id)))
                                :button (:toggle . ,(equal id current))))))
    menu))

(defun ordo-chat--mode-menu ()
  "Return the header's mode menu, as `agent-shell--mode-line-mode-menu'."
  (let ((menu (make-sparse-keymap "Session mode"))
        (buffer (current-buffer))
        (current (ordo-chat--current-mode-id)))
    (dolist (mode (reverse (ordo-chat--available-modes)))
      (let ((id (map-elt mode :id)))
        (define-key menu (vector (intern (concat "mode-" id)))
                    `(menu-item ,(map-elt mode :name)
                                ,(lambda () (interactive)
                                   (with-current-buffer buffer (ordo-chat--set-mode-id id)))
                                :button (:toggle . ,(equal id current))))))
    menu))

(defun ordo-chat--thought-level-menu ()
  "Return the header's thought level menu.
As `agent-shell--mode-line-thought-level-menu'."
  (let ((menu (make-sparse-keymap "Thought level"))
        (buffer (current-buffer))
        (current (ordo-chat--current-thought-level-id)))
    (dolist (value (reverse (ordo-chat--available-thought-levels)))
      (let ((id (map-elt value :value)))
        (define-key menu (vector (intern (concat "thought-level-" id)))
                    `(menu-item ,(map-elt value :name)
                                ,(lambda () (interactive)
                                   (with-current-buffer buffer (ordo-chat--set-thought-level-id id)))
                                :button (:toggle . ,(equal id current))))))
    menu))

(defun ordo-chat--config-option-menu (option)
  "Return a menu of OPTION's values.
As `agent-shell--mode-line-config-option-menu'."
  (let ((menu (make-sparse-keymap (map-elt option :name)))
        (buffer (current-buffer)))
    (dolist (choice (reverse (ordo-chat--config-option-value-choices option)))
      (let ((value (map-elt (cdr choice) :value)))
        (define-key menu (vector (intern (concat "value-" value)))
                    `(menu-item ,(car choice)
                                ,(lambda () (interactive)
                                   (with-current-buffer buffer
                                     (ordo-session-set-config-option
                                      ordo-chat--session (map-elt option :id) value)))
                                :button (:toggle . ,(equal value (map-elt option :current-value)))))))
    menu))

(defun ordo-chat--more-menu ()
  "Return the menu of the options the header has no segment for.
As `agent-shell--mode-line-more-menu': one submenu per option, labelled
with the option's name and current value."
  (let ((menu (make-sparse-keymap "More")))
    (dolist (option (reverse (ordo-chat--more-config-options)))
      (define-key menu (vector (intern (concat "config-" (map-elt option :id))))
                  `(menu-item ,(format "%s (%s)" (map-elt option :name)
                                       (ordo-chat--config-option-value-name
                                        option (map-elt option :current-value)))
                              ,(ordo-chat--config-option-menu option))))
    menu))

;;;; Header

(defcustom ordo-show-session-id nil
  "Non-nil to display the session ID in the header."
  :type 'boolean
  :group 'ordo)

(defcustom ordo-show-busy-indicator t
  "Non-nil to show the busy indicator animation in the header and mode line."
  :type 'boolean
  :group 'ordo)

(defcustom ordo-busy-indicator-frames 'wide
  "Frames for the busy indicator animation.
Can be a symbol selecting a predefined style, a list of frame strings,
a string shown as is, without animating, or a function returning any of
these (or nil to show nothing).  When providing custom frames, do not
include leading spaces as padding is added automatically.

A function takes no arguments and is called in the chat buffer on
every heartbeat tick, so keep it cheap."
  :type '(choice (const :tag "Circle" circle)
                 (const :tag "Wave" wave)
                 (const :tag "Dots block" dots-block)
                 (const :tag "Dots round" dots-round)
                 (const :tag "Wide" wide)
                 (string :tag "Static string")
                 (repeat :tag "Custom frames" string)
                 (function :tag "Function"))
  :group 'ordo)

(defvar-local ordo-chat--busy-timer nil
  "The busy indicator's timer, ten beats a second, or nil when idle.")
(defvar-local ordo-chat--busy-beat nil
  "The busy indicator's beat count, or nil when idle.")
(defvar-local ordo-chat--busy-drawn nil
  "The busy frames last drawn, so a beat that changes neither draws nothing.")

(defvar-local ordo-chat--header-base nil
  "The header from the last full update, without its busy frame.
Heartbeat ticks reuse it, as agent-shell's reuse its header model.")

(defun ordo-chat--busy-indicator-frame ()
  "Return the busy frame, or nil when not busy.
As `agent-shell--busy-indicator-frame'."
  (when-let* ((ordo-show-busy-indicator)
              (frames (pcase (if (functionp ordo-busy-indicator-frames)
                                 (funcall ordo-busy-indicator-frames)
                               ordo-busy-indicator-frames)
                        ('circle '("●" "●" "●" "●" "●" " " " " " " " "  " "))
                        ('wave '("▁" "▂" "▃" "▄" "▅" "▆" "▇" "█" "▇" "▆" "▅" "▄" "▃" "▂"))
                        ('dots-block '("⣷" "⣯" "⣟" "⡿" "⢿" "⣻" "⣽" "⣾"))
                        ('dots-round '("⢎⡰" "⢎⡡" "⢎⡑" "⢎⠱" "⠎⡱" "⢊⡱" "⢌⡱" "⢆⡱"))
                        ('wide '("░   " "░░  " "░░░ " "░░░░" "░░░ " "░░  " "░   " "    "))
                        ((and (pred stringp) frame) (list frame))
                        ((and (or (pred listp) (pred vectorp)) frames) frames)
                        (_ '("▁" "▂" "▃" "▄" "▅" "▆" "▇" "█" "▇" "▆" "▅" "▄" "▃" "▂"))))
              (value ordo-chat--busy-beat))
    (concat " " (seq-elt frames (mod value (length frames))))))

(defvar projectile-mode)
(declare-function projectile-project-root "projectile")
(declare-function projectile-project-name "projectile")

(defun ordo-chat--project-name ()
  "Return the name of the session's project, as `agent-shell--project-name'."
  (let ((default-directory (file-name-as-directory
                            (ordo-session-project ordo-chat--session))))
    (or (when-let* (((boundp 'projectile-mode))
                    projectile-mode
                    ((fboundp 'projectile-project-name))
                    (root (projectile-project-root)))
          (projectile-project-name root))
        (when-let* (((fboundp 'project-name))
                    (project (project-current)))
          (project-name project))
        (file-name-nondirectory (string-remove-suffix "/" default-directory)))))

(defun ordo-chat--session-id-indicator ()
  "Return the agent's session id for the header, or nil.
As `agent-shell--session-id-indicator'."
  (when-let* ((ordo-show-session-id)
              (id (ordo-session-backend-id ordo-chat--session))
              ((not (string-empty-p id))))
    (propertize id 'font-lock-face 'ordo-chat-session-id)))

(defun ordo-chat--header-segment (text face what command menu)
  "Return TEXT in FACE, opening MENU on a click.
WHAT names the menu in the tooltip, with COMMAND's key."
  (propertize text
              'font-lock-face face
              'help-echo (concat (format "Open %s menu " what)
                                 (propertize (key-description
                                              (where-is-internal command ordo-chat-mode-map t))
                                             'face 'ordo-key-binding))
              'mouse-face 'mode-line-highlight
              'local-map (let ((map (make-sparse-keymap)))
                           (define-key map [header-line down-mouse-1] #'ignore)
                           (define-key map [header-line mouse-1] menu)
                           map)))

(defun ordo-chat--header-text ()
  "Return the header without its busy frame.
As agent-shell's text header (`agent-shell--render-header-model'):
backend, model, thought level, mode with the count of the other
options, project, session id and context used, joined by \" ➤ \".
The cost is the mode line's; see `ordo-chat--mode-line-cost'."
  (let ((model (ordo-chat--model-name))
        (thought-level (ordo-chat--thought-level-name))
        (mode (ordo-chat--mode-name))
        (more (length (ordo-chat--more-config-options)))
        (session-id (ordo-chat--session-id-indicator))
        (context (ordo--context-usage-indicator)))
    (concat
     " "
     ;; The session's title first, so what the pane calls this session and
     ;; what the session calls itself are the same name.
     (propertize (ordo-session-title ordo-chat--session)
                 'font-lock-face 'ordo-chat-session-title)
     " ➤ "
     (propertize (capitalize (ordo-backend-name (ordo-session-backend ordo-chat--session)))
                 'font-lock-face 'ordo-buffer-name)
     (if model
         (concat " ➤ " (ordo-chat--header-segment model 'ordo-model "LLM model"
                                                 'ordo-chat-set-model (ordo-chat--model-menu)))
       "")
     (if thought-level
         (concat " ➤ " (ordo-chat--header-segment thought-level 'ordo-thought-level "thought level"
                                                 'ordo-chat-set-thought-level
                                                 (ordo-chat--thought-level-menu)))
       "")
     (if mode
         (concat " ➤ " (ordo-chat--header-segment mode 'ordo-session-mode "session mode"
                                                 'ordo-chat-set-mode (ordo-chat--mode-menu)))
       "")
     (if (> more 0)
         (concat " " (propertize (format "(+%d)" more)
                                 'font-lock-face 'shadow
                                 'help-echo "Open more session options"
                                 'mouse-face 'mode-line-highlight
                                 'local-map (let ((map (make-sparse-keymap)))
                                              (define-key map [header-line down-mouse-1] #'ignore)
                                              (define-key map [header-line mouse-1]
                                                          (ordo-chat--more-menu))
                                              map)))
       "")
     " ➤ "
     (propertize (ordo-chat--project-name) 'font-lock-face 'ordo-chat-session-directory)
     (if session-id (concat " ➤ " session-id) "")
     (if context
         (concat (if (> (length context) 1) " ➤ " " ") context)
       ""))))

(defun ordo-chat--update-header (&optional cache-enabled)
  "Set the header line, as `agent-shell--update-header-and-mode-line'.
With CACHE-ENABLED, used by heartbeat ticks, only the busy frame is new."
  (unless (and cache-enabled ordo-chat--header-base)
    (setq ordo-chat--header-base (ordo-chat--header-text)))
  (setq header-line-format (concat ordo-chat--header-base
                                   (or (ordo-chat--busy-indicator-frame) "")))
  (force-mode-line-update))

(defcustom ordo-prompt-busy-frames '("|" "/" "-" "\\")
  "Frames animating the prompt while the agent works.
A list or vector of strings, drawn ahead of the prompt's chevron, a
string shown as is, without animating, or a function returning either
\(or nil to show nothing).  For example, \"Claude|> \".

A function takes no arguments and is called in the chat buffer on every
heartbeat tick, so keep it cheap."
  :type '(choice (repeat :tag "Frames" string)
                 (string :tag "Static string")
                 (function :tag "Function"))
  :group 'ordo)

(defvar-local ordo-chat--busy-prompt-overlay nil
  "Overlay drawing the busy frame ahead of the live prompt, or nil.
See `ordo-chat--animate-busy-prompt'.")

(defun ordo-chat--prompt-busy-frame ()
  "Return the prompt's busy frame for the heartbeat's beat, or nil when idle.
As `agent-shell-chat--busy-frame'."
  (when-let* ((ordo-show-busy-indicator)
              (ordo-chat--busy-beat)
              (frames (if (functionp ordo-prompt-busy-frames)
                          (funcall ordo-prompt-busy-frames)
                        ordo-prompt-busy-frames))
              ((not (seq-empty-p frames))))
    (if (stringp frames)
        frames
      (seq-elt frames (mod ordo-chat--busy-beat (seq-length frames))))))

(defun ordo-chat--animate-busy-prompt ()
  "Draw the heartbeat's busy frame ahead of the live prompt's chevron.
As `agent-shell--animate-busy-prompt': \"Claude> \" shows as
\"Claude|> \" while the agent works, and as \"Claude> \" once it ends."
  (if-let* ((frame (ordo-chat--prompt-busy-frame))
            ((ordo-chat--live-prompt-p))
            (chevron (save-excursion
                       (goto-char (cdr comint-last-prompt))
                       (skip-chars-backward " \t" (car comint-last-prompt))
                       (1- (point))))
            ((>= chevron (car comint-last-prompt))))
      (let ((overlay (or ordo-chat--busy-prompt-overlay
                         (setq ordo-chat--busy-prompt-overlay
                               (make-overlay chevron (cdr comint-last-prompt)))))
            (drawn (propertize frame 'face 'ordo-secondary)))
        ;; Runs on every heartbeat tick, so an unchanged overlay is left
        ;; alone rather than trigger a redisplay.
        (unless (and (eql (overlay-start overlay) chevron)
                     (eql (overlay-end overlay)
                          (marker-position (cdr comint-last-prompt))))
          (move-overlay overlay chevron (cdr comint-last-prompt)))
        (unless (equal (overlay-get overlay 'before-string) drawn)
          (overlay-put overlay 'before-string drawn)))
    (ordo-chat--clear-busy-prompt)))

(defun ordo-chat--clear-busy-prompt ()
  "Remove the busy frame drawn by `ordo-chat--animate-busy-prompt'."
  (when ordo-chat--busy-prompt-overlay
    (delete-overlay ordo-chat--busy-prompt-overlay)
    (setq ordo-chat--busy-prompt-overlay nil)))

(defun ordo-chat--draw-busy ()
  "Redraw the header and the busy prompt for the current beat.
As `agent-shell--make-heartbeat-handler': a beat redraws only a buffer
that shows and whose frames changed, and an idle one always redraws."
  (if (or (not ordo-chat--busy-beat) (get-buffer-window (current-buffer) t))
      (let ((frames (list (ordo-chat--busy-indicator-frame)
                          (ordo-chat--prompt-busy-frame))))
        (unless (and ordo-chat--busy-beat (equal frames ordo-chat--busy-drawn))
          (setq ordo-chat--busy-drawn frames)
          (ordo-chat--update-header (and ordo-chat--busy-beat t))
          (ordo-chat--animate-busy-prompt)))
    (setq ordo-chat--busy-drawn nil)))

(defun ordo-chat--busy-tick (buffer)
  "Count a beat in BUFFER and draw it."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when ordo-chat--busy-beat
        (cl-incf ordo-chat--busy-beat)
        (ordo-chat--draw-busy)))))

(defun ordo-chat--follow-heartbeat ()
  "Run the busy indicator while the session starts or works.
As agent-shell's heartbeat, which runs from a prompt's send, or the
agent's start, until the turn or the start ends."
  (if (and ordo-show-busy-indicator
           (memq (ordo-session-status ordo-chat--session) '(starting working needs-you)))
      (unless ordo-chat--busy-timer
        (ordo-chat--draw-busy)
        (setq ordo-chat--busy-beat 0
              ordo-chat--busy-timer (run-at-time 0 0.1 #'ordo-chat--busy-tick
                                                 (current-buffer))))
    (when ordo-chat--busy-timer
      (ordo-chat--stop-heartbeat)
      (ordo-chat--draw-busy))))

(defun ordo-chat--stop-heartbeat ()
  "Stop the busy indicator's timer, as for `kill-buffer-hook'."
  (when ordo-chat--busy-timer
    (cancel-timer ordo-chat--busy-timer))
  (setq ordo-chat--busy-timer nil
        ordo-chat--busy-beat nil))

;;;; Events

(defun ordo-chat--follow-status ()
  "Make the buffer follow the session's status.
Leaving `starting' finishes the bootstrap block.  `working' sets
ordo-shell's busy flag.  Any other status ends the turn as agent-shell
does: the turn is tidied up and the busy flag cleared, and the prompt
comes back, as `agent-shell--finish-output' brings it: a live prompt is
kept, so only `ordo-shell-finish-output-hook' runs."
  (let ((status (ordo-session-status ordo-chat--session)))
    (unless (eq status 'starting)
      (ordo-chat--bootstrap-done status))
    (pcase status
      ('working (setq ordo-shell--busy t))
      ('starting)
      (_
       (unless (eq status 'needs-you)
         (ordo-chat--turn-over))
       (setq ordo-shell--busy nil)
       (unless (ordo-chat--live-prompt-p)
         (ordo-shell--output-filter (ordo-shell--process)
                                   (ordo-shell-prompt ordo-shell--config))
         ;; As `agent-shell--print-prompt': a busy frame moves to the
         ;; new prompt at once.
         (ordo-chat--animate-busy-prompt))
       (run-hooks 'ordo-shell-finish-output-hook)
       ;; A turn that stopped short leaves the queue unsent, and
       ;; agent-shell then lists it.
       (when (ordo-session-queue-held-p ordo-chat--session)
         ;; After a cancel the person has just seen the list, in the
         ;; question that kept it.
         (ordo-chat--queue-display
          :skip-summary (ordo-session-hold-queue ordo-chat--session)))))))

(defun ordo-chat--handle (event entry)
  "Update this buffer for session EVENT and ENTRY."
  (pcase event
    ((or 'entry-added 'entry-updated)
     ;; As agent-shell: a queued prompt joins the input ring when the
     ;; queue sends it, as the merged text, not when it was queued.
     (when (and (eq event 'entry-added)
                (eq (plist-get entry :type) 'user)
                (plist-get entry :queued))
       (comint-add-to-input-history (plist-get entry :text))
       (ordo-shell--write-input-ring-history ordo-shell--config))
     (ordo-chat--render entry))
    ('status-changed (ordo-chat--follow-status) (ordo-chat--follow-heartbeat))
    ('info-changed
     ;; As agent-shell on `current_mode_update' and on a `session/set_mode'
     ;; the agent agreed to: each echoes, the modes first listed do not.
     (when (eq entry 'mode)
       (message "Session mode: %s"
                (ordo-chat--mode-name
                 (plist-get (ordo-session-modes ordo-chat--session) :currentModeId))))
     (ordo-chat--draw-startup)
     ;; As agent-shell: slash commands fill their block whenever they
     ;; come.  Options and modes are listed once, at Ready; later changes
     ;; show in the header only.
     (when (or ordo-chat--ready
               (not (seq-empty-p (ordo-session-commands ordo-chat--session))))
       (ordo-chat--draw-commands))
     (ordo-chat--follow-title)
     (ordo-chat--update-header))
    ;; A crew member's or a delegate's buffer was opened for it, not by
    ;; the person, so it goes with the session unless they are looking at
    ;; it.  A session the person started keeps its buffer.
    ('ended
     (when (and (or (ordo-session-crew ordo-chat--session)
                    (and (fboundp 'ordo-native-tools-delegated-p)
                         (ordo-native-tools-delegated-p ordo-chat--session)))
                (not (get-buffer-window (current-buffer) t)))
       (let ((ordo-session--internal-kill t))
         (kill-buffer (current-buffer)))))))

(defun ordo-chat--buffer-name (session)
  "Return the chat buffer name for SESSION: its title, as the pane shows it."
  (format "*ordo: %s*" (ordo-session-title session)))

(defun ordo-chat--follow-title ()
  "Name this buffer after the session's title, as the pane shows it.
The agent can retitle a session, and `ordo-sessions-rename' does, so a
buffer opened before either would otherwise keep the name it was born
with."
  (let ((name (ordo-chat--buffer-name ordo-chat--session)))
    (unless (equal name (buffer-name))
      (ordo-shell-set-buffer-name (current-buffer) name))))

(defun ordo-chat--make-subscriber (buffer session)
  "Return the hook function that feeds BUFFER with events of SESSION."
  (lambda (changed event entry)
    (when (and (eq changed session) (buffer-live-p buffer))
      (condition-case err
          (with-current-buffer buffer (ordo-chat--handle event entry))
        (error (message "ordo-chat: %s: %s" (buffer-name buffer)
                        (error-message-string err)))))))

(defun ordo-chat--unsubscribe ()
  "Stop listening for events; the session lives on."
  (remove-hook 'ordo-session-events-functions ordo-chat--subscriber))

;;;; Commands

(defun ordo-chat--input-start ()
  "Return where the text typed at the prompt begins."
  (marker-position (cdr comint-last-prompt)))

(defun ordo-chat--input ()
  "Return the text typed at the prompt, trimmed, or nil when it is blank."
  (let ((text (string-trim (buffer-substring-no-properties
                            (ordo-chat--input-start) (point-max)))))
    (unless (string-empty-p text) text)))

(defun ordo-chat--expand-truncated-regions (prompt)
  "Return PROMPT with each `ordo-chat-region-id' span replaced by its full text.
As `agent-shell--expand-truncated-regions': a region quoted into the
prompt shows at most five lines, and the full text is what is sent."
  (ordo-with-work-buffer
    (insert prompt)
    (goto-char (point-min))
    (let (match)
      (while (setq match (text-property-search-forward
                          'ordo-chat-region-id nil (lambda (_ val) val)))
        (when-let* ((full-text (get-text-property (prop-match-beginning match)
                                                  'ordo-chat-region-text))
                    (beg (prop-match-beginning match)))
          (delete-region beg (prop-match-end match))
          (goto-char beg)
          (insert full-text))))
    (buffer-string)))

(defun ordo-chat--take-input (&optional busy)
  "Clear the prompt and return its text, or signal when it is blank.
Truncated regions in it are expanded.  `ordo-chat-before-send-hook' runs
first, and the text joins the input ring unless BUSY: a prompt queued or
steered mid-turn joins it only when the queue sends it, as agent-shell's."
  (unless (ordo-chat--input) (user-error "The prompt is empty"))
  (let ((text (string-trim
               (substring-no-properties
                (ordo-chat--expand-truncated-regions
                 (buffer-substring (ordo-chat--input-start) (point-max)))))))
    (ordo-chat--save-before-prompt)
    (run-hooks 'ordo-chat-before-send-hook)
    (unless busy
      (comint-add-to-input-history text)
      (ordo-shell--write-input-ring-history ordo-shell--config))
    (delete-region (ordo-chat--input-start) (point-max))
    text))

(defconst ordo-chat--builtins '("help" "clear" "config")
  "Inputs ordo-shell handles itself while idle, as shell-maker does.")

(defun ordo-chat--busy-p ()
  "Return non-nil while the session takes no prompt: it queues them.
As `shell-maker-busy' in agent-shell, which a permission request
waiting for its answer keeps busy too."
  (memq (ordo-session-status ordo-chat--session) '(starting working needs-you)))

(defun ordo-chat-send (&optional steer)
  "Send the prompt text to the session, as `agent-shell-submit'.
The session draws the prompt as its `user' entry.  While busy, the text
goes to `ordo-busy-submit-default-function', which queues it, or with a
prefix argument STEER to `ordo-busy-submit-override-function', which
steers.  STEER at an empty prompt mid-turn calls
`ordo-busy-submit-reroute-function', which offers to steer the last
queued prompt.

While idle, as with agent-shell's `shell-maker-submit', a blank prompt
and the inputs in `ordo-chat--builtins' go to `ordo-shell-submit' and are
not sent.  \"clear\" erases the buffer's text, not the session's entries:
an entry updated afterwards is drawn anew above the prompt.  While busy
they are queued like any prompt."
  (interactive "P")
  (let ((text (ordo-chat--input)))
    (cond ((ordo-chat--busy-p)
           (if text
               (ordo--busy-submit :prompt (ordo-chat--take-input t) :override steer)
             (when (and steer ordo-busy-submit-reroute-function)
               (funcall ordo-busy-submit-reroute-function))))
          ((and text (not (member text ordo-chat--builtins)))
           ;; Refused before the input is taken, so the typed text stays.
           (when (memq (ordo-session-status ordo-chat--session) '(done failed))
             (user-error "This session has no agent; open it from the sessions pane to resume it"))
           (ordo-session-send ordo-chat--session (ordo-chat--take-input)))
          (t
           (ordo-shell-submit)
           (when (equal text "clear")
             (maphash (lambda (_id marker) (set-marker marker nil)) ordo-chat--starts)
             (clrhash ordo-chat--starts)
             (clrhash ordo-chat--drawn)
             (setq ordo-chat--stale-bodies nil)
             (ordo-chat--cancel-stale-timer)
             ;; The cleared transcript is not the input's to bring back.
             (ordo-chat--reset-undo-history))))))

(defun ordo-chat-steer ()
  "Redirect the running turn with the prompt text, and clear the prompt.
As `agent-shell-submit-override': at an empty prompt mid-turn it offers
to steer the last queued prompt, and while idle it sends as RET does."
  (interactive)
  (ordo-chat-send '(4)))

(defun ordo-chat--interrupt ()
  "Cancel the session's turn, asking about its queue as agent-shell does.
agent-shell asks when a cancelled turn ends with prompts queued: yes
sends them as the next turn; no keeps them and shows how to resume or
remove them.  ordo asks as it cancels, since the session decides what
the turn end does with the queue.  With nothing running, the queue is
left alone."
  (let ((queue (ordo-session-queue ordo-chat--session)))
    (ordo-session-cancel
     ordo-chat--session
     (cond ((not (memq (ordo-session-status ordo-chat--session) '(working needs-you)))
            'continue)
           ((not queue) nil)
           ((y-or-n-p (format "%s

Continue?" (ordo-chat--queue-summary)))
            'continue)
           (t 'hold)))))

(defun ordo-chat-cancel ()
  "Cancel the session's running turn.
Prompts queued behind it are sent next or kept, as the person answers:
see `ordo-chat--interrupt'."
  (interactive)
  (ordo-chat--interrupt))

(defun ordo-chat--answer (choice)
  "Answer the head permission request with CHOICE."
  (ordo-session-answer ordo-chat--session choice))

(defun ordo-chat-allow () "Allow the requested action once." (interactive) (ordo-chat--answer 'allow))
(defun ordo-chat-always () "Allow the requested action from now on." (interactive) (ordo-chat--answer 'always))

(defun ordo-chat-deny ()
  "Deny the requested action and cancel the turn.
As agent-shell's Reject: the agent does not know why it was refused, so
the turn stops for the person to say."
  (interactive)
  (ordo-chat--answer 'deny)
  (ordo-chat--interrupt))

(defun ordo-chat--diffs-title (diffs)
  "Return a header-line title for DIFFS, as `agent-shell--diffs-title'.
The file name when DIFFS has a single entry, else \"N files\"."
  (cond ((null diffs) nil)
        ((= (length diffs) 1)
         (when-let* ((file (map-elt (car diffs) :file)))
           (file-name-nondirectory file)))
        (t (format "%d files" (length diffs)))))

(defun ordo-chat--diff-target ()
  "Return (ID . DIFFS) of the tool call at point, else of the pending request.
Point may be on the tool call's block or on its permission card."
  (let* ((qualified (map-elt (get-text-property (point) 'ordo-ui-state) :qualified-id))
         (id (and qualified
                  (string-match "\\`[^-]+-\\(?:permission-\\)?\\(.+\\)\\'" qualified)
                  (match-string 1 qualified)))
         (diffs (and id
                     (or (map-elt (ordo-chat--tool-call id) :diffs)
                         (when-let* ((entry (seq-find
                                             (lambda (e) (and (eq (plist-get e :type) 'tool)
                                                              (equal (plist-get e :toolCallId) id)))
                                             (ordo-session-entries ordo-chat--session))))
                           (ordo-chat--diff-infos entry))))))
    (if diffs
        (cons id diffs)
      (when-let* ((pair (cl-find-if (lambda (pair) (and (map-elt (cdr pair) :permission)
                                                        (map-elt (cdr pair) :diffs)))
                                    ordo-chat--tool-calls)))
        (cons (car pair) (map-elt (cdr pair) :diffs))))))

(defun ordo-chat-diff-view ()
  "Show the diffs of the tool call or permission card at point.
As agent-shell's permission diff viewer: while the tool call waits for
permission, accepting in the diff buffer allows it once and rejecting
denies it and cancels the turn, through `ordo-session-answer'; killing
the buffer asks which.  With point elsewhere, the pending request's
diffs are shown."
  (interactive)
  (let* ((target (or (ordo-chat--diff-target) (user-error "No diff to show")))
         (id (car target))
         (diffs (cdr target))
         (call (ordo-chat--tool-call id))
         (existing (map-elt call :diff-buffer)))
    (if (buffer-live-p existing)
        (pop-to-buffer existing '((display-buffer-reuse-window
                                   display-buffer-use-some-window
                                   display-buffer-same-window)))
      (let* ((chat (current-buffer))
             (pending (map-elt call :permission))
             (answer (lambda (choice)
                       (when (buffer-live-p chat)
                         (with-current-buffer chat
                           (if (eq choice 'allow) (ordo-chat-allow) (ordo-chat-deny))))))
             (buffer (ordo-diff
                      :diffs diffs
                      :title (ordo-chat--diffs-title diffs)
                      :on-accept (when pending
                                   (lambda () (interactive) (funcall answer 'allow)))
                      :on-reject (when pending
                                   (lambda ()
                                     (interactive)
                                     (when (y-or-n-p "Interrupt?")
                                       (funcall answer 'deny))))
                      :on-exit (when pending
                                 (lambda ()
                                   (pcase (condition-case nil
                                              (if (y-or-n-p "Accept changes?") 'allow 'deny)
                                            (quit nil))
                                     ('nil (message "Ignored"))
                                     (choice (funcall answer choice))))))))
        (when call
          (with-current-buffer chat
            (ordo-chat--save-tool-call id (list (cons :diff-buffer buffer)))))))))

(defun ordo-chat--resolve (choice)
  "Resolve the conflict at point with CHOICE."
  (if-let* ((id (get-text-property (point) 'ordo-entry-id)))
      (ordo-session-resolve-conflict ordo-chat--session id choice)
    (user-error "Not on a conflict")))

(defun ordo-chat-conflict-keep () "Keep the unsaved edits; the agent's write is refused." (interactive) (ordo-chat--resolve 'keep))
(defun ordo-chat-conflict-take () "Replace the buffer with the agent's text, and save it." (interactive) (ordo-chat--resolve 'take))
(defun ordo-chat-conflict-diff () "Show the buffer against the agent's text; the conflict stays open." (interactive) (ordo-chat--resolve 'diff))

;;;; Sending a region

(cl-defun ordo-chat--file-link (label file line-start line-end
                                     &key (face 'ordo-link) (hint "open file"))
  "Return LABEL as a link opening FILE at lines LINE-START to LINE-END.
As `agent-shell--make-file-link': FACE nil leaves LABEL's own face, and
HINT is echoed when the cursor enters the link."
  (ordo-chat--make-button
   :text label
   :boxed nil
   :action (lambda ()
             (interactive)
             (ordo-markdown-visit-file :file file :line-start line-start
                                      :line-end line-end))
   :properties (append (when face (list 'font-lock-face face 'face face))
                       (list 'cursor-sensor-functions
                             (list (lambda (_window _old-pos action)
                                     (when (eq action 'entered)
                                       (message "Press RET to %s" hint))))))))

(defun ordo-chat--substring-with-faces (start end)
  "Return the text from START to END with only its face properties."
  (let ((text (buffer-substring start end)))
    (set-text-properties 0 (length text) nil text)
    (dolist (prop '(face font-lock-face) text)
      (let ((pos start))
        (while (< pos end)
          (let ((next (next-single-property-change pos prop nil end)))
            (when-let* ((value (get-text-property pos prop)))
              (put-text-property (- pos start) (- next start) prop value text))
            (setq pos next)))))))

(defun ordo-chat--numbered-region (from to cap)
  "Return the lines from FROM to TO numbered, as agent-shell previews them.
Past CAP lines, the rest is behind an \"Expand...\" button."
  (save-excursion
    (let* ((first (line-number-at-pos from))
           (last (progn (goto-char to)
                        (when (and (bolp) (not (bobp))) (backward-char))
                        (line-number-at-pos)))
           (lines (progn
                    (goto-char (point-min))
                    (forward-line (1- first))
                    (cl-loop for n from first to last
                             collect (concat (format "   %d: " n)
                                             (ordo-chat--substring-with-faces
                                              (line-beginning-position)
                                              (line-end-position)))
                             do (forward-line 1)))))
      (if (<= (length lines) cap)
          (string-join lines "\n")
        (let ((full (string-join lines "\n"))
              (id (gensym "ordo-chat-region-")))
          (ordo--add-text-properties
           (concat (string-join (seq-take lines cap) "\n")
                   "\n\n   "
                   (ordo-chat--make-button
                    :text "Expand..."
                    :help "RET to expand"
                    :action (lambda ()
                              (interactive)
                              (save-excursion
                                (goto-char (point-min))
                                (when-let* ((match (text-property-search-forward
                                                    'ordo-chat-region-id id t))
                                            (inhibit-read-only t))
                                  (delete-region (prop-match-beginning match)
                                                 (prop-match-end match))
                                  (goto-char (prop-match-beginning match))
                                  (insert full))))))
           'ordo-chat-region-id id
           'ordo-chat-region-text full))))))

(defun ordo-chat--region-text (start end project)
  "Return the text from START to END as `agent-shell-send-region' sends it.
As `agent-shell--get-region-context': in a file buffer, a link labelled
with the file, relative to PROJECT when inside it, and its lines, then
the text numbered and capped at five lines, or with its faces and no
numbers when it is one line.  Elsewhere, the plain text."
  (let ((file (buffer-file-name)))
    (if (not file)
        (buffer-substring-no-properties start end)
      (let* ((first (line-number-at-pos start))
             (last (save-excursion
                     (goto-char end)
                     (when (and (bolp) (not (bobp))) (backward-char))
                     (line-number-at-pos)))
             (path (if (file-in-directory-p file project)
                       (file-relative-name file project)
                     file)))
        (concat (ordo-chat--file-link (if (= first last)
                                         (format "%s:%d" path first)
                                       (format "%s:%d-%d" path first last))
                                     file first last)
                "\n\n"
                (if (= (count-lines start end) 1)
                    (ordo-chat--substring-with-faces start end)
                  (ordo-chat--numbered-region start end 5)))))))

(defun ordo-chat--region-target ()
  "Return the chat buffer a region goes to.
The most recently used one whose session's project holds this buffer's
directory, else the most recently used one."
  (let ((chats (cl-remove-if-not (lambda (b) (eq (buffer-local-value 'major-mode b)
                                                 'ordo-chat-mode))
                                 (buffer-list))))
    (or (cl-find-if (lambda (b)
                      (file-in-directory-p
                       default-directory
                       (ordo-session-project (buffer-local-value 'ordo-chat--session b))))
                    chats)
        (car chats)
        (user-error "No ordo chat buffer"))))

;;;###autoload
(defun ordo-chat-send-region (start end)
  "Quote the text from START to END into a session's prompt.
As `agent-shell-send-region': nothing is sent, and the chat buffer is
shown with point after the text.  The session is the one
`ordo-chat--region-target' picks."
  (interactive (if (use-region-p)
                   (list (region-beginning) (region-end))
                 (user-error "No region selected")))
  (let* ((buffer (ordo-chat--region-target))
         (text (ordo-chat--region-text
                start end
                (ordo-session-project (buffer-local-value 'ordo-chat--session buffer)))))
    (deactivate-mark)
    (pop-to-buffer buffer)
    (goto-char (point-max))
    (insert "\n\n" text)))

;;;; Copying and yanking

(defun ordo-chat--filter-buffer-substring (start end &optional delete)
  "Return the text between START and END, adjusted for copying.
If DELETE is non-nil, delete the text between START and END.
As `agent-shell--filter-buffer-substring': every text property goes,
ordo-shell's hidden markers go, one \"> \" per line goes from text
`ordo-chat--block-quote' marked, and a collapsed fold indicator is
copied pointing down, since the body it hides is copied along with it.
START and END may be given in either order."
  (let* ((beg (min start end))
         (fin (max start end))
         (text (buffer-substring beg fin)))
    (when delete
      (delete-region beg fin))
    ;; Indicators carry `read-only', which travels with the text into the
    ;; temp buffer and would otherwise block `replace-match'.
    (when (string-search "▶" text)
      (setq text
            (with-temp-buffer
              (let ((inhibit-read-only t))
                (insert text)
                (goto-char (point-min))
                (while (search-forward "▶" nil t)
                  (when (eq (get-text-property (match-beginning 0) 'ordo-ui-section)
                            'indicator)
                    (replace-match "▼" t t)))
                (buffer-string)))))
    ;; Keyed on the property ordo-shell tags its markers with, so a
    ;; response that only mentions one keeps its words.
    (when (string-search "<ordo-shell-" text)
      (setq text (replace-regexp-in-string
                  (rx "<ordo-shell-" (+ (any "a-z-")) ">")
                  (lambda (match)
                    (if (get-text-property 0 'ordo-shell--marker match) "" match))
                  text nil t)))
    (substring-no-properties
     (replace-regexp-in-string
      (rx line-start "> ")
      (lambda (match)
        (if (get-text-property 0 'ordo-block-quote match) "" match))
      text nil t))))

(defcustom ordo-clipboard-image-handlers
  (list
   (list (cons :command "wl-paste")
         (cons :save (lambda (file-path)
                       (with-temp-buffer
                         (let* ((coding-system-for-read 'binary)
                                (exit-code (call-process "wl-paste" nil (list t nil) nil "--type" "image/png")))
                           (if (zerop exit-code)
                               (write-region nil nil file-path)
                             (error "Command wl-paste failed with exit code %d" exit-code)))))))
   (list (cons :command "pngpaste")
         (cons :save (lambda (file-path)
                       (let ((exit-code (call-process "pngpaste" nil nil nil file-path)))
                         (unless (zerop exit-code)
                           (error "Command pngpaste failed with exit code %d" exit-code))))))
   (list (cons :command "xclip")
         (cons :save (lambda (file-path)
                       (when-let* ((targets (and (eq (window-system) 'x)
                                                 (gui-get-selection 'CLIPBOARD 'TARGETS)))
                                   ((vectorp targets))
                                   ((not (seq-contains-p targets 'image/png))))
                         (error "No image/png in clipboard"))
                       (with-temp-buffer
                         (set-buffer-multibyte nil)
                         (let ((exit-code (call-process "xclip" nil t nil
                                                        "-selection" "clipboard"
                                                        "-t" "image/png" "-o")))
                           (unless (zerop exit-code)
                             (error "Command xclip failed with exit code %d" exit-code))
                           (write-region (point-min) (point-max) file-path nil 'silent))))))
   (list (cons :command "powershell")
         (cons :save (lambda (file-path)
                       (let ((exit-code (call-process "powershell" nil nil nil
                                                      "-Command"
                                                      (format "& {(Get-Clipboard -Format image).Save(%s)}"
                                                              (shell-quote-argument file-path)))))
                         (unless (zerop exit-code)
                           (error "Command powershell failed with exit code %d" exit-code)))))))
  "Handlers for saving clipboard images to a file.
As `agent-shell-clipboard-image-handlers'.  Each handler is an alist
with the following keys:

  :command  The executable name to look up via `executable-find'.
  :save     A function taking FILE-PATH that saves the clipboard
            image there, signaling an error on failure.

Handlers are tried in order.  The first whose :command is found
on the system is used."
  :type '(repeat (alist :key-type symbol :value-type sexp))
  :group 'ordo)

(defun ordo-chat--ensure-gitignore (project-root)
  "If .ordo/ is not ignored under PROJECT-ROOT, add it to .git/info/exclude.
As `agent-shell--ensure-gitignore' does for .agent-shell/."
  (condition-case nil
      (when-let* (((eq 'Git (vc-responsible-backend project-root t)))
                  (default-directory project-root)
                  ((not (zerop (process-file "git" nil nil nil
                                             "check-ignore" "-q" ".ordo"))))
                  ;; In a linked worktree git reads only the common dir's
                  ;; info/exclude; --git-path finds that file.
                  (exclude-file (with-temp-buffer
                                  (when (zerop (process-file
                                                "git" nil t nil "rev-parse"
                                                "--git-path" "info/exclude"))
                                    (expand-file-name
                                     (string-trim (buffer-string))
                                     project-root)))))
        (make-directory (file-name-directory exclude-file) t)
        (with-temp-buffer
          (when (file-exists-p exclude-file)
            (insert-file-contents exclude-file))
          (goto-char (point-max))
          (unless (bolp)
            (insert "\n"))
          (insert "/.ordo/\n")
          (write-region nil nil exclude-file)))
    (error nil)))

(defun ordo-chat--dot-subdir (subdir)
  "Return the project's .ordo/SUBDIR, creating it if needed.
As `agent-shell--dot-subdir': the files are in the project so the agent
can read them, and when the directory is first made, .ordo/ is added to
.git/info/exclude unless git already ignores it."
  (let* ((root (file-name-as-directory (ordo-session-project ordo-chat--session)))
         (dir (expand-file-name (file-name-concat ".ordo" subdir) root)))
    (unless (file-directory-p dir)
      (make-directory dir t)
      (ordo-chat--ensure-gitignore root))
    dir))

(cl-defun ordo-chat--save-clipboard-image (&key destination-dir no-error)
  "Save the clipboard image to DESTINATION-DIR and return its file.
When NO-ERROR is non-nil, return nil instead of signaling errors.
As `agent-shell--save-clipboard-image'; see `ordo-clipboard-image-handlers'."
  (unless destination-dir
    (error "Destination-dir is required"))
  (let* ((file-path (expand-file-name
                     (format "clipboard-%s.png" (format-time-string "%Y%m%d-%H%M%S"))
                     destination-dir))
         (handler (seq-find (lambda (h) (executable-find (map-elt h :command)))
                            ordo-clipboard-image-handlers)))
    (cond
     ((not handler)
      (unless no-error
        (error "No clipboard image utility found (tried: %s)"
               (mapconcat (lambda (h) (map-elt h :command))
                          ordo-clipboard-image-handlers ", "))))
     (t
      (condition-case err
          (funcall (map-elt handler :save) file-path)
        (error
         (unless no-error
           (signal (car err) (cdr err)))))
      (cond
       ((not (file-exists-p file-path))
        (unless no-error
          (error "Clipboard image file was not created")))
       ((zerop (file-attribute-size (file-attributes file-path)))
        (delete-file file-path)
        (unless no-error
          (error "No image found in clipboard")))
       (t
        file-path))))))

(defun ordo-chat--file-mention (path)
  "Return PATH as an @ mention, quoted when it holds whitespace.
As `agent-shell--file-mention'."
  (if (string-match-p "[[:space:]]" path)
      (format "@\"%s\"" path)
    (concat "@" path)))

(defun ordo-chat--files-context (files)
  "Return FILES as @ mentions for the prompt, images previewed.
As `agent-shell--get-files-context' with no agent directory."
  (mapconcat
   (lambda (file)
     (if-let* (((display-graphic-p))
               ((image-supported-file-p file))
               (image (create-image file nil nil :max-width 200)))
         (ordo-chat--file-link
          (propertize (ordo-chat--file-mention file)
                      'display image
                      'pointer 'hand
                      'ordo-context-image t
                      'modification-hooks
                      ;; Delete the whole image if any of it is deleted.
                      (list (lambda (edit-start edit-end)
                              (when-let* (((get-text-property edit-start 'ordo-context-image))
                                          (image-start (or (previous-single-property-change
                                                            (1+ edit-start) 'ordo-context-image)
                                                           (point-min)))
                                          (image-end (or (next-single-property-change
                                                          edit-start 'ordo-context-image)
                                                         (point-max)))
                                          (inhibit-modification-hooks t))
                                (when (> image-end edit-end)
                                  (delete-region edit-end image-end))
                                (when (< image-start edit-start)
                                  (delete-region image-start edit-start))))))
          file nil nil :face nil :hint "open image")
       (ordo-chat--file-link (propertize (ordo-chat--file-mention file) 'pointer 'hand)
                            file nil nil)))
   files "\n\n"))

;; Inherit yank's `delete-selection' property so `delete-selection-mode'
;; replaces the active region on paste.
(put 'ordo-chat-yank-dwim 'delete-selection 'yank)
(defun ordo-chat-yank-dwim (&optional arg)
  "Yank, or paste the clipboard's image into the prompt.
As `agent-shell-yank-dwim': an image is saved under the project's
.ordo/screenshots/ and its @ mention is added to the prompt.  Otherwise
`yank' runs with ARG as usual.  See `ordo-clipboard-image-handlers'."
  (interactive "*P")
  (if-let* (((window-system))
            (dir (ordo-chat--dot-subdir "screenshots"))
            (image (ordo-chat--save-clipboard-image :destination-dir dir :no-error t)))
      (let ((inhibit-read-only t))
        (save-excursion
          (goto-char (point-max))
          (insert "\n\n" (ordo-chat--files-context (list image)))))
    (yank arg)))

;;;; Single-key commands

(defun ordo-chat--typing-at-prompt-p ()
  "Return non-nil when a character key was typed at the live prompt.
As `agent-shell--typing-at-prompt-p': the single-letter keys type there,
and act anywhere else in the buffer."
  (and (ordo-chat--live-prompt-p)
       (>= (point) (ordo-chat--input-start))
       (integerp last-command-event)
       (> (length (this-command-keys-vector)) 0)
       (eq (key-binding (this-command-keys-vector)) this-command)))

(defun ordo-chat--block-quote (text)
  "Return TEXT with each line prefixed by \"> \", displayed as a bar.
As `agent-shell--block-quote'."
  (let* ((bar (propertize "▌" 'face 'ordo-markdown-blockquote))
         (wrap (propertize "▌ " 'face 'ordo-markdown-blockquote))
         (rendered (concat "> " (replace-regexp-in-string (rx "\n") "\n> " text)))
         (pos 0))
    (add-text-properties 0 (length rendered)
                         (list 'wrap-prefix wrap
                               'face 'ordo-markdown-blockquote
                               'font-lock-face 'ordo-markdown-blockquote
                               'ordo-block-quote t)
                         rendered)
    (while (string-match (rx line-start ">") rendered pos)
      (put-text-property (match-beginning 0) (match-end 0) 'display bar rendered)
      (setq pos (match-end 0)))
    rendered))

(defun ordo-chat-quote-region ()
  "Quote the active region into the prompt, as `agent-shell-quote-region'.
At the prompt, or with no region, the key types itself.  The mark is
left where point was."
  (interactive nil ordo-chat-mode)
  (if (or (ordo-chat--typing-at-prompt-p)
          (ordo-shell-point-at-last-prompt-p)
          (not (region-active-p)))
      (self-insert-command 1)
    ;; ordo's prompt stays live for the whole turn, so agent-shell's
    ;; fallback for a shell without one, the prompt queue, is not needed.
    (let ((quoted (ordo-chat--block-quote
                   (string-trim (buffer-substring-no-properties
                                 (region-beginning) (region-end))))))
      (deactivate-mark)
      (push-mark nil t)
      (let ((inhibit-read-only t))
        (goto-char (point-max))
        (insert "\n\n" quoted "\n\n")))))

(defun ordo-chat-image-scale-increase ()
  "Widen the image at point, or every image.
As `agent-shell-image-scale-increase': at the prompt the key types itself."
  (interactive nil ordo-chat-mode)
  (if (ordo-chat--typing-at-prompt-p)
      (self-insert-command 1)
    (ordo-markdown-image-scale-increase)))

(defun ordo-chat-image-scale-decrease ()
  "Narrow the image at point, or every image.
As `agent-shell-image-scale-decrease': at the prompt the key types itself."
  (interactive nil ordo-chat-mode)
  (if (ordo-chat--typing-at-prompt-p)
      (self-insert-command 1)
    (ordo-markdown-image-scale-decrease)))

(defun ordo-chat-image-scale-reset ()
  "Reset image sizes, as `agent-shell-image-scale-reset'.
At the prompt the key types itself."
  (interactive nil ordo-chat-mode)
  (if (ordo-chat--typing-at-prompt-p)
      (self-insert-command 1)
    (ordo-markdown-image-scale-reset)))

(setq ordo-markdown-image-scale-increase-command #'ordo-chat-image-scale-increase
      ordo-markdown-image-scale-decrease-command #'ordo-chat-image-scale-decrease
      ordo-markdown-image-scale-reset-command #'ordo-chat-image-scale-reset)

(defun ordo-chat-other-buffer ()
  "Switch to another session's chat buffer.
agent-shell's key switches between a shell and its viewport; ordo has no
viewport, so it reads another ordo chat buffer, the most recent first."
  (interactive)
  (let ((others (mapcar #'buffer-name
                        (seq-filter (lambda (b)
                                      (and (not (eq b (current-buffer)))
                                           (eq (buffer-local-value 'major-mode b)
                                               'ordo-chat-mode)))
                                    (buffer-list)))))
    (unless others
      (user-error "No other ordo chat buffer"))
    (switch-to-buffer (completing-read "ordo chat: " others nil t nil nil (car others)))))

;;;; Motion

(defun ordo--prompt-face-p (value)
  "Return non-nil when a `font-lock-face' VALUE marks a prompt.
As `agent-shell--prompt-face-p': a live prompt carries
`comint-highlight-prompt', a drawn one may carry it repeated."
  (let ((faces (if (listp value) value (list value))))
    (or (memq 'comint-highlight-prompt faces)
        (memq 'ordo-prompt faces))))

(defun ordo-chat-next-permission-button ()
  "Jump to the next permission button, as `agent-shell-next-permission-button'."
  (interactive nil ordo-chat-mode)
  (when-let* ((found (save-mark-and-excursion
                       (when (get-text-property (point) 'ordo-chat-permission-button)
                         (when-let* ((next-change (next-single-property-change
                                                   (point) 'ordo-chat-permission-button)))
                           (goto-char next-change)))
                       (when-let* ((next (text-property-search-forward
                                          'ordo-chat-permission-button t t)))
                         (prop-match-beginning next)))))
    (deactivate-mark)
    (goto-char found)
    found))

(defun ordo-chat-previous-permission-button ()
  "Jump to the previous permission button, as agent-shell's."
  (interactive nil ordo-chat-mode)
  (when-let* ((found (save-mark-and-excursion
                       (when (get-text-property (point) 'ordo-chat-permission-button)
                         (when-let* ((prev-change (previous-single-property-change
                                                   (point) 'ordo-chat-permission-button)))
                           (goto-char prev-change)))
                       (when-let* ((prev (text-property-search-backward
                                          'ordo-chat-permission-button t t)))
                         (prop-match-beginning prev)))))
    (deactivate-mark)
    (goto-char found)
    found))

(defun ordo-chat-jump-to-latest-permission-button-row ()
  "Jump to the latest permission button row.
As `agent-shell-jump-to-latest-permission-button-row': point goes to
the first button of the latest row, in every window showing the buffer.
Returns non-nil if a permission button was found, nil otherwise."
  (interactive nil ordo-chat-mode)
  (when-let* ((found (save-mark-and-excursion
                       (goto-char (point-max))
                       (ordo-chat-previous-permission-button))))
    (deactivate-mark)
    (let ((target (save-excursion
                    (goto-char found)
                    (beginning-of-line)
                    (ordo-chat-next-permission-button)
                    (point))))
      (goto-char target)
      (dolist (window (get-buffer-window-list (current-buffer) nil t))
        (set-window-point window target)))
    t))

(defun ordo-chat--item-positions (backward)
  "Return the candidate positions of the next item, or the previous if BACKWARD.
As `agent-shell-next-item': prompts, blocks, permission buttons,
images, links, source blocks, blockquotes and table cells.  ordo has no
elicitation forms, so agent-shell's form fields are not among them."
  (delq nil
        (list (save-mark-and-excursion
                (when (comint-next-prompt (if backward -1 1))
                  (point)))
              (save-mark-and-excursion
                (if backward (ordo-ui-backward-block) (ordo-ui-forward-block)))
              (save-mark-and-excursion
                (if backward
                    (ordo-chat-previous-permission-button)
                  (ordo-chat-next-permission-button)))
              (save-mark-and-excursion
                (if backward
                    (ordo-markdown--previous-visible-image)
                  (ordo-markdown--next-visible-image)))
              (save-mark-and-excursion
                (if backward
                    (ordo-markdown--previous-visible-link)
                  (ordo-markdown--next-visible-link)))
              (save-mark-and-excursion
                (if backward
                    (ordo-markdown--previous-visible-source-block)
                  (ordo-markdown--next-visible-source-block)))
              (save-mark-and-excursion
                (if backward
                    (ordo-markdown--previous-visible-blockquote)
                  (ordo-markdown--next-visible-blockquote)))
              (save-mark-and-excursion
                (ordo-markdown--search-visible
                 :property 'ordo-markdown-table-cell-start
                 :backwards backward)))))

(defun ordo-chat--goto-item (backward leave-table)
  "Move to the next item, or the previous if BACKWARD, as agent-shell.
LEAVE-TABLE first moves past the table point is in."
  (if (ordo-chat--typing-at-prompt-p)
      (self-insert-command 1)
    (when-let* ((leave-table)
                (table (ordo-markdown-table-at (point))))
      (goto-char (map-elt table (if backward :start :end))))
    (let* ((current-pos (point))
           (prompt-pos (save-mark-and-excursion
                         (when (comint-next-prompt (if backward -1 1))
                           (point))))
           (positions (seq-filter (lambda (position)
                                    (if backward (< position current-pos) (> position current-pos)))
                                  (seq-map (lambda (position)
                                             (ordo-markdown-table--entry-position
                                              :position position :from current-pos))
                                           (ordo-chat--item-positions backward))))
           (next-pos (when positions
                       (if backward (seq-max positions) (seq-min positions)))))
      (when next-pos
        (deactivate-mark)
        (goto-char next-pos)
        (when (eq next-pos prompt-pos)
          (comint-skip-prompt))))))

(defun ordo-chat-next-item (&optional leave-table)
  "Go to the next item, as `agent-shell-next-item'.
Could be a prompt, an expandable item, a permission button, a displayed
image, a rendered link, a source block, a blockquote, or a rendered
markdown table, entered at its first cell and walked a cell at a time.
With prefix LEAVE-TABLE, carry on from the end of the table point is
in.  At the prompt, a character key types itself."
  (interactive "P" ordo-chat-mode)
  (ordo-chat--goto-item nil leave-table))

(defun ordo-chat-previous-item (&optional leave-table)
  "Go to the previous item, as `agent-shell-previous-item'.
With prefix LEAVE-TABLE, carry on from the start of the table point is
in.  At the prompt, a character key types itself."
  (interactive "P" ordo-chat-mode)
  (ordo-chat--goto-item t leave-table))

(defun ordo-chat-backward-up-item ()
  "Go to the first cell of the table point is in, else `backward-up-list'.
As `agent-shell-backward-up-item'."
  (interactive nil ordo-chat-mode)
  (if-let* ((position (ordo-markdown-table--first-cell (point))))
      (goto-char position)
    (call-interactively #'backward-up-list)))

;;;; What the copied queue and completion files call

(defun ordo--shell-buffer (&rest _)
  "Return the chat buffer a queue command acts on, as `agent-shell--shell-buffer'.
The current buffer when it is one, else `ordo-chat--region-target''s."
  (if (derived-mode-p 'ordo-chat-mode)
      (current-buffer)
    (ordo-chat--region-target)))

(defun ordo-buffers ()
  "Return the live chat buffers, as `agent-shell-buffers'."
  (seq-filter (lambda (b) (eq (buffer-local-value 'major-mode b) 'ordo-chat-mode))
              (buffer-list)))

(defun ordo--echo (format-string &rest args)
  "Echo FORMAT-STRING and ARGS without logging, as `agent-shell--echo'."
  (let ((message-log-max nil))
    (apply #'message format-string args)))

(defun ordo-chat--submit (text)
  "Send TEXT now, as a prompt submitted at the prompt is: it joins the ring."
  (comint-add-to-input-history text)
  (ordo-shell--write-input-ring-history ordo-shell--config)
  (ordo-session-send ordo-chat--session text))

(declare-function projectile-project-p "projectile")
(declare-function projectile-current-project-files "projectile")

(defun ordo--project-files ()
  "Return the session project's files, as `agent-shell--project-files'."
  (let ((default-directory (file-name-as-directory
                            (ordo-session-project ordo-chat--session))))
    (cond
     ((and (boundp 'projectile-mode)
           projectile-mode
           (projectile-project-p))
      (let ((root (file-name-as-directory (expand-file-name (projectile-project-root)))))
        (mapcar (lambda (f) (string-remove-prefix root f))
                (projectile-current-project-files))))
     ((fboundp 'project-current)
      (when-let* ((proj (project-current))
                  (root (file-name-as-directory (expand-file-name (project-root proj)))))
        (mapcar (lambda (f) (string-remove-prefix root f))
                (project-files proj))))
     (t nil))))

(setq ordo-diff-interrupt-command #'ordo-chat-cancel)

;;;; The mode

(defvar-keymap ordo-chat-mode-map
  :parent ordo-shell-mode-map
  :doc "Keys of the session buffer, as `agent-shell-mode-map'.
C-c C-p opens ordo's permission menu, C-c C-e answers a pending
question."
  "TAB" #'ordo-chat-next-item
  "<backtab>" #'ordo-chat-previous-item
  "n" #'ordo-chat-next-item
  "p" #'ordo-chat-previous-item
  "C-M-u" #'ordo-chat-backward-up-item
  "r" #'ordo-chat-quote-region
  "+" #'ordo-chat-image-scale-increase
  "-" #'ordo-chat-image-scale-decrease
  "0" #'ordo-chat-image-scale-reset
  "C-<tab>" #'ordo-chat-cycle-mode
  "C-c C-c" #'ordo-chat-cancel
  "C-c C-m" #'ordo-chat-set-mode
  "C-c C-v" #'ordo-chat-set-model
  "C-c C-t" #'ordo-chat-set-thought-level
  "C-c C-o" #'ordo-chat-other-buffer
  "C-c C-s" #'ordo-chat-set-config-option
  "C-c C-p" #'ordo-chat-permission-menu-open
  "C-c C-e" #'ordo-chat-elicit-answer
  "C-c C-l" #'ordo-chat-login
  "<remap> <yank>" #'ordo-chat-yank-dwim
  "<remap> <comint-send-input>" #'ordo-chat-send
  "<remap> <comint-delchar-or-maybe-eof>" #'delete-char
  "<remap> <comint-history-isearch-backward-regexp>" #'ordo-shell-search-history
  "M-RET" #'ordo-chat-steer
  "M-<return>" #'ordo-chat-steer)

(defconst ordo-chat--shell-name "ordo-chat"
  "The ordo-shell config name: it names `ordo-chat-mode' and its map.")

;; RET is `ordo-chat-send', so no input reaches ordo-shell's `execute-command'.
(ordo-shell-define-major-mode (make-ordo-shell-config :name ordo-chat--shell-name)
                             ordo-chat-mode-map)
(declare-function ordo-chat-mode "ordo-chat")
(declare-function ordo-native-tools-delegated-p "ordo-native-tools" (session))

(defun ordo-chat--prompt (backend-name)
  "Return the prompt for a backend named BACKEND-NAME, as agent-shell's.
\"claude\" gives \"Claude> \" and \"openrouter\" gives \"Openrouter> \"."
  (concat (capitalize backend-name) "> "))

;;;; Entry points

(defun ordo-chat-buffer (session)
  "Return the live chat buffer of SESSION, or nil."
  (cl-find-if (lambda (b) (eq (buffer-local-value 'ordo-chat--session b) session))
              (buffer-list)))

(defun ordo-chat-draft-p (session)
  "Return non-nil when SESSION's chat buffer holds unsent prompt text."
  (when-let* ((buffer (ordo-chat-buffer session)))
    (with-current-buffer buffer (and (ordo-chat--input) t))))

(defun ordo-chat-open (session)
  "Return SESSION's chat buffer, creating it and drawing its entries first.
A buffer that fails to draw is killed, so the next call starts afresh
rather than return it half made."
  (or (ordo-chat-buffer session)
      (ordo-chat--make-buffer session)))

(defun ordo-chat--make-buffer (session)
  "Return a new chat buffer of SESSION, its entries drawn."
  (let ((buffer (generate-new-buffer (ordo-chat--buffer-name session)))
        (made nil))
    (unwind-protect
        (with-current-buffer buffer
          (ordo-chat--set-up-buffer session)
          (setq made t)
          buffer)
      (unless made
        (let ((ordo-session--internal-kill t))
          (kill-buffer buffer))))))

(defun ordo-chat--stop-following ()
  "Stop this buffer's subscription, its heartbeat and its stale-body timer.
For `kill-buffer-hook', and for `change-major-mode-hook': another major
mode drops the buffer's state and its local hooks, and the subscriber on
the global hook would outlive both."
  (ordo-chat--unsubscribe)
  (ordo-chat--stop-heartbeat)
  (when ordo-chat--stale-timer
    (cancel-timer ordo-chat--stale-timer)))

(defun ordo-chat--set-up-buffer (session)
  "Make the current, new buffer the chat buffer of SESSION."
  (ordo-chat-mode)
  (let ((prompt (ordo-chat--prompt
                 (ordo-backend-name (ordo-session-backend session)))))
    (setq-local ordo-shell--buffer-name-override (buffer-name)
                ordo-shell-prompt-before-killing-buffer nil
                ;; ordo scrolls by itself.  comint's `recenter' comes after
                ;; it drops the old prompt, and on Neomacs it can signal,
                ;; which would leave the buffer without a prompt.
                comint-scroll-show-maximum-output nil)
    (ordo-shell--initialize (make-ordo-shell-config
                            :name ordo-chat--shell-name
                            :prompt prompt
                            :prompt-regexp (regexp-quote prompt))))
  ;; As agent-shell: the prompt ordo-shell printed goes, and the
  ;; prompt comes back after its hidden failed-command marker.
  (let ((inhibit-read-only t))
    (erase-buffer))
  (set-marker (process-mark (ordo-shell--process)) (point-max))
  ;; As agent-shell, whose buffer runs in its cwd.  Only a directory
  ;; that exists: processes started here (diff, git) need one.
  (let ((project (file-name-as-directory (ordo-session-project session))))
    (when (file-directory-p project)
      (setq default-directory project)))
  (setq ordo-chat--session session
        ordo-chat--starts (make-hash-table)
        ordo-chat--drawn (make-hash-table))
  ;; Before anything is drawn, so a buffer killed for failing to
  ;; draw leaves no timer behind.
  (add-hook 'kill-buffer-hook #'ordo-chat--stop-following nil t)
  (add-hook 'change-major-mode-hook #'ordo-chat--stop-following nil t)
  (ordo-ui-mode +1)
  (setq-local filter-buffer-substring-function #'ordo-chat--filter-buffer-substring)
  (setq-local beginning-of-defun-function #'ordo--beginning-of-block)
  (setq-local end-of-defun-function #'ordo--end-of-block)
  (setq-local mode-line-misc-info
              (append mode-line-misc-info '((:eval (ordo-chat--mode-line-cost)))))
  (ordo-chat-completion--setup)
  ;; The queue outlives the buffer, in the session, but not Emacs.
  (add-hook 'kill-emacs-query-functions #'ordo-chat--queue-confirm-kill-emacs)
  (add-hook 'ordo-ui-post-expand-fragment-at-point-hook
            #'ordo-chat--render-markdown nil t)
  (ordo-shell-finish-output :config ordo-shell--config :success nil)
  (let ((ordo-shell-inhibit-auto-scroll t)
        (status (ordo-session-status session)))
    (ordo-chat--draw-startup)
    (unless (eq status 'starting)
      ;; Draws every entry, with all it holds.
      (ordo-chat--bootstrap-done status))
    (unless (memq status '(starting working needs-you))
      (ordo-chat--turn-over)))
  (setq ordo-shell--busy (eq (ordo-session-status session) 'working))
  (ordo-chat--update-header)
  (ordo-chat--follow-heartbeat)
  (setq ordo-chat--subscriber (ordo-chat--make-subscriber (current-buffer) session))
  (add-hook 'ordo-session-events-functions ordo-chat--subscriber)
  (set-buffer-modified-p nil)
  (goto-char (point-max))
  (ordo-chat--reset-undo-history))

(provide 'ordo-chat)
;;; ordo-chat.el ends here
