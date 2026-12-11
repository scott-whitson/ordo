;;; test-ordo-session-store.el --- sessions outlive Emacs -*- lexical-binding: t; -*-
(require 'ert)
(defvar ass-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path ass-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'ordo-sessions)
(require 'ordo-index)
(require 'ordo-test-helpers)
(require 'ordo-test-vec0)
(ordo-test-ensure-vec0-or-skip!)

(defmacro ass--with-store (&rest body)
  "Run BODY with a scratch database, transcript directory and registry."
  (declare (indent 0))
  `(ordo-test-with-temp-db
    (let ((ordo-session-directory (make-temp-file "ass-dir" t))
          (ordo-session--registry (make-hash-table :test #'equal))
          (ordo-session-events-functions nil))
      (unwind-protect (progn ,@body)
        (delete-directory ordo-session-directory t)))))

(defun ass--session (&optional backend)
  "Return a session with a user turn, a thought, an answer and a tool call."
  (let ((s (ordo-session-create (or backend (make-ordo-test-backend)) "/proj" "My title")))
    (setf (ordo-session-backend-id s) "fake-1")
    (ordo-session-add-entry s '(:type user :text "hello agent"))
    (ordo-session-add-entry s '(:type thought :text "secret musing"))
    (ordo-session-add-entry s '(:type tool :title "Read foo.el"))
    (ordo-session-add-entry s '(:type agent :text "hello human"))
    s))

(ert-deftest ass-save-writes-the-row-and-the-transcript ()
  (ass--with-store
    (let ((s (ass--session)))
      (ordo-session-save s)
      (ordo-session-save s)              ; idempotent
      (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sessions;"))))
      (should (equal (list (ordo-session-id s) "test" "fake-1" "/proj" "My title")
                     (car (sqlite-select (ordo-db) "SELECT id, backend, backend_id, project, title
FROM sessions;"))))
      (let ((text (with-temp-buffer
                    (insert-file-contents (ordo-session-file s))
                    (buffer-string))))
        (should (string-prefix-p "# My title\n" text))
        (should (string-match-p "^## You\n\nhello agent" text))
        (should (string-match-p "^## Agent\n\nhello human" text))
        (should (string-match-p "Tool: Read foo.el" text))
        (should-not (string-match-p "secret musing" text)))
      (should (equal (list (concat (ordo-session-id s) ".md"))
                     (directory-files ordo-session-directory nil "\\`[^.]"))))))

(ert-deftest ass-a-turn-ending-saves-through-the-hook ()
  (ass--with-store
    (let ((ordo-session-events-functions (list #'ordo-session--persist))
          (s (ass--session)))
      (ordo-session-turn-ended s nil)
      (should (file-exists-p (ordo-session-file s)))
      (should (equal '("idle") (car (sqlite-select (ordo-db) "SELECT status FROM sessions;")))))))

(ert-deftest ass-stored-sessions-load-as-done ()
  (ass--with-store
    (let ((s (ass--session)) (backend (make-ordo-test-backend)))
      (ordo-session-save s)
      (clrhash ordo-session--registry)
      (cl-letf (((symbol-function 'ordo-session-make-backend) (lambda (_name) backend)))
        (ordo-session-load-stored)
        (ordo-session-load-stored))      ; twice: no duplicates
      (let ((loaded (ordo-session-get (ordo-session-id s))))
        (should (= 1 (length (ordo-session-all))))
        (should (eq 'done (ordo-session-status loaded)))
        (should (equal "fake-1" (ordo-session-backend-id loaded)))
        (should (equal "My title" (ordo-session-title loaded)))
        (should (= (ordo-session-created s) (ordo-session-created loaded)))
        (should-not (ordo-session-state loaded))))))

(ert-deftest ass-the-model-survives-the-store ()
  (ass--with-store
    (let ((s (ass--session)) (backend (make-ordo-test-backend)))
      (setf (ordo-session-model s) "m1")
      (ordo-session-save s)
      (clrhash ordo-session--registry)
      (cl-letf (((symbol-function 'ordo-session-make-backend) (lambda (_name) backend)))
        (ordo-session-load-stored))
      (should (equal "m1" (ordo-session-model (ordo-session-get (ordo-session-id s))))))))

(ert-deftest ass-a-handle-opened-at-schema-6-still-saves ()
  ;; An Emacs that reloads this file in place keeps a database handle
  ;; opened before the model column existed.  The save adds the column.
  (ass--with-store
    (let ((db (ordo-db)) (s (ass--session)))
      (sqlite-execute db "DROP TABLE sessions;")
      (sqlite-execute db "CREATE TABLE sessions (id TEXT PRIMARY KEY, backend TEXT,
backend_id TEXT, project TEXT, title TEXT, status TEXT, created REAL, updated REAL);")
      (setq ordo-session--checked-db nil)
      (setf (ordo-session-model s) "m1")
      (ordo-session-save s)
      (should (equal '(("m1")) (sqlite-select db "SELECT model FROM sessions;")))
      (should (file-exists-p (ordo-session-file s))))))

(ert-deftest ass-a-failed-row-write-still-writes-the-transcript ()
  (ass--with-store
    (let ((s (ass--session)))
      (ordo-session-db)
      (cl-letf (((symbol-function 'sqlite-execute)
                 (lambda (&rest _) (error "Disk I/O error"))))
        (ordo-session--save-safely s))
      (should (file-exists-p (ordo-session-file s))))))

(defun ass--resume (capabilities)
  "Save a session, reload it, and resume it on a fake agent with CAPABILITIES.
Return (SESSION . LOG-FILE)."
  (let* ((log (make-temp-file "ass-log"))
         (scenario (make-temp-file "ass-scn"))
         (backend (make-ordo-acp-backend
                   :name "fake" :command (ordo-test-fake-agent scenario log)))
         (s (ass--session backend)))
    (with-temp-file scenario
      (prin1 `(:capabilities ,capabilities) (current-buffer)))
    (ordo-session-save s)
    (setf (ordo-session-entries s) nil (ordo-session-status s) 'done)
    (ordo-backend-resume backend s)
    (cons s log)))

(ert-deftest ass-resume-loads-when-the-agent-can ()
  (ass--with-store
    (pcase-let ((`(,s . ,log) (ass--resume '(:loadSession t))))
      (unwind-protect
          (progn
            (ordo-test-wait-until (lambda () (eq (ordo-session-status s) 'idle)))
            (let ((load (cl-find "session/load" (ordo-test-fake-log log)
                                 :key (lambda (m) (plist-get m :method)) :test #'equal)))
              (should load)
              (should (equal "fake-1" (plist-get (plist-get load :params) :sessionId)))
              (should (equal "/proj" (plist-get (plist-get load :params) :cwd)))))
        (ordo-session-end s)))))

(defun ass--resume-stored-model (scenario-plist)
  "Store a session with model \"m1\", reload it, resume it on SCENARIO-PLIST.
Return (SESSION . LOG-FILE)."
  (let* ((log (make-temp-file "ass-log"))
         (scenario (make-temp-file "ass-scn"))
         (backend (make-ordo-acp-backend
                   :name "fake" :command (ordo-test-fake-agent scenario log)))
         (s (ass--session backend)))
    (with-temp-file scenario (prin1 scenario-plist (current-buffer)))
    (setf (ordo-session-model s) "m1")
    (ordo-session-save s)
    (clrhash ordo-session--registry)
    (cl-letf (((symbol-function 'ordo-session-make-backend) (lambda (_name) backend)))
      (ordo-session-load-stored))
    (let ((loaded (ordo-session-get (ordo-session-id s))))
      (should (equal "m1" (ordo-session-model loaded)))
      (ordo-backend-resume backend loaded)
      (cons loaded log))))

(ert-deftest ass-an-acp-resume-asks-for-the-stored-model ()
  ;; Deliberate since the model column: a resumed ACP session asks its
  ;; agent for the model it was saved with, as a crew start does.
  (ass--with-store
    (pcase-let ((`(,s . ,log) (ass--resume-stored-model '(:capabilities (:loadSession t)))))
      (unwind-protect
          (progn
            (ordo-test-wait-until (lambda () (eq (ordo-session-status s) 'idle)))
            (let ((set (cl-find "session/set_config_option" (ordo-test-fake-log log)
                                :key (lambda (m) (plist-get m :method)) :test #'equal)))
              (should set)
              (should (equal "m1" (plist-get (plist-get set :params) :value)))))
        (ordo-session-end s)))))

(ert-deftest ass-a-refused-stored-model-still-resumes ()
  (ass--with-store
    (pcase-let ((`(,s . ,_log) (ass--resume-stored-model
                                '(:capabilities (:loadSession t) :config-error t))))
      (unwind-protect
          (progn
            (ordo-test-wait-until (lambda () (eq (ordo-session-status s) 'idle)))
            (should (cl-find-if (lambda (step) (equal (plist-get step :unapplied) "model"))
                                (ordo-session-startup s))))
        (ordo-session-end s)))))

(ert-deftest ass-resume-opens-the-transcript-when-it-cannot ()
  (ass--with-store
    (save-window-excursion
      (pcase-let ((`(,s . ,log) (ass--resume '(:loadSession :json-false))))
        (unwind-protect
            (progn
              (ordo-test-wait-until (lambda () (get-file-buffer (ordo-session-file s))))
              (with-current-buffer (get-file-buffer (ordo-session-file s))
                (should view-mode)
                (should (string-match-p "hello agent" (buffer-string))))
              (should-not (cl-find "session/load" (ordo-test-fake-log log)
                                   :key (lambda (m) (plist-get m :method)) :test #'equal))
              (should (eq 'done (ordo-session-status s)))
              (should (cl-find-if (lambda (e) (eq (plist-get e :type) 'notice))
                                  (ordo-session-entries s))))
          (when-let* ((b (get-file-buffer (ordo-session-file s)))) (kill-buffer b))
          (ordo-session-end s))))))

;;; Resume with the save hook on.  The earlier resume tests run without it,
;; which is how a resume emptying the transcript went unseen.

(defun ass--stored-and-reloaded (backend scenario-plist)
  "Save a session on BACKEND, forget it, and reload it from the store.
BACKEND's command is replaced to run the fake agent on SCENARIO-PLIST.
Return (SESSION . LOG-FILE); the session came from `ordo-session-load-stored'."
  (let* ((log (make-temp-file "ass-log"))
         (scenario (make-temp-file "ass-scn"))
         (s (ass--session backend)))
    (with-temp-file scenario (prin1 scenario-plist (current-buffer)))
    (when (ordo-acp-backend-p backend)
      (setf (ordo-acp-backend-command backend)
            (or (plist-get scenario-plist :command)
                (ordo-test-fake-agent scenario log))))
    (ordo-session-save s)
    (clrhash ordo-session--registry)
    (cl-letf (((symbol-function 'ordo-session-make-backend) (lambda (_name) backend)))
      (ordo-session-load-stored))
    (cons (ordo-session-get (ordo-session-id s)) log)))

(defun ass--file-text (session)
  (with-temp-buffer (insert-file-contents (ordo-session-file session)) (buffer-string)))

(defmacro ass--with-persisting-store (&rest body)
  (declare (indent 0))
  `(ass--with-store
     (save-window-excursion
       (let ((ordo-session-events-functions (list #'ordo-session--persist)))
         ,@body))))

(defun ass--cleanup (s)
  (when-let* ((b (get-file-buffer (ordo-session-file s)))) (kill-buffer b))
  (ignore-errors (ordo-session-end s)))

(ert-deftest ass-resume-without-loadsession-keeps-the-transcript ()
  (ass--with-persisting-store
    (pcase-let ((`(,s . ,_) (ass--stored-and-reloaded
                             (make-ordo-acp-backend :name "fake")
                             '(:capabilities (:loadSession :json-false)))))
      (unwind-protect
          (progn
            (ordo-backend-resume (ordo-session-backend s) s)
            (ordo-test-wait-until (lambda () (get-file-buffer (ordo-session-file s))))
            (should (string-match-p "hello agent" (ass--file-text s))))
        (ass--cleanup s)))))

(ert-deftest ass-a-failed-session-load-keeps-the-transcript ()
  (ass--with-persisting-store
    (pcase-let ((`(,s . ,_) (ass--stored-and-reloaded
                             (make-ordo-acp-backend :name "fake")
                             '(:capabilities (:loadSession t) :load-exit 3))))
      (unwind-protect
          (progn
            (ordo-backend-resume (ordo-session-backend s) s)
            (ordo-test-wait-until (lambda () (eq 'failed (ordo-session-status s))))
            (should (string-match-p "hello agent" (ass--file-text s)))
            (should (equal '("failed") (car (sqlite-select (ordo-db) "SELECT status FROM sessions;")))))
        (ass--cleanup s)))))

(ert-deftest ass-a-spawn-failure-on-resume-keeps-the-transcript ()
  (ass--with-persisting-store
    (pcase-let ((`(,s . ,_) (ass--stored-and-reloaded
                             (make-ordo-acp-backend :name "fake")
                             '(:command ("/nonexistent/agent")))))
      (unwind-protect
          (progn
            (ordo-backend-resume (ordo-session-backend s) s)
            (should (eq 'failed (ordo-session-status s)))
            (should (string-match-p "hello agent" (ass--file-text s))))
        (ass--cleanup s)))))

(ert-deftest ass-a-replay-rebuilds-and-rewrites-the-transcript ()
  (ass--with-persisting-store
    (pcase-let ((`(,s . ,_) (ass--stored-and-reloaded
                             (make-ordo-acp-backend :name "fake")
                             '(:capabilities (:loadSession t)
                               :load-updates
                               ((:sessionUpdate "user_message_chunk"
                                 :content (:type "text" :text "replayed question"))
                                (:sessionUpdate "agent_message_chunk"
                                 :content (:type "text" :text "replayed answer")))))))
      (unwind-protect
          (progn
            (should (ordo-session-stale s))
            (ordo-backend-resume (ordo-session-backend s) s)
            (ordo-test-wait-until (lambda () (eq 'idle (ordo-session-status s))))
            (should-not (ordo-session-stale s))
            (let ((text (ass--file-text s)))
              (should (string-match-p "replayed question" text))
              (should (string-match-p "replayed answer" text))))
        (ass--cleanup s)))))

(ert-deftest ass-a-shorter-replay-never-shrinks-the-transcript ()
  ;; An agent may replay less than was stored, a compacted history say.
  ;; The file holds two messages and the replay one, so it is added to.
  (ass--with-persisting-store
    (pcase-let ((`(,s . ,_) (ass--stored-and-reloaded
                             (make-ordo-acp-backend :name "fake")
                             '(:capabilities (:loadSession t)
                               :load-updates
                               ((:sessionUpdate "agent_message_chunk"
                                 :content (:type "text" :text "a summary")))))))
      (unwind-protect
          (progn
            (ordo-backend-resume (ordo-session-backend s) s)
            (ordo-test-wait-until (lambda () (eq 'idle (ordo-session-status s))))
            (should (ordo-session-stale s))
            (let ((text (ass--file-text s)))
              (should (string-match-p "hello agent" text))
              (should (string-match-p "hello human" text))))
        (ass--cleanup s)))))

(ert-deftest ass-a-prompt-is-saved-as-it-is-sent ()
  ;; A crash mid-turn loses the answer being streamed, not the prompt.
  (ass--with-store
    (let ((ordo-session-events-functions (list #'ordo-session--persist))
          (s (ass--session)))
      (ordo-session-turn-ended s nil)
      (ordo-session-send s "asked before the crash")
      (should (eq 'working (ordo-session-status s)))
      (should (string-match-p "asked before the crash" (ass--file-text s))))))

(ert-deftest ass-an-empty-replay-keeps-the-transcript ()
  (ass--with-persisting-store
    (pcase-let ((`(,s . ,_) (ass--stored-and-reloaded
                             (make-ordo-acp-backend :name "fake")
                             '(:capabilities (:loadSession t) :load-updates nil))))
      (unwind-protect
          (progn
            (ordo-backend-resume (ordo-session-backend s) s)
            (ordo-test-wait-until (lambda () (eq 'idle (ordo-session-status s))))
            ;; Nothing was replayed, so memory holds less than the file.
            (should (ordo-session-stale s))
            (ordo-session-save s)
            (should (string-match-p "hello agent" (ass--file-text s))))
        (ass--cleanup s)))))

(ert-deftest ass-a-junk-line-during-an-empty-replay-keeps-the-session-stale ()
  (ass--with-persisting-store
    (pcase-let ((`(,s . ,_) (ass--stored-and-reloaded
                             (make-ordo-acp-backend :name "fake")
                             '(:capabilities (:loadSession t)
                               :load-updates ((:raw "not json"))))))
      (unwind-protect
          (progn
            (ordo-backend-resume (ordo-session-backend s) s)
            (ordo-test-wait-until (lambda () (eq 'idle (ordo-session-status s))))
            ;; The junk line arrived during the replay, as a notice.
            (should (cl-find 'notice (ordo-session-entries s)
                             :key (lambda (e) (plist-get e :type))))
            (should (ordo-session-stale s))
            (ordo-session-save s)
            (should (string-match-p "hello agent" (ass--file-text s))))
        (ass--cleanup s)))))

(ert-deftest ass-a-stale-session-appends-its-new-turns-once ()
  (ass--with-persisting-store
    (pcase-let ((`(,s . ,_) (ass--stored-and-reloaded
                             (make-ordo-acp-backend :name "fake")
                             '(:capabilities (:loadSession t)
                               :turns (((:update (:sessionUpdate "agent_message_chunk"
                                                  :content (:type "text" :text "fresh answer"))))))))) 
      (unwind-protect
          (progn
            (ordo-backend-resume (ordo-session-backend s) s)
            (ordo-test-wait-until (lambda () (eq 'idle (ordo-session-status s))))
            (ordo-session-send s "fresh question")
            (ordo-test-wait-until (lambda () (and (eq 'idle (ordo-session-status s))
                                                 (ordo-session-last-entry s 'agent))))
            (ordo-session-save s)        ; a second save must not repeat it
            (let ((text (ass--file-text s)))
              (should (string-match-p "hello agent" text))
              (should (= 1 (with-temp-buffer
                             (insert text) (goto-char (point-min))
                             (how-many "fresh question"))))
              (should (= 1 (with-temp-buffer
                             (insert text) (goto-char (point-min))
                             (how-many "fresh answer"))))))
        (ass--cleanup s)))))

(ert-deftest ass-the-pane-survives-a-failed-load-and-retries ()
  (ass--with-store
    (save-window-excursion
      (let ((ordo-sessions--loaded nil))
        (unwind-protect
            (progn
              (cl-letf (((symbol-function 'ordo-session-load-stored)
                         (lambda () (error "database is locked"))))
                (ordo-sessions))
              (should (get-buffer ordo-sessions--buffer-name))
              (should-not ordo-sessions--loaded))
          (when (get-buffer ordo-sessions--buffer-name)
            (kill-buffer ordo-sessions--buffer-name)))))))

(ert-deftest ass-opening-a-done-session-resumes-it-or-fails-it-with-a-notice ()
  "The stub backend cannot resume, so RET leaves the session failed, saying why."
  (ass--with-store
    (save-window-excursion
      (let ((s (ordo-session-create (make-ordo-test-backend) "/proj" "t")))
        (setf (ordo-session-status s) 'done)
        (cl-letf (((symbol-function 'tabulated-list-get-id) (lambda () s)))
          (ordo-sessions-open))
        (should (eq 'failed (ordo-session-status s)))
        (should (string-match-p "cannot resume"
                                (plist-get (ordo-session-last-entry s 'notice) :text)))
        (when-let* ((b (ordo-chat-buffer s))) (kill-buffer b))))))

;;; A native session's message log goes where its transcript goes.

(defun ass--with-log (s)
  "Save S and give it a one-line native message log; return the log's path."
  (ordo-session-save s)
  (let ((log (ordo-session-native-log s)))
    (make-directory (file-name-directory log) t)
    (with-temp-file log (insert "{\"message\":{\"role\":\"user\",\"content\":\"x\"}}\n"))
    log))

(defun ass--moved-with-log (dir)
  "Delete a session with a transcript and a log to DIR; check where both went."
  (let* ((s (ass--session))
         (log (ass--with-log s))
         (file (ordo-session-file s)))
    (ordo-session-delete s dir)
    (should-not (file-exists-p file))
    (should-not (file-exists-p log))
    (should (file-exists-p (expand-file-name (file-name-nondirectory file) dir)))
    (should (file-exists-p (ordo-session-native-log s dir)))
    (should (string-prefix-p (file-name-as-directory dir) (ordo-session-native-log s dir)))))

(ert-deftest ass-delete-moves-the-native-log-with-the-transcript ()
  (ass--with-store
    (ass--moved-with-log (make-temp-file "ass-trash" t))))

(ert-deftest ass-an-archive-moves-the-native-log-too ()
  (ass--with-store
    (ass--moved-with-log (expand-file-name ordo-session-archive-directory
                                           ordo-session-directory))))

(ert-deftest ass-the-trash-moves-the-native-log-too ()
  (ass--with-store
    (let* ((s (ass--session))
           (log (ass--with-log s)))
      (ordo-session-delete s)
      (should-not (file-exists-p log))
      (should (file-exists-p
               (ordo-session-native-log
                s (expand-file-name (format "%s/%s/" ordo-session-trash-directory
                                            (format-time-string "%F"))
                                    ordo-session-directory)))))))

(ert-deftest ass-a-log-already-in-dir-moves-nothing ()
  (ass--with-store
    (let* ((s (ass--session))
           (log (ass--with-log s))
           (dir (make-temp-file "ass-archive" t))
           (taken (ordo-session-native-log s dir)))
      (make-directory (file-name-directory taken) t)
      (with-temp-file taken (insert "older"))
      (should-error (ordo-session-delete s dir) :type 'file-already-exists)
      (should (file-exists-p (ordo-session-file s)))
      (should (file-exists-p log))
      (should (ordo-session-get (ordo-session-id s))))))

(ert-deftest ass-a-native-file-in-dir-moves-nothing ()
  ;; The log cannot go to DIR/.native when that is a file.
  (ass--with-store
    (let* ((s (ass--session))
           (log (ass--with-log s))
           (dir (make-temp-file "ass-archive" t)))
      (with-temp-file (expand-file-name ordo-session-native-directory dir) (insert "x"))
      (should-error (ordo-session-delete s dir) :type 'file-error)
      (should (file-exists-p (ordo-session-file s)))
      (should (file-exists-p log))
      (should-not (file-exists-p (expand-file-name (file-name-nondirectory
                                                    (ordo-session-file s))
                                                   dir)))
      (should (ordo-session-get (ordo-session-id s))))))

(ert-deftest ass-a-transcript-already-in-dir-leaves-the-log ()
  ;; The log moves first; a transcript that cannot follow brings it back.
  (ass--with-store
    (let* ((s (ass--session))
           (log (ass--with-log s))
           (dir (make-temp-file "ass-archive" t)))
      (with-temp-file (expand-file-name (file-name-nondirectory (ordo-session-file s)) dir)
        (insert "older"))
      (should-error (ordo-session-delete s dir) :type 'file-already-exists)
      (should (file-exists-p log))
      (should-not (file-exists-p (ordo-session-native-log s dir)))
      (should (ordo-session-get (ordo-session-id s))))))

(ert-deftest ass-a-failed-move-back-keeps-the-first-error ()
  (ass--with-store
    (let* ((s (ass--session))
           (log (ass--with-log s))
           (dir (make-temp-file "ass-archive" t))
           (moved (ordo-session-native-log s dir))
           (rename (symbol-function 'rename-file)))
      (with-temp-file (expand-file-name (file-name-nondirectory (ordo-session-file s)) dir)
        (insert "older"))
      (cl-letf (((symbol-function 'rename-file)
                 (lambda (from &rest args)
                   (if (equal from moved)
                       (error "Move back broke")
                     (apply rename from args)))))
        (should-error (ordo-session-delete s dir) :type 'file-already-exists))
      (should-not (file-exists-p log))
      (should (file-exists-p moved))
      (should (ordo-session-get (ordo-session-id s))))))

(ert-deftest aidx-the-sessions-directory-is-read-when-used ()
  (let ((other (make-temp-file "ass-other" t)))
    (unwind-protect
        (let ((ordo-session-directory other))
          (should (equal other (ordo-collection-directory "sessions"))))
      (delete-directory other t))))

(ert-deftest aidx-loading-the-index-does-not-load-the-session-layer ()
  (with-temp-buffer
    (call-process (expand-file-name invocation-name invocation-directory) nil t nil
                  "-Q" "-batch" "-L" ass-root
                  "--eval" "(progn (require 'package) (package-initialize))"
                  "--eval" "(require 'ordo-index)"
                  "--eval" "(princ (if (featurep 'ordo-session) \"loaded\" \"clean\"))")
    (should (equal "clean" (car (last (split-string (buffer-string) "\n" t)))))))

(ert-deftest aidx-the-sessions-collection-is-planned-but-not-enabled ()
  (should (equal 'file (alist-get "sessions" ordo-index-plan nil nil #'equal)))
  (should (equal ordo-session-directory (ordo-collection-directory "sessions")))
  (should-not (member "sessions" ordo-enabled-collections)))

(provide 'test-ordo-session-store)
;;; test-ordo-session-store.el ends here
