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

;;; The gate's check runner and :after-check recorder, for both crew suites

(defun gate-test--sync-run (_unit dir argv run-dir)
  "Run ARGV in DIR, waiting for it; return `process'.
ARGV arrives already wrapped, as the systemd runner receives it, so a
run that leaves no `exit' file fails here too."
  (let ((default-directory dir))
    (apply #'call-process (car argv) nil nil nil (cdr argv)))
  'process)

(defun gate-test--report-script (&optional exit)
  "Write an :after-check script; return (SCRIPT . LOG), the file it records in.
Each call adds the line \"VERDICT|RUN|BUNDLE|ITEMS\" to LOG.  RUN is
\"run\" when the second argument is a directory and that argument in
brackets otherwise.  ITEMS is `ORDO_GATE_ITEMS' with \"=\" for each tab
and \",\" for each newline.  The script exits EXIT, or 0."
  (let ((script (make-temp-file "gate-report" nil ".sh"))
        (log (make-temp-file "gate-report-log")))
    (with-temp-file script
      (insert "[ -d \"$2\" ] && run=run || run=\"[$2]\"\n"
              "printf '%s|%s|%s|%s\\n' \"$1\" \"$run\" \"$ORDO_GATE_BUNDLE\" "
              "\"$(printf '%s' \"$ORDO_GATE_ITEMS\" | tr '\\t\\n' '=,')\" >> " log "\n"
              (format "exit %d\n" (or exit 0))))
    (cons script log)))

(defun gate-test--reports (log)
  "The lines the :after-check script wrote to LOG, sorted, once every report ended.
Reports started in one tick run side by side, so their order in LOG is
not fixed."
  (while (seq-some (lambda (p) (string-prefix-p "ordo-gate-report" (process-name p)))
                   (process-list))
    (accept-process-output nil 0.05))
  (with-temp-buffer
    (insert-file-contents log)
    (sort (split-string (buffer-string) "\n" t) #'string<)))

(provide 'ordo-crew-test-git)
;;; ordo-crew-test-git.el ends here
