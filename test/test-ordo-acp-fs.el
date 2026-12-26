;;; test-ordo-acp-fs.el --- agents read and write through Emacs buffers -*- lexical-binding: t; -*-
(require 'ert)
(defvar aaf-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path aaf-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'ordo-acp)
(require 'ordo-acp-fs)
(require 'ordo-chat)
(require 'ordo-test-helpers)

(defvar aaf--dir nil "Scratch project directory of the running test.")

(defmacro aaf--with-dir (&rest body)
  "Run BODY with `aaf--dir' a scratch directory, deleted afterwards.
Buffers visiting files in it are killed first."
  (declare (indent 0))
  `(let ((aaf--dir (file-name-as-directory (make-temp-file "aaf" t)))
         (ordo-session-events-functions nil))
     (unwind-protect (progn ,@body)
       (dolist (b (buffer-list))
         (when (and (buffer-file-name b)
                    (string-prefix-p aaf--dir (buffer-file-name b)))
           (with-current-buffer b (set-buffer-modified-p nil))
           (kill-buffer b)))
       (delete-directory aaf--dir t))))

(defun aaf--file (name text)
  "Write TEXT to NAME in the scratch directory and return its path."
  (let ((path (expand-file-name name aaf--dir)))
    (with-temp-file path (insert text))
    path))

(defun aaf--disk (path)
  (with-temp-buffer (insert-file-contents path) (buffer-string)))

(defun aaf--session ()
  (ordo-session-create (make-ordo-test-backend) aaf--dir "t"))

(defun aaf--write (session path content)
  "Write CONTENT to PATH for SESSION; return a cons cell, its car the reply once given.
The car is (ERROR) when the reply came, so a nil error is told from no reply."
  (let ((cell (list nil)))
    (ordo-acp-fs-write session (list :path path :content content)
                      (lambda (err) (setcar cell (list err))))
    cell))

(defun aaf--conflict (session)
  (ordo-session-last-entry session 'conflict))

(ert-deftest aaf-read-prefers-the-live-buffer ()
  (aaf--with-dir
    (let ((path (aaf--file "a.txt" "on disk\n")))
      (with-current-buffer (find-file-noselect path)
        (insert "unsaved "))
      (should (equal "unsaved on disk\n"
                     (plist-get (ordo-acp-fs-read (list :path path)) :content))))))

(ert-deftest aaf-read-honours-line-and-limit ()
  (aaf--with-dir
    (let ((path (aaf--file "a.txt" "one\ntwo\nthree\nfour\n")))
      (should (equal "two\nthree\n"
                     (plist-get (ordo-acp-fs-read (list :path path :line 2 :limit 2))
                                :content)))
      (should (equal "three\nfour\n"
                     (plist-get (ordo-acp-fs-read (list :path path :line 3)) :content)))
      (should (equal "one\n"
                     (plist-get (ordo-acp-fs-read (list :path path :limit 1)) :content))))))

(ert-deftest aaf-read-of-a-missing-file-is-an-error-naming-it ()
  (aaf--with-dir
    (let* ((path (expand-file-name "nope.txt" aaf--dir))
           (err (should-error (ordo-acp-fs-read (list :path path)) :type 'jsonrpc-error)))
      (should (eql -32002 (alist-get 'jsonrpc-error-code (cdr err))))
      (should (string-match-p (regexp-quote path)
                              (alist-get 'jsonrpc-error-message (cdr err)))))))

(ert-deftest aaf-write-without-a-buffer-writes-disk ()
  (aaf--with-dir
    (let* ((path (expand-file-name "new/dir/a.txt" aaf--dir))
           (reply (aaf--write (aaf--session) path "hello\n")))
      (should (equal '(nil) (car reply)))
      (should (equal "hello\n" (aaf--disk path))))))

(ert-deftest aaf-write-into-an-unmodified-buffer-saves-it ()
  (aaf--with-dir
    (let* ((path (aaf--file "a.txt" "old\n"))
           (buffer (find-file-noselect path))
           (reply (aaf--write (aaf--session) path "new\n")))
      (should (equal '(nil) (car reply)))
      (should (equal "new\n" (aaf--disk path)))
      (should (equal "new\n" (with-current-buffer buffer (buffer-string))))
      (should-not (buffer-modified-p buffer)))))

(defun aaf--unsaved (name)
  "Return the path of a file NAME on disk \"disk\\n\" whose buffer has unsaved edits."
  (let ((path (aaf--file name "disk\n")))
    (with-current-buffer (find-file-noselect path)
      (insert "mine "))
    path))

(ert-deftest aaf-write-into-unsaved-edits-asks ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session))
           (reply (aaf--write s path "theirs\n")))
      (should-not (car reply))
      (should (eq 'needs-you (ordo-session-status s)))
      (should (equal path (plist-get (aaf--conflict s) :path)))
      (should (equal "theirs\n" (plist-get (aaf--conflict s) :incoming)))
      (should (equal "disk\n" (aaf--disk path)))
      (should (equal "mine disk\n" (with-current-buffer (find-buffer-visiting path)
                                     (buffer-string)))))))

(ert-deftest aaf-keep-mine-replies-with-an-error-and-writes-nothing ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session))
           (reply (aaf--write s path "theirs\n")))
      (ordo-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'keep)
      (let ((err (car (car reply))))
        (should (eql -32001 (plist-get err :code)))
        (should (string-match-p (regexp-quote (format "the user kept their unsaved edits to %s; nothing was written" path))
                                (plist-get err :message))))
      (should (equal "disk\n" (aaf--disk path)))
      (should (buffer-modified-p (find-buffer-visiting path)))
      (should (eq 'keep (plist-get (aaf--conflict s) :answer)))
      (should (eq 'working (ordo-session-status s))))))

(ert-deftest aaf-take-theirs-replaces-and-saves ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session))
           (reply (aaf--write s path "theirs\n")))
      (ordo-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'take)
      (should (equal '(nil) (car reply)))
      (should (equal "theirs\n" (aaf--disk path)))
      (should-not (buffer-modified-p (find-buffer-visiting path)))
      (should (eq 'take (plist-get (aaf--conflict s) :answer))))))

(ert-deftest aaf-diff-keeps-waiting ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session))
           (reply (aaf--write s path "theirs\n")))
      (save-window-excursion
        (ordo-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'diff)
        (should (get-buffer "*Diff*"))
        ;; The agent's text was copied to a buffer only to be compared.
        (should-not (cl-some (lambda (b) (string-prefix-p "*agent version of" (buffer-name b)))
                             (buffer-list)))
        (ordo-test-wait-until (lambda () (not (get-buffer-process "*Diff*"))))
        (let ((kill-buffer-query-functions nil))
          (kill-buffer "*Diff*")))
      (should-not (car reply))
      (should-not (plist-get (aaf--conflict s) :answer))
      (should (eq 'needs-you (ordo-session-status s))))))

(ert-deftest aaf-two-writes-to-one-buffer-are-two-conflicts ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--write s path "one\n")
      (aaf--write s path "two\n")
      (let ((ids (mapcar (lambda (e) (plist-get e :id))
                         (cl-remove-if-not (lambda (e) (eq 'conflict (plist-get e :type)))
                                           (ordo-session-entries s)))))
        (should (= 2 (length ids)))
        (ordo-session-resolve-conflict s (car ids) 'keep)
        (should (eq 'needs-you (ordo-session-status s)))
        (ordo-session-resolve-conflict s (cadr ids) 'keep)
        (should (eq 'working (ordo-session-status s)))))))

(ert-deftest aaf-a-pending-permission-keeps-needs-you-past-a-conflict ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (ordo-session-request-permission s '(:request (:id 1) :title "run" :options nil))
      (aaf--write s path "theirs\n")
      (ordo-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'keep)
      (should (eq 'needs-you (ordo-session-status s)))
      (should (ordo-session-permissions s))
      (ordo-session-answer s 'allow)
      (should (eq 'working (ordo-session-status s))))))

(ert-deftest aaf-a-permission-answer-leaves-a-pending-conflict-needs-you ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (ordo-session-request-permission s '(:request (:id 1) :title "run" :options nil))
      (aaf--write s path "theirs\n")
      (ordo-session-answer s 'allow)
      (should (eq 'needs-you (ordo-session-status s)))
      (ordo-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'keep)
      (should (eq 'working (ordo-session-status s))))))

;;;; Buffers whose file moved on

(defun aaf--touch-disk (path text)
  "Change PATH on disk behind its buffer's back, with a clearly newer mtime."
  (with-temp-file path (insert text))
  (set-file-times path (time-add (current-time) 100)))

(ert-deftest aaf-a-file-changed-on-disk-is-a-conflict ()
  (aaf--with-dir
    (let* ((path (aaf--file "a.txt" "old\n"))
           (buffer (find-file-noselect path))
           (s (aaf--session)))
      (aaf--touch-disk path "other\n")
      (let ((reply (aaf--write s path "theirs\n")))
        (should-not (car reply))
        (should (eq 'needs-you (ordo-session-status s)))
        (should (equal "other\n" (aaf--disk path)))
        (should (equal "old\n" (with-current-buffer buffer (buffer-string))))
        (should-not (buffer-modified-p buffer))
        (ordo-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'take)
        (should (equal '(nil) (car reply)))
        (should (equal "theirs\n" (aaf--disk path)))
        (should (equal "theirs\n" (with-current-buffer buffer (buffer-string))))
        (should-not (buffer-modified-p buffer))))))

(ert-deftest aaf-a-failed-take-keeps-the-supersession-warning ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (buffer (find-buffer-visiting path))
           (s (aaf--session)))
      (aaf--touch-disk path "other\n")
      (should-not (verify-visited-file-modtime buffer))
      (aaf--write s path "theirs\n")
      (set-file-modes path #o444)
      (ordo-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'take)
      (should (equal "other\n" (aaf--disk path)))
      (should (buffer-modified-p buffer))
      (should-not (verify-visited-file-modtime buffer)))))

(ert-deftest aaf-a-write-keeps-markers-in-the-unchanged-prefix ()
  (aaf--with-dir
    (let* ((path (aaf--file "a.txt" "keep\nold\n"))
           (buffer (find-file-noselect path))
           (marker (with-current-buffer buffer (copy-marker 3))))
      (aaf--write (aaf--session) path "keep\nnew\n")
      (should (= 3 (marker-position marker)))
      (should (equal "keep\nnew\n" (with-current-buffer buffer (buffer-string))))
      (should-not (buffer-modified-p buffer)))))

(ert-deftest aaf-a-failed-write-leaves-the-buffer-alone ()
  (aaf--with-dir
    (let* ((path (aaf--file "a.txt" "old\n"))
           (buffer (find-file-noselect path))
           (reply nil))
      (set-file-modes path #o444)
      (setq reply (aaf--write (aaf--session) path "new\n"))
      (should (eql -32603 (plist-get (car (car reply)) :code)))
      (should (equal "old\n" (with-current-buffer buffer (buffer-string))))
      (should-not (buffer-modified-p buffer)))))

(ert-deftest aaf-a-failed-take-is-marked-and-reported ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session))
           (reply (aaf--write s path "theirs\n")))
      (set-file-modes path #o444)
      (ordo-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'take)
      (should (eql -32603 (plist-get (car (car reply)) :code)))
      (should (eq 'error (plist-get (aaf--conflict s) :answer)))
      (should (cl-find 'notice (ordo-session-entries s)
                       :key (lambda (e) (plist-get e :type))))
      (should (equal "disk\n" (aaf--disk path))))))

(ert-deftest aaf-a-write-keeps-the-files-line-endings ()
  (aaf--with-dir
    (let* ((path (expand-file-name "crlf.txt" aaf--dir)))
      (let ((coding-system-for-write 'binary))
        (write-region "one\r\ntwo\r\n" nil path nil 'silent))
      (find-file-noselect path)
      (aaf--write (aaf--session) path "one\ntwo\nthree\n")
      (should (equal "one\r\ntwo\r\nthree\r\n"
                     (with-temp-buffer
                       (set-buffer-multibyte nil)
                       (insert-file-contents-literally path)
                       (buffer-string)))))))

;;;; Paths from the agent

(ert-deftest aaf-relative-paths-resolve-against-the-project ()
  (aaf--with-dir
    (let ((s (aaf--session)))
      (aaf--file "a.txt" "x\n")
      (should (equal (expand-file-name "a.txt" aaf--dir)
                     (ordo-acp-fs-resolve s "a.txt")))
      (should (equal "/etc/passwd" (ordo-acp-fs-resolve s "/etc/passwd"))))))

(ert-deftest aaf-a-relative-path-may-not-escape-the-project ()
  (aaf--with-dir
    (let* ((s (aaf--session))
           (err (should-error (ordo-acp-fs-resolve s "../outside.txt") :type 'jsonrpc-error)))
      (should (eql -32002 (alist-get 'jsonrpc-error-code (cdr err))))
      (should (string-match-p (regexp-quote "../outside.txt")
                              (alist-get 'jsonrpc-error-message (cdr err)))))))

(ert-deftest aaf-a-remote-path-is-refused-without-touching-it ()
  "A stand-in handler plays the remote method, so no connection is tried."
  (aaf--with-dir
    (let* ((s (aaf--session))
           (touched nil)
           (file-name-handler-alist
            (list (cons "\\`/aafremote:"
                        (lambda (op &rest args)
                          (if (eq op 'file-remote-p)
                              "/aafremote:h:"
                            (push op touched)
                            (let ((file-name-handler-alist nil)) (apply op args)))))))
           (err (should-error (ordo-acp-fs-resolve s "/aafremote:h:/etc/shadow")
                              :type 'jsonrpc-error)))
      (should (eql -32002 (alist-get 'jsonrpc-error-code (cdr err))))
      (should (string-match-p "Remote paths are not supported: /aafremote:h:/etc/shadow"
                              (alist-get 'jsonrpc-error-message (cdr err))))
      (should-not touched))))

(ert-deftest aaf-a-path-that-expands-to-a-remote-one-is-refused ()
  "The remote part can sit behind `..' or `.', where the raw path hides it."
  (aaf--with-dir
    (let* ((s (aaf--session))
           (touched nil)
           (file-name-handler-alist
            (list (cons "\\`/aafremote:"
                        (lambda (op &rest args)
                          (if (eq op 'file-remote-p)
                              "/aafremote:h:"
                            (push op touched)
                            (let ((file-name-handler-alist nil)) (apply op args))))))))
      (dolist (path '("/foo/../aafremote:h:/etc/shadow" "/./aafremote:h:/etc/shadow"))
        (let ((err (should-error (ordo-acp-fs-resolve s path) :type 'jsonrpc-error)))
          (should (eql -32002 (alist-get 'jsonrpc-error-code (cdr err))))
          (should (string-match-p "Remote paths are not supported"
                                  (alist-get 'jsonrpc-error-message (cdr err))))))
      ;; Expanding hands the collapsed name to its handler, which for a
      ;; real remote method can open the connection.
      (should-not touched))))

;;;; Through the fake agent

(defvar aaf--log nil)

(defun aaf--agent-session (scenario)
  "Start a session on the fake agent running SCENARIO, and return it."
  (let* ((file (make-temp-file "aaf-scn"))
         (_ (with-temp-file file (prin1 scenario (current-buffer))))
         (backend (make-ordo-acp-backend
                   :name "fake" :command (ordo-test-fake-agent file aaf--log)))
         (s (ordo-session-create backend aaf--dir "t")))
    (ordo-backend-start backend s)
    (ordo-test-wait-until (lambda () (eq 'idle (ordo-session-status s))))
    s))

(defun aaf--stop (s)
  (when-let* ((p (plist-get (ordo-session-state s) :process)))
    (set-process-sentinel p #'ignore)
    (delete-process p)))

(defun aaf--replies ()
  (cl-remove-if (lambda (m) (plist-get m :method)) (ordo-test-fake-log aaf--log)))

(ert-deftest aaf-end-to-end-through-the-fake ()
  (aaf--with-dir
    (let* ((aaf--log (make-temp-file "aaf-log"))
           (path (aaf--unsaved "a.txt"))
           (process-environment (cons (concat "FAKE_ACP_FILE=" path) process-environment))
           (s (aaf--agent-session
               '(:turns (((:request "fs/write_text_file"
                                    (:sessionId "fake-1" :path "FILE" :content "theirs\n"))))))))
      (unwind-protect
          (progn
            (ordo-session-send s "go")
            (ordo-test-wait-until (lambda () (eq 'needs-you (ordo-session-status s))))
            (should (null (aaf--replies)))
            (ordo-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'take)
            (ordo-test-wait-until (lambda () (eq 'idle (ordo-session-status s))))
            (let ((reply (car (aaf--replies))))
              (should (plist-member reply :result))
              (should-not (plist-get reply :error)))
            (should (equal "theirs\n" (aaf--disk path))))
        (aaf--stop s)))))

(ert-deftest aaf-keep-mine-reaches-the-agent-as-an-error ()
  (aaf--with-dir
    (let* ((aaf--log (make-temp-file "aaf-log"))
           (path (aaf--unsaved "a.txt"))
           (process-environment (cons (concat "FAKE_ACP_FILE=" path) process-environment))
           (s (aaf--agent-session
               '(:turns (((:request "fs/write_text_file"
                                    (:sessionId "fake-1" :path "FILE" :content "theirs\n"))))))))
      (unwind-protect
          (progn
            (ordo-session-send s "go")
            (ordo-test-wait-until (lambda () (eq 'needs-you (ordo-session-status s))))
            (ordo-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'keep)
            (ordo-test-wait-until (lambda () (eq 'idle (ordo-session-status s))))
            (should (eql -32001 (plist-get (plist-get (car (aaf--replies)) :error) :code)))
            (should (equal "disk\n" (aaf--disk path))))
        (aaf--stop s)))))

(ert-deftest aaf-a-cancel-with-a-write-waiting-touches-nothing ()
  (aaf--with-dir
    (let* ((aaf--log (make-temp-file "aaf-log"))
           (path (aaf--unsaved "a.txt"))
           (process-environment (cons (concat "FAKE_ACP_FILE=" path) process-environment))
           (s (aaf--agent-session
               '(:turns (((:request "fs/write_text_file"
                                    (:sessionId "fake-1" :path "FILE" :content "theirs\n"))))))))
      (unwind-protect
          (progn
            (ordo-session-send s "go")
            (ordo-test-wait-until (lambda () (eq 'needs-you (ordo-session-status s))))
            (ordo-session-cancel s)
            (ordo-test-wait-until (lambda () (eq 'idle (ordo-session-status s))))
            (should (eq 'cancelled (plist-get (aaf--conflict s) :answer)))
            (should (eql -32001 (plist-get (plist-get (car (aaf--replies)) :error) :code)))
            (should (equal "disk\n" (aaf--disk path)))
            (should (buffer-modified-p (find-buffer-visiting path))))
        (aaf--stop s)))))

(ert-deftest aaf-a-dead-agent-cancels-a-waiting-write ()
  (aaf--with-dir
    (let* ((aaf--log (make-temp-file "aaf-log"))
           (path (aaf--unsaved "a.txt"))
           (process-environment (cons (concat "FAKE_ACP_FILE=" path) process-environment))
           (s (aaf--agent-session
               '(:turns (((:request "fs/write_text_file"
                                    (:sessionId "fake-1" :path "FILE" :content "theirs\n"))))))))
      (unwind-protect
          (progn
            (ordo-session-send s "go")
            (ordo-test-wait-until (lambda () (eq 'needs-you (ordo-session-status s))))
            (delete-process (plist-get (ordo-session-state s) :process))
            (ordo-test-wait-until (lambda () (eq 'failed (ordo-session-status s))))
            (should (eq 'cancelled (plist-get (aaf--conflict s) :answer)))
            (should (equal "disk\n" (aaf--disk path))))
        (aaf--stop s)))))

(ert-deftest aaf-a-write-replies-with-an-empty-object ()
  (aaf--with-dir
    (let* ((aaf--log (make-temp-file "aaf-log"))
           (path (expand-file-name "new.txt" aaf--dir))
           (process-environment (cons (concat "FAKE_ACP_FILE=" path) process-environment))
           (s (aaf--agent-session
               '(:turns (((:request "fs/write_text_file"
                                    (:sessionId "fake-1" :path "FILE" :content "x\n"))))))))
      (unwind-protect
          (let* ((results nil)
                 (spy (lambda (_conn &rest args)
                        (when (plist-member args :result)
                          (push (plist-get args :result) results)))))
            (advice-add 'jsonrpc-connection-send :before spy)
            (unwind-protect
                (progn
                  (ordo-session-send s "go")
                  (ordo-test-wait-until (lambda () (eq 'idle (ordo-session-status s)))))
              (advice-remove 'jsonrpc-connection-send spy))
            (should (plist-member (car (aaf--replies)) :result))
            (should (cl-find-if (lambda (r) (and (hash-table-p r) (zerop (hash-table-count r))))
                                results)))
        (aaf--stop s)))))

(ert-deftest aaf-malformed-parameters-are-answered-with-invalid-params ()
  (aaf--with-dir
    (let* ((aaf--log (make-temp-file "aaf-log"))
           (s (aaf--agent-session
               '(:turns (((:request "fs/write_text_file" (:sessionId "fake-1" :content "x"))
                          (:request "fs/write_text_file" (:sessionId "fake-1" :path 5 :content "x"))
                          (:request "fs/write_text_file" (:sessionId "fake-1" :path "a.txt" :content 5))
                          (:request "fs/read_text_file" (:sessionId "fake-1"))
                          (:request "fs/read_text_file" (:sessionId "fake-1" :path "a.txt" :line "x"))))))))
      (unwind-protect
          (progn
            (ordo-session-send s "go")
            (ordo-test-wait-until (lambda () (eq 'idle (ordo-session-status s))))
            (let ((replies (aaf--replies)))
              (should (= 5 (length replies)))
              (dolist (r replies)
                (should (eql -32602 (plist-get (plist-get r :error) :code))))))
        (aaf--stop s)))))

(ert-deftest aaf-a-read-through-the-fake-sees-unsaved-edits ()
  (aaf--with-dir
    (let* ((aaf--log (make-temp-file "aaf-log"))
           (path (aaf--unsaved "a.txt"))
           (process-environment (cons (concat "FAKE_ACP_FILE=" path) process-environment))
           (s (aaf--agent-session
               '(:turns (((:request "fs/read_text_file"
                                    (:sessionId "fake-1" :path "FILE"))))))))
      (unwind-protect
          (progn
            (ordo-session-send s "go")
            (ordo-test-wait-until (lambda () (eq 'idle (ordo-session-status s))))
            (should (equal "mine disk\n"
                           (plist-get (plist-get (car (aaf--replies)) :result) :content))))
        (aaf--stop s)))))

;;;; The chat keys

(ert-deftest aaf-the-chat-entry-carries-k-t-and-d ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session))
           (chat (ordo-chat-open s)))
      (unwind-protect
          (progn
            (aaf--write s path "theirs\n")
            (with-current-buffer chat
              (goto-char (point-min))
              (let* ((pos (text-property-any (point-min) (point-max) 'ordo-entry-id
                                             (plist-get (aaf--conflict s) :id)))
                     (map (get-text-property pos 'keymap)))
                (should (eq #'ordo-chat-conflict-keep (lookup-key map "k")))
                (should (eq #'ordo-chat-conflict-take (lookup-key map "t")))
                (should (eq #'ordo-chat-conflict-diff (lookup-key map "d")))
                (goto-char pos)
                (ordo-chat-conflict-take)))
            (should (equal "theirs\n" (aaf--disk path)))
            (with-current-buffer chat
              (should-not (get-text-property
                           (text-property-any (point-min) (point-max) 'ordo-entry-id
                                              (plist-get (aaf--conflict s) :id))
                           'keymap))))
        (kill-buffer chat)))))

;;;; Files the agent wrote itself

(defun aaf--locations (&rest paths)
  "Return PATHS as an ACP `locations' array: a vector of (:path PATH)."
  (vconcat (mapcar (lambda (p) (list :path p)) paths)))

(defun aaf--completed (session &rest fields)
  "Send SESSION a completed tool call with FIELDS; return its entry."
  (ordo-acp--update session (append (list :sessionUpdate "tool_call" :toolCallId "c1"
                                         :status "completed")
                                   fields))
  (ordo-session-last-entry session 'tool))

(defun aaf--behind-emacs (path text)
  "Write TEXT to PATH as an agent would, with a modtime clearly unlike the buffer's."
  (with-temp-file path (insert text))
  (set-file-times path (time-add (current-time) 100)))

(ert-deftest aaf-a-completed-tool-reverts-an-unmodified-buffer ()
  (aaf--with-dir
    (let* ((path (aaf--file "a.txt" "old\n"))
           (buffer (find-file-noselect path))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations path))
      (should (equal "agent\n" (with-current-buffer buffer (buffer-string))))
      (should-not (aaf--conflict s)))))

(ert-deftest aaf-a-completed-tool-never-reverts-unsaved-edits ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (buffer (find-buffer-visiting path))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations path))
      (should (aaf--conflict s))
      (should (eq 'needs-you (ordo-session-status s)))
      (should (equal "mine disk\n" (with-current-buffer buffer (buffer-string)))))))

(ert-deftest aaf-keep-mine-after-the-fact-saves-over-the-agents-file ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations path))
      (ordo-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'keep)
      (should (equal "mine disk\n" (aaf--disk path)))
      (should (eq 'keep (plist-get (aaf--conflict s) :answer))))))

(ert-deftest aaf-take-after-the-fact-reverts-the-buffer ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations path))
      (ordo-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'take)
      (should (equal "agent\n" (with-current-buffer (find-buffer-visiting path) (buffer-string))))
      (should (equal "agent\n" (aaf--disk path))))))

(ert-deftest aaf-a-diff-item-path-counts-too ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :content (vector (list :type "diff" :path path :oldText "disk\n" :newText "x\n")))
      (should (aaf--conflict s)))))

(ert-deftest aaf-a-relative-location-resolves-against-the-project ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (vector (list :path "a.txt")))
      (should (equal path (plist-get (aaf--conflict s) :path))))))

(ert-deftest aaf-a-repeated-completed-raises-one-conflict ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations path))
      (ordo-acp--update s (list :sessionUpdate "tool_call_update" :toolCallId "c1"
                               :status "completed"))
      (should (= 1 (length (ordo-session-pending-conflicts s)))))))

(ert-deftest aaf-a-refused-path-is-a-notice-not-an-error ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations "../outside" path))
      (should (ordo-session-last-entry s 'notice))
      (should (aaf--conflict s)))))

(ert-deftest aaf-a-cancel-leaves-an-after-the-fact-conflict-pending ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations path))
      (ordo-acp--cancel-conflicts s)
      (should (= 1 (length (ordo-session-pending-conflicts s)))))))

(ert-deftest aaf-a-second-completion-adds-a-second-conflict ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations path))
      (ordo-acp--update s (list :sessionUpdate "tool_call" :toolCallId "c2"
                               :status "completed" :locations (aaf--locations path)))
      (should (= 2 (length (ordo-session-pending-conflicts s)))))))

(ert-deftest aaf-a-failed-keep-restores-the-modtime-and-reports ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations path))
      (cl-letf (((symbol-function 'save-buffer) (lambda (&rest _) (error "disk full"))))
        (ordo-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'keep))
      (should (eq 'error (plist-get (aaf--conflict s) :answer)))
      (should (ordo-session-last-entry s 'notice))
      (should-not (verify-visited-file-modtime (find-buffer-visiting path))))))

(ert-deftest aaf-a-tool-naming-an-unchanged-file-does-nothing ()
  (aaf--with-dir
    (let* ((clean (aaf--file "clean.txt" "same\n"))
           (dirty (aaf--unsaved "dirty.txt"))
           (clean-buffer (find-file-noselect clean))
           (s (aaf--session))
           (reverted nil))
      (cl-letf (((symbol-function 'revert-buffer)
                 (lambda (&rest _) (setq reverted t))))
        (aaf--completed s :locations (vector (list :path clean) (list :path dirty))))
      (should-not reverted)
      (should-not (aaf--conflict s))
      (should (equal "same\n" (with-current-buffer clean-buffer (buffer-string))))
      (should (equal "mine disk\n" (with-current-buffer (find-buffer-visiting dirty) (buffer-string)))))))

(ert-deftest aaf-take-refuses-after-the-person-edited-again ()
  (aaf--with-dir
    (let* ((path (aaf--unsaved "a.txt"))
           (buffer (find-buffer-visiting path))
           (s (aaf--session)))
      (aaf--behind-emacs path "agent\n")
      (aaf--completed s :locations (aaf--locations path))
      (with-current-buffer buffer (insert "more "))
      (ordo-session-resolve-conflict s (plist-get (aaf--conflict s) :id) 'take)
      (should (equal "mine more disk\n" (with-current-buffer buffer (buffer-string))))
      (should (= 1 (length (ordo-session-pending-conflicts s))))
      (should (ordo-session-last-entry s 'notice)))))

(ert-deftest aaf-keep-and-take-with-the-buffer-gone-report-an-error ()
  (dolist (choice '(keep take))
    (aaf--with-dir
      (let* ((path (aaf--unsaved "a.txt"))
             (s (aaf--session)))
        (aaf--behind-emacs path "agent\n")
        (aaf--completed s :locations (aaf--locations path))
        (with-current-buffer (find-buffer-visiting path)
          (set-buffer-modified-p nil) (kill-buffer))
        (ordo-session-resolve-conflict s (plist-get (aaf--conflict s) :id) choice)
        (should (eq 'error (plist-get (aaf--conflict s) :answer)))
        (should (string-match-p "nothing was done"
                                (plist-get (ordo-session-last-entry s 'notice) :text)))
        (should (equal "agent\n" (aaf--disk path)))))))
