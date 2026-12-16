;;; ordo-chat-usage.el --- Session usage tracking utilities -*- lexical-binding: t; -*-

;; Copyright (C) 2024 Alvaro Ramirez

;; Author: Alvaro Ramirez https://xenodium.com
;; URL: https://github.com/xenodium/agent-shell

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
;; Copied into ordo from agent-shell 20261120.1305, agent-shell-usage.el, and renamed.

;;; Commentary:
;;
;; Report issues at https://github.com/xenodium/agent-shell/issues
;;
;; ✨ Please support this work https://github.com/sponsors/xenodium ✨

;;; Commentary:
;;
;; Provides session usage tracking functionality for ordo.
;;
;; It also shows the session's cost in the chat's mode line, and saves
;; the project's modified buffers before a prompt.
;;
;; In ordo this file only displays usage.  `ordo-session-usage-summary' is
;; the one parser of the agent's usage payloads, so agent-shell's two
;; parsers (`--save-usage' and `--update-usage-from-notification') and
;; the turn-end usage box's option are not copied, and the chat buffer's
;; session stands in for `agent-shell--state'.

;;; Code:

(eval-when-compile
  (require 'cl-lib))
(require 'map)
(require 'ordo-faces)
(require 'ordo-session)

(defvar ordo-chat--session)

(defun ordo--session-usage ()
  "Return the chat buffer's session usage in agent-shell's usage shape.
An alist of :context-used, :context-size, :cost-amount and
:cost-currency, read from `ordo-session-usage-summary'.  ordo keeps no
token counts, so the token keys agent-shell also has are absent."
  (let ((usage (ordo-session-usage-summary ordo-chat--session)))
    `((:context-used . ,(plist-get usage :used))
      (:context-size . ,(plist-get usage :size))
      (:cost-amount . ,(plist-get usage :cost))
      (:cost-currency . ,(plist-get usage :currency)))))

(defcustom ordo-show-context-usage-indicator 'detailed
  "Whether and how to show the context usage indicator.

When set to t, displays a vertical bar character indicating
fill level.  When set to `detailed', displays a numeric format
like \"➤ 29k/200k (29%%)\".  When nil, no indicator is shown.

Color-coded: green (low), yellow (high), red (critical).
Only appears when the ACP server provides usage information."
  :type '(choice (const :tag "Hidden" nil)
                 (const :tag "Bar" t)
                 (const :tag "Detailed" detailed))
  :group 'ordo)

(defun ordo--format-number-compact (num)
  "Format NUM compactly with k/m/b suffixes."
  (cond
   ((>= num 1000000000) (format "%.0fb" (/ num 1000000000.0)))
   ((>= num 1000000) (format "%.0fm" (/ num 1000000.0)))
   ((>= num 1000) (format "%.0fk" (/ num 1000.0)))
   (t (format "%d" num))))

(defun ordo--usage-has-data-p (usage)
  "Return non-nil if USAGE contains meaningful data.
Checks if any token counts or context size are non-zero."
  (or (> (or (map-elt usage :total-tokens) 0) 0)
      (> (or (map-elt usage :context-size) 0) 0)))

(defun ordo-show-usage ()
  "Display current session usage information in the minibuffer.
This is a stub UI function for testing usage tracking before implementing
a more polished presentation method."
  (interactive)
  (unless (derived-mode-p 'ordo-chat-mode)
    (error "Not in an ordo buffer"))
  (unless (ordo--usage-has-data-p (ordo--session-usage))
    (error "Usage not available"))
  (message "\n%s\n" (ordo--format-usage (ordo--session-usage) t)))

(defun ordo--format-usage (usage &optional multiline)
  "Format USAGE data as a display string.
USAGE should be an alist/plist with keys for token counts, context, and cost.
When MULTILINE is non-nil, format as right-aligned labeled rows."
  (let ((tokens
         (string-join
          (delq nil
                (list
                 (when (> (or (map-elt usage :input-tokens) 0) 0)
                   (format "%s in" (ordo--format-number-compact
                                    (map-elt usage :input-tokens))))
                 (when (> (or (map-elt usage :output-tokens) 0) 0)
                   (format "%s out" (ordo--format-number-compact
                                     (map-elt usage :output-tokens))))
                 (when (and (map-elt usage :thought-tokens)
                            (> (map-elt usage :thought-tokens) 0))
                   (format "%s thought" (ordo--format-number-compact
                                         (map-elt usage :thought-tokens))))
                 (when (and (map-elt usage :cached-read-tokens)
                            (> (map-elt usage :cached-read-tokens) 0))
                   (format "%s cached" (ordo--format-number-compact
                                        (map-elt usage :cached-read-tokens))))))
          " · "))
        (context
         (concat
          (if (> (or (map-elt usage :context-used) 0) 0)
              (ordo--format-number-compact (or (map-elt usage :context-used) 0))
            "0")
          "/"
          (if (> (or (map-elt usage :context-size) 0) 0)
              (ordo--format-number-compact (or (map-elt usage :context-size) 0))
            "?")
          (if (and (map-elt usage :context-size)
                   (> (map-elt usage :context-size) 0))
              (format " (%.1f%%)" (* 100.0 (/ (float (or (map-elt usage :context-used) 0))
                                              (map-elt usage :context-size))))
            "")))
        (total
         (let ((n (or (map-elt usage :total-tokens) 0)))
           (if (> n 0)
               (format " (%s total)" (ordo--format-number-compact n))
             "")))
        (cost (ordo--format-cost usage)))
    (if multiline
        (concat
         (propertize " Context: "
                     'face 'ordo-secondary
                     'font-lock-face 'ordo-secondary)
         context "\n"
         (propertize "  Tokens: "
                     'face 'ordo-secondary
                     'font-lock-face 'ordo-secondary)
         tokens total "\n"
         (propertize "    Cost: "
                     'face 'ordo-secondary
                     'font-lock-face 'ordo-secondary)
         cost)
      (concat
       (propertize "Context: "
                   'face 'ordo-secondary
                   'font-lock-face 'ordo-secondary)
       context " "
       (propertize "Tokens: "
                   'face 'ordo-secondary
                   'font-lock-face 'ordo-secondary)
       tokens total " "
       (propertize "Cost: "
                   'face 'ordo-secondary
                   'font-lock-face 'ordo-secondary)
       cost))))

(defun ordo--format-cost (usage)
  "Format USAGE's cost as currency followed by amount.

Dollars are the common case, so USD (or no currency at all) renders
as \"$\".  Any other ISO 4217 code is kept as reported.

Amounts round up to the next cent, so a session that spent a
fraction of a cent never reads as free.

For example, :cost-amount 0.4237 with :cost-currency \"USD\" gives
\"$0.43\", with \"CHF\" gives \"CHF 0.43\", :cost-amount 0.000597
gives \"$0.01\", and no cost gives \"$0.00\"."
  (concat (if (member (map-elt usage :cost-currency) '(nil "USD"))
              "$"
            (concat (map-elt usage :cost-currency) " "))
          ;; Back off by a tolerance before rounding up, since an exact
          ;; cent does not survive the scaling: (* 0.07 100) is
          ;; 7.00000000000000089, which would otherwise reach 8 cents.
          (format "%.2f" (/ (ceiling (- (* (or (map-elt usage :cost-amount) 0) 100)
                                        1e-9))
                            100.0))))

(defun ordo-chat--mode-line-cost ()
  "Return the session's cumulative cost for the mode line, or nil.
This is the one place the chat shows the cost.  An agent that reports
no cost leaves the mode line unchanged, and nothing here may signal,
because it runs during redisplay.

For example, a session at 0.4237 USD gives \"  Cost: $0.43\"."
  (when-let* ((ordo-chat--session)
              (usage (ordo--session-usage))
              ((numberp (map-elt usage :cost-amount))))
    (concat "  " (propertize (concat "Cost: " (ordo--format-cost usage))
                             'face 'ordo-secondary
                             'help-echo (ordo--format-usage usage)))))

;;; Saving the project before a prompt

(defcustom ordo-chat-save-before-prompt t
  "When non-nil, save modified project buffers before each prompt.
The agent reads files from disk, so without this it cannot see edits
you have not saved.  With it, every prompt writes your unsaved work,
which mixes your edits with the agent's in file history.  A save also
runs `before-save-hook', so a formatter there reformats a file you may
be midway through editing in another window."
  :type 'boolean
  :group 'ordo)

(defun ordo-chat--save-project-buffers (root)
  "Save modified file-visiting buffers under ROOT.  Return the paths saved.
A buffer whose file changed on disk since it was visited is skipped and
named, because `basic-save-buffer' would ask whether to overwrite it:
yes clobbers the agent's edit and no aborts the prompt.  Each save that
fails becomes a message, so one unwritable file cannot stop the prompt."
  (let ((root (file-name-as-directory (expand-file-name root)))
        saved stale)
    (dolist (buf (buffer-list))
      (with-current-buffer buf
        (when (and buffer-file-name
                   (buffer-modified-p)
                   (string-prefix-p root (expand-file-name buffer-file-name)))
          (if (not (verify-visited-file-modtime))
              (push buffer-file-name stale)
            (when (with-demoted-errors "ordo-chat: could not save buffer: %S"
                    (save-buffer)
                    t)
              (push buffer-file-name saved))))))
    (when stale
      (message "ordo-chat: not saving %d buffer(s) whose file changed on disk: %s"
               (length stale)
               (mapconcat #'file-name-nondirectory (nreverse stale) ", ")))
    (nreverse saved)))

(defun ordo-chat--save-before-prompt ()
  "Save the chat's project buffers, if `ordo-chat-save-before-prompt' says so.
The chat buffer runs in its session's project, so `default-directory'
is the root to save under.  The save is a cost the user accepted, so it
is announced."
  (when ordo-chat-save-before-prompt
    (when-let* ((saved (ordo-chat--save-project-buffers default-directory)))
      (message "ordo-chat: saved %d modified buffer(s) before prompting"
               (length saved)))))

(defun ordo--context-usage-face (percentage)
  "Return the face for context usage at PERCENTAGE.
Green for normal, yellow for warning, red for critical."
  (cond
   ((>= percentage 85) 'ordo-error)
   ((>= percentage 60) 'ordo-warning)
   (t 'ordo-success)))

(defun ordo--context-usage-indicator-bar (usage context-used context-size)
  "Return a bar indicator for context USAGE.
CONTEXT-USED and CONTEXT-SIZE are token counts."
  (let* ((percentage (/ (* 100.0 context-used) context-size))
         (indicator (cond
                     ((>= percentage 100) "█")
                     ((>= percentage 87.5) "▇")
                     ((>= percentage 75) "▆")
                     ((>= percentage 62.5) "▅")
                     ((>= percentage 50) "▄")
                     ((>= percentage 37.5) "▃")
                     ((>= percentage 25) "▂")
                     ((> percentage 0) "▁")
                     (t nil))))
    (when indicator
      (propertize indicator
                  'face (ordo--context-usage-face percentage)
                  'help-echo (ordo--format-usage usage)))))

(defun ordo--context-usage-indicator-detailed (usage context-used context-size)
  "Return a detailed indicator for context USAGE.
CONTEXT-USED and CONTEXT-SIZE are token counts.
Format: \"29k/200k (29%)\"."
  (let ((percentage (/ (* 100.0 context-used) context-size)))
    (propertize (format "%s/%s (%.0f%%%%)"
                        (ordo--format-number-compact context-used)
                        (ordo--format-number-compact context-size)
                        percentage)
                'face (ordo--context-usage-face percentage)
                'help-echo (ordo--format-usage usage))))

(defun ordo--context-usage-indicator ()
  "Return a string indicating context usage percentage.
Dispatches to bar or detailed indicator based on
`ordo-show-context-usage-indicator'.
Only returns an indicator if enabled and usage data is available."
  (when-let* ((ordo-show-context-usage-indicator)
              ((ordo--usage-has-data-p (ordo--session-usage)))
              (usage (ordo--session-usage))
              (context-used (map-elt usage :context-used))
              (context-size (map-elt usage :context-size))
              ((> context-size 0)))
    (pcase ordo-show-context-usage-indicator
      ('detailed
       (ordo--context-usage-indicator-detailed usage context-used context-size))
      (_
       (ordo--context-usage-indicator-bar usage context-used context-size)))))

(provide 'ordo-chat-usage)
;;; ordo-chat-usage.el ends here
