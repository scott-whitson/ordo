;;; test-ordo-ui.el --- ordo's copied display libraries -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; Covers ordo-ui, ordo-markdown, ordo-faces, ordo-styles and ordo-shell,
;; which are agent-shell's and shell-maker's code under ordo's names.

;;; Code:

(require 'ert)
(require 'cl-lib)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-ui)
(require 'ordo-markdown)
(require 'ordo-faces)
(require 'ordo-styles)
(require 'ordo-shell)

(defconst atui--root
  (expand-file-name ".." (file-name-directory (or load-file-name buffer-file-name))))

(ert-deftest atui-fragment-roundtrip ()
  "A fragment collapses and expands, hiding and showing its body."
  (with-temp-buffer
    (let ((inhibit-read-only t))
      (ordo-ui-update-fragment
       (ordo-ui-make-fragment-model :namespace-id "1" :block-id "b"
                                   :label-left "Label" :body "the body text")
       :expanded t)
      (goto-char (point-min))
      (search-forward "the body text")
      (should-not (invisible-p (match-beginning 0)))
      (goto-char (point-min))
      (search-forward "Label")
      (ordo-ui-toggle-fragment)
      (goto-char (point-min))
      (search-forward "the body text")
      (should (invisible-p (match-beginning 0)))
      (goto-char (point-min))
      (search-forward "Label")
      (ordo-ui-toggle-fragment)
      (goto-char (point-min))
      (search-forward "the body text")
      (should-not (invisible-p (match-beginning 0))))))

(ert-deftest atui-no-symbol-collision ()
  "The five copied files define no symbol another ordo*.el or Emacs defines."
  (let* ((five '("ordo-ui" "ordo-markdown" "ordo-faces" "ordo-styles" "ordo-shell"))
         (others (cl-remove-if
                  (lambda (f) (member (file-name-base f) five))
                  (directory-files atui--root t "\\`ordo.*\\.el\\'")))
         (expr (format "(let (before)
  (dolist (f '%S) (load f nil t))
  (dolist (e load-history)
    (when (and (stringp (car e))
               (not (string-match-p \"/ordo-\\\\(ui\\\\|markdown\\\\|faces\\\\|styles\\\\|shell\\\\)\\\\.el\" (car e))))
      (dolist (x (cdr e))
        (let ((s (if (consp x) (and (not (memq (car x) '(provide require))) (cdr x)) x)))
          (when (and s (symbolp s)) (push s before))))))
  (let ((seen (make-hash-table :test 'eq)) dup)
    (dolist (s before) (puthash s t seen))
    (dolist (n '%S) (load (expand-file-name n \"%s\") nil t))
    (dolist (e load-history)
      (when (and (stringp (car e))
                 (string-match-p \"/ordo-\\\\(ui\\\\|markdown\\\\|faces\\\\|styles\\\\|shell\\\\)\\\\.el\" (car e)))
        (dolist (x (cdr e))
          (let ((s (if (consp x) (and (not (memq (car x) '(provide require))) (cdr x)) x)))
            (when (and s (symbolp s) (gethash s seen)) (push s dup))))))
    (princ (format \"%%S\" (delete-dups dup)))))"
                       others five atui--root))
         (out (with-temp-buffer
                (call-process (expand-file-name invocation-name invocation-directory)
                              nil t nil "-Q" "-batch" "-L" atui--root
                              "--eval" "(progn (require 'package) (package-initialize))"
                              "--eval" expr)
                (buffer-string))))
    (should (equal out "nil"))))

(provide 'test-ordo-ui)
;;; test-ordo-ui.el ends here
