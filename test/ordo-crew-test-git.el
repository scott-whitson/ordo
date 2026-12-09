;;; ordo-crew-test-git.el --- Shared crew test helpers -*- lexical-binding: t; -*-
;;; Commentary:
;; The project, git and age helpers the queue and gate suites share.
;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'ordo-crew-queue)

(defmacro crew-test--with-project (root &rest body)
  "Bind ROOT to a fresh project directory and run BODY with a fresh queue directory."
  (declare (indent 1))
  `(let* ((ordo-crew-directory (file-name-as-directory (make-temp-file "crew-q" t)))
          (,root (let ((d (expand-file-name "my-app/" (make-temp-file "crew-root" t))))
                   (make-directory d t) d))
          (ordo-crew-changed-hook nil))
     (unwind-protect (progn ,@body)
       (dolist (b (buffer-list))
         (when (and (buffer-file-name b)
                    (string-prefix-p ordo-crew-directory (buffer-file-name b)))
           (with-current-buffer b (set-buffer-modified-p nil))
           (kill-buffer b))))))

(defun crew-test--age (root id days)
  "Back-date every log line of item ID in ROOT's queue by DAYS."
  (ordo-crew--with-queue root
    (ordo-crew--goto id)
    (let ((end (save-excursion (org-end-of-subtree t t) (point)))
          (stamp (format-time-string "[%Y-%m-%d %a %H:%M]" (time-subtract nil (* days 86400)))))
      (while (re-search-forward "^- \\[[^]]+\\]" end t)
        (replace-match (concat "- " stamp) t t)))))

(defun crew-test--git (root &rest args)
  "Run git ARGS in ROOT, failing the test on error."
  (let ((default-directory root))
    (should (eql 0 (apply #'call-process "git" nil nil nil
                          "-c" "user.name=t" "-c" "user.email=t@t" args)))))

(defun crew-test--git-out (root &rest args)
  "Run git ARGS in ROOT; return its trimmed output."
  (with-temp-buffer
    (let ((default-directory root))
      (should (eql 0 (apply #'call-process "git" nil t nil args))))
    (string-trim (buffer-string))))

(defun crew-test--repo (root)
  "Make ROOT a repository on main with one commit, and return its sha."
  (crew-test--git root "init" "-q" "-b" "main")
  (crew-test--git root "commit" "-q" "--allow-empty" "-m" "start")
  (crew-test--git-out root "rev-parse" "HEAD"))

(provide 'ordo-crew-test-git)
;;; ordo-crew-test-git.el ends here
