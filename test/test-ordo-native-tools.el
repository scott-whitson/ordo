;;; test-ordo-native-tools.el --- native loop: the six tools -*- lexical-binding: t; -*-
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(add-to-list 'load-path (expand-file-name ".." (file-name-directory
                                                (or load-file-name buffer-file-name))))
(require 'ert)
(require 'cl-lib)
(require 'ordo-native-tools)
(require 'ordo-test-helpers)

(defmacro ant-with (spec &rest body)
  "Run BODY with SPEC (S PROJECT) bound to a session and its temp project.
The project holds a.el (\"(needle)\\n\") and b.txt.  Buffers visiting
files of the project are killed afterwards."
  (declare (indent 1))
  (let ((s (nth 0 spec)) (project (nth 1 spec)))
    `(let* ((,project (file-name-as-directory (make-temp-file "ant-proj" t)))
            (ordo-session--registry (make-hash-table :test #'equal))
            (ordo-session-events-functions nil)
            (,s (ordo-session-create (make-ordo-test-backend) ,project "t")))
       (with-temp-file (expand-file-name "a.el" ,project) (insert "(needle)\n"))
       (with-temp-file (expand-file-name "b.txt" ,project) (insert "text\n"))
       (unwind-protect (progn ,@body)
         (dolist (b (buffer-list))
           (when (and (buffer-file-name b)
                      (string-prefix-p (file-truename ,project)
                                       (file-truename (buffer-file-name b))))
             (with-current-buffer b (set-buffer-modified-p nil))
             (kill-buffer b)))
         (delete-directory ,project t)))))

(defun ant-run (s tool args &optional limit)
  "Run TOOL with ARGS on session S and wait for its result plist."
  (let (result)
    (ordo-native-tools-run s tool args limit (lambda (r) (setq result r)))
    (ordo-test-wait-until (lambda () result))))

(defun ant-file (project name)
  "Return the text of NAME in PROJECT."
  (with-temp-buffer (insert-file-contents (expand-file-name name project)) (buffer-string)))

;;; The permission rule

(ert-deftest ant-the-permission-table ()
  (dolist (row '(("read" "ask" nil nil) ("read" "edit" nil nil) ("read" "auto" nil nil)
                 ("grep" "ask" nil nil) ("find" "auto" nil nil)
                 ("read" "auto" t t) ("grep" "auto" t t) ("find" "auto" t t)
                 ("write" "ask" nil t) ("write" "edit" nil nil) ("write" "auto" nil nil)
                 ("edit" "ask" nil t) ("edit" "edit" nil nil) ("edit" "auto" nil nil)
                 ("write" "auto" t t) ("edit" "edit" t t)
                 ("shell" "ask" nil t) ("shell" "edit" nil t) ("shell" "auto" nil nil)
                 ("shell" "auto" t t)
                 ("crew_list" "ask" nil nil) ("crew_show" "auto" t nil)))
    (pcase-let ((`(,tool ,mode ,outside ,expected) row))
      (should (eq expected (and (ordo-native-tools-asks-p tool mode outside) t))))))

(ert-deftest ant-an-unknown-mode-asks ()
  (should (ordo-native-tools-asks-p "write" "nonsense" nil))
  (should (ordo-native-tools-asks-p "shell" nil nil)))

(ert-deftest ant-a-symlink-out-of-the-project-is-outside ()
  (ant-with (s project)
    (let ((elsewhere (make-temp-file "ant-out" t)))
      (unwind-protect
          (progn
            (make-symbolic-link elsewhere (expand-file-name "link" project))
            (should (ordo-native-tools-outside-p s (ordo-native-tools-resolve s "link")))
            (should (ordo-native-tools-outside-p s (ordo-native-tools-resolve s "link/x"))))
        (delete-directory elsewhere t)))))

(ert-deftest ant-dotdot-out-of-the-project-is-outside ()
  (ant-with (s project)
    (should (ordo-native-tools-outside-p s (ordo-native-tools-resolve s "../other/x")))
    (should (ordo-native-tools-outside-p
             s (ordo-native-tools-resolve
                s (expand-file-name "sibling/x" (file-name-directory
                                                 (directory-file-name project))))))
    (should-not (ordo-native-tools-outside-p s (ordo-native-tools-resolve s "src/../a.el")))))

(ert-deftest ant-a-new-file-inside-is-inside ()
  (ant-with (s _project)
    (should-not (ordo-native-tools-outside-p s (ordo-native-tools-resolve s "new/dir/f.el")))))

(ert-deftest ant-paths-name-what-a-call-touches ()
  (should (equal (ordo-native-tools-paths "read" '(:path "a.el")) '("a.el")))
  (should (equal (ordo-native-tools-paths "grep" '(:pattern "x")) '(".")))
  (should (equal (ordo-native-tools-paths "find" '(:glob "*" :path "/etc")) '("/etc")))
  (should-not (ordo-native-tools-paths "shell" '(:command "ls"))))

(ert-deftest ant-the-definitions-name-six-tools ()
  (should (equal (mapcar (lambda (d) (plist-get (plist-get d :function) :name))
                         (ordo-native-tools-definitions))
                 '("read" "write" "edit" "shell" "grep" "find")))
  ;; They serialize as the API wants them.
  (should (stringp (json-serialize (vconcat (ordo-native-tools-definitions))))))

(ert-deftest ant-the-entry-uses-acp-kinds-and-raw-input ()
  (ant-with (s project)
    (let ((entry (ordo-native-tools-entry "edit" '(:path "a.el") s)))
      (should (equal (plist-get entry :kind) "edit"))
      (should (equal (plist-get entry :rawInput) '(:path "a.el")))
      (should (equal (plist-get (aref (plist-get entry :locations) 0) :path)
                     (expand-file-name "a.el" project))))
    (should (equal (plist-get (ordo-native-tools-entry "shell" '(:command "ls") s) :kind)
                   "execute"))
    (should (equal (plist-get (ordo-native-tools-entry "grep" '(:pattern "x") s) :kind)
                   "search"))))

;;; read

(ert-deftest ant-read-numbers-lines-and-honours-a-range ()
  (ant-with (s project)
    (with-temp-file (expand-file-name "abc" project) (insert "a\nb\nc\n"))
    (let ((text (plist-get (ant-run s "read" '(:path "abc" :offset 2 :limit 1)) :text)))
      (should (string-match-p "2\tb" text))
      (should-not (string-match-p "a" text)))))

(ert-deftest ant-read-sees-an-unsaved-buffer ()
  (ant-with (s project)
    (with-current-buffer (find-file-noselect (expand-file-name "a.el" project))
      (goto-char (point-max))
      (insert "(unsaved)\n"))
    (should (string-match-p "unsaved" (plist-get (ant-run s "read" '(:path "a.el")) :text)))))

(ert-deftest ant-read-of-a-missing-file-fails ()
  (ant-with (s _project)
    (let ((r (ant-run s "read" '(:path "nope.el"))))
      (should (plist-get r :failed))
      (should (string-match-p "nope.el" (plist-get r :text))))))

(ert-deftest ant-read-of-a-binary-file-says-so ()
  (ant-with (s project)
    (with-temp-file (expand-file-name "bin" project) (insert "a\0b"))
    (let ((r (ant-run s "read" '(:path "bin"))))
      (should (plist-get r :failed))
      (should (string-match-p "binary" (plist-get r :text))))))

;;; write and edit

(ert-deftest ant-write-creates-a-file-with-a-diff ()
  (ant-with (s project)
    (let ((r (ant-run s "write" '(:path "new/f.el" :content "hi\n"))))
      (should-not (plist-get r :failed))
      (should (equal (ant-file project "new/f.el") "hi\n"))
      (let ((diff (car (plist-get r :content))))
        (should (equal (plist-get diff :type) "diff"))
        (should (equal (plist-get diff :newText) "hi\n"))
        (should-not (plist-get diff :oldText))))))

(ert-deftest ant-edit-replaces-one-exact-string ()
  (ant-with (s project)
    (let ((r (ant-run s "edit" '(:path "a.el" :old_string "needle" :new_string "pin"))))
      (should-not (plist-get r :failed))
      (should (equal (ant-file project "a.el") "(pin)\n"))
      (let ((diff (car (plist-get r :content))))
        (should (equal (plist-get diff :type) "diff"))
        (should (equal (plist-get diff :path) (expand-file-name "a.el" project)))
        (should (equal (plist-get diff :oldText) "(needle)\n"))
        (should (equal (plist-get diff :newText) "(pin)\n"))))))

(ert-deftest ant-edit-fails-when-absent ()
  (ant-with (s project)
    (let ((r (ant-run s "edit" '(:path "a.el" :old_string "hay" :new_string "x"))))
      (should (plist-get r :failed))
      (should (equal (ant-file project "a.el") "(needle)\n")))))

(ert-deftest ant-edit-fails-when-not-unique ()
  (ant-with (s project)
    (with-temp-file (expand-file-name "a.el" project) (insert "x x\n"))
    (let ((r (ant-run s "edit" '(:path "a.el" :old_string "x" :new_string "y"))))
      (should (plist-get r :failed))
      (should (string-match-p "2 times" (plist-get r :text)))
      (should (equal (ant-file project "a.el") "x x\n")))))

(ert-deftest ant-edit-goes-through-a-visiting-buffer ()
  (ant-with (s project)
    (let ((buffer (find-file-noselect (expand-file-name "a.el" project))))
      (ant-run s "edit" '(:path "a.el" :old_string "needle" :new_string "pin"))
      (with-current-buffer buffer
        (should (equal (buffer-string) "(pin)\n"))
        (should-not (buffer-modified-p))))))

(ert-deftest ant-a-write-over-unsaved-edits-raises-a-conflict ()
  (ant-with (s project)
    (with-current-buffer (find-file-noselect (expand-file-name "a.el" project))
      (insert ";; mine\n"))
    (let (result)
      (ordo-native-tools-run s "write" '(:path "a.el" :content "theirs\n") nil
                             (lambda (r) (setq result r)))
      (let ((conflict (ordo-session-last-entry s 'conflict)))
        (should conflict)
        (should (eq (ordo-session-status s) 'needs-you))
        (should-not result)
        (ordo-session-resolve-conflict s (plist-get conflict :id) 'keep))
      (should (plist-get result :failed))
      (should (equal (ant-file project "a.el") "(needle)\n")))))

;;; shell

(ert-deftest ant-shell-returns-output-and-exit-code ()
  (ant-with (s _project)
    (let ((r (ant-run s "shell" '(:command "echo hi; exit 3"))))
      (should (plist-get r :failed))
      (should (string-match-p "hi" (plist-get r :text)))
      (should (string-match-p "exit code 3" (plist-get r :text))))))

(ert-deftest ant-shell-times-out ()
  (ant-with (s _project)
    (let (result proc)
      (setq proc (ordo-native-tools-run s "shell" '(:command "sleep 5" :timeout 1) nil
                                        (lambda (r) (setq result r))))
      (ordo-test-wait-until (lambda () result) 4)
      (should (plist-get result :failed))
      (should (string-match-p "timed out after 1" (plist-get result :text)))
      (should-not (process-live-p proc)))))

(ert-deftest ant-shell-input-is-closed ()
  ;; A command that reads its input must not wait until the timeout.
  (ant-with (s _project)
    (let ((r (ant-run s "shell" '(:command "cat; echo done" :timeout 3) nil)))
      (should-not (plist-get r :failed))
      (should (string-match-p "done" (plist-get r :text))))))

(ert-deftest ant-shell-runs-in-the-project ()
  (ant-with (s project)
    (should (string-match-p (regexp-quote (directory-file-name (file-truename project)))
                            (plist-get (ant-run s "shell" '(:command "pwd -P")) :text)))))

;;; grep and find

(ert-deftest ant-grep-finds-with-and-without-ripgrep ()
  (ant-with (s _project)
    (dolist (rg (list ordo-native-tools-rg-program nil))
      (when (or (null rg) (executable-find rg))
        (let* ((ordo-native-tools-rg-program rg)
               (r (ant-run s "grep" '(:pattern "needle"))))
          (should-not (plist-get r :failed))
          (should (string-match-p "^a\\.el:1:" (plist-get r :text))))))))

(ert-deftest ant-grep-with-no-match-is-not-a-failure ()
  (ant-with (s _project)
    (dolist (rg (list ordo-native-tools-rg-program nil))
      (when (or (null rg) (executable-find rg))
        (let* ((ordo-native-tools-rg-program rg)
               (r (ant-run s "grep" '(:pattern "absent-zzz"))))
          (should-not (plist-get r :failed))
          (should (string-match-p "No matches" (plist-get r :text))))))))

(ert-deftest ant-find-matches-a-glob ()
  (ant-with (s _project)
    (dolist (rg (list ordo-native-tools-rg-program nil))
      (when (or (null rg) (executable-find rg))
        (let* ((ordo-native-tools-rg-program rg)
               (text (plist-get (ant-run s "find" '(:glob "*.el")) :text)))
          (should (string-match-p "^a\\.el$" text))
          (should-not (string-match-p "b\\.txt" text)))))))

;;; Cutting

(ert-deftest ant-output-is-cut-keeping-start-and-end ()
  (let* ((text (concat (make-string 1000 ?x) "END"))
         (cut (ordo-native-tools-cut text 100)))
    (should (string-prefix-p "x" cut))
    (should (string-suffix-p "END" cut))
    (should (string-match-p "characters cut" cut))
    (should (<= (length cut) (+ 100 40)))
    (should (equal (ordo-native-tools-cut "short" 100) "short"))))

(ert-deftest ant-tool-output-is-cut-to-the-limit ()
  (ant-with (s _project)
    (let ((text (plist-get (ant-run s "shell" '(:command "seq 1 100000") 200) :text)))
      (should (string-match-p "^1\n" text))
      (should (string-match-p "100000" text))
      (should (string-match-p "characters cut" text)))))

(provide 'test-ordo-native-tools)
;;; test-ordo-native-tools.el ends here
