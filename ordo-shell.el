;;; ordo-shell.el --- Interaction mode for making comint shells  -*- lexical-binding: t -*-

;; Copyright (C) 2023 Alvaro Ramirez

;; Author: Alvaro Ramirez https://xenodium.com
;; URL: https://github.com/xenodium/shell-maker
;; Package-Version: 20261118.1212
;; Package-Revision: nil
;; Package-Requires: ((emacs "27.1"))

;; This package is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation; either version 3, or (at your option)
;; any later version.

;; This package is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with GNU Emacs.  If not, see <https://www.gnu.org/licenses/>.
;; Copied into ordo from shell-maker 20261118.1212, shell-maker.el, and renamed.

;;; Commentary:

;; This is a comint-based generic package used for building concrete
;; shells.
;;
;; Much inspiration comes from IELM
;; https://www.gnu.org/software/emacs/manual/html_node/emacs/Lisp-Interaction.html
;;
;; Support the work https://github.com/sponsors/xenodium

;;; Code:

(require 'cl-lib)
(require 'comint)
(require 'map)
(require 'seq)
(require 'shell)
(require 'view)


(defcustom ordo-shell-logging nil
  "Logging disabled by default (slows things down).

Enable it for troubleshooting issues."
  :type 'boolean
  :group 'ordo-shell)

(defcustom ordo-shell-prompt-before-killing-buffer t
  "If non-nil, confirm killing buffer without saving."
  :type 'boolean
  :group 'ordo-shell)

(defcustom ordo-shell-transcript-default-path nil
  "Default path to save transcripts to."
  :type 'directory
  :group 'ordo-shell)

(defcustom ordo-shell-transcript-default-filename
  (lambda ()
    "transcript.txt")
  "Default file name to save transcripts to.

As a function, so it can also logic to generate a name.

For example:

\(lambda ()
    (format-time-string \"%F-%T-transcript.txt\"))"
  :type 'function
  :group 'ordo-shell)

(defcustom ordo-shell-root-path user-emacs-directory
  "Root path location to store internal shell files."
  :type 'directory
  :group 'ordo-shell)

(defcustom ordo-shell-forget-file-after-clear nil
  "If non-nil, reset file path after clear command."
  :type 'boolean
  :group 'ordo-shell)

(defvar-local ordo-shell--input nil)

(defvar-local ordo-shell--current-request-id 0)

(defvar ordo-shell--show-invisible-markers nil)

(cl-defstruct
    ordo-shell-config
  name
  prompt
  prompt-regexp
  validate-command
  execute-command
  on-command-finished
  redact-log-output)

(defvar-local ordo-shell--busy nil)

(defvar-local ordo-shell--config nil)

(defvar-local ordo-shell--file nil)

(defvar-local ordo-shell--buffer-name-override nil)

(defvar-keymap ordo-shell-mode-map
  :parent comint-mode-map
  :doc "Base keymap for `ordo-shell' based modes."
  "S-<return>" #'newline
  "<remap> <rename-buffer>" #'ordo-shell-rename-buffer
  "<remap> <save-buffer>" #'ordo-shell-save-session-transcript
  "C-M-h" #'ordo-shell-mark-output)

(defun ordo-shell-define-major-mode (config &optional mode-map)
  "Define the major mode for the shell using CONFIG.

Optionally use MODE-MAP."
  (if mode-map
      (eval `(define-derived-mode ,(ordo-shell-major-mode config) comint-mode
               ,(ordo-shell-config-name config)
               ,(format "Major mode for %s shell." (ordo-shell-config-name config))
               (use-local-map ',mode-map)))
    (let ((mode-map-symbol (intern (format "%s-mode-map" ;; ordo: modes are NAME-mode (R7).
                                           (downcase (ordo-shell-config-name config))))))
      (when (boundp mode-map-symbol)
        (makunbound mode-map-symbol))
      (eval `(defvar-keymap ,mode-map-symbol
               :parent ordo-shell-mode-map))
      (eval `(define-derived-mode ,(ordo-shell-major-mode config) comint-mode
               ,(ordo-shell-config-name config)
               ,(format "Major mode for %s shell." (ordo-shell-config-name config))
               (use-local-map ,mode-map-symbol))))))

(defun ordo-shell--initialize (config)
  "Initialize shell using CONFIG."
  (unless (eq major-mode (ordo-shell-major-mode config))
    (user-error "Not in a shell"))
  (setq-local ordo-shell--config (copy-sequence config))
  (visual-line-mode +1)
  ;; Prevents fontifying streamed response as prompt.
  (setq comint-prompt-regexp
        (ordo-shell-prompt-regexp config))
  (add-to-list 'kill-buffer-query-functions #'ordo-shell-kill-buffer-query)
  (setq-local paragraph-separate "\\'")
  (setq-local paragraph-start comint-prompt-regexp)
  (setq comint-input-sender (lambda (_proc input)
                              (setq ordo-shell--input input)))
  (setq comint-process-echoes nil)
  (setq-local comint-prompt-read-only t)
  (setq comint-get-old-input 'ordo-shell--get-old-input)
  (setq-local comint-completion-addsuffix nil)
  (setq-local imenu-generic-expression
              `((nil ,(concat (ordo-shell-prompt-regexp config) "\\(.*\\)") 1)))
  (ordo-shell--read-input-ring-history config)
  (unless (or (comint-check-proc (ordo-shell-buffer config))
              (get-buffer-process (ordo-shell-buffer config)))
    (condition-case nil
        (start-process (ordo-shell-process-name config)
                       (ordo-shell-buffer config) "hexl")
      (file-error (start-process
                   (ordo-shell-process-name config)
                   (ordo-shell-buffer config) "cat")))
    (set-process-query-on-exit-flag (ordo-shell--process) nil)
    (goto-char (point-max))
    (setq-local comint-inhibit-carriage-motion t)

    (ordo-shell--set-pm (point-max))
    (unless comint-use-prompt-regexp
      (let ((inhibit-read-only t))
        (add-text-properties
         (point-min) (point-max)
         '(rear-nonsticky t field output inhibit-line-move-field-capture t))))
    (ordo-shell--output-filter (ordo-shell--process)
                                (ordo-shell-prompt config))
    (set-marker comint-last-input-start (ordo-shell--pm))
    (set-process-filter (get-buffer-process
                         (ordo-shell-buffer config))
                        'ordo-shell--output-filter)
    (set-buffer-modified-p nil)))

(cl-defun ordo-shell--write-reply (&key config reply failed on-output)
  "Write REPLY to CONFIG prompt.  Set FAILED to record failure.

Use ON-OUTPUT function to monitor output text."
  (unless config
    (error "Missing config"))
  (unless reply
    (error "Missing reply"))
  (let ((inhibit-read-only t)
        (shell-buffer (ordo-shell-buffer config))
        (output (concat reply
                        (if failed
                            (propertize "\n<ordo-shell-failed-command>\n"
                                        'invisible (not ordo-shell--show-invisible-markers))
                          "")
                        (ordo-shell-prompt ordo-shell--config))))
    (with-current-buffer shell-buffer
      (if (ordo-shell--should-auto-scroll-p) ;; auto-scroll
          (progn
            (goto-char (point-max))
            (ordo-shell--output-filter (ordo-shell--process) output))
        (save-excursion
          (goto-char (point-max))
          (ordo-shell--output-filter (ordo-shell--process) output)))))
  (when on-output
    (funcall on-output reply)))

(defun ordo-shell--freeze-submitted-input ()
  "Make the just-submitted input read-only and drop its hover highlight.

Meant to run right after `comint-send-input', while
`comint-last-input-start' and `comint-last-input-end' still bracket the
input that was just committed.

`front-sticky' blocks inserting immediately before the input; keeping
`read-only' out of `rear-nonsticky' (rear-sticky, the default) blocks
appending immediately after it.  This mirrors the read-only output
ordo-shell already inserts, so a submitted prompt becomes as immutable
as the agent's reply.  The live prompt stays editable independently, via
the prompt marker's own `rear-nonsticky' (see `ordo-shell--output-filter').

Also removes the `mouse-face'/`help-echo' comint adds so old input can
be re-inserted with the mouse: submitted prompts are immutable here, so the
hover highlight (the `highlight' face, `:extend t', painting the whole
line) is just noise.

Drops the undo history too.  Its entries describe the input that was
just frozen, so undo could only fail on read-only text (or, once the
reply pushes things around, delete the wrong text).  Only the live
prompt is meant to be undoable.  Buffers with undo disabled
\(`buffer-disable-undo') are left alone."
  (when (and comint-last-input-start comint-last-input-end
             (< (marker-position comint-last-input-start)
                (marker-position comint-last-input-end)))
    (let ((inhibit-read-only t))
      (add-text-properties comint-last-input-start comint-last-input-end
                           '(read-only t front-sticky (read-only)))
      (remove-text-properties comint-last-input-start comint-last-input-end
                              '(mouse-face nil help-echo nil))))
  (unless (eq buffer-undo-list t)
    (setq buffer-undo-list nil)))

(cl-defun ordo-shell-submit (&key input on-output on-finished)
  "Submit current input.

Optionally, insert INPUT into shell.

If invoked programmatically, get notified:

Use ON-OUTPUT: function to monitor command response text.

Of the form:

 (lambda (response)
  (message \"Command: %s\" response))

Use ON-FINISHED: function to monitor when command is finished.

Of the form:

 (lambda (input output success)
  (message \"Finished: %s\" success))."
  (interactive)
  (unless (eq major-mode (ordo-shell-major-mode ordo-shell--config))
    (user-error "Not in a shell"))
  (goto-char (point-max))
  (let* ((shell-buffer (ordo-shell-buffer ordo-shell--config))
         (called-interactively (called-interactively-p #'interactive))
         (ordo-shell--input))
    (with-current-buffer shell-buffer
      (when input
        (goto-char (point-max))
        (insert input)))
    (comint-send-input) ;; Sets ordo-shell--input
    (ordo-shell--freeze-submitted-input)
    (when (ordo-shell--clear-input-for-execution :input ordo-shell--input
                                                  :on-output on-output)
      (if called-interactively
          (ordo-shell--eval-input-on-buffer-v2 :input ordo-shell--input
                                                :config ordo-shell--config)
        (ordo-shell--eval-input-on-buffer-v2 :input ordo-shell--input
                                              :config ordo-shell--config
                                              :on-output on-output
                                              :on-finished on-finished)))))

(defun ordo-shell-point-at-last-prompt-p ()
  "Return non-nil if point is at last prompt."
  (unless (eq major-mode (ordo-shell-major-mode ordo-shell--config))
    (user-error "Not in a shell"))
  (save-excursion
    (let ((point (point)))
      (goto-char (point-max))
      (when (re-search-backward comint-prompt-regexp nil t)
        (>= point (match-end 0))))))

(defun ordo-shell-clear-buffer ()
  "Clear the current shell buffer."
  (interactive)
  (when ordo-shell-forget-file-after-clear
    (setq ordo-shell--file nil))
  (when (ordo-shell--process)
    (comint-clear-buffer)))

(defun ordo-shell-search-history ()
  "Search previous input history."
  (interactive)
  (unless (eq major-mode (ordo-shell-major-mode ordo-shell--config))
    (user-error "Not in a shell"))
  (let ((candidate (completing-read
                    "History: "
                    (delete-dups
                     (seq-filter
                      (lambda (item)
                        (not (string-empty-p item)))
                      (ring-elements comint-input-ring))) nil t)))
    (delete-region (comint-line-beginning-position) (point-max))
    (insert candidate)))

;; Thanks to https://www.n16f.net/blog/making-ielm-more-comfortable
(defun ordo-shell--read-input-ring-history (config)
  "Read input ring history from file using CONFIG."
  (let ((path (ordo-shell-history-file-path config)))
    (make-directory
     (file-name-directory path) t)
    (setq-local comint-input-ring-file-name nil)
    (setq-local comint-input-ignoredups t)
    (setq comint-input-ring
          (ordo-shell--plain-input-ring
           (ignore-errors
             (with-temp-buffer
               (let ((coding-system-for-read 'utf-8))
                 (insert-file-contents path))
               (read (current-buffer))))))))

(defun ordo-shell--write-input-ring-history (config)
  "Write input ring history to file using CONFIG."
  (let ((path (ordo-shell-history-file-path config))
        (ring (ordo-shell--plain-input-ring comint-input-ring))
        (print-length nil)
        (print-level nil)
        (coding-system-for-write 'utf-8))
    (make-directory
     (file-name-directory path) t)
    (with-temp-file path
      (insert (prin1-to-string ring)))))

(defun ordo-shell--plain-input-ring (ring)
  "Return a copy of RING holding only multibyte strings without properties.

Text properties are dropped so byte-compiled closures (for example, from
`cursor-sensor-functions') never reach the history file.  Unibyte
entries, left behind by older history files read as raw bytes, are
decoded as UTF-8.

Returns an empty ring if RING is not a ring.

For example, a ring with elements:

  (#(\"open foo.md\" 5 11 (cursor-sensor-functions (...)))
   \"\\346\\227\\245\\346\\234\\254\")

yields a ring with elements:

  (\"open foo.md\" \"日本\")"
  (let ((plain (make-ring (if (ring-p ring)
                              (ring-size ring)
                            (min 1500 comint-input-ring-size)))))
    (when (ring-p ring)
      (seq-do (lambda (item)
                (ring-insert plain (substring-no-properties
                                    (if (multibyte-string-p item)
                                        item
                                      (decode-coding-string item 'utf-8)))))
              (seq-filter #'stringp (reverse (ring-elements ring)))))
    plain))

(defun ordo-shell--re-search-forward-prompt (prompt-regexp &optional bound)
  "Search forward for a real prompt matching PROMPT-REGEXP before BOUND.

Skips matches in response content by verifying that the matched
text has `comint-highlight-prompt' face."
  (let (found)
    (while (and (not found)
                (re-search-forward prompt-regexp bound t))
      (when (memq 'comint-highlight-prompt
                  (ensure-list
                   (get-text-property (match-beginning 0) 'font-lock-face)))
        (setq found t)))
    found))

(defun ordo-shell-narrow-to-prompt ()
  "Narrow buffer to the command line (and any following command output) at point."
  (interactive)
  (let ((begin (ordo-shell--prompt-begin-position)))
    (narrow-to-region
     begin
     (save-excursion
       (goto-char (ordo-shell--prompt-end-position))
       (ordo-shell--re-search-forward-prompt
        (ordo-shell-prompt-regexp ordo-shell--config))
       (if (= begin (ordo-shell--prompt-begin-position))
           (point-max)
         (ordo-shell--prompt-begin-position))))))


(defun ordo-shell--prompt-end-position ()
  "Based on `shell--prompt-end-position'."
  (save-excursion
    (goto-char (ordo-shell--prompt-begin-position))
    (unless (comint-next-prompt 1)
      (error "No end found"))
    (point)))

(defun ordo-shell-mark-output ()
  "If at latest prompt, mark last output.
Otherwise mark current output at location."
  (interactive)
  (unless (eq major-mode (ordo-shell-major-mode ordo-shell--config))
    (user-error "Not in a shell"))
  (let ((current-pos (point))
        (revert-pos)
        (start)
        (end)
        (prompt-pos (save-excursion
                      (goto-char (process-mark
                                  (get-buffer-process (current-buffer))))
                      (point))))
    (when (>= (point) prompt-pos)
      (goto-char prompt-pos)
      (forward-line -1)
      (end-of-line))
    (save-excursion
      (save-restriction
        (ordo-shell-narrow-to-prompt)
        (unless
            (cond
             ((re-search-backward "<ordo-shell-end-of-prompt>" nil t)
              (forward-char (length "<ordo-shell-end-of-prompt>"))
              t)
             ((re-search-backward
               (ordo-shell-prompt-regexp ordo-shell--config) nil t)
              (if (re-search-forward "<ordo-shell-end-of-prompt>" nil t)
                  t
                (end-of-line))
              t)
             (t
              nil))
          (setq revert-pos t))
        (setq start (point))))
    (save-excursion
      (save-restriction
        (ordo-shell-narrow-to-prompt)
        (setq end (point-max))))
    (when revert-pos
      (goto-char current-pos)
      (user-error "Not available"))
    (set-mark (1- end))
    (goto-char (1+ start))))

(defun ordo-shell--prompt-begin-position ()
  "Based on `shell--prompt-begin-position'."
  (save-excursion
    (let ((old-point (point)))
      (max
       (save-excursion
         (call-interactively #'comint-previous-prompt)
         (re-search-backward comint-prompt-regexp nil t)
         (point))
       (save-excursion
         (re-search-backward comint-prompt-regexp nil t)
         (point))
       (save-excursion
         (call-interactively #'comint-next-prompt)
         (re-search-backward comint-prompt-regexp nil t)
         (if (<= (point) old-point)
             (point)
           (point-min)))))))

(cl-defun ordo-shell--clear-input-for-execution (&key input on-output)
  "Clear INPUT prior to shell execution.

Invokes optional ON-OUTPUT with error output.

Return t if INPUT us cleared.  nil otherwise."
  (unless input
    (error "Missing input"))
  (unless ordo-shell--busy
    (setq ordo-shell--busy t)
    (cond
     ((string-equal "help" (string-trim input))
      ;; TODO: output help to on-output also.
      (ordo-shell--print-help)
      (setq ordo-shell--busy nil)
      ;; Reprints the prompt without `ordo-shell-finish-output', so notify
      ;; the same observers.
      (run-hooks 'ordo-shell-finish-output-hook)
      nil)
     ((string-equal "clear" (string-trim input))
      (call-interactively #'ordo-shell-clear-buffer)
      (ordo-shell--output-filter (ordo-shell--process)
                                  (ordo-shell-prompt ordo-shell--config))
      (setq ordo-shell--busy nil)
      (set-buffer-modified-p nil)
      ;; `clear' bypasses `ordo-shell-finish-output' but still brings the
      ;; prompt back, so notify the same observers.
      (run-hooks 'ordo-shell-finish-output-hook)
      nil)
     ((string-equal "config" (string-trim input))
      (ordo-shell--write-reply :config ordo-shell--config
                                :reply (ordo-shell--dump-config ordo-shell--config)
                                :on-output on-output)
      (setq ordo-shell--busy nil)
      ;; Reprints the prompt without `ordo-shell-finish-output', so notify
      ;; the same observers.
      (run-hooks 'ordo-shell-finish-output-hook)
      nil)
     ((and (ordo-shell-config-validate-command
            ordo-shell--config)
           (funcall (ordo-shell-config-validate-command
                     ordo-shell--config) input))
      (let ((error (concat "\n"
                           (funcall (ordo-shell-config-validate-command
                                     ordo-shell--config) input)
                           "\n\n")))
        (ordo-shell--write-reply :config ordo-shell--config
                                  :reply error
                                  :on-output on-output
                                  :failed t)
        (ordo-shell--notify-on-command-finished
         :config ordo-shell--config
         :input input
         :output error
         :success nil))
      (setq ordo-shell--busy nil)
      ;; Reprints the prompt without `ordo-shell-finish-output', so notify
      ;; the same observers.
      (run-hooks 'ordo-shell-finish-output-hook)
      nil)
     ((string-empty-p (string-trim input))
      (ordo-shell--output-filter (ordo-shell--process)
                                  (concat "\n" (ordo-shell-prompt ordo-shell--config)))
      (setq ordo-shell--busy nil)
      ;; Empty input reprints the prompt without going through
      ;; `ordo-shell-finish-output', so notify the same observers.
      (run-hooks 'ordo-shell-finish-output-hook)
      nil)
     (t
      t))))

(defun ordo-shell--increment-request-id ()
  "Increment variable `ordo-shell--current-request-id'."
  (unless (or (boundp 'ordo-shell--current-request-id)
              (eq major-mode (ordo-shell-major-mode ordo-shell--config)))
    (error "Not in a shell"))
  (if (= ordo-shell--current-request-id most-positive-fixnum)
      (setq ordo-shell--current-request-id 0)
    (setq ordo-shell--current-request-id (1+ ordo-shell--current-request-id))))

(defun ordo-shell--current-request-id ()
  "Access variable `ordo-shell--current-request-id' with right mode ensured."
  (if (or (boundp 'ordo-shell--current-request-id)
          (eq major-mode (ordo-shell-major-mode ordo-shell--config)))
      ordo-shell--current-request-id
    (error "Not in a shell")))

(defun ordo-shell--set-pm (pos)
  "Set the process mark in the current buffer to POS."
  (set-marker (process-mark
               (get-buffer-process
                (ordo-shell-buffer ordo-shell--config))) pos))

(defun ordo-shell--pm nil
  "Return the process mark of the current buffer."
  (process-mark (get-buffer-process
                 (ordo-shell-buffer ordo-shell--config))))

(defun ordo-shell--get-old-input nil
  "Return the previous input surrounding point."
  (save-excursion
    (beginning-of-line)
    (unless (looking-at-p comint-prompt-regexp)
      (re-search-backward comint-prompt-regexp))
    (comint-skip-prompt)
    (and-let* ((start (point))
               (end (save-excursion
                      (if (re-search-forward comint-prompt-regexp nil t)
                          (match-beginning 0)
                        (point-max)))))
      (string-trim (buffer-substring start end)))))

(cl-defun ordo-shell--write-partial-reply (&key config reply on-output)
  "Write partial REPLY to CONFIG shell.

Use ON-OUTPUT function to monitor output text."
  (unless config
    (error "Missing config"))
  (unless reply
    (error "Missing reply"))
  (let ((inhibit-read-only t)
        (shell-buffer (ordo-shell-buffer config)))
    (with-current-buffer shell-buffer
      (if (eobp)
          (progn
            (goto-char (point-max))
            (ordo-shell--output-filter (ordo-shell--process) reply))
        (save-excursion
          (goto-char (point-max))
          (ordo-shell--output-filter (ordo-shell--process) reply))))
    (when on-output
      (funcall on-output reply))))

(cl-defun ordo-shell-write-output (&key config output on-output)
  "Write OUTPUT to CONFIG shell buffer.

Must be called from within the shell buffer.

Use ON-OUTPUT function to monitor output text."
  (ordo-shell--write-partial-reply :config config
                                    :reply (or output "<nil-message>")
                                    :on-output on-output))

(defvar ordo-shell-finish-output-hook nil
  "Hook run in the shell buffer after output finishes and the prompt returns.

Run at the end of `ordo-shell-finish-output' (every command completion,
error and init) and after the built-in `clear' command brings the prompt
back.  Use it to react once the buffer has settled, for example to
re-apply overlays.")

(cl-defun ordo-shell-finish-output (&key config success on-output)
  "Finish output for CONFIG shell buffer.

Must be called from within the shell buffer.

SUCCESS indicates whether the command succeeded.
Use ON-OUTPUT function to monitor output text."
  (setq ordo-shell--busy nil)
  (let ((auto-scroll (eobp)))
    (ordo-shell--write-reply :config config
                              :reply (save-excursion
                                       (goto-char (point-max))
                                       (cond ((looking-back "\n\n" nil) "")
                                             ((looking-back "\n" nil) "\n")
                                             (t "\n\n")))
                              :on-output on-output
                              :failed (not success))
    (when auto-scroll
      (goto-char (point-max))))
  (when success
    (ordo-shell--write-input-ring-history config))
  (run-hooks 'ordo-shell-finish-output-hook))

(defun ordo-shell--clip-output-range (start end)
  "Clip START/END range so it does not extend into the prompt.

Returns an alist with :start and :end, or nil if the resulting range
is empty.

For example, with prompt at positions 100-113:

  (ordo-shell--clip-output-range 50 200) => ((:start . 50) (:end . 100))
  (ordo-shell--clip-output-range 50 80)  => ((:start . 50) (:end . 80))
  (ordo-shell--clip-output-range 50 50)  => nil"
  (when-let* ((prompt-start (and comint-last-prompt
                                 (marker-position (car comint-last-prompt))))
              (prompt-end (marker-position (cdr comint-last-prompt)))
              ((< prompt-start prompt-end)))
    (setq end (min end prompt-start)))
  (when (< start end)
    (list (cons :start start)
          (cons :end end))))

(defvar ordo-shell-inhibit-auto-scroll nil
  "Non-nil skips auto-scrolling during bulk buffer updates.
Bind this around many consecutive insertions (for example, restoring
a session's history) to avoid a window visibility check per insertion.")

(defun ordo-shell--should-auto-scroll-p ()
  "Return t when streaming should auto-scroll the buffer to point-max.
True when point is at end-of-buffer AND end-of-buffer is visible in
every window displaying the buffer.  Wheel-scrolling moves the window
without moving point, so checking only `eobp' would keep the window
snapping back to the bottom while the user is reading.

Returns nil when `ordo-shell-inhibit-auto-scroll' is non-nil.

Visibility is asked of redisplay via `pos-visible-in-window-p' rather
than compared against `window-end', whose value can land one position
short of point-max at a trailing-newline end-of-buffer, silently
disarming auto-scroll while the user is in fact at the bottom."
  (and (not ordo-shell-inhibit-auto-scroll)
       (eobp)
       ;; Callers rendering above the prompt narrow, but the window
       ;; still shows the whole buffer, so ask about its real end.
       ;; Asked while narrowed, `pos-visible-in-window-p' can signal
       ;; `args-out-of-range', and the jit-lock pass it runs fontifies
       ;; the narrowed buffer, which hangs `visual-wrap-prefix-mode'
       ;; (see agent-shell#842).
       (save-restriction
         (widen)
         (cl-every (lambda (window)
                     (pos-visible-in-window-p (point-max) window))
                   (get-buffer-window-list nil 'no-mini)))))

(defmacro ordo-shell-with-auto-scroll-edit (&rest body)
  "Execute BODY, preserving point unless already at end of buffer."
  (save-restriction)
  `(let ((new-location))
     (if (ordo-shell--should-auto-scroll-p)
         (progn
           (goto-char (point-max))
           (set-marker comint-last-output-start (point))
           ,@body
           (let ((proc (get-buffer-process (current-buffer)))
                 (point (point)))
             (when (and proc (> point (process-mark proc)))
               (set-marker (process-mark proc) point))
             (setq new-location point))
           (goto-char (point-max)))
       (save-excursion
         (goto-char (point-max))
         (set-marker comint-last-output-start (point))
         ,@body
         (let ((proc (get-buffer-process (current-buffer)))
               (point (point)))
           (when (and proc (> point (process-mark proc)))
             (set-marker (process-mark proc) point))
           (setq new-location point))))
     (when-let* (((not comint-use-prompt-regexp))
                 (safe-range (ordo-shell--clip-output-range
                              (marker-position comint-last-output-start)
                              new-location)))
       (with-silent-modifications
         (add-text-properties (map-elt safe-range :start) (map-elt safe-range :end)
                              `(read-only t
                                rear-nonsticky
                                (field inhibit-line-move-field-capture font-lock-face)
                                front-sticky
                                (read-only field inhibit-line-move-field-capture)
                                field output
                                inhibit-line-move-field-capture t))))))

(defun ordo-shell--log (config format &rest args)
  "Write FORMAT with ARGS, using CONFIG."
  (unless format
    (setq format "<nil>"))
  (when args
    (setq format (apply #'format format args)))
  (when (and ordo-shell-logging config)
    (when (ordo-shell-config-redact-log-output config)
      (setq format
            (funcall (ordo-shell-config-redact-log-output config) format)))
    (with-current-buffer (get-buffer-create (format "*%s-log*"
                                                    (ordo-shell-process-name config)))
      (goto-char (point-max))
      (insert format))))

(defun ordo-shell--process nil
  "Get shell buffer process."
  (get-buffer-process (ordo-shell-buffer ordo-shell--config)))

(defun ordo-shell-save-session-transcript ()
  "Save shell transcript to file."
  (interactive)
  (unless (eq major-mode (ordo-shell-major-mode ordo-shell--config))
    (user-error "Not in a shell"))
  (if ordo-shell--file
      (let ((content (buffer-string))
            (path ordo-shell--file))
        (with-temp-buffer
          (insert content)
          (write-file path nil))
        (set-buffer-modified-p nil))
    (when-let* ((path (read-file-name "Write file: "
				      (when ordo-shell-transcript-default-path
                                        (file-name-as-directory ordo-shell-transcript-default-path))
				      nil nil (funcall ordo-shell-transcript-default-filename)))
                (content (buffer-string)))
      (with-temp-buffer
        (insert content)
        (write-file path t))
      (setq ordo-shell--file path)
      (set-buffer-modified-p nil))))

(cl-defun ordo-shell--extract-history (prompt-regexp &key (propertized t) (trimmed t))
  "Extract command/response history by walking the current buffer.

Walks the buffer with `re-search-forward', finding prompt boundaries
with PROMPT-REGEXP, extracting each exchange as a small substring.

When PROPERTIZED is non-nil (the default), use text property checks
to distinguish real prompts and markers from identical text in LLM
responses.  Set to nil for transcript files where properties are
not available.

When TRIMMED is non-nil (the default), surrounding whitespace is
stripped from each command and response via `string-trim'.  Pass nil
to receive the raw substrings — useful when the caller wants to
apply a smarter, property-aware trim in its own layer (e.g. so
display-only padding embedded by a custom renderer survives).

Returns a list of (command . response) cons.

In a buffer with:

  Prompt> hello
  <ordo-shell-end-of-prompt>Hi there
  Prompt> bye
  <ordo-shell-end-of-prompt>Goodbye

  (ordo-shell--extract-history \"^Prompt> \")
  ;; => ((\"hello\" . \"Hi there\") (\"bye\" . \"Goodbye\"))"
  (let (result)
    (save-excursion
      (goto-char (point-min))
      (while (if propertized
                 (ordo-shell--re-search-forward-prompt prompt-regexp)
               (re-search-forward prompt-regexp nil t))
        (let* ((command-start (point))
               (next-prompt (save-excursion
                              (if (if propertized
                                      ;; Search propertized
                                      (ordo-shell--re-search-forward-prompt
                                       prompt-regexp)
                                    ;; Search plainly
                                    (re-search-forward prompt-regexp nil t))
                                  (match-beginning 0)
                                (point-max))))
               (end-marker (ordo-shell--find-marker
                            "<ordo-shell-end-of-prompt>" next-prompt
                            :propertized propertized))
               (failed-marker (ordo-shell--find-marker
                               "<ordo-shell-failed-command>" next-prompt
                               :propertized propertized))
               (interrupted-marker (ordo-shell--find-marker
                                    "<ordo-shell-interrupted-command>" next-prompt
                                    :propertized propertized)))
          ;; Keep exchange unless failed (interrupted commands are kept).
          (when-let* (((and end-marker
                            (or (not failed-marker)
                                interrupted-marker)))
                      (raw-command (buffer-substring command-start (car end-marker)))
                      (raw-response (buffer-substring (cdr end-marker) next-prompt))
                      (command (if trimmed (string-trim raw-command) raw-command))
                      (response (if trimmed (string-trim raw-response) raw-response))
                      ((not (and (string-empty-p command)
                                 (string-empty-p response)))))
            (push (cons (unless (string-empty-p command)
                          command)
                        (unless (string-empty-p response)
                          response))
                  result))
          (goto-char next-prompt))))
    (nreverse result)))

(cl-defun ordo-shell--find-marker (marker bound &key (propertized t))
  "Find MARKER with `ordo-shell--marker' property before BOUND.

Returns (start . end) of the marker text, or nil if not found.
When PROPERTIZED is non-nil (the default), only matches markers
inserted by ordo-shell (identified by the `ordo-shell--marker'
text property), ignoring identical text in LLM responses."
  (save-excursion
    (let (found)
      (while (and (not found)
                  (search-forward marker bound t))
        (when (or (not propertized) ;; Short-circuit without prop check.
                  (get-text-property (match-beginning 0) 'ordo-shell--marker))
          (setq found (cons (match-beginning 0) (point)))))
      found)))

(defun ordo-shell-insert-end-of-prompt-marker ()
  "Insert the `<ordo-shell-end-of-prompt>' delimiter at the process mark.

The delimiter separates a submitted command from its response so
`ordo-shell--extract-history' can pair them.  ordo-shell emits
this automatically when input is submitted; external callers may
use it when synthesizing past exchanges (e.g. when restoring or
replaying a session outside the normal input path).

The marker is invisible to the user unless
`ordo-shell--show-invisible-markers' or `ordo-shell-logging' is
enabled.

Inserts directly at `point-max' rather than via the output
filter so the prompt-detection side effects (which strip
`comint-highlight-prompt' from `comint-last-prompt' and reassign
it to whatever the current line matches) don't affect replayed
or surrounding prompts.

Advances the process mark to the delimiter's end, but never rewinds
it.  A caller synthesizing history above a live prompt narrows to end
before that prompt, so `point-max' here is the prompt's start: moving
the mark there would make the `PROMPT> ' text part of the next
submitted message."
  (let* ((process (ordo-shell--process))
         (buffer (process-buffer process))
         (marker (if ordo-shell-logging
                     (propertize "<ordo-shell-end-of-prompt>"
                                 'ordo-shell--marker t
                                 'field 'output
                                 'read-only t
                                 'front-sticky '(read-only)
                                 'rear-nonsticky '(field read-only))
                   (propertize "<ordo-shell-end-of-prompt>"
                               'ordo-shell--marker t
                               'invisible (not ordo-shell--show-invisible-markers)
                               'field 'output
                               'read-only t
                               'front-sticky '(read-only)
                               'rear-nonsticky '(field read-only)))))
    (with-current-buffer buffer
      (let ((inhibit-read-only t)
            (buffer-undo-list t)
            (auto-scroll (ordo-shell--should-auto-scroll-p)))
        (save-excursion
          (goto-char (point-max))
          (insert marker)
          (when (> (point) (process-mark process))
            (set-marker (process-mark process) (point))))
        (when auto-scroll
          (goto-char (point-max)))))))

(defun ordo-shell--output-filter (process string)
  "Copy of `comint-output-filter' but avoids fontifying non-prompt text.

Uses PROCESS and STRING same as `comint-output-filter'.

Output is read-only and never the user's to undo, so it's kept out of
the undo history: recording it would put the shell's own writes ahead
of whatever was typed at the live prompt, which is the only text undo
should ever reach."
  (when-let* ((oprocbuf (process-buffer process)))
    (with-current-buffer oprocbuf
      (let ((inhibit-read-only t)
            (buffer-undo-list t))
        (save-restriction
          (widen)
          (goto-char (point-max))
          (set-marker comint-last-output-start (point))
          (insert string)
          (set-marker (process-mark process) (point))
          (goto-char (process-mark process))
          (when-let* (((not comint-use-prompt-regexp))
                      (safe-range (ordo-shell--clip-output-range
                                   (marker-position comint-last-output-start)
                                   (point))))
            (with-silent-modifications
              (add-text-properties (map-elt safe-range :start) (map-elt safe-range :end)
                                   `(read-only t
                                     rear-nonsticky
                                     (field inhibit-line-move-field-capture font-lock-face)
                                     front-sticky
                                     (read-only field inhibit-line-move-field-capture)
                                     field output
                                     inhibit-line-move-field-capture t))))
          (when-let* ((prompt-start (save-excursion (forward-line 0) (point)))
                      (inhibit-read-only t)
                      (line (buffer-substring prompt-start (point)))
                      ((string-match comint-prompt-regexp line))
                      ;; Bound the prompt to what actually matched, not the
                      ;; whole line.  When a full `PROMPT> INPUT' turn is
                      ;; rendered through this filter (e.g. a replayed or
                      ;; echoed submission that never went through
                      ;; `comint-send-input'), `(point)' sits past the user
                      ;; input, so highlighting to `(point)' would paint the
                      ;; input with `comint-highlight-prompt' too.
                      (prompt-end (min (point) (+ prompt-start (match-end 0)))))
            (with-silent-modifications
              (or (= (point-min) prompt-start)
                  (get-text-property (1- prompt-start) 'read-only)
                  (put-text-property (1- prompt-start)
                                     prompt-start 'read-only 'fence))
              (add-text-properties prompt-start (point)
                                   '(read-only t front-sticky (read-only))))
            (when comint-last-prompt
              (font-lock--remove-face-from-text-property
               (car comint-last-prompt)
               (cdr comint-last-prompt)
               'font-lock-face
               'comint-highlight-prompt))
            (setq comint-last-prompt
                  (cons (copy-marker prompt-start) (copy-marker prompt-end)))
            (font-lock-append-text-property prompt-start prompt-end
                                            'font-lock-face
                                            'comint-highlight-prompt)
            (add-text-properties prompt-start (point)
                                 `(rear-nonsticky
                                   (field inhibit-line-move-field-capture read-only font-lock-face)))))))))

(defun ordo-shell-buffer (config)
  "Get buffer from CONFIG."
  (get-buffer-create (ordo-shell-buffer-name config)))

(defun ordo-shell-buffer-name (config)
  "Get buffer name from CONFIG."
  (if ordo-shell--buffer-name-override
      ordo-shell--buffer-name-override
    (ordo-shell-buffer-default-name (ordo-shell-config-name config))))

(defun ordo-shell-buffer-default-name (name)
  "Make default buffer name from NAME."
  (concat "*" (downcase name) "*"))

(defun ordo-shell-major-mode (config)
  "Get major mode from CONFIG."
  (unless config
    (error "No ordo-shell config available"))
  (intern (concat (downcase (ordo-shell-config-name config)) "-mode"))) ;; ordo: modes are NAME-mode (R7).

(defun ordo-shell-major-mode-map (config)
  "Get major mode map from CONFIG."
  (intern (concat (downcase (ordo-shell-config-name config)) "-mode-map"))) ;; ordo: modes are NAME-mode (R7).

(defun ordo-shell-process-name (config)
  "Get process name from CONFIG."
  (downcase (ordo-shell-config-name config)))

(defun ordo-shell-history-file-path (config)
  "Get history file path from CONFIG."
  (concat
   (file-name-as-directory
    (ordo-shell-files-path config))
   "history"))

(defun ordo-shell-files-path (config)
  "Get shell internal files path from CONFIG."
  (expand-file-name (concat
                     (file-name-as-directory
                      (downcase (ordo-shell-config-name config))))
                    ordo-shell-root-path))

(defun ordo-shell-prompt (config)
  "Get prompt from CONFIG."
  (if (ordo-shell-config-prompt config)
      (ordo-shell-config-prompt config)
    (concat (ordo-shell-config-name config) "> ")))

(defun ordo-shell-rename-buffer ()
  "Rename current shell buffer."
  (interactive)
  (unless (eq major-mode (ordo-shell-major-mode ordo-shell--config))
    (user-error "Not in a shell"))
  (let ((new-name (string-trim
                   (read-string "Rename buffer: " (buffer-name (current-buffer))))))
    (ordo-shell-set-buffer-name (current-buffer) new-name)))

(defun ordo-shell-set-buffer-name (buffer new-name)
  "Set the BUFFER NEW-NAME."
  (with-current-buffer buffer
    (when (string-empty-p new-name)
      (user-error "Name shouldn't be empty"))
    (rename-buffer new-name t)
    (setq ordo-shell--buffer-name-override (buffer-name (current-buffer)))))

(defun ordo-shell-prompt-regexp (config)
  "Get prompt regexp from CONFIG."
  (if (ordo-shell-config-prompt-regexp config)
      (ordo-shell-config-prompt-regexp config)
    (concat "^" (ordo-shell-prompt config))))

(defun ordo-shell--print-help ()
  "Print help."
  (ordo-shell-echo
   (let ((rows))
     (mapatoms
      (lambda (symbol)
        (when (and (string-match (concat "^" (downcase (ordo-shell-config-name
                                                        ordo-shell--config)) "-shell")
                                 (symbol-name symbol))
                   (commandp symbol))
          (push `(,(string-join
                    (seq-filter
                     (lambda (item)
                       (not (string-match "menu" item)))
                     (mapcar
                      (lambda (keys)
                        (propertize (key-description keys)
                                    'font-lock-face 'font-lock-string-face))
                      (or
                       (where-is-internal
                        (symbol-function symbol)
                        comint-mode-map
                        nil nil (command-remapping 'comint-next-input))
                       (where-is-internal
                        (symbol-function symbol)
                        (symbol-value
                         (ordo-shell-major-mode-map ordo-shell--config))
                        nil nil (command-remapping symbol))
                       (where-is-internal
                        symbol (symbol-value
                                (ordo-shell-major-mode-map ordo-shell--config))
                        nil nil (command-remapping symbol))))) " or ")
                  ,(propertize
                    (symbol-name symbol)
                    'font-lock-face 'font-lock-doc-face)
                  ,(car
                    (split-string
                     (or (documentation symbol t) "")
                     "\n")))
                rows))))
     (ordo-shell--indent-text
      2
      (format "
Type your input and press %s to submit.

Type %s and press %s to clear all content.

%s shell is based on %s. Check out the current %s for all enabled features.

%s"
              (ordo-shell--propertize-key-binding "-shell-submit" ordo-shell--config)
              (propertize "clear" 'font-lock-face 'italic)
              (ordo-shell--propertize-key-binding "-shell-submit" ordo-shell--config)
              (propertize (ordo-shell-config-name ordo-shell--config)
                          'font-lock-face 'font-lock-comment-face)
              (ordo-shell--actionable-text "comint-mode"
                                            (lambda ()
                                              (describe-function 'comint-mode)))
              (ordo-shell--actionable-text "major mode"
                                            (lambda ()
                                              (describe-mode)))
              (ordo-shell--format-help-rows
               ;; Commands with keybinding listed first.
               (sort rows
                     (lambda (a b)
                       (cond
                        ((and (string-empty-p (nth 0 a))
                              (string-empty-p (nth 0 b)))
                         nil)
                        ((string= (nth 0 a) "") nil)
                        ((string= (nth 0 b) "") t)
                        (t (string> (nth 0 a) (nth 0 b))))))))))))

(defun ordo-shell-kill-buffer-query ()
  "Added to `kill-buffer-query-functions' to prevent losing unsaved transcripts."
  (when (and ordo-shell-prompt-before-killing-buffer
             ordo-shell--config
             (buffer-modified-p)
             (y-or-n-p (format "Save transcript for %s?" (buffer-name))))
    (ordo-shell-save-session-transcript))
  t)

(defun ordo-shell--format-help-rows (rows)
  "Format help ROWS as stacked entries.

Each row is a list of (KEYS COMMAND-NAME DESCRIPTION).

For example, given:

  ((\"p or <backtab>\" \"agent-shell-previous-item\" \"Go to previous item.\")
   (\"n or TAB\" \"agent-shell-next-item\" \"Go to next item.\"))

The output is:

  agent-shell-previous-item p or <backtab>
  Go to previous item.

  agent-shell-next-item n or TAB
  Go to next item."
  (mapconcat
   (lambda (row)
     (let ((keys (nth 0 row))
           (name (nth 1 row))
           (desc (nth 2 row)))
       (concat
        name
        (unless (string-empty-p keys)
          (concat " " keys))
        (unless (string-empty-p desc)
          (concat "\n" desc)))))
   rows "\n\n"))

(defun ordo-shell-echo (text &optional keep-in-history)
  "Echo TEXT to shell.

If KEEP-IN-HISTORY, don't mark to ignore it."
  (interactive "P")
  (unless (eq major-mode (ordo-shell-major-mode ordo-shell--config))
    (user-error "Not in a shell"))
  (with-current-buffer (ordo-shell-buffer ordo-shell--config)
    (let ((inhibit-read-only t))
      (goto-char (point-max))
      (ordo-shell--output-filter (ordo-shell--process)
                                  (concat
                                   text
                                   (if keep-in-history
                                       ""
                                     (propertize "\n<ordo-shell-failed-command>\n"
                                                 'invisible (not ordo-shell--show-invisible-markers)))))
      (comint-send-input) ;; Sets ordo-shell--input
      (ordo-shell--output-filter
       (ordo-shell--process)
       (concat "\n" (ordo-shell-prompt ordo-shell--config))))))

(defun ordo-shell--make-ret-binding-map (fun)
  "Make (kbd \"RET\") binding map to FUN."
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") fun)
    (define-key map [mouse-1] fun)
    (define-key map [remap self-insert-command] 'ignore)
    map))

(defun ordo-shell--actionable-text (text fun)
  "Make actionable TEXT invoking FUN."
  (propertize text
              'font-lock-face 'link
              'keymap (ordo-shell--make-ret-binding-map
                       (lambda ()
                         (interactive)
                         (funcall fun)))))

(defun ordo-shell--indent-text (n-spaces text)
  "Indent TEXT by N-SPACES."
  (replace-regexp-in-string "^" (make-string n-spaces ?\s) text t))

(defun ordo-shell--propertize-key-binding (symbol-suffix config)
  "Propertize SYMBOL-SUFFIX using CONFIG."
  (mapconcat
   (lambda (keys)
     (propertize (key-description keys)
                 'font-lock-face 'font-lock-string-face))
   (where-is-internal
    (symbol-function (intern (concat (downcase (ordo-shell-config-name config)) symbol-suffix)))
    (symbol-value (ordo-shell-major-mode-map config))) " or "))

(defun ordo-shell--dump-config (config)
  "Dump CONFIG to a string."
  (concat
   "\nbuffer: " (buffer-name (current-buffer))
   "\nname: " (ordo-shell-config-name config)
   "\nprompt: " (ordo-shell-config-prompt config)
   "\nprompt-regexp: " (ordo-shell-config-prompt-regexp config)
   (propertize "\n<ordo-shell-failed-command>\n"
               'invisible (not ordo-shell--show-invisible-markers))
   "\n\n"))

(cl-defun ordo-shell--eval-input-on-buffer-v2 (&key input config on-output on-finished)
  "Evaluate INPUT in CONFIG's shell buffer.

Use ON-OUTPUT: function to monitor command response text.

Of the form:

 (lambda (response)
  (message \"Command: %s\" response))

Use ON-FINISHED: function to monitor when command is finished.

Of the form:

 (lambda (input output success)
  (message \"Finished: %s\" success))."
  (unless config
    (error "Missing mandatory :config param"))
  (unless input
    (error "Missing mandatory :input param"))
  (ordo-shell-insert-end-of-prompt-marker)
  (ordo-shell--write-partial-reply :config config
                                    :reply "\n")
  (let* ((request-id (ordo-shell--increment-request-id))
         (shell-buffer (ordo-shell-buffer ordo-shell--config))
         (executor (ordo-shell-config-execute-command config))
         (history (butlast
                   (with-current-buffer shell-buffer
                     (ordo-shell--extract-history
                      (ordo-shell-prompt-regexp config)))))
         (full-output))
    (funcall executor input
             ;; shell attributes exposed to command executors.
             (list
              (cons :history history)
              (cons :log (lambda (format &rest args)
                           (apply #'ordo-shell--log (append (list config format) args))))
              (cons :buffer shell-buffer)
              (cons :write-output (lambda (output &optional force)
                                    (setq output (or output "<nil-message>"))
                                    (when-let* ((active (or force
                                                            (and (eq request-id (with-current-buffer shell-buffer
                                                                                  (ordo-shell--current-request-id)))
                                                                 (buffer-live-p shell-buffer)))))
                                      (with-current-buffer shell-buffer
                                        (ordo-shell-write-output :config config
                                                                  :output output
                                                                  :on-output on-output)))
                                    (setq full-output (concat full-output output))))
              (cons :finish-output (lambda (success)
                                     (when-let* ((active (and (buffer-live-p shell-buffer)
                                                              (eq request-id (with-current-buffer shell-buffer
                                                                               (ordo-shell--current-request-id))))))
                                       (with-current-buffer shell-buffer
                                         (ordo-shell-finish-output :config config
                                                                    :success success
                                                                    :on-output on-output)))
                                     ;; Do not execute anything requiring a shell buffer
                                     ;; after this point, as on-finished or on-finished
                                     ;; subscribers may kill the shell buffers.
                                     ;; Use let-bound values to save anything that may require
                                     ;; the shell buffer.
                                     (when on-finished
                                       (funcall on-finished input full-output success))
                                     (with-current-buffer shell-buffer
                                       (ordo-shell--notify-on-command-finished
                                        :config config
                                        :input input
                                        :output full-output
                                        :success success))))))))

(cl-defun ordo-shell--notify-on-command-finished (&key config input output success)
  "Notify CONFIG's :on-command-finished observer of INPUT, OUTPUT, and SUCCESS."
  (when (ordo-shell-config-on-command-finished config)
    (let* ((params (func-arity (ordo-shell-config-on-command-finished config)))
           (params-max (cdr params)))
      (cond ((= params-max 2)
             (funcall (ordo-shell-config-on-command-finished config)
                      input
                      output))
            ((= params-max 3)
             (funcall (ordo-shell-config-on-command-finished config)
                      input
                      output
                      success))
            (t
             (message (concat ":on-command-finished expects "
                              "(lambda (command output)) or "
                              "(lambda (command output success))")))))))

(provide 'ordo-shell)

;;; ordo-shell.el ends here
