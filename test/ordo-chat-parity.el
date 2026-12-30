;;; ordo-chat-parity.el --- golden capture of ordo's chat buffer -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; Helpers for the chat parity tests.  A scenario in test/fixtures/chat/
;; is a `fake-acp-agent' scenario (see test/fake-acp-agent.el) with more
;; keys: :prompt, the text the test sends, if any; :default-mode, the
;; session mode set at startup; :resume, to resume session "fake-1"
;; through `session/load'; :restore-verbosity, agent-shell's and ordo's
;; restore verbosity, `minimal' when absent; :queue, a prompt typed and
;; submitted while the first turn runs, which queues it, after which the
;; capture waits for every turn in :turns.  A scenario whose `session/new' fails
;; (:new-error) is captured once the error is shown.  The scenario `permission'
;; answers each permission request with its `allow_once' option; its
;; golden `permission-pending' is the buffer just before that answer.
;;
;; A scenario with :native t is a `fake-openai-server' scenario instead,
;; played by a native session on provider "fake" with model m1.  Its
;; :files, an alist of (PATH . TEXT), are written into the project first.
;; `native-permission' answers its permission as `permission' does, and
;; its golden `native-permission-pending' is the buffer before the answer.
;;
;; `ordo-chat-parity-ordo' plays a scenario through ordo's chat buffer and
;; returns the buffer as `ordo-chat-parity-normalize' describes;
;; test/golden/chat/NAME.eld holds that value for each scenario.  The
;; goldens were first captured from agent-shell, so face names are still
;; spelled as agent-shell's (see `ordo-chat-parity--upstream-face').  To
;; regenerate every golden after a deliberate change:
;;
;;   emacs -Q -batch -L . -L test -l test/ordo-chat-parity.el \
;;     -f ordo-chat-parity-write-goldens

;;; Code:

(require 'cl-lib)
(require 'map)
(require 'seq)
(require 'subr-x)
(require 'ordo-test-helpers)

(defconst ordo-chat-parity--dir
  (file-name-directory (or load-file-name buffer-file-name))
  "The test directory.")

(defconst ordo-chat-parity-scenarios
  '("message" "thought" "tools" "edit-diff" "plan" "permission" "error"
    "usage" "image" "options" "models" "stop-reason" "default-mode"
    "default-mode-refused" "load" "load-full" "load-default-mode" "start-failed"
    "queue" "queue-drain"
    "native-message" "native-thought" "native-tools" "native-edit-diff"
    "native-permission" "native-error")
  "Every scenario in test/fixtures/chat/, by name.")

(defconst ordo-chat-parity-goldens
  (append ordo-chat-parity-scenarios '("permission-pending" "native-permission-pending"))
  "Every golden in test/golden/chat/, by name.
Each is named after its scenario, except the two `-pending' ones.")

(defun ordo-chat-parity-scenario-file (name)
  "Return the file of scenario NAME."
  (expand-file-name (format "fixtures/chat/%s.eld" name) ordo-chat-parity--dir))

(defun ordo-chat-parity--golden-file (name)
  (expand-file-name (format "golden/chat/%s.eld" name) ordo-chat-parity--dir))

(defun ordo-chat-parity-read-golden (name)
  "Return the golden plist of scenario NAME."
  (with-temp-buffer
    (insert-file-contents (ordo-chat-parity--golden-file name))
    (read (current-buffer))))

;;;; Normalization

(defconst ordo-chat-parity--replacements
  `(("fake-1" . "SID")
    ;; The capture's scratch directory, which holds agent-shell's cache.
    (,(concat (regexp-quote (file-name-as-directory temporary-file-directory))
              "ordo-parity[^/]*")
     . "TMP")
    ;; ISO dates, with or without a time and a zone.
    ("[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\([T ][0-9]\\{2\\}:[0-9]\\{2\\}\\(:[0-9]\\{2\\}\\(\\.[0-9]+\\)?\\)?\\(Z\\|[+-][0-9]\\{2\\}:?[0-9]\\{2\\}\\)?\\)?" . "TS")
    ;; Elapsed times such as 1.2s, 350ms, 3m 4s or 1h2m.
    ("\\_<\\([0-9]+\\(\\.[0-9]+\\)?\\(ms\\|[hms]\\)\\)\\( ?[0-9]+\\(\\.[0-9]+\\)?\\(ms\\|[hms]\\)\\)*\\_>" . "DUR"))
  "Regexps of volatile text and what `ordo-chat-parity-normalize' puts there.")

(defun ordo-chat-parity--face-at (pos)
  "Return the face at POS: `face' and `font-lock-face' when both differ."
  (let ((face (get-text-property pos 'face))
        (flf (get-text-property pos 'font-lock-face)))
    (cond ((null flf) face)
          ((or (null face) (equal face flf)) flf)
          (t (list face flf)))))

(defun ordo-chat-parity--batch-mode-line (format)
  "Return FORMAT, a mode line construct, as text, for batch Emacs.
`format-mode-line' returns \"\" when `noninteractive'."
  ;; ponytail: covers strings, symbols, (:eval FORM) and lists of these,
  ;; with %% as the only %-construct; agent-shell's text header uses no
  ;; more.  Extend here if a header grows other constructs.
  (pcase format
    ((pred stringp) (string-replace "%%" "%" format))
    ((pred null) "")
    ((pred symbolp) (ordo-chat-parity--batch-mode-line (symbol-value format)))
    (`(:eval ,form) (ordo-chat-parity--batch-mode-line (eval form t)))
    ((pred consp) (mapconcat #'ordo-chat-parity--batch-mode-line format ""))
    (_ "")))

(defun ordo-chat-parity--normalize-string (string)
  "Return STRING normalized as `ordo-chat-parity-normalize' says."
  (dolist (r ordo-chat-parity--replacements string)
    (setq string (replace-regexp-in-string (car r) (cdr r) string t t))))

(defun ordo-chat-parity--runs (props value-at)
  "Return the runs (START END VALUE) of the current buffer.
A run ends at each change of a property in PROPS.  VALUE-AT returns the
value at a position; runs whose value is nil are left out.  START and
END count from 0."
  (let ((pos (point-min)) runs)
    (while (< pos (point-max))
      (let ((next (apply #'min (mapcar (lambda (p)
                                         (next-single-property-change
                                          pos p nil (point-max)))
                                       props)))
            (value (funcall value-at pos)))
        (when value
          (push (list (1- pos) (1- next) value) runs))
        (setq pos next)))
    (nreverse runs)))

(defun ordo-chat-parity-visible-markers (buffer)
  "Return the ordo-shell or shell-maker marker texts in BUFFER that show.
A marker is text such as <ordo-shell-end-of-prompt>; ruling R9 lets the
normalizer rename them only while every character of each is invisible."
  (with-current-buffer buffer
    (save-excursion
      (save-restriction
        (widen)
        (goto-char (point-min))
        (let (visible)
          (while (re-search-forward "<\\(ordo-shell\\|shell-maker\\)-[a-z-]+>" nil t)
            (unless (cl-loop for pos from (match-beginning 0) below (match-end 0)
                             always (invisible-p pos))
              (push (match-string-no-properties 0) visible)))
          (nreverse visible))))))

(defun ordo-chat-parity-normalize (buffer &optional extra)
  "Return BUFFER as (:text TEXT :faces RUNS :invisible FOLDS :header HEADER).
EXTRA is a list of (REGEXP . REPLACEMENT) applied before the others.
TEXT is the whole buffer text and HEADER the shown header line, both
with session ids, ISO timestamps, durations, BUFFER's name and the
capture's scratch directory replaced by SID, TS, DUR, BUF and TMP.
RUNS is a list of (START END FACE), one per stretch of the normalized
text over which the `face' and `font-lock-face' properties do not
change and are not both nil.  FOLDS is a list of (START END VALUE),
one per stretch over which `invisible', from text or an overlay, has
the non-nil VALUE."
  (let ((name (buffer-name buffer))
        (header (with-current-buffer buffer
                  (and header-line-format
                       (substring-no-properties
                        (if noninteractive
                            (ordo-chat-parity--batch-mode-line header-line-format)
                          (format-mode-line header-line-format nil nil buffer))))))
        text faces folds)
    (with-temp-buffer
      (setq-local inhibit-read-only t)  ; the copied text keeps `read-only'
      (insert (with-current-buffer buffer
                (save-restriction (widen) (buffer-string))))
      ;; Overlay folds become text properties, so they move with the
      ;; text when normalization below changes its length.
      (dolist (o (with-current-buffer buffer
                   (overlays-in (point-min) (point-max))))
        (when-let* ((value (overlay-get o 'invisible)))
          (put-text-property (overlay-start o) (overlay-end o) 'invisible value)))
      ;; ordo-shell's hidden markers are shell-maker's, renamed (ruling
      ;; R9); `ordo-chat-parity-visible-markers' checks they stay hidden.
      ;; The new spelling keeps the old one's properties.
      (goto-char (point-min))
      (while (search-forward "<ordo-shell-" nil t)
        (let ((start (match-beginning 0))
              (props (text-properties-at (match-beginning 0))))
          (replace-match "<shell-maker-" t t)
          (set-text-properties start (point) props)))
      ;; `replace-match' keeps the properties of the text it replaces.
      (dolist (r (append extra (list (cons (regexp-quote name) "BUF"))
                         ordo-chat-parity--replacements))
        (goto-char (point-min))
        (while (re-search-forward (car r) nil t)
          (replace-match (cdr r) t t)))
      (setq text (buffer-substring-no-properties (point-min) (point-max)))
      (setq faces (ordo-chat-parity--runs '(face font-lock-face)
                                         #'ordo-chat-parity--face-at)
            folds (ordo-chat-parity--runs '(invisible)
                                         (lambda (pos) (get-text-property pos 'invisible)))))
    (list :text text
          :faces faces
          :invisible folds
          :header (and header
                       (ordo-chat-parity--normalize-string
                        (replace-regexp-in-string (regexp-quote name) "BUF" header t t))))))

(defun ordo-chat-parity--wait (pred what &optional timeout)
  "Run process output until PRED is non-nil; signal naming WHAT after TIMEOUT."
  (let ((deadline (+ (float-time) (or timeout 20))))
    (while (not (funcall pred))
      (when (> (float-time) deadline)
        (error "Timed out waiting for %s" what))
      (accept-process-output nil 0.05))))

;;;; ordo

(defvar ordo-session-directory)
(defvar ordo-session-default-modes)
(defvar ordo-chat-session-restore-verbosity)
(defvar ordo-shell-root-path)
(defvar ordo-session-events-functions)
(declare-function ordo-chat-open "ordo-chat")
(declare-function ordo-chat-send "ordo-chat")
(declare-function ordo-chat-allow "ordo-chat")
(declare-function ordo-session-create "ordo-session")
(declare-function ordo-session-status "ordo-session")
(declare-function ordo-backend-start "ordo-session")
(declare-function ordo-backend-resume "ordo-session")
(declare-function make-ordo-acp-backend "ordo-acp")
(declare-function make-ordo-native-backend "ordo-native")
(declare-function fake-openai-start "fake-openai-server")
(declare-function fake-openai-stop "fake-openai-server")
(declare-function fake-openai-url "fake-openai-server")
(defvar ordo-session-providers)

(defun ordo-chat-parity--stop-agent (session)
  "Stop SESSION's agent process, if it runs."
  (when-let* ((p (plist-get (ordo-session-state session) :process)))
    (set-process-sentinel p #'ignore)
    (delete-process p)))

(cl-defun ordo-chat-parity-ordo (scenario &key file resume reopen)
  "Play SCENARIO through ordo's chat buffer; return it normalized.
Scenarios `permission-pending' and `native-permission-pending' return
the buffer just before the permission answer.  FILE, when given, is the scenario file to play instead of SCENARIO's own.
RESUME resumes the session through `session/load' and sends no prompt.
REOPEN kills the chat buffer once the turn is over and returns a new
one, drawn from the session's entries.

The chat is captured as agent-shell's is, in batch without font-lock.
ordo caches images under `ordo-session-directory', so that directory's
image cache is renamed to agent-shell's in the text."
  (require 'ordo-chat)
  (require 'ordo-acp)
  (let* ((pending-p (member scenario '("permission-pending" "native-permission-pending")))
         (scenario (if pending-p (string-remove-suffix "-pending" scenario) scenario))
         (file (or file (ordo-chat-parity-scenario-file scenario)))
         (plist (with-temp-buffer (insert-file-contents file)
                                  (read (current-buffer))))
         (prompt (plist-get plist :prompt))
         (queue (plist-get plist :queue))
         (turns (length (plist-get plist :turns)))
         (resume (or resume (plist-get plist :resume)))
         (fails (plist-get plist :new-error))
         (native (plist-get plist :native))
         (server (when native
                   (require 'ordo-native)
                   (require 'fake-openai-server)
                   (fake-openai-start plist)))
         (ordo-session-providers (if server
                                     (list (list "fake" :url (fake-openai-url server)))
                                   ordo-session-providers))
         (ordo-chat-session-restore-verbosity
          (or (plist-get plist :restore-verbosity) 'minimal))
         (ordo-session-default-modes (and (plist-get plist :default-mode)
                                         (list (cons "fake" (plist-get plist :default-mode)))))
         (tmp (make-temp-file "ordo-parity" t))
         (cwd (file-name-as-directory (expand-file-name "project" tmp)))
         (ordo-session-directory (expand-file-name "sessions" tmp))
         (ordo-shell-root-path (file-name-as-directory tmp))
         (ordo-session-events-functions nil)
         (backend (if native
                      (make-ordo-native-backend :name "fake")
                    (make-ordo-acp-backend
                     :name "fake"
                     :command (ordo-test-fake-agent
                               file (expand-file-name "fake.log" tmp)))))
         (buffers (buffer-list))
         session chat pending)
    (unwind-protect
        (progn
          (make-directory cwd)
          (pcase-dolist (`(,path . ,text) (plist-get plist :files))
            (let ((f (expand-file-name path cwd)))
              (make-directory (file-name-directory f) t)
              (with-temp-file f (insert text))))
          (setq session (ordo-session-create backend cwd "t"))
          (when native (setf (ordo-session-model session) "m1"))
          (when resume
            (setf (ordo-session-backend-id session) "fake-1"
                  (ordo-session-stale session) t)) ; as loaded from storage
          (setq chat (ordo-chat-open session))
          (if resume
              (ordo-backend-resume backend session)
            (ordo-backend-start backend session))
          (ordo-chat-parity--wait (lambda () (eq (ordo-session-status session)
                                                (if fails 'failed 'idle)))
                                 "ordo to start")
          (when prompt
            (with-current-buffer chat
              (goto-char (point-max))
              (insert prompt)
              (ordo-chat-send)
              (when queue
                (goto-char (point-max))
                (insert queue)
                (ordo-chat-send)))
            (ordo-chat-parity--wait
             (lambda ()
               (pcase (and (or (not queue)
                               (>= (seq-count (lambda (e) (eq (plist-get e :type) 'user))
                                              (ordo-session-entries session))
                                   turns))
                           (ordo-session-status session))
                 ('needs-you
                  (when (member scenario '("permission" "native-permission"))
                    (setq pending (ordo-chat-parity--ordo-normalize chat tmp))
                    (with-current-buffer chat (ordo-chat-allow)))
                  nil)
                 ('idle t)))
             "the turn to end"))
          ;; Streamed text is drawn on a timer, as agent-shell's is.
          (accept-process-output nil 0.2)
          (when reopen
            (kill-buffer chat)
            (setq chat (ordo-chat-open session)))
          (if pending-p
              (or pending (error "No permission request arrived"))
            (ordo-chat-parity--ordo-normalize chat tmp)))
      (when session (ordo-chat-parity--stop-agent session))
      (when server (fake-openai-stop server))
      (let ((kill-buffer-query-functions nil))
        (dolist (b (buffer-list))
          (unless (memq b buffers) (kill-buffer b))))
      (delete-directory tmp t))))

(defun ordo-chat-parity-turn (value)
  "Return the turn in VALUE, a normalized buffer, as (:text TEXT :faces RUNS).
TEXT runs from the end of the first prompt's marker to the last prompt,
so the startup lines, which differ by backend, are left out.  RUNS are
VALUE's face runs within it, counted from 0."
  (let* ((text (plist-get value :text))
         (start (+ (string-search "<shell-maker-end-of-prompt>" text)
                   (length "<shell-maker-end-of-prompt>")))
         (end (cl-loop with at = nil
                       for i = (string-search "Fake> " text)
                       then (string-search "Fake> " text (1+ i))
                       while i do (setq at i)
                       finally return at)))
    (list :text (substring text start end)
          :faces (cl-loop for (s e face) in (plist-get value :faces)
                          when (and (< s end) (> e start))
                          collect (list (- (max s start) start) (- (min e end) start) face)))))

(defun ordo-chat-parity--upstream-face (face)
  "Return FACE with ordo's face names spelled as agent-shell's.
The copies renamed agent-shell- to ordo- and, where that collided,
ordo-chat-; FACE may be a symbol or a list of faces and attributes."
  (cond ((and (symbolp face) (string-match "\\`ordo-\\(?:chat-\\)?" (symbol-name face)))
         (intern (concat "agent-shell-" (substring (symbol-name face) (match-end 0)))))
        ((consp face) (cons (ordo-chat-parity--upstream-face (car face))
                            (ordo-chat-parity--upstream-face (cdr face))))
        (t face)))

(defun ordo-chat-parity--ordo-normalize (chat tmp)
  "Return CHAT normalized, its image cache under TMP renamed to agent-shell's.
The queue commands the pending block names are spelled as agent-shell's.
Face names are agent-shell's, as `ordo-chat-parity--upstream-face' spells
them.  The value also has :visible-markers, from
`ordo-chat-parity-visible-markers'."
  (let ((value (ordo-chat-parity-normalize
                chat (list (cons (regexp-quote (expand-file-name "sessions/images/" tmp))
                                 (expand-file-name "cache/agent-shell/content/" tmp))
                           ;; The pending block names the renamed queue commands.
                           (cons "M-x ordo-chat-queue-" "M-x agent-shell-prompt-queue-")))))
    (plist-put value :faces (mapcar (pcase-lambda (`(,start ,end ,face))
                                      (list start end (ordo-chat-parity--upstream-face face)))
                                    (plist-get value :faces)))
    (append value (list :visible-markers (ordo-chat-parity-visible-markers chat)))))

(defun ordo-chat-parity-write-goldens ()
  "Write test/golden/chat/NAME.eld from ordo for every scenario."
  (dolist (name ordo-chat-parity-goldens)
    (let ((value (map-delete (ordo-chat-parity-ordo name) :visible-markers)))
      (with-temp-file (ordo-chat-parity--golden-file name)
        (let ((print-length nil) (print-level nil) (print-escape-newlines nil))
          (insert ";; Generated by `ordo-chat-parity-write-goldens'.  Do not edit.\n")
          (pp value (current-buffer))))
      (message "wrote %s" name))))

(provide 'ordo-chat-parity)
;;; ordo-chat-parity.el ends here
