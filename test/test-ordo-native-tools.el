;;; test-ordo-native-tools.el --- native loop: the tools -*- lexical-binding: t; -*-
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

(ert-deftest ant-an-unknown-crew-tool-asks-and-is-not-exempt ()
  ;; Only the crew tools ordo registers skip the ask; the model picks names.
  (should (ordo-native-tools-asks-p "crew_x" "auto" nil))
  (should (ordo-native-tools-asks-p "crew_x" "auto" t))
  (should-not (ordo-native-tools-asks-p "crew_list" "ask" t)))

(ert-deftest ant-the-crew-allow-list-is-the-crew-s-tools ()
  (require 'ordo-crew-rpc)
  (should (equal (sort (copy-sequence ordo-native-tools-crew-tools) #'string<)
                 (sort (mapcar (lambda (tool) (plist-get tool :name)) ordo-crew--mcp-tools)
                       #'string<))))

(ert-deftest ant-a-dangling-symlink-out-is-outside ()
  (ant-with (s project)
    (let ((out (make-temp-file "ant-out" t)))
      (unwind-protect
          (progn
            ;; A file link whose target does not exist yet.
            (make-symbolic-link (expand-file-name "pwned" out) (expand-file-name "dang" project))
            (should (ordo-native-tools-outside-p s (ordo-native-tools-resolve s "dang")))
            (should (ordo-native-tools-call-asks-p s "write" '(:path "dang" :content "x") "auto"))
            ;; A directory link whose target does not exist yet.
            (make-symbolic-link (expand-file-name "newdir" out) (expand-file-name "dd" project))
            (should (ordo-native-tools-outside-p s (ordo-native-tools-resolve s "dd/f")))
            (should (ordo-native-tools-call-asks-p s "write" '(:path "dd/f" :content "x") "auto"))
            (should-not (file-exists-p (expand-file-name "pwned" out))))
        (delete-directory out t)))))

(ert-deftest ant-a-remote-path-is-refused-without-touching-it ()
  (ant-with (s _project)
    ;; Loading TRAMP reads local files; only the remote paths are off limits.
    (cl-letf* ((remote (lambda (args) (and (stringp (car args))
                                           (string-match-p "\\`/\\(?:ssh\\|sudo\\):" (car args)))))
               (truename (symbol-function 'file-truename))
               (exists (symbol-function 'file-exists-p))
               ((symbol-function 'file-truename)
                (lambda (&rest args)
                  (if (funcall remote args) (ert-fail (format "file-truename %S" args))
                    (apply truename args))))
               ((symbol-function 'file-exists-p)
                (lambda (&rest args)
                  (if (funcall remote args) (ert-fail (format "file-exists-p %S" args))
                    (apply exists args)))))
      (dolist (path '("/ssh:h:/x" "/sudo::/etc/shadow"))
        (should-error (ordo-native-tools-resolve s path) :type 'ordo-native-tools-error)
        ;; Asking is moot: the call is an error result, so it never asks.
        (should-not (ordo-native-tools-call-asks-p s "read" (list :path path) "ask"))
        (let (result)
          (ordo-native-tools-run s "read" (list :path path) nil (lambda (r) (setq result r)))
          (should (plist-get result :failed))
          (should (string-match-p "remote paths are not supported" (plist-get result :text))))))))

;; The handler is a stand-in, so the test opens no TRAMP connection.
(ert-deftest ant-a-path-that-expands-to-a-remote-one-is-refused ()
  "The remote part can sit behind `..', where the raw path hides it."
  (ant-with (s project)
    (let* ((touched nil)
           ;; One `..' for each directory of the project: more would stay
           ;; as /../ and name a local file.
           (climb (mapconcat (lambda (_) "..") (split-string project "/" t) "/"))
           (file-name-handler-alist
            (list (cons "\\`/antremote:"
                        (lambda (op &rest args)
                          (if (eq op 'file-remote-p)
                              "/antremote:h:"
                            (push op touched)
                            (let ((file-name-handler-alist nil)) (apply op args))))))))
      (dolist (path (list "/x/../antremote:h:~/y" (concat climb "/antremote:h:/etc/shadow")))
        (let ((err (should-error (ordo-native-tools-resolve s path)
                                 :type 'ordo-native-tools-error)))
          (should (equal (cadr err) (format "remote paths are not supported: %s" path))))
        (let (result)
          (ordo-native-tools-run s "read" (list :path path) nil (lambda (r) (setq result r)))
          (should (plist-get result :failed))
          (should (string-match-p "remote paths are not supported" (plist-get result :text)))))
      ;; Expanding hands the collapsed name to its handler, which for a
      ;; real remote method can open the connection.
      (should-not touched))))

(ert-deftest ant-guarded-files-ask-except-in-auto ()
  (ant-with (s _project)
    (dolist (path '(".git/config" ".git/hooks/pre-commit" "sub/.git/x" ".githooks/pre-push"
                    ".envrc" "sub/.envrc" ".dir-locals.el" "lib/.dir-locals-2.el"))
      (dolist (tool '("write" "edit"))
        (should (ordo-native-tools-call-asks-p s tool (list :path path) "edit"))
        (should-not (ordo-native-tools-call-asks-p s tool (list :path path) "auto"))))
    ;; Ordinary files in edit mode do not ask, and reading a guarded file does not.
    (should-not (ordo-native-tools-call-asks-p s "write" '(:path "src/a.el") "edit"))
    (should-not (ordo-native-tools-call-asks-p s "read" '(:path ".git/config") "ask"))))

(ert-deftest ant-guarded-names-match-in-any-case ()
  ;; A case-insensitive file system (drvfs, macOS) maps .GIT to .git.
  (ant-with (s _project)
    (dolist (path '(".GIT/config" ".Git/hooks/x" ".DIR-LOCALS.EL" ".EnvRC" ".GITHOOKS/x"))
      (should (ordo-native-tools-call-asks-p s "write" (list :path path) "edit")))))

(ert-deftest ant-a-file-named-like-a-guarded-directory-is-guarded ()
  ;; In a worktree or submodule .git is a file that points git elsewhere.
  (ant-with (s _project)
    (dolist (path '(".git" "sub/.git" ".githooks" ".GIT"))
      (should (ordo-native-tools-call-asks-p s "write" (list :path path :content "gitdir: evil")
                                             "edit")))))

(ert-deftest ant-a-link-to-a-guarded-file-is-guarded ()
  (ant-with (s project)
    (make-directory (expand-file-name ".git" project))
    (with-temp-file (expand-file-name ".git/config" project) (insert "x"))
    (make-symbolic-link (expand-file-name ".git/config" project) (expand-file-name "cfg" project))
    (should (ordo-native-tools-call-asks-p s "write" '(:path "cfg" :content "y") "edit"))))

(ert-deftest ant-malformed-arguments-are-an-error-result ()
  (ant-with (s _project)
    (let ((before (length (buffer-list))))
      (dolist (call '(("grep" (:pattern nil)) ("grep" (:pattern 3))
                      ("find" (:glob nil)) ("read" (:path "a\0b"))
                      ("read" (:path nil)) ("shell" (:command nil))
                      ("edit" (:path "a.el" :old_string nil :new_string "x"))))
        (let (result)
          (should-not (condition-case err
                          (progn (ordo-native-tools-run s (car call) (cadr call) nil
                                                        (lambda (r) (setq result r)))
                                 nil)
                        (error err)))
          (ordo-test-wait-until (lambda () result))
          (should (plist-get result :failed))))
      (should (= before (length (buffer-list)))))))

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

(ert-deftest ant-the-definitions-name-the-ten-tools ()
  (should (equal (mapcar (lambda (d) (plist-get (plist-get d :function) :name))
                         (ordo-native-tools-definitions))
                 '("read" "write" "edit" "shell" "grep" "find"
                   "web_fetch" "web_search" "history" "delegate")))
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

(ert-deftest ant-runaway-output-stops-the-command ()
  (ant-with (s _project)
    (let (result proc)
      (setq proc (ordo-native-tools-run s "shell" '(:command "yes") 1000
                                        (lambda (r) (setq result r))))
      (ordo-test-wait-until (lambda () result) 4)
      (should-not (process-live-p proc))
      (should (plist-get result :failed))
      (should (string-match-p "output stopped" (plist-get result :text)))
      (should (< (length (plist-get result :text)) 2000)))))

(ert-deftest ant-the-model-cannot-raise-or-break-the-timeout ()
  (ant-with (s _project)
    ;; A huge timeout is capped by the setting.
    (let ((ordo-native-tools-shell-timeout 1))
      (let ((r (ant-run s "shell" '(:command "sleep 5" :timeout 100000))))
        (should (string-match-p "timed out after 1" (plist-get r :text)))))
    ;; A negative or non-numeric one is ignored, not fired at once.
    (dolist (bad '(-1 0 "10"))
      (let ((r (ant-run s "shell" (list :command "sleep 0.2; echo ok" :timeout bad))))
        (should-not (plist-get r :failed))
        (should (string-match-p "ok" (plist-get r :text)))))))

(ert-deftest ant-shell-runs-in-the-project ()
  (ant-with (s project)
    (should (string-match-p (regexp-quote (directory-file-name (file-truename project)))
                            (plist-get (ant-run s "shell" '(:command "pwd -P")) :text)))))

;; `cat' of an executable once put raw bytes in the conversation, and every
;; request after it failed: `json-serialize' refuses them.
(ert-deftest ant-binary-output-can-be-sent ()
  (ant-with (s _project)
    (dolist (limit '(nil 20))
      (let ((r (ant-run s "shell" '(:command "printf 'caf\\303\\251 \\177ELF\\000\\270\\377 end of the output'")
                        limit)))
        (should-not (plist-get r :failed))
        (should (string-match-p "the output" (plist-get r :text)))
        (should-not (string-search "\0" (plist-get r :text)))
        (should (json-serialize (list :text (plist-get r :text)
                                      :full (or (plist-get r :full) "")
                                      :content (vconcat (plist-get r :content)))))
        (should (string-search "caf\u00e9 \177ELF\uFFFD\uFFFD\uFFFD"
                               (or (plist-get r :full) (plist-get r :text))))))))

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

(ert-deftest ant-a-command-that-exits-before-eof-is-not-a-failure ()
  ;; A fast command can exit before its end-of-file is sent, and sending
  ;; it then signals "not running"; that is no failure of the command.
  (ant-with (s _project)
    (cl-letf (((symbol-function 'process-send-eof)
               (lambda (&rest _) (error "Process ordo-native-grep not running"))))
      (let ((r (ant-run s "grep" '(:pattern "absent-zzz"))))
        (should-not (plist-get r :failed))
        (should (string-match-p "No matches" (plist-get r :text)))))))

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
    ;; Under four times the limit, so the command runs to its end and the
    ;; result keeps both ends.  More than that stops the command.
    (let ((text (plist-get (ant-run s "shell" '(:command "seq 1 150") 200) :text)))
      (should (string-match-p "^1\n" text))
      (should (string-match-p "150" text))
      (should (string-match-p "characters cut" text)))))

(ert-deftest ant-a-small-limit-still-captures-the-whole-output ()
  ;; R1.3: the capture cap no longer follows the result limit, so the
  ;; command runs to its end and the full text holds all of it.
  (ant-with (s _project)
    (let ((result (ant-run s "shell" '(:command "seq 1 2000") 100)))
      (should (string-match-p "characters cut" (plist-get result :text)))
      (should (string-suffix-p "2000\n" (plist-get result :full)))
      (should (string-prefix-p "1\n" (plist-get result :full))))))

(ert-deftest ant-history-never-asks ()
  ;; R3.3: it reads only what the session was already given.
  (dolist (mode '("ask" "edit" "auto"))
    (should-not (ordo-native-tools-asks-p "history" mode nil))))

;;;; Review fixes of Task 6

(ert-deftest ant-dispatch-takes-the-mode-from-the-session ()
  ;; ordo-native.el passes no mode: the mode kept in ordo-native-tools.el
  ;; decides, and the dispatch asks through the session itself.
  (ant-with (s _project)
    (ordo-session-set-status s 'idle)
    (ordo-session-set-status s 'working)
    (ordo-native-tools--set-mode s "ask")
    (let (result)
      (ordo-native-tools-dispatch
       s '(:id "c1" :name "write" :arguments "{\"path\":\"n.el\",\"content\":\"x\"}")
       :done (lambda (r) (setq result r)))
      (should (eq (ordo-session-status s) 'needs-you))
      (should-not result)
      (should (equal (plist-get (car (ordo-session-permissions s)) :options)
                     (ordo-native-tools-options nil)))
      (ordo-native-tools-answer (plist-get (car (ordo-session-permissions s)) :request) 'deny)
      (should (equal (plist-get result :text) "denied by the user")))
    (ordo-native-tools--set-mode s "auto")
    (let (result)
      (ordo-native-tools-dispatch
       s '(:id "c2" :name "write" :arguments "{\"path\":\"n.el\",\"content\":\"x\"}")
       :done (lambda (r) (setq result r)))
      (should-not (plist-get result :failed)))))

(ert-deftest ant-a-dead-turn-cannot-answer ()
  (ant-with (s _project)
    (ordo-session-set-status s 'idle)
    (ordo-session-set-status s 'working)
    (ordo-native-tools--set-mode s "ask")
    (let (result (live t))
      (ordo-native-tools-dispatch
       s '(:id "c1" :name "write" :arguments "{\"path\":\"n.el\",\"content\":\"x\"}")
       :live (lambda () live) :done (lambda (r) (setq result r)))
      (setq live nil)
      (ordo-native-tools-answer (plist-get (car (ordo-session-permissions s)) :request) 'allow)
      (should-not result))))

(ert-deftest ant-a-symlink-cycle-asks-and-is-never-always ()
  (ant-with (s project)
    (make-symbolic-link "loop2" (expand-file-name "loop" project))
    (make-symbolic-link "loop" (expand-file-name "loop2" project))
    (should (ordo-native-tools-call-asks-p s "read" '(:path "loop") "auto"))
    (should (ordo-native-tools-call-asks-p s "grep" '(:pattern "x" :path "loop/x") "auto"))
    (should-not (ordo-native-tools-always-covers-p s "write" '(:path "loop" :content "x")))))

(ert-deftest ant-the-starting-mode-is-checked ()
  (ant-with (s _project)
    (let ((name (ordo-backend-name (ordo-session-backend s))))
      (dolist (row `((((,name . "edit")) "edit") (((,name . "auto")) "auto")
                     (((,name . "yolo")) "ask") (((,name . 3)) "ask") (nil "ask")))
        (let ((ordo-session-default-modes (car row)))
          (should (equal (ordo-native-tools-starting-mode s) (cadr row))))))))

(ert-deftest ant-echoed-arguments-and-names-are-cut ()
  (let ((long (make-string 1000 ?x)))
    (dolist (call (list (list :id "c" :name long :arguments "{}")
                        (list :id "c" :name "read" :arguments (concat "{\"path\":\"" long))))
      (let ((message (condition-case err (progn (ordo-native-tools-parse call) nil)
                       (ordo-native-tools-error (cadr err)))))
        (should message)
        (should (< (length message) 400))))))

(ert-deftest ant-shell-drops-secret-variables ()
  (ant-with (s _project)
    (let ((process-environment
           (append '("MY_API_KEY=s3cr1" "GH_TOKEN=s3cr2" "db_password=s3cr3"
                     "X_SECRET=s3cr4" "my_token=s3cr5" "OPENROUTER_KEY=s3cr6"
                     "AWS_SECRET_ACCESS_KEY=s3cr7" "GITHUB_PAT=s3cr8"
                     "DB_PASSWD=s3cr9" "X_CREDENTIALS=s3crA"
                     "ANT_KEEP=kept" "KEYBOARD_LAYOUT=us" "HOME=/ant-home")
                   process-environment)))
      (let ((text (plist-get (ant-run s "shell" '(:command "env")) :text)))
        (should (string-match-p "ANT_KEEP=kept" text))
        (should (string-match-p "KEYBOARD_LAYOUT=us" text))
        (should (string-match-p "^HOME=/ant-home" text))
        (should (string-match-p "^PATH=" text))
        (should-not (string-match-p "s3cr" text))))))

(provide 'test-ordo-native-tools)
;;; test-ordo-native-tools.el ends here
