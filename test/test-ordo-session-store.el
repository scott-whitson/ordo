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

(ert-deftest ass-a-blank-session-is-not-saved ()
  (ass--with-store
    (let* ((ordo-session-events-functions
            (list #'ordo-session--name-from-prompt #'ordo-session--persist))
           (s (ordo-session-create (make-ordo-test-backend) "/proj" "proj"))
           (rows (lambda () (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sessions;")))))
      (ordo-session-turn-ended s nil)
      (ordo-session-add-entry s '(:type notice :text "started"))
      (ordo-session-rename s "Named by the agent")
      (ordo-session--save-running)
      (should (equal (ordo-session-title s) "Named by the agent"))
      (should (= 0 (funcall rows)))
      (should-not (file-exists-p (ordo-session-file s)))
      (ordo-session-end s)
      (should (= 0 (funcall rows)))
      (should-not (file-exists-p (ordo-session-file s)))
      (let ((s2 (ordo-session-create (make-ordo-test-backend) "/proj" "proj")))
        (ordo-session-turn-ended s2 nil)
        (ordo-session-send s2 "first prompt")
        (should (= 1 (funcall rows)))
        (should (file-exists-p (ordo-session-file s2)))))))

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
    (setf (ordo-session-stale s) t) ; as loaded from storage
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
    (call-process (expand-file-name invocation-name invocation-directory) nil '(t nil) nil
                  "-Q" "-batch" "-L" ass-root
                  "--eval" "(progn (require 'package) (package-initialize))"
                  "--eval" "(require 'ordo-index)"
                  "--eval" "(princ (if (featurep 'ordo-session) \"loaded\" \"clean\"))")
    (should (equal "clean" (buffer-string)))))

(ert-deftest aidx-the-sessions-collection-is-planned-but-not-enabled ()
  (should (equal 'file (alist-get "sessions" ordo-index-plan nil nil #'equal)))
  (should (equal ordo-session-directory (ordo-collection-directory "sessions")))
  (should-not (member "sessions" ordo-enabled-collections)))

;;;; Naming a session after its first prompt

(defun ass--named (title entries &optional status)
  "Return the title a session gets after ENTRIES, its prompts.
The session starts in /proj/my-app/ with TITLE and STATUS, `idle' by
default, and only the naming hook runs: these tests say nothing about
saving.  Each of ENTRIES is a prompt's text, or a plist for an entry that
is more than its text."
  (ass--with-store
    (let ((ordo-session-events-functions (list #'ordo-session--name-from-prompt))
          (s (ordo-session-create (make-ordo-test-backend) "/proj/my-app/" title)))
      (setf (ordo-session-status s) (or status 'idle))
      (dolist (entry entries)
        (ordo-session-add-entry s (if (stringp entry)
                                      (list :type 'user :text entry)
                                    (append (list :type 'user) entry))))
      (ordo-session-title s))))

(ert-deftest ass-the-naming-hook-is-installed ()
  (should (memq #'ordo-session--name-from-prompt ordo-session-events-functions)))

(ert-deftest ass-a-first-prompt-names-a-session-called-after-its-directory ()
  (should (equal (ass--named "my-app" '("Fix the parser bug in ordo"))
                 "Fix the parser bug in ordo")))

(ert-deftest ass-a-title-someone-chose-is-left-alone ()
  ;; The agent's own title, and the person's `R', both win over the prompt.
  (should (equal (ass--named "My title" '("Fix the parser bug")) "My title"))
  (should (equal (ass--named "dev@my-app" '("Fix the parser bug")) "dev@my-app")))

(ert-deftest ass-a-later-prompt-never-replaces-the-name ()
  ;; Including the one case the title alone cannot tell: the first prompt
  ;; naming the session after its own directory.
  (should (equal (ass--named "my-app" '("Fix the parser bug" "And again"))
                 "Fix the parser bug"))
  (should (equal (ass--named "my-app" '("my-app" "Fix the parser bug"))
                 "my-app")))

(ert-deftest ass-a-prompt-with-nothing-to-name-leaves-the-title ()
  (should (equal (ass--named "my-app" '("   \n\t \n")) "my-app"))
  (should (equal (ass--named "my-app" '("###")) "my-app")))

(ert-deftest ass-a-prompt-ordo-sent-itself-names-nothing ()
  ;; `m' distills with a prompt of its own, which is not the person speaking.
  (should (equal (ass--named "my-app" '((:text "Record only what will stay true"
                                          :distill t)))
                 "my-app")))

(ert-deftest ass-a-replayed-prompt-names-nothing ()
  ;; A `starting' session's user entries are its replay, and its transcript
  ;; already carries whatever name it has.
  (should (equal (ass--named "my-app" '("Fix the parser bug") 'starting) "my-app")))

(ert-deftest ass-a-name-is-one-line-with-its-markers-gone ()
  (should (equal (ass--named "my-app" '("## Plan\n\nDo the thing")) "Plan"))
  (should (equal (ass--named "my-app" '(">   Two    spaces  here")) "Two spaces here"))
  (should (equal (ass--named "my-app" '("1. Numbered step")) "Numbered step")))

(ert-deftest ass-a-long-prompt-is-cut-at-a-word-boundary ()
  (let ((name (ass--named "my-app"
                          '("Please refactor the parser so that it handles the new syntax"))))
    (should (<= (length name) ordo-session-name-length))
    (should (equal name "Please refactor the parser so that it handles"))
    (should-not (string-suffix-p " " name)))
  ;; A first word longer than the whole name is cut anyway, rather than lost.
  (let ((name (ass--named "my-app" (list (make-string 60 ?x)))))
    (should (= (length name) ordo-session-name-length))))

(ert-deftest ass-the-transcript-carries-the-name-the-prompt-gave ()
  (ass--with-store
    (let ((ordo-session-events-functions (list #'ordo-session--name-from-prompt))
          (s (ordo-session-create (make-ordo-test-backend) "/proj/my-app/" "my-app")))
      (setf (ordo-session-status s) 'idle)
      (ordo-session-add-entry s '(:type user :text "Fix the parser bug"))
      (with-temp-buffer
        (insert-file-contents (ordo-session-file s))
        (goto-char (point-min))
        (should (equal (buffer-substring-no-properties (point-min) (line-end-position))
                       "# Fix the parser bug"))))))


(ert-deftest ass-the-crew-and-distilled-marks-survive-the-store ()
  (ass--with-store
    (let ((s (ass--session)) (plain (ass--session)) (backend (make-ordo-test-backend)))
      (setf (ordo-session-crew s) t (ordo-session-distilled s) 12.5)
      (ordo-session-save s)
      (ordo-session-save plain)
      (clrhash ordo-session--registry)
      (cl-letf (((symbol-function 'ordo-session-make-backend) (lambda (_name) backend)))
        (ordo-session-load-stored))
      (let ((loaded (ordo-session-get (ordo-session-id s)))
            (other (ordo-session-get (ordo-session-id plain))))
        (should (eq t (ordo-session-crew loaded)))
        (should (= 12.5 (ordo-session-distilled loaded)))
        ;; A record saved without them reads as neither.
        (should-not (ordo-session-crew other))
        (should-not (ordo-session-distilled other))))))

;;; Releasing a session that ended

(ert-deftest ass-an-ended-session-keeps-no-entries-and-reads-its-transcript ()
  "An end saves, then leaves the session as `ordo-session-load-stored' would."
  (ass--with-store
    (let ((s (ass--session)))
      (setf (ordo-session-status s) 'idle)
      (ordo-session-end s)
      (should-not (ordo-session-entries s))
      (should (ordo-session-stale s))
      (should (eql 0 (ordo-session-appended s)))
      (should (equal (mapcar (lambda (e) (plist-get e :text))
                             (ordo-session-transcript-tail s))
                     '("hello agent" "hello human")))
      ;; What it says next is added to the file, which is never rewritten
      ;; from the one entry memory now holds.
      (ordo-session-add-entry s '(:type user :text "one more"))
      (ordo-session-save s)
      (should (equal (mapcar (lambda (e) (plist-get e :text))
                             (ordo-session-transcript-tail s))
                     '("hello agent" "hello human" "one more"))))))

(ert-deftest ass-an-end-that-cannot-save-keeps-the-entries ()
  (ass--with-store
    (let ((s (ass--session)))
      (setf (ordo-session-status s) 'idle)
      (cl-letf (((symbol-function 'ordo-session-save)
                 (lambda (&rest _) (error "Disk full")))
                ((symbol-function 'message) #'ignore))
        (ordo-session-end s))
      (should (= 4 (length (ordo-session-entries s))))
      (should-not (ordo-session-stale s)))))

(ert-deftest ass-the-exit-hook-saves-a-running-session-of-any-backend ()
  "What a turn still running has streamed is in memory only."
  (ass--with-store
    (let ((s (ass--session)))
      (setf (ordo-session-status s) 'working)
      (ordo-session--save-running)
      (should (string-match-p
               "hello human"
               (with-temp-buffer
                 (insert-file-contents (ordo-session-file s))
                 (buffer-string)))))))

(provide 'test-ordo-session-store)
;;; test-ordo-session-store.el ends here
