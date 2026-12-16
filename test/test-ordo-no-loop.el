;;; test-ordo-no-loop.el --- the self-improvement loop is gone -*- lexical-binding: t; -*-
;;
;; The loop that let a session propose changes to ordo, its session
;; command and its retrieval harness never ran a session, and were
;; deleted.  This suite pins the absence: a stray `require' or a test
;; helper can bring a deleted file back with every other suite green.
;;; Code:

(require 'ert)
(defvar anl-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path anl-root)

(ert-deftest anl-the-loop-cannot-be-required ()
  (dolist (feature '(ordo-loop ordo-self ordo-eval))
    (should-not (require feature nil t))
    (should-not (file-exists-p
                 (expand-file-name (format "%s.el" feature) anl-root)))))

(ert-deftest anl-no-live-file-names-the-loop ()
  "No root ordo*.el, README.org or AGENTS.md names a loop feature."
  (let ((offenders '()))
    (dolist (file (append (directory-files anl-root t "\\`ordo.*\\.el\\'")
                          (mapcar (lambda (f) (expand-file-name f anl-root))
                                  '("README.org" "AGENTS.md"))))
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (while (re-search-forward "ordo-\\(loop\\|self\\|eval\\)\\b" nil t)
          (push (format "%s:%d" (file-relative-name file anl-root)
                        (line-number-at-pos))
                offenders))))
    (should (equal offenders '()))))

(provide 'test-ordo-no-loop)
;;; test-ordo-no-loop.el ends here
