;;; ordo-styles.el --- Status/kind label style. -*- lexical-binding: t; -*-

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
;; Copied into ordo from agent-shell 20261120.1305, agent-shell-styles.el, and renamed.

;;; Commentary:
;;
;; The label a tool call's status and kind are drawn with.
;;
;; Report issues at https://github.com/xenodium/agent-shell/issues
;;
;; ✨ Please support this work https://github.com/sponsors/xenodium ✨

;;; Code:

(require 'map)
(require 'seq)
(require 'ordo-faces)

(declare-function ordo--add-text-properties "ordo-ui")

(defun ordo--short-kind-label (kind)
  "Return a short label for tool call KIND string."
  (pcase kind
    ("search" "find")
    ("execute" "command")
    (_ kind)))

(defun ordo--status-config (status)
  "Return alist with :label, :icon, and :face for STATUS string.

  (ordo--status-config \"completed\")
  ;; => ((:label . \"done\") (:icon . \"✓\") (:face . ordo-success))"
  (pcase status
    ("pending" '((:label . "wait") (:icon . "◔") (:face . ordo-pending)))
    ("in_progress" '((:label . "busy") (:icon . "◔") (:face . ordo-warning)))
    ("completed" '((:label . "done") (:icon . "✓") (:face . ordo-success)))
    ("failed" '((:label . "error") (:icon . "✗") (:face . ordo-error)))
    (_ '((:label . "unknown") (:icon . "?") (:face . ordo-warning)))))

(defun ordo--icon-and-kind-status-kind-label (status kind)
  "Render STATUS as a colored icon followed by KIND as a heading.

KIND is capitalized and shares `ordo-section-heading' with the
\"Thinking\" label and the activity group header, so every entry in a
group reads at the same weight, with the title beside it plain.  Nothing
is padded: fragments sit a blank line apart, so a fixed kind column buys
no scanning and only opens a gap.  Entries carrying no KIND, like plan
steps, render the icon alone.

  (ordo--icon-and-kind-status-kind-label \"completed\" \"execute\")
  ;; => \"✓ Command\"

  (ordo--icon-and-kind-status-kind-label \"pending\" nil)
  ;; => \"◔\"

STATUS is a string like \"completed\" or nil.
KIND is a string like \"read\" or nil.
Returns a propertized string or nil."
  (let* ((status-config (ordo--status-config status))
         (status-text (when status
                        (propertize (map-elt status-config :icon)
                                    'font-lock-face (map-elt status-config :face))))
         (kind-text (when kind
                      (propertize (capitalize
                                   (string-replace
                                    "_" " "
                                    (ordo--short-kind-label kind)))
                                  'font-lock-face 'ordo-section-heading))))
    (if (and status-text kind-text)
        (concat status-text " " kind-text)
      (or status-text kind-text))))

(provide 'ordo-styles)

;;; ordo-styles.el ends here
