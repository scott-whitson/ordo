;;; test-ordo-sessions.el --- the session commands -*- lexical-binding: t; -*-
(require 'ert)
(defvar asn-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path asn-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'ordo-sessions)
(require 'ordo-native)
(require 'ordo-test-helpers)

;; The pane loads stored sessions the first time it is shown, which opens
;; the database.  These tests are about the pane, so they start loaded.
(setq ordo-sessions--loaded t)

(ert-deftest asn-the-project-picks-the-backend ()
  (let ((ordo-session-default-backend "openrouter")
        (ordo-session-project-backends '(("~/work/x" . "claude"))))
    (should (equal (ordo-session-backend-for (expand-file-name "~/work/x/")) "claude"))
    (should (equal (ordo-session-backend-for "~/work/x") "claude"))
    (should (equal (ordo-session-backend-for "/elsewhere/") "openrouter"))))

(ert-deftest asn-an-unknown-backend-is-named ()
  (let ((ordo-session-backends '(("openrouter" "p"))))
    (should (string-match-p "nope" (error-message-string
                                    (should-error (ordo-session-make-backend "nope")
                                                  :type 'user-error))))))

(defconst asess-models
  '(:sessionId "fake-1"
    :configOptions [(:id "model" :category "model" :currentValue "opus"
                     :options [(:value "opus" :name "Opus")
                               (:group "more" :name "More"
                                :options [(:value "sonnet" :name "Sonnet")])])])
  "A session/new result that reports two models, one inside a group.")

(defvar asess-sessions nil "Sessions started by the running test.")

(defmacro asess-with-agents (backends &rest body)
  "Run BODY with fake agents BACKENDS, an alist of name to t or a program.
A name mapped to t runs the fake agent; a string names a missing program.
Sessions start in a fresh project-less directory, `asess-dir', and the
agent cache lives in a fresh `ordo-session-directory'.  Any title,
completion or directory prompt fails the test unless BODY rebinds it."
  (declare (indent 1))
  `(let* ((scenario (make-temp-file "asess-scenario"))
          (fake (ordo-test-fake-agent scenario (make-temp-file "asess-log")))
          (asess-dir (file-name-as-directory (make-temp-file "asess-proj" t)))
          (ordo-session-directory (make-temp-file "asess-sessions" t))
          (ordo-session--agents-warned nil)
          (ordo-session--registry (make-hash-table :test #'equal))
          (ordo-session-backends
           (mapcar (lambda (cell)
                     (if (eq (cdr cell) t) (cons (car cell) fake)
                       (list (car cell) (cdr cell))))
                   ,backends))
          (ordo-session-default-backend "claude")
          (ordo-session-project-backends nil)
          (ordo-session-events-functions (list #'ordo-session--note-agent))
          (default-directory asess-dir)
          (asess-sessions nil))
     (with-temp-file scenario
       (prin1 (list :turns nil :new-result asess-models) (current-buffer)))
     (unwind-protect
         (cl-letf (((symbol-function 'project-current) (lambda (&rest _) nil))
                   ((symbol-function 'read-string)
                    (lambda (&rest _) (error "Asked for a title")))
                   ((symbol-function 'completing-read)
                    (lambda (&rest _) (error "Asked to complete")))
                   ((symbol-function 'read-directory-name)
                    (lambda (&rest _) (error "Asked for a directory")))
                   ((symbol-function 'pop-to-buffer) #'set-buffer))
           ,@body)
       (dolist (s asess-sessions)
         (when-let* ((p (plist-get (ordo-session-state s) :process)))
           (set-process-sentinel p #'ignore)
           (delete-process p))
         (when-let* ((b (ordo-chat-buffer s))) (kill-buffer b)))
       (delete-directory asess-dir t)
       (delete-directory ordo-session-directory t))))

(defun asess-start (&rest args)
  "Call `ordo-session-new' with ARGS interactively, wait until idle.
ARGS is the prefix argument, or nothing.  Return the new session."
  (let ((current-prefix-arg (car args)))
    (call-interactively #'ordo-session-new))
  (let ((session (car (sort (seq-difference (ordo-session-all) asess-sessions)
                            (lambda (a b) (> (ordo-session-created a)
                                             (ordo-session-created b)))))))
    (push session asess-sessions)
    (ordo-test-wait-until (lambda () (eq (ordo-session-status session) 'idle)))
    session))

(defun asess-agent-model (session)
  (list (ordo-backend-name (ordo-session-backend session)) (ordo-session-model session)))

(ert-deftest asess-plain-call-asks-nothing ()
  (asess-with-agents '(("claude" . t) ("openrouter" . t))
    (let ((session (asess-start)))
      (should (equal (asess-agent-model session) '("claude" "opus")))
      (should (equal (ordo-session-project session) asess-dir))
      (should (equal (ordo-session-title session)
                     (file-name-nondirectory (directory-file-name asess-dir)))))))

(ert-deftest asess-plain-call-respects-the-project-backend ()
  (asess-with-agents '(("claude" . t) ("openrouter" . t))
    (let ((ordo-session-project-backends (list (cons asess-dir "openrouter"))))
      (should (equal (car (asess-agent-model (asess-start))) "openrouter")))))

(ert-deftest asess-models-are-cached-and-last-used-survives-restart ()
  (asess-with-agents '(("claude" . t) ("openrouter" . t))
    (let (picked)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (setq picked (all-completions "" collection))
                   "openrouter · default"))
                ((symbol-function 'read-directory-name)
                 (lambda (_prompt dir &rest _) dir)))
        ;; Nothing cached yet: one bare default per agent.
        (should (equal (asess-agent-model (asess-start '(4))) '("openrouter" "opus")))
        (should (equal picked '("claude · default" "openrouter · default"))))
      (let ((file (expand-file-name ".agents.eld" ordo-session-directory)))
        (should (file-exists-p file))
        (let ((data (with-temp-buffer (insert-file-contents file)
                                      (read (current-buffer)))))
          (should (equal (assoc "openrouter" (plist-get data :models))
                         '("openrouter" "opus" "sonnet")))))
      (should (equal (asess-agent-model (asess-start)) '("openrouter" "opus"))))))

(ert-deftest asess-picking-a-pair-starts-that-agent-and-model ()
  (asess-with-agents '(("claude" . t) ("openrouter" . t))
    (asess-start)                       ; caches claude's models, not openrouter's
    (let (picked)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (setq picked (all-completions "" collection))
                   "claude · sonnet"))
                ((symbol-function 'read-directory-name)
                 (lambda (_prompt dir &rest _) dir)))
        (let ((session (asess-start '(4))))
          (should (equal (asess-agent-model session) '("claude" "sonnet")))
          (should (equal (ordo-session-project session) asess-dir))))
      (should (equal picked '("claude · default" "claude · opus" "claude · sonnet"
                              "openrouter · default"))))
    (should (equal (asess-agent-model (asess-start)) '("claude" "sonnet")))))

(ert-deftest asess-the-picker-hides-a-missing-agent ()
  (asess-with-agents '(("claude" . t) ("openrouter" . "asess-no-such-program"))
    (let (picked)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (setq picked (all-completions "" collection))
                   (user-error "stop"))))
        (should-error (asess-start '(4)) :type 'user-error))
      (should (equal picked '("claude · default"))))))

(ert-deftest asn-a-provider-makes-a-native-backend ()
  (let ((ordo-session-providers '(("asn-gonk" :url "http://x/v1"))))
    (let ((backend (ordo-session-make-backend "asn-gonk")))
      (should (ordo-native-backend-p backend))
      (should (equal (ordo-backend-name backend) "asn-gonk")))
    (should-not (executable-find "asn-gonk"))
    (should (ordo-session--installed-p "asn-gonk"))))

(ert-deftest asn-the-picker-offers-a-provider-default-until-its-list-is-known ()
  (asess-with-agents '(("claude" . t))
    (let ((ordo-session-providers '(("gonk" :url "http://x/v1")))
          picked)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (setq picked (all-completions "" collection))
                   (user-error "stop"))))
        (should-error (ordo-session--pick-agent) :type 'user-error)
        (should (equal picked '("claude · default" "gonk · default")))
        (ordo-session--agents-put :models '(("gonk" "qwen" "small")))
        (should-error (ordo-session--pick-agent) :type 'user-error)
        (should (equal picked '("claude · default" "gonk · qwen" "gonk · small")))
        ;; A provider's own :models count as known before any fetch.
        (let ((ordo-session-providers '(("or" :url "http://y/v1" :models ("a/b")))))
          (should-error (ordo-session--pick-agent) :type 'user-error)
          (should (member "or · a/b" picked))
          (should-not (member "or · default" picked))
          ;; They win over a cached list, as they do when a session starts.
          (ordo-session--agents-put :models '(("or" "x/cached")))
          (should-error (ordo-session--pick-agent) :type 'user-error)
          (should (member "or · a/b" picked))
          (should-not (member "or · x/cached" picked)))))))

(ert-deftest asess-a-model-change-updates-last-used ()
  (asess-with-agents '(("claude" . t))
    (let ((session (asess-start)))
      (ordo-session-set-model session "sonnet")
      (ordo-test-wait-until (lambda () (equal (ordo-session-model session) "sonnet")))
      (should (equal (asess-agent-model (asess-start)) '("claude" "sonnet"))))))

(ert-deftest asess-naming-a-missing-agent-is-refused ()
  (asess-with-agents '(("openrouter" . "asess-no-such-program"))
    (should (string-match-p "Cannot start openrouter: .asess-no-such-program. is not on PATH"
                            (error-message-string
                             (should-error (ordo-session-new nil "openrouter")
                                           :type 'user-error))))
    (should-not (ordo-session-all))))

;; The cache is a convenience: a bad file or a failed write never stops a
;; session from starting.

(ert-deftest asess-a-malformed-cache-reads-as-empty ()
  (dolist (text '("42" "\"str\"" "[1 2]" "(a b c)" "(:last)"
                  "(:last (\"claude\" . 5))" "(:last 5)" "(:models 7)"))
    (asess-with-agents '(("claude" . t) ("openrouter" . t))
      (make-directory ordo-session-directory t)
      (with-temp-file (ordo-session--agents-file) (insert text))
      (should-not (ordo-session--agents))
      (should (equal (asess-agent-model (asess-start)) '("claude" "opus")))
      (with-temp-file (ordo-session--agents-file) (insert text))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) "openrouter · default"))
                ((symbol-function 'read-directory-name)
                 (lambda (_prompt dir &rest _) dir)))
        (should (equal (asess-agent-model (asess-start '(4))) '("openrouter" "opus")))))))

(ert-deftest asess-an-unwritable-cache-directory-still-starts ()
  (asess-with-agents '(("claude" . t))
    (set-file-modes ordo-session-directory #o555)
    (unwind-protect
        (let ((session (asess-start)))
          (should (equal (asess-agent-model session) '("claude" "opus")))
          (should-not (file-exists-p (ordo-session--agents-file))))
      (set-file-modes ordo-session-directory #o755))))

(ert-deftest asess-two-writers-keep-each-others-keys ()
  (asess-with-agents '(("claude" . t))
    (ordo-session--agents-put :models '(("claude" "opus")))
    ;; Another Emacs writes :last between this one's reads.
    (with-temp-file (ordo-session--agents-file)
      (prin1 '(:models (("claude" "opus")) :last ("openrouter" . "x")) (current-buffer)))
    (ordo-session--agents-put :models '(("claude" "opus" "sonnet")))
    (should (equal (ordo-session--agents)
                   '(:models (("claude" "opus" "sonnet")) :last ("openrouter" . "x"))))))

(ert-deftest asess-the-cache-hook-needs-only-ordo-session ()
  (should (memq #'ordo-session--note-agent
                (default-value 'ordo-session-events-functions)))
  (should (equal (symbol-file 'ordo-session--note-agent 'defun)
                 (symbol-file 'ordo-session-create 'defun))))

;;; The sessions pane

(defconst asp--no-store "/nonexistent/ordo-test-sessions/"
  "An `ordo-session-directory' that is not there.
A redraw picks up the transcripts it holds, so a pane test that is not
about that reads none of the operator's own.")

(defmacro asp-with-sessions (specs &rest body)
  "Run BODY with fresh sessions made from SPECS, each (VAR PROJECT STATUS CREATED).
`ordo-session-events-functions' is empty, so the pane is not subscribed,
and the store is `asp--no-store', so no transcript is picked up unless
BODY binds one.  Each session holds an empty thought, which no transcript
shows: a session with no entry is blank, and has no row."
  (declare (indent 1))
  `(let ((ordo-session--registry (make-hash-table :test #'equal))
         (ordo-session-events-functions nil)
         (ordo-session-directory asp--no-store)
         ;; The specs date sessions from 1970, and most tests are not
         ;; about the Older fold.
         (ordo-sessions-fold-after-days nil)
         (backend (make-ordo-test-backend)))
     (let ,(mapcar (lambda (spec)
                     `(,(nth 0 spec)
                       (let ((s (ordo-session-create backend ,(nth 1 spec)
                                                    ,(symbol-name (nth 0 spec)))))
                         (setf (ordo-session-status s) ',(nth 2 spec)
                               (ordo-session-created s) ,(nth 3 spec)
                               (ordo-session-entries s)
                               (list (list :type 'thought :text "" :id 1)))
                         s)))
                   specs)
       ,@body)))

(defun asp-ids ()
  "Return the pane's row ids with sessions shown by title."
  (mapcar (lambda (row) (if (ordo-session-p (car row))
                            (ordo-session-title (car row))
                          (car row)))
          (ordo-sessions--rows)))

(ert-deftest asp-rows-order-by-last-change ()
  (asp-with-sessions ((a "/p/" idle 1.0) (b "/p/" needs-you 0.5)
                      (c "/p/" working 2.0) (d "/q/" idle 9.0)
                      (e "/r/" needs-you 0.1))
    ;; No stamp moves, so `created' is the last change of each.
    (should (equal (asp-ids) '(new new-home "/q/" "d" "/p/" "c" "a" "b" "/r/" "e")))))

(ert-deftest asp-rows-order-a-project-by-last-change ()
  (asp-with-sessions ((a "/p/" idle 1.0) (b "/p/" idle 2.0) (c "/p/" idle 3.0))
    (setf (ordo-session-updated a) 30.0
          (ordo-session-updated b) 10.0
          (ordo-session-updated c) 20.0)
    (should (equal (asp-ids) '(new new-home "/p/" "a" "c" "b")))))

(ert-deftest asp-rows-order-projects-by-their-newest-change ()
  (asp-with-sessions ((a "/p/" idle 1.0) (b "/q/" idle 2.0)
                      (c "/p/" idle 3.0) (d "/q/" idle 4.0))
    (setf (ordo-session-updated a) 10.0
          (ordo-session-updated b) 5.0
          (ordo-session-updated c) 100.0
          (ordo-session-updated d) 50.0)
    (should (equal (asp-ids) '(new new-home "/p/" "c" "a" "/q/" "d" "b")))))

(ert-deftest asp-a-newer-working-session-is-not-lifted-by-needs-you ()
  ;; Asking a question is itself a change, so a parked session is normally
  ;; newest and sits on top.  When it is not, time decides: the removed
  ;; `needs-you' lift must not bring it back, inside a project or across.
  (asp-with-sessions ((parked "/p/" needs-you 2.0) (busy "/p/" working 1.0))
    (setf (ordo-session-updated parked) 5.0
          (ordo-session-updated busy) 50.0)
    (should (equal (asp-ids) '(new new-home "/p/" "busy" "parked"))))
  (asp-with-sessions ((p "/p/" needs-you 1.0) (q "/q/" working 2.0))
    (setf (ordo-session-updated p) 5.0
          (ordo-session-updated q) 50.0)
    (should (equal (asp-ids) '(new new-home "/q/" "q" "/p/" "p")))))

(ert-deftest asp-rows-group-by-project ()
  (asp-with-sessions ((a "/p/" idle 1.0) (b "/q/" idle 2.0) (c "/p" done 3.0))
    (should (equal (asp-ids) '(new new-home "/p/" "c" "a" "/q/" "b")))
    (let ((row (nth 3 (ordo-sessions--rows))))
      (should (equal (aref (cadr row) 0) "✓"))
      (should (string-match-p "\\`[0-9]+d\\'" (aref (cadr row) 2))))))

(defun asp--save-and-reload (session)
  "Save SESSION to a store, forget it, and return its reloaded record."
  (ordo-session-save session)
  (clrhash ordo-session--registry)
  (cl-letf (((symbol-function 'ordo-session-make-backend) (lambda (_name) (make-ordo-test-backend))))
    (ordo-session-load-stored))
  (ordo-session-get (ordo-session-id session)))

(ert-deftest asp-a-stored-session-round-trips-its-updated-stamp ()
  (ordo-test-with-temp-db
    (let ((ordo-session-directory (make-temp-file "asp-store" t))
          (ordo-session--registry (make-hash-table :test #'equal))
          (ordo-session-events-functions nil))
      (unwind-protect
          (let ((s (ordo-session-create (make-ordo-test-backend) "/p/" "p")))
            (setf (ordo-session-updated s) 42.5)
            (let ((loaded (asp--save-and-reload s)))
              (should (= 42.5 (ordo-session-updated loaded)))
              (should (= 42.5 (ordo-session-modified loaded)))))
        (delete-directory ordo-session-directory t)))))

(ert-deftest asp-a-stored-session-without-updated-keeps-created ()
  (ordo-test-with-temp-db
    (let ((ordo-session-directory (make-temp-file "asp-store" t))
          (ordo-session--registry (make-hash-table :test #'equal))
          (ordo-session-events-functions nil))
      (unwind-protect
          (let ((s (ordo-session-create (make-ordo-test-backend) "/p/" "p")))
            (setf (ordo-session-updated s) nil)
            (ordo-session-save s)
            ;; A row written before the column held a value.
            (sqlite-execute (ordo-db) "UPDATE sessions SET updated = NULL;")
            (clrhash ordo-session--registry)
            (cl-letf (((symbol-function 'ordo-session-make-backend) (lambda (_name) (make-ordo-test-backend))))
              (ordo-session-load-stored))
            (let ((loaded (ordo-session-get (ordo-session-id s))))
              (should-not (ordo-session-updated loaded))
              (should (= (ordo-session-created loaded)
                         (ordo-session-modified loaded)))))
        (delete-directory ordo-session-directory t)))))

(ert-deftest asp-a-status-change-refreshes-the-pane ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (unwind-protect
        (save-window-excursion
          (ordo-sessions)
          (with-current-buffer ordo-sessions--buffer-name
            (should (string-match-p "○" (buffer-string))))
          ;; No redraw so recent that this one would wait it out.
          (setq ordo-sessions--redrawn 0)
          (ordo-session-set-status a 'working)
          (ordo-session-set-status a 'needs-you)
          (ordo-session-set-status a 'working)
          (ordo-session-set-status a 'needs-you)
          ;; Batch Emacs is never idle, so run the pending timer by hand.
          ;; Three events must have armed exactly one.
          (should (timerp ordo-sessions--timer))
          (should (= 1 (cl-count #'ordo-sessions--refresh timer-idle-list
                                 :key #'timer--function)))
          (timer-event-handler ordo-sessions--timer)
          (should-not ordo-sessions--timer)
          (with-current-buffer ordo-sessions--buffer-name
            (should (string-match-p "◐" (buffer-string))))
          (with-current-buffer ordo-sessions--buffer-name
            (should-not (string-match-p "○" (buffer-string)))))
      (when (get-buffer ordo-sessions--buffer-name)
        (kill-buffer ordo-sessions--buffer-name))
      (should-not (memq 'ordo-sessions--on-event ordo-session-events-functions)))))

(ert-deftest asp-a-hook-error-does-not-propagate ()
  (cl-letf (((symbol-function 'run-with-idle-timer)
             (lambda (&rest _) (error "boom"))))
    (let ((ordo-sessions--timer nil))
      (ordo-sessions--on-event nil 'created nil))))

(ert-deftest asp-a-redraw-soon-after-another-waits-out-the-interval ()
  ;; A streaming agent sends a burst many times a second.
  (let ((ordo-sessions--timer nil)
        (ordo-sessions--redrawn (float-time)))
    (unwind-protect
        (progn
          (ordo-sessions--on-event nil 'entry-added nil)
          (should (memq ordo-sessions--timer timer-list))
          (should-not (memq ordo-sessions--timer timer-idle-list)))
      (when ordo-sessions--timer (cancel-timer ordo-sessions--timer)))))

(ert-deftest asp-a-redraw-lists-the-store-only-when-it-changed ()
  (let ((ordo-session-directory (file-name-as-directory (make-temp-file "asp-store" t)))
        (ordo-session--registry (make-hash-table :test #'equal))
        (ordo-session-events-functions nil)
        (ordo-sessions--listed nil)
        (reads 0))
    (unwind-protect
        (cl-letf (((symbol-function 'ordo-session-adopt-transcripts)
                   (lambda () (cl-incf reads) 0)))
          (ordo-sessions--rows)
          (ordo-sessions--rows)
          (should (= 1 reads))
          ;; `g' reads it whatever its stamp says.
          (ordo-sessions--forget-listing)
          (ordo-sessions--rows)
          (should (= 2 reads)))
      (delete-directory ordo-session-directory t))))

(ert-deftest asp-ret-resumes-a-failed-session ()
  ;; An agent that died is started again, as one that ended is.
  (asp-with-sessions ((a "/p/" failed 1.0))
    (let (resumed)
      (cl-letf (((symbol-function 'ordo-session--resume)
                 (lambda (session) (push session resumed))))
        (unwind-protect
            (save-window-excursion
              (delete-other-windows)
              (ordo-sessions)
              (with-current-buffer ordo-sessions--buffer-name
                (goto-char (point-min))
                (forward-line 3)
                (should (eq (tabulated-list-get-id) a))
                (ordo-sessions-open))
              (should (equal resumed (list a))))
          (when (get-buffer ordo-sessions--buffer-name)
            (kill-buffer ordo-sessions--buffer-name))
          (when-let* ((chat (ordo-chat-buffer a))) (kill-buffer chat)))))))

(ert-deftest asp-ret-opens-the-session-buffer ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (let (chat)
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (ordo-sessions)
            (with-current-buffer ordo-sessions--buffer-name
              (goto-char (point-min))
              (forward-line 2)
              (ordo-sessions-open)   ; on the heading: nothing happens
              (forward-line 1)
              (should (eq (tabulated-list-get-id) a))
              (ordo-sessions-open))
            (setq chat (ordo-chat-buffer a))
            (should chat)
            (should (eq (window-buffer (selected-window)) chat))
            (should-not (window-parameter (selected-window) 'window-side)))
        (when (get-buffer ordo-sessions--buffer-name)
          (kill-buffer ordo-sessions--buffer-name))
        (when (buffer-live-p chat) (kill-buffer chat))))))

(ert-deftest asp-showing-the-pane-selects-its-first-row ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (let ((main (selected-window)))
            (ordo-sessions)
            (should (eq (window-buffer (selected-window))
                        (get-buffer ordo-sessions--buffer-name)))
            (should (eq (tabulated-list-get-id) 'new))
            ;; Shown but not selected: the key selects it, it does not hide.
            (select-window main)
            (ordo-sessions)
            (should (eq (window-buffer (selected-window))
                        (get-buffer ordo-sessions--buffer-name)))))
      (when (get-buffer ordo-sessions--buffer-name)
        (kill-buffer ordo-sessions--buffer-name)))))

(ert-deftest asp-the-start-rows-start-sessions ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (let (calls)
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (ordo-sessions)
            (cl-letf (((symbol-function 'ordo-session-new)
                       (lambda (&rest args) (push args calls) nil)))
              (with-current-buffer ordo-sessions--buffer-name
                (goto-char (point-min))
                (ordo-sessions-open))
              (with-current-buffer ordo-sessions--buffer-name
                (goto-char (point-min))
                (forward-line 1)
                (should (eq (tabulated-list-get-id) 'new-home))
                (ordo-sessions-open '(4))))
            (should (equal (nreverse calls) '((nil nil nil) ((4) nil "~/")))))
        (when (get-buffer ordo-sessions--buffer-name)
          (kill-buffer ordo-sessions--buffer-name))))))

(ert-deftest asp-a-start-row-uses-the-window-you-came-from ()
  ;; Two main windows: the session starts in the right one's project and
  ;; its chat buffer replaces the right one's buffer, though the left one
  ;; comes first in `window-list'.
  (asp-with-sessions ((a "/p/" idle 1.0))
    (let ((left-buf (generate-new-buffer "asp-left"))
          (right-buf (generate-new-buffer "asp-right"))
          (chat (generate-new-buffer "asp-chat"))
          offered)
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (with-current-buffer left-buf (setq default-directory "/left/"))
            (with-current-buffer right-buf (setq default-directory "/right/"))
            (switch-to-buffer left-buf)
            (let ((right (split-window-right)))
              (set-window-buffer right right-buf)
              (select-window right)
              (ordo-sessions)
              (cl-letf (((symbol-function 'project-current) (lambda (&rest _) nil))
                        ((symbol-function 'ordo-session-new)
                         (lambda (&rest _)
                           (setq offered (ordo-session--project-to-offer))
                           (pop-to-buffer chat))))
                (with-current-buffer ordo-sessions--buffer-name
                  (goto-char (point-min))
                  (ordo-sessions-open)))
              (should (equal offered "/right/"))
              (should (eq (window-buffer right) chat))
              (should (eq (selected-window) right))))
        (when (get-buffer ordo-sessions--buffer-name)
          (kill-buffer ordo-sessions--buffer-name))
        (mapc #'kill-buffer (list left-buf right-buf chat))))))

(ert-deftest asp-running-it-again-hides-the-pane ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (save-window-excursion
      (ordo-sessions)
      (should (get-buffer-window ordo-sessions--buffer-name))
      (ordo-sessions)
      (should-not (get-buffer-window ordo-sessions--buffer-name)))
    (kill-buffer ordo-sessions--buffer-name)))

(ert-deftest asn-a-missing-project-directory-is-refused ()
  (let ((ordo-session--registry (make-hash-table :test #'equal))
        (ordo-session-backends '(("openrouter" "p")))
        (gone (expand-file-name "asn-no-such-dir/" temporary-file-directory)))
    (should (string-match-p "asn-no-such-dir"
                            (error-message-string
                             (should-error (ordo-session-new nil "openrouter" gone)
                                           :type 'user-error))))
    (should-not (ordo-session-all))))

;;; Lifetimes

(defun asp-fake-session (dir)
  "Start a session on the fake agent in DIR, and wait until it is idle."
  (let* ((scenario (make-temp-file "asp-scenario"))
         (backend (make-ordo-acp-backend
                   :name "fake"
                   :command (ordo-test-fake-agent scenario (make-temp-file "asp-log"))))
         (session (ordo-session-create backend dir "fake")))
    (with-temp-file scenario (prin1 '(:turns nil) (current-buffer)))
    (ordo-backend-start backend session)
    (ordo-test-wait-until (lambda () (eq (ordo-session-status session) 'idle)))
    session))

(defun asp-process (session)
  (plist-get (ordo-session-state session) :process))

(ert-deftest asp-killing-the-buffer-keeps-the-session ()
  (ordo-test-with-temp-store
   (let ((ordo-session--registry (make-hash-table :test #'equal))
        (ordo-session-events-functions nil)
        (dir (file-name-as-directory (make-temp-file "asp-proj" t)))
        session chat)
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (setq session (asp-fake-session dir))
          (ordo-session-add-entry session (list :type 'user :text "hello"))
          (setq chat (ordo-chat-open session))
          (kill-buffer chat)
          (should (memq session (ordo-session-all)))
          (should (process-live-p (asp-process session)))
          (should-not (ordo-chat-buffer session))
          (ordo-sessions)
          (with-current-buffer ordo-sessions--buffer-name
            (goto-char (point-min))
            (forward-line 3)
            (should (eq (tabulated-list-get-id) session))
            (ordo-sessions-open))
          (setq chat (ordo-chat-buffer session))
          (should chat)
          (with-current-buffer chat
            (should (string-match-p "hello" (buffer-string)))))
      (when (get-buffer ordo-sessions--buffer-name)
        (kill-buffer ordo-sessions--buffer-name))
      (when (buffer-live-p chat) (kill-buffer chat))
      (when session (ordo-session-end session))
      (delete-directory dir t)))))

(ert-deftest asp-the-exit-hook-saves-before-the-agents-are-killed ()
  "The runner takes the save off the hook, so the file's own form is run here."
  (let ((kill-emacs-hook nil))
    (with-temp-buffer
      (insert-file-contents (locate-library "ordo-session.el"))
      (re-search-forward "^(add-hook 'kill-emacs-hook")
      (goto-char (match-beginning 0))
      (eval (read (current-buffer)) t))
    (should (equal kill-emacs-hook (list #'ordo-session--save-running)))
    ;; ordo-acp loads after ordo-session, and adds its hook as it does there.
    (add-hook 'kill-emacs-hook #'ordo-acp--stop-all)
    (should (equal kill-emacs-hook
                   (list #'ordo-session--save-running #'ordo-acp--stop-all)))))

(ert-deftest asp-kill-emacs-leaves-no-agent-process ()
  (ordo-test-with-temp-db
    (let ((ordo-session--registry (make-hash-table :test #'equal))
          (ordo-session-events-functions nil)
          (ordo-session-directory (file-name-as-directory (make-temp-file "asp-store" t)))
          (dir (file-name-as-directory (make-temp-file "asp-proj" t)))
          (sessions nil))
      (unwind-protect
          (progn
            (should (memq #'ordo-acp--stop-all kill-emacs-hook))
            (push (asp-fake-session dir) sessions)
            (push (asp-fake-session dir) sessions)
            (should (cl-every (lambda (s) (process-live-p (asp-process s))) sessions))
            ;; What a turn still running has streamed is in memory only.
            (ordo-session-add-entry (car sessions) '(:type agent :text "half an answer"))
            ;; The hook's order: every running session is saved, then
            ;; the agents are killed.
            (ordo-session--save-running)
            (ordo-acp--stop-all)
            (ordo-test-wait-until
             (lambda () (not (cl-some (lambda (s) (process-live-p (asp-process s)))
                                      sessions)))
             2)
            ;; A kill we asked for changes no status, so the exit itself
            ;; must have saved it.
            (should (string-match-p
                     "half an answer"
                     (with-temp-buffer
                       (insert-file-contents (ordo-session-file (car sessions)))
                       (buffer-string)))))
        (dolist (s sessions) (ordo-session-end s))
        (delete-directory ordo-session-directory t)
        (delete-directory dir t)))))

(ert-deftest asp-ending-a-session-stops-it-and-says-so ()
  (let ((ordo-session--registry (make-hash-table :test #'equal))
        (ordo-session-events-functions nil)
        (dir (file-name-as-directory (make-temp-file "asp-proj" t)))
        session events)
    (unwind-protect
        (progn
          (setq session (asp-fake-session dir))
          (add-hook 'ordo-session-events-functions
                    (lambda (_s event _e) (push event events)))
          (ordo-session-end session)
          (should (eq (ordo-session-status session) 'done))
          (should (memq 'ended events))
          (ordo-test-wait-until (lambda () (not (process-live-p (asp-process session))))
                               2))
      (delete-directory dir t))))

(ert-deftest asp-j-and-k-move-and-x-ends ()
  (dolist (cell '(("j" . next-line) ("k" . previous-line) ("x" . ordo-sessions-end)))
    (should (eq (cdr cell) (lookup-key ordo-sessions-mode-map (car cell)))))
  ;; Meow's motion state outranks the pane's map for the keys it binds.
  (let ((motion (make-sparse-keymap)))
    (define-key motion "j" 'meow-next)
    (define-key motion "k" 'meow-prev)
    (with-temp-buffer
      (ordo-sessions-mode)
      (let ((emulation-mode-map-alists `(((t . ,motion)))))
        (should (eq 'meow-prev (key-binding "k")))
        (should (eq 'ordo-sessions-end (key-binding "x")))))))

(ert-deftest asp-ending-marks-the-row-while-the-session-ends ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (ordo-session-add-entry a '(:type user :text "hi"))
    (let (during)
      (asp-with-pane a
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                  ((symbol-function 'ordo-session-end)
                   (lambda (s)
                     (setq during (buffer-string))
                     (setf (ordo-session-status s) 'done))))
          (call-interactively #'ordo-sessions-end))
        (should (string-match-p "⊘ +a" during))
        (should-not (string-search "⊘" (buffer-string)))
        (should (string-match-p "✓ +a" (buffer-string)))))))

(ert-deftest asp-ending-an-ended-session-says-so ()
  (asp-with-sessions ((a "/p/" done 1.0))
    (setf (ordo-session-stale a) t)
    (asp-with-pane a
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) (error "Asked"))))
        (should-error (ordo-sessions-end) :type 'user-error)))))

;;; Blank sessions

(ert-deftest asp-a-blank-session-has-no-row-until-a-prompt ()
  (asp-with-sessions ((a "/p/" idle 1.0) (b "/p/" starting 2.0) (c "/p/" idle 3.0)
                      (d "/p/" failed 4.0))
    (dolist (s (list a b c d)) (setf (ordo-session-entries s) nil))
    (should (equal (asp-ids) '(new new-home "/p/" "d")))
    (ordo-session-add-entry a '(:type notice :text "ready"))
    (should-not (member "a" (asp-ids)))
    (ordo-session-add-entry a '(:type user :text "hi"))
    (ordo-session-send b "queued while starting")
    (setf (ordo-session-crew c) t)
    (should (member "a" (asp-ids)))
    (should (member "b" (asp-ids)))
    (should-not (ordo-session-blank-p c))))

(ert-deftest asp-closing-a-blank-session-ends-and-forgets-it ()
  (asp-with-sessions ((a "/p/" idle 1.0) (b "/p/" idle 2.0) (c "/p/" idle 3.0))
    (dolist (s (list a c)) (setf (ordo-session-entries s) nil))
    (dolist (s (list a b)) (kill-buffer (ordo-chat-open s)))
    (let ((ordo-session--internal-kill t)) (kill-buffer (ordo-chat-open c)))
    (should (eq (ordo-session-status a) 'done))
    (should-not (memq a (ordo-session-all)))
    (should (eq (ordo-session-status b) 'idle))
    (should (memq b (ordo-session-all)))
    (should (memq c (ordo-session-all)))))

(ert-deftest asess-a-session-whose-buffer-fails-is-ended ()
  (asess-with-agents '(("claude" . t))
    (let (made)
      (cl-letf (((symbol-function 'ordo-chat-open)
                 (lambda (s) (setq made s) (error "Drawing failed"))))
        (should-error (ordo-session-new)))
      (should (eq (ordo-session-status made) 'done))
      (should-not (ordo-session-all)))))

(ert-deftest asp-c-in-the-pane-uses-the-project-at-point ()
  (should (eq 'ordo-session-new (lookup-key ordo-sessions-mode-map "c")))
  (asp-with-sessions ((a "/p/" idle 1.0) (b "/q/" idle 2.0))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (ordo-sessions)
          (cl-letf (((symbol-function 'project-current) (lambda (&rest _) nil))
                    ((symbol-function 'read-directory-name)
                     (lambda (&rest _) (error "Asked for a directory"))))
            (with-current-buffer ordo-sessions--buffer-name
              (setq default-directory "/elsewhere/")
              (goto-char (point-min))
              (while (not (eq (tabulated-list-get-id) a)) (forward-line 1))
              (should (equal (ordo-session--project-to-offer) "/p/")))))
      (when (get-buffer ordo-sessions--buffer-name)
        (kill-buffer ordo-sessions--buffer-name)))))

;;; Renaming and deleting

(defmacro asp-with-pane (session &rest body)
  "Run BODY in the pane with point on SESSION's row.
The pane is shown for the duration and killed afterwards, so a test can
type at the row the way a person would."
  (declare (indent 1))
  `(unwind-protect
       (save-window-excursion
         (delete-other-windows)
         (ordo-sessions)
         (with-current-buffer ordo-sessions--buffer-name
           (goto-char (point-min))
           (while (and (not (equal (tabulated-list-get-id) ,session)) (not (eobp)))
             (forward-line 1))
           (should (equal (tabulated-list-get-id) ,session))
           ,@body))
     (when (get-buffer ordo-sessions--buffer-name)
       (kill-buffer ordo-sessions--buffer-name))))

(ert-deftest asp-rename-reaches-the-row-the-transcript-and-the-pane ()
  (ordo-test-with-temp-db
   (asp-with-sessions ((a "/p/" done 1.0))
     (let ((ordo-session-directory (make-temp-file "asp-store" t)))
       (unwind-protect
           ;; Loaded from storage, so it has no agent and no entries.
           (let ((session (asp--save-and-reload a)))
             (should (equal (ordo-session-title session) "a"))
             (asp-with-pane session
               (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "Renamed")))
                 (call-interactively #'ordo-sessions-rename))
               (should (equal (ordo-session-title session) "Renamed"))
               (ordo-sessions--refresh)
               (should (string-match-p "Renamed" (buffer-string))))
             (should (equal "Renamed"
                            (caar (sqlite-select
                                   (ordo-db)
                                   (format "SELECT title FROM sessions WHERE id = %s;"
                                           (ordo--sql-quote (ordo-session-id session)))))))
             (should (string-match-p
                      "\\`# Renamed$"
                      (with-temp-buffer
                        (insert-file-contents (ordo-session-file session))
                        (buffer-string)))))
         (delete-directory ordo-session-directory t))))))

(ert-deftest asp-delete-trashes-the-transcript-and-drops-its-rows ()
  (ordo-test-with-temp-db
   (asp-with-sessions ((a "/p/" done 1.0))
     (let ((ordo-session-directory (make-temp-file "asp-store" t)))
       (unwind-protect
           (let* ((id (ordo-session-id a))
                  (file (ordo-session-file a)))
             (ordo-session-add-entry a (list :type 'agent :text "hello"))
             (ordo-session-save a)
             (should (file-exists-p file))
             (let ((sid (ordo-source-upsert (list :kind "file" :path file))))
               (sqlite-execute (ordo-db)
                               (format "INSERT INTO data (source_id, chunk) VALUES (%d, 'x');"
                                       sid)))
             (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;"))))
             (asp-with-pane a
               (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
                 (call-interactively #'ordo-sessions-delete)))
             (should-not (ordo-session-get id))
             (should-not (file-exists-p file))
             (should (= 0 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sessions;"))))
             (should (= 0 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;"))))
             (should (= 0 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data;"))))
             (should (file-exists-p
                      (expand-file-name (format "%s/%s/%s.md"
                                               ordo-session-trash-directory
                                               (format-time-string "%F") id)
                                        ordo-session-directory))))
         (delete-directory ordo-session-directory t))))))

(ert-deftest asp-delete-is-refused-while-the-agent-runs ()
  (ordo-test-with-temp-db
   (asp-with-sessions ((a "/p/" idle 1.0))
     (let ((ordo-session-directory (make-temp-file "asp-store" t)))
       (unwind-protect
           (let ((file (ordo-session-file a)))
             (ordo-session-save a)
             (should (ordo-session-running-p a))
             (asp-with-pane a
               (cl-letf (((symbol-function 'yes-or-no-p)
                          (lambda (&rest _) (ert-fail "asked to confirm"))))
                 (should-error (call-interactively #'ordo-sessions-delete)
                               :type 'user-error)))
             ;; Everything is left alone.
             (should (file-exists-p file))
             (should (eq (ordo-session-get (ordo-session-id a)) a))
             (should (= 1 (caar (sqlite-select (ordo-db)
                                               "SELECT count(*) FROM sessions;")))))
         (delete-directory ordo-session-directory t))))))

(ert-deftest asp-a-row-is-the-mark-the-title-and-the-age ()
  (asp-with-sessions ((a "/p/" needs-you 1.0))
    (dolist (row (ordo-sessions--rows))
      (should (= 3 (length (cadr row)))))
    (let ((row (seq-find (lambda (row) (ordo-session-p (car row)))
                         (ordo-sessions--rows))))
      (should (equal (aref (cadr row) 0) "◐"))
      (should (equal (aref (cadr row) 1) "a"))
      (should (string-match-p "\\`[0-9]+[smhd]\\'" (aref (cadr row) 2))))))

(ert-deftest asp-the-age-reads-in-four-units ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (dolist (spec '((9 . "9s") (750 . "12m") (10800 . "3h") (172800 . "2d")))
      (setf (ordo-session-updated a) (- (float-time) (car spec)))
      (should (equal (ordo-sessions--age a) (cdr spec))))))

(ert-deftest asp-a-project-heading-is-underlined-not-bold ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (let* ((rows (ordo-sessions--rows))
           (heading (seq-find (lambda (row) (equal (car row) "/p/")) rows))
           (face (get-text-property 0 'face (aref (cadr heading) 1))))
      (should (= 3 (length (cadr heading))))
      (should (eq face 'underline))
      (should-not (eq face 'bold))
      ;; The start rows keep the face they had.
      (should (eq 'link (get-text-property 0 'face (aref (cadr (car rows)) 1)))))))

;;; Crew sessions fold under one heading

(ert-deftest asp-a-crew-title-is-name-at-project ()
  (should (ordo-sessions--crew-p "lead@ordo"))
  (should (ordo-sessions--crew-p "Ana-2@my.proj"))
  (should-not (ordo-sessions--crew-p "ordo"))
  (should-not (ordo-sessions--crew-p "fix the bug @ home"))
  (should-not (ordo-sessions--crew-p "mail me@x now"))
  (should-not (ordo-sessions--crew-p "a@b@c"))
  (should-not (ordo-sessions--crew-p "@x"))
  (should-not (ordo-sessions--crew-p "x@")))

(defun asp--crews-heading ()
  (seq-find (lambda (row) (eq (car row) 'crews)) (ordo-sessions--rows)))

(ert-deftest asp-crews-are-collapsed-by-default ()
  (let ((ordo-sessions--crews-open nil))
    (asp-with-sessions ((a "/p/" idle 5.0) (lead@p "/p/" idle 9.0)
                        (bob@q "/q/" idle 8.0))
      (should (equal (asp-ids) '(new new-home "/p/" "a" crews)))
      (should (string-match-p "▸ Crews (2)\\'"
                              (aref (cadr (asp--crews-heading)) 1))))))

(ert-deftest asp-a-crew-flagged-session-folds-whatever-its-title ()
  (let ((ordo-sessions--crews-open nil))
    (asp-with-sessions ((a "/p/" idle 5.0) (b "/p/" idle 9.0))
      (setf (ordo-session-crew b) t)
      (should (equal (asp-ids) '(new new-home "/p/" "a" crews)))
      (should (string-match-p "▸ Crews (1)\\'"
                              (aref (cadr (asp--crews-heading)) 1))))))

(ert-deftest asp-the-collapsed-heading-counts-who-needs-you ()
  (let ((ordo-sessions--crews-open nil))
    (asp-with-sessions ((lead@p "/p/" needs-you 9.0) (bob@q "/q/" idle 8.0)
                        (cy@q "/q/" needs-you 7.0))
      (should (string-match-p "▸ Crews (3, 2 need you)\\'"
                              (aref (cadr (asp--crews-heading)) 1)))
      (setq ordo-sessions--crews-open t)
      (should (string-match-p "▾ Crews (3)\\'"
                              (aref (cadr (asp--crews-heading)) 1))))))

(ert-deftest asp-tab-toggles-the-crews-and-nests-them ()
  (let ((ordo-sessions--crews-open nil))
    (asp-with-sessions ((a "/p/" idle 5.0) (lead@p "/p/" idle 9.0)
                        (bob@q "/q/" idle 8.0) (cy@q "/q/" idle 7.0))
      (asp-with-pane 'crews
        (execute-kbd-macro (kbd "TAB"))
        (should ordo-sessions--crews-open)
        (should (eq (tabulated-list-get-id) 'crews))
        (should (equal (asp-ids)
                       '(new new-home "/p/" "a" crews
                         "/p/" "lead@p" "/q/" "bob@q" "cy@q")))
        (let ((rows (ordo-sessions--rows)))
          (should (string-prefix-p "  " (aref (cadr (nth 5 rows)) 1)))
          (should (string-prefix-p "  " (aref (cadr (nth 6 rows)) 1))))
        (execute-kbd-macro (kbd "RET"))
        (should-not ordo-sessions--crews-open)
        (should (equal (asp-ids) '(new new-home "/p/" "a" crews)))))))

(ert-deftest asp-an-agents-sessions-fold-under-its-own-heading ()
  (let ((ordo-sessions-fold-backends '("robot")) (ordo-sessions--backends-open nil)
        (ordo-sessions--crews-open nil) (robot (make-ordo-acp-backend :name "robot")))
    (asp-with-sessions ((a "/p/" idle 5.0) (b "/p/" needs-you 9.0) (c "/q/" done 8.0)
                        (lead@p "/p/" idle 7.0))
      (dolist (s (list b c lead@p)) (setf (ordo-session-backend s) robot))
      ;; A crew member stays under Crews, whatever its agent.
      (should (equal (asp-ids) '(new new-home "/p/" "a" (backend . "robot") crews)))
      (should (equal "▸ Robot (2, 1 needs you)"
                     (aref (cadr (assoc '(backend . "robot") (ordo-sessions--rows))) 1)))
      (asp-with-pane '(backend . "robot")
        (execute-kbd-macro (kbd "TAB"))
        (should (equal (tabulated-list-get-id) '(backend . "robot")))
        (should (equal (asp-ids) '(new new-home "/p/" "a" (backend . "robot")
                                   "/p/" "b" "/q/" "c" crews)))
        (execute-kbd-macro (kbd "RET"))
        (should (equal (asp-ids)
                       '(new new-home "/p/" "a" (backend . "robot") crews)))))))

(ert-deftest asp-an-agents-heading-shows-its-live-session ()
  (let ((ordo-sessions-fold-backends '("robot")) (ordo-sessions--backends-open nil)
        (robot (make-ordo-acp-backend :name "robot")))
    (asp-with-sessions ((a "/p/" done 5.0) (b "/p/" failed 6.0) (lead@p "/p/" working 7.0))
      (dolist (s (list a b)) (setf (ordo-session-backend s) robot))
      (cl-flet ((mark (id) (aref (cadr (assoc id (ordo-sessions--rows))) 0)))
        (should (equal "" (mark '(backend . "robot"))))
        (pcase-dolist (`(,status . ,shown)
                       '((idle . "○") (working . "●") (needs-you . "◐")))
          (setf (ordo-session-status a) status)
          (should (equal shown (mark '(backend . "robot")))))
        ;; The most pressing one shows, and an open heading keeps its mark.
        (setf (ordo-session-status b) 'idle
              (ordo-session-status a) 'working)
        (let ((ordo-sessions--backends-open '("robot")))
          (should (equal "●" (mark '(backend . "robot")))))
        (should (equal "" (mark 'crews)))))))


(ert-deftest asp-no-crew-sessions-no-crews-heading ()
  (asp-with-sessions ((a "/p/" idle 5.0))
    (should-not (asp--crews-heading))))

;;; Old sessions fold under one heading

(ert-deftest asp-old-sessions-fold-unless-they-are-active ()
  (let ((ordo-sessions--older-open nil)
        (now (float-time)))
    (asp-with-sessions ((new "/p/" idle 1.0) (old "/p/" done 1.0)
                        (busy "/q/" working 1.0) (asks "/q/" needs-you 2.0))
      (setf (ordo-session-updated new) (- now (* 13 86400))
            (ordo-session-updated old) (- now (* 15 86400)))
      (let ((ordo-sessions-fold-after-days 14))
        (should (equal (asp-ids)
                       '(new new-home "/p/" "new" "/q/" "asks" "busy" older)))
        (asp-with-pane 'older
          (execute-kbd-macro (kbd "TAB"))
          (should (equal (last (asp-ids) 3) '(older "/p/" "old")))
          (execute-kbd-macro (kbd "RET"))
          (should (eq (car (last (asp-ids))) 'older))))
      (should-not (memq 'older (asp-ids))))))

(ert-deftest asp-the-pane-is-as-wide-as-its-columns ()
  (with-temp-buffer
    (ordo-sessions-mode)
    (should (= ordo-sessions--width
               (apply #'+ (mapcar (lambda (column) (1+ (nth 1 column)))
                                  tabulated-list-format))))
    (should (<= (length "New home session")
                (nth 1 (aref tabulated-list-format 1))))))

;;; Transcripts the database does not know

(defun asp--write-transcript (name title project backend)
  "Write a transcript NAME into `ordo-session-directory'.
It carries TITLE, PROJECT and BACKEND, in the header the writer makes."
  (with-temp-file (expand-file-name name ordo-session-directory)
    (insert (format "# %s\n\n%s, %s, started 2026-12-01 10:00\n\n"
                    title project backend))))

(ert-deftest asp-the-pane-picks-up-a-transcript-the-database-does-not-know ()
  (asp-with-sessions ((known "/p/" idle 1.0))
    (let ((ordo-session-directory (make-temp-file "asp-store" t)))
      (unwind-protect
          (progn
            (asp--write-transcript "s999.md" "old chat" "/w/" "claude")
            ;; The title is the row's, the project is the heading's, and
            ;; the backend is the one the header names.
            (should (equal (asp-ids) '(new new-home "/w/" "old chat" "/p/" "known")))
            (let* ((rows (ordo-sessions--rows))
                   (session (car (seq-find (lambda (row)
                                             (and (ordo-session-p (car row))
                                                  (equal (ordo-session-id (car row)) "s999")))
                                           rows))))
              (should (equal (ordo-session-title session) "old chat"))
              (should (equal (ordo-session-project session) "/w/"))
              (should (equal (ordo-backend-name (ordo-session-backend session)) "claude"))
              ;; A record with no agent, as one loaded from the database is.
              (should (eq (ordo-session-status session) 'done))
              (should (ordo-session-stale session))
              (should-not (ordo-session-entries session))
              ;; The start time the header names is what it dates from.
              (should (equal (format-time-string "%F" (ordo-session-created session))
                             "2026-12-01"))))
        (delete-directory ordo-session-directory t)))))

(ert-deftest asp-a-second-pass-over-the-store-adds-nothing ()
  (asp-with-sessions ((known "/p/" idle 1.0))
    (let ((ordo-session-directory (make-temp-file "asp-store" t)))
      (unwind-protect
          (progn
            ;; The store holds a transcript of a session the registry
            ;; already has, and one it does not.
            (ordo-session--write-transcript known)
            (asp--write-transcript "s999.md" "old chat" "/w/" "claude")
            (should (equal (asp-ids) '(new new-home "/w/" "old chat" "/p/" "known")))
            (should (equal (asp-ids) '(new new-home "/w/" "old chat" "/p/" "known")))
            (should (= 2 (length (ordo-session-all))))
            (should (= 1 (length (seq-filter (lambda (s) (equal (ordo-session-id s) "s999"))
                                             (ordo-session-all))))))
        (delete-directory ordo-session-directory t)))))

(ert-deftest asp-the-pickup-reads-no-subdirectory ()
  (asp-with-sessions ((known "/p/" idle 1.0))
    (let ((ordo-session-directory (make-temp-file "asp-store" t)))
      (unwind-protect
          (progn
            (asp--write-transcript "s1.md" "kept" "/w/" "claude")
            ;; The trash the pane's delete makes, an images directory, the archive,
            ;; and any other directory: none of them holds a session.
            (make-directory (expand-file-name ".trash/2026-12-06"
                                              ordo-session-directory) t)
            (asp--write-transcript ".trash/2026-12-06/s2.md" "trashed" "/w/" "claude")
            (make-directory (expand-file-name "images" ordo-session-directory) t)
            (asp--write-transcript "images/s3.md" "an image" "/w/" "claude")
            ;; A distilled conversation is archived, and stays out of the list.
            (make-directory (expand-file-name ordo-session-archive-directory
                                              ordo-session-directory) t)
            (asp--write-transcript ".archive/s5.md" "archived" "/w/" "claude")
            (make-directory (expand-file-name ".hidden" ordo-session-directory) t)
            (asp--write-transcript ".hidden/s4.md" "hidden" "/w/" "claude")
            (should (equal (asp-ids) '(new new-home "/w/" "kept" "/p/" "known"))))
        (delete-directory ordo-session-directory t)))))

(ert-deftest asp-a-file-that-is-not-a-transcript-is-skipped ()
  (asp-with-sessions ((known "/p/" idle 1.0))
    (let ((ordo-session-directory (make-temp-file "asp-store" t)))
      (unwind-protect
          (progn
            ;; Empty, half written, and a start time that is not one.
            (with-temp-file (expand-file-name "empty.md" ordo-session-directory))
            (with-temp-file (expand-file-name "half.md" ordo-session-directory)
              (insert "# a title\n"))
            (with-temp-file (expand-file-name "bad-time.md" ordo-session-directory)
              (insert "# a title\n\n/p/, claude, started whenever\n\n"))
            ;; Not a transcript at all: the wrong name, and dotted.
            (with-temp-file (expand-file-name "notes.txt" ordo-session-directory)
              (insert "# a title\n\n/p/, claude, started 2026-12-01 10:00\n\n"))
            (with-temp-file (expand-file-name ".hidden.md" ordo-session-directory)
              (insert "# a title\n\n/p/, claude, started 2026-12-01 10:00\n\n"))
            (should (equal (asp-ids) '(new new-home "/p/" "known"))))
        (delete-directory ordo-session-directory t)))))

(defun asp--pickup-cost ()
  "Return (READS . MESSAGES) for one `ordo-session-adopt-transcripts' call.
READS counts the transcript headers read; MESSAGES counts the lines the
pickup printed about a transcript it would not take."
  (let ((reads 0) (messages 0)
        (header (symbol-function 'ordo-session--transcript-header))
        (report (symbol-function 'message)))
    (cl-letf (((symbol-function 'ordo-session--transcript-header)
               (lambda (file) (cl-incf reads) (funcall header file)))
              ((symbol-function 'message)
               (lambda (&rest args)
                 (if (and (stringp (car args))
                          (string-prefix-p "ordo-session: skipping transcript"
                                           (car args)))
                     (cl-incf messages)
                   (apply report args)))))
      (ordo-session-adopt-transcripts))
    (cons reads messages)))

(ert-deftest asp-a-refused-transcript-is-not-read-or-reported-again ()
  ;; A redraw happens on an idle timer after every event burst, so a file
  ;; that is not a transcript must cost nothing after the first look.
  (asp-with-sessions ((known "/p/" idle 1.0))
    (let ((ordo-session-directory (make-temp-file "asp-store" t))
          (ordo-session--refused (make-hash-table :test #'equal)))
      (unwind-protect
          (progn
            ;; One header naming a backend that is not configured, which
            ;; is reported, and one that is not a header at all.
            (asp--write-transcript "s1.md" "gone" "/w/" "none")
            (with-temp-file (expand-file-name "half.md" ordo-session-directory)
              (insert "# half written\n"))
            (should (equal (asp--pickup-cost) '(2 . 1)))
            (should (equal (asp--pickup-cost) '(0 . 0)))
            (should-not (ordo-session-get "s1"))
            (should-not (ordo-session-get "half"))
            ;; An edit that makes one a transcript still brings it in, and
            ;; leaves the other refused and unread.  The longer title moves
            ;; the file's size, so its stamp changes whatever the clock's
            ;; resolution is.
            (asp--write-transcript "s1.md" "back for good" "/w/" "claude")
            (should (equal (asp--pickup-cost) '(1 . 0)))
            (should (equal (ordo-session-title (ordo-session-get "s1"))
                           "back for good"))
            (should (equal (asp--pickup-cost) '(0 . 0))))
        (delete-directory ordo-session-directory t)))))

(ert-deftest asp-the-pickup-writes-nothing-to-the-database ()
  ;; The real `ordo-session-events-functions' are in place, so a save of
  ;; any kind would show here.
  (ordo-test-with-temp-db
    (let ((ordo-session-directory (make-temp-file "asp-store" t))
          (ordo-session--registry (make-hash-table :test #'equal)))
      (unwind-protect
          (progn
            (asp--write-transcript "s999.md" "old chat" "/w/" "claude")
            (should (= 1 (ordo-session-adopt-transcripts)))
            (should (= 0 (caar (sqlite-select (ordo-db)
                                              "SELECT count(*) FROM sessions;"))))
            ;; A redraw reads the store again, and still writes nothing.
            (ordo-sessions--rows)
            (should (= 0 (caar (sqlite-select (ordo-db)
                                              "SELECT count(*) FROM sessions;")))))
        (delete-directory ordo-session-directory t)))))

(provide 'test-ordo-sessions)
;;; test-ordo-sessions.el ends here

;;; Distilling a conversation into unidex

(defmacro asd-with-store (&rest body)
  "Run BODY with a throwaway database and session store, no distill running.
Put it inside `asp-with-sessions' or `asess-with-agents', which bind the
store themselves."
  (declare (indent 0))
  `(ordo-test-with-temp-db
    (let ((ordo-session-directory (make-temp-file "asd-store" t))
          (ordo-session--distilling (make-hash-table :test #'eq)))
      (unwind-protect (progn ,@body)
        (delete-directory ordo-session-directory t)))))

(defun asd-settle ()
  "Run the timers the distill path defers its steps to."
  (dotimes (_ 5) (accept-process-output nil 0.02)))

(defun asd-saved (session)
  "Save SESSION with one message and a corpus row for its transcript."
  (ordo-session-add-entry session (list :type 'agent :text "hello"))
  (ordo-session-save session)
  (let ((sid (ordo-source-upsert (list :kind "file" :path (ordo-session-file session)))))
    (sqlite-execute (ordo-db) (format "INSERT INTO data (source_id, chunk) VALUES (%d, 'x');"
                                      sid))))

(defun asd-count (table)
  "Return how many rows TABLE holds."
  (caar (sqlite-select (ordo-db) (format "SELECT count(*) FROM %s;" table))))

(defun asd-archived (session)
  "Return where SESSION's transcript goes when it is archived."
  (expand-file-name (concat (ordo-session-id session) ".md")
                    (expand-file-name ordo-session-archive-directory
                                      ordo-session-directory)))

(ert-deftest asd-m-distills-the-session-at-point ()
  (should (eq 'ordo-session-distill (lookup-key ordo-sessions-mode-map "m"))))

(ert-deftest asd-a-busy-session-is-refused ()
  (asp-with-sessions ((a "/p/" working 1.0) (b "/p/" needs-you 2.0))
    (cl-letf (((symbol-function 'y-or-n-p)
               (lambda (&rest _) (ert-fail "asked to confirm"))))
      (should-error (ordo-session-distill a) :type 'user-error)
      (should-error (ordo-session-distill b) :type 'user-error))
    (should-not (ordo-test-backend-methods backend 'prompt))))

(ert-deftest asd-a-native-session-is-distilled-like-any-other ()
  "Part 1 refused a native session, which had no MCP tools; part 2 gives
it unidex, so `m' asks to confirm like anywhere else."
  (let* ((ordo-session--registry (make-hash-table :test #'equal))
         (ordo-session-events-functions nil)
         (ordo-session--distilling (make-hash-table :test #'eq))
         (s (ordo-session-create (make-ordo-native-backend :name "gonk") "/p/" "n")))
    (setf (ordo-session-status s) 'idle)
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) nil)))
      (should (condition-case nil (progn (ordo-session-distill s) t)
                (user-error nil))))
    (should-not (gethash s ordo-session--distilling))))

(ert-deftest asd-the-prompt-names-the-archive-path ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (let ((ordo-session--distilling (make-hash-table :test #'eq))
          asked)
      (cl-letf (((symbol-function 'y-or-n-p)
                 (lambda (prompt) (setq asked prompt) t)))
        (ordo-session-distill a))
      (should (string-search " a " asked))
      (let ((sent (cadr (car (ordo-test-backend-methods backend 'prompt)))))
        (should (string-search (asd-archived a) sent))
        (should (string-search "unidex_remember" sent))))))

(ert-deftest asd-yes-archives-the-conversation ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (asd-with-store
      (let ((file (ordo-session-file a)) asked)
        (asd-saved a)
        (cl-letf (((symbol-function 'y-or-n-p)
                   (lambda (prompt) (push prompt asked) t)))
          (ordo-session-distill a)
          (ordo-session-turn-ended a "end_turn")
          (ordo-test-wait-until (lambda () (file-exists-p (asd-archived a)))))
        (should (equal (car asked) "No memories recorded. Archive anyway? "))
        (should-not (file-exists-p file))
        (should-not (ordo-session-get (ordo-session-id a)))
        (should-not (memq a (mapcar #'car (ordo-sessions--rows))))
        (should (= 0 (asd-count "sessions")))
        (should (= 0 (asd-count "sources")))
        (should (= 0 (asd-count "data")))
        (should (ordo-test-backend-methods backend 'stop))))))

(ert-deftest asd-no-keeps-everything ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (asd-with-store
      (let (asked)
        (asd-saved a)
        (cl-letf (((symbol-function 'y-or-n-p)
                   (lambda (prompt) (push prompt asked) (null (cdr asked)))))
          (ordo-session-distill a)
          (ordo-session-turn-ended a "end_turn")
          (ordo-test-wait-until (lambda () (= 2 (length asked)))))
        (asd-settle)
        (should (file-exists-p (ordo-session-file a)))
        (should-not (file-exists-p (asd-archived a)))
        (should (eq (ordo-session-get (ordo-session-id a)) a))
        (should (eq (ordo-session-status a) 'idle))
        (should (memq a (mapcar #'car (ordo-sessions--rows))))
        (should (= 1 (asd-count "sessions")))
        (should (= 1 (asd-count "sources")))
        (should-not (gethash a ordo-session--distilling))))))

(ert-deftest asd-a-cancelled-or-failed-turn-archives-nothing ()
  (dolist (reason '("cancelled" "error"))
    (asp-with-sessions ((a "/p/" idle 1.0))
      (asd-with-store
        (asd-saved a)
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
          (ordo-session-distill a))
        (cl-letf (((symbol-function 'y-or-n-p)
                   (lambda (&rest _) (ert-fail "asked to archive"))))
          (ordo-session-turn-ended a reason)
          (asd-settle))
        (should (file-exists-p (ordo-session-file a)))
        (should-not (file-exists-p (asd-archived a)))
        (should (eq (ordo-session-get (ordo-session-id a)) a))
        (should-not (gethash a ordo-session--distilling))))))

(defun asd-tool (id title status)
  "Return a fake-agent step announcing tool call ID, TITLE, in STATUS."
  `(:update (:sessionUpdate "tool_call" :toolCallId ,id :title ,title :status ,status)))

(ert-deftest asd-the-turn-counts-its-completed-remember-calls ()
  (asess-with-agents '(("claude" . t))
    (asd-with-store
      (with-temp-file scenario
        (prin1 (list :turns
                     (list (list (asd-tool "t1" "mcp__unidex__unidex_remember" "pending")
                                 '(:update (:sessionUpdate "tool_call_update"
                                            :toolCallId "t1" :status "completed"))
                                 (asd-tool "t2" "unidex_remember" "completed")
                                 (asd-tool "t3" "mcp__unidex__unidex_remember" "failed")
                                 (asd-tool "t4" "Read" "completed")
                                 '(:stop "end_turn"))))
               (current-buffer)))
      (let ((session (asess-start)) asked)
        ;; A call from before the distill turn is not one of its memories.
        (ordo-session-add-entry session '(:type tool :title "unidex_remember"
                                          :status "completed"))
        (cl-letf (((symbol-function 'y-or-n-p)
                   (lambda (prompt) (push prompt asked) (null (cdr asked)))))
          (ordo-session-distill session)
          (ordo-test-wait-until (lambda () (= 2 (length asked)))))
        (should (equal (car asked) "2 memories recorded. Archive this conversation? "))
        (should (eq (ordo-session-status session) 'idle))))))

(ert-deftest asd-an-agent-that-cannot-load-reads-the-transcript ()
  (asess-with-agents '(("claude" . t))
    (asd-with-store
      (add-hook 'ordo-session-events-functions #'ordo-session--persist)
      (let* ((log (car (last fake)))
             (origin (asess-start))
             asked helper refused)
        (ordo-session-add-entry origin '(:type agent :text "the word is plover"))
        (ordo-session-end origin)
        (cl-letf (((symbol-function 'y-or-n-p)
                   (lambda (prompt)
                     (push prompt asked)
                     (when (cdr asked)
                       ;; While the helper distills, the origin is still
                       ;; marked, so a second `m' on it is refused.
                       (setq helper (cl-find origin (ordo-session-all) :test-not #'eq)
                             refused (condition-case nil
                                         (progn (ordo-session-distill origin) nil)
                                       (user-error t))))
                     t)))
          (ordo-session-distill origin)
          (ordo-test-wait-until (lambda () (= 2 (length asked))) 10)
          (ordo-test-wait-until (lambda () (file-exists-p (asd-archived origin)))))
        (should refused)
        (let ((prompt (cl-find-if (lambda (m) (equal (plist-get m :method) "session/prompt"))
                                  (ordo-test-fake-log log))))
          (should prompt)
          (let ((text (plist-get (aref (plist-get (plist-get prompt :params) :prompt) 0)
                                 :text)))
            (should (string-search "plover" text))
            (should (string-search (asd-archived origin) text))))
        ;; The helper's transcript is a copy: it goes to the trash, and only
        ;; the origin's is archived.
        (should-not (ordo-session-all))
        (should (= 0 (hash-table-count ordo-session--distilling)))
        (should-not (file-exists-p (asd-archived helper)))
        (should (file-exists-p
                 (expand-file-name (format "%s/%s/%s.md" ordo-session-trash-directory
                                           (format-time-string "%F")
                                           (ordo-session-id helper))
                                   ordo-session-directory)))
        ;; The view of the transcript the resume showed went with the file.
        (should-not (find-buffer-visiting (ordo-session-file origin)))
        (should-not (find-buffer-visiting (asd-archived origin)))))))

(defmacro asd-with-fresh-refused (&rest body)
  "Run BODY with the distill hook on, then fail if a fresh session started.
The deferred steps run from timers, which swallow a failure, so the
start is recorded and checked afterwards."
  (declare (indent 0))
  `(let (started)
     (cl-letf (((symbol-function 'ordo-session-new)
                (lambda (&rest _) (setq started t) (error "No fresh session here"))))
       (add-hook 'ordo-session-events-functions #'ordo-session--distill-event)
       ,@body
       (asd-settle))
     (should-not started)))

(ert-deftest asd-a-helper-ended-while-starting-starts-no-other ()
  (asp-with-sessions ((origin "/p/" done 1.0) (helper "/p/" starting 2.0))
    (let ((ordo-session--distilling (make-hash-table :test #'eq)))
      (puthash origin (list :origin origin :phase 'delegated) ordo-session--distilling)
      (puthash helper (list :origin origin :phase 'waiting) ordo-session--distilling)
      (asd-with-fresh-refused
        (ordo-session-set-status helper 'done))
      (should (= 0 (hash-table-count ordo-session--distilling))))))

(ert-deftest asd-a-loadable-origin-ended-while-starting-is-not-replaced ()
  (asp-with-sessions ((origin "/p/" starting 1.0))
    (asd-with-store
      ;; A transcript to read, so only the guard can stop the fallback.
      (asd-saved origin)
      (puthash origin (list :origin origin :phase 'waiting) ordo-session--distilling)
      (asd-with-fresh-refused
        (ordo-session-set-status origin 'done))
      (should-not (gethash origin ordo-session--distilling)))))

(ert-deftest asd-prompts-queued-during-the-turn-wait-for-the-answer ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (asd-with-store
      (asd-saved a)
      (let (asked sent-at-question)
        (cl-letf (((symbol-function 'y-or-n-p)
                   (lambda (prompt)
                     (push prompt asked)
                     (when (cdr asked)
                       (setq sent-at-question
                             (length (ordo-test-backend-methods backend 'prompt))))
                     (null (cdr asked)))))
          (ordo-session-distill a)
          (ordo-session-send a "later")
          (ordo-session-turn-ended a "end_turn")
          (ordo-test-wait-until (lambda () (= 2 (length asked)))))
        (asd-settle)
        (should (= 1 sent-at-question))
        ;; A no releases the queue.
        (should (equal (cadr (cadr (ordo-test-backend-methods backend 'prompt))) "later"))))))

(ert-deftest asd-the-archive-is-never-overwritten ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (asd-with-store
      (asd-saved a)
      (make-directory (file-name-directory (asd-archived a)) t)
      (with-temp-file (asd-archived a) (insert "earlier"))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
        (ordo-session-distill a)
        (ordo-session-turn-ended a "end_turn")
        (asd-settle))
      (should (equal "earlier" (with-temp-buffer
                                 (insert-file-contents (asd-archived a))
                                 (buffer-string))))
      (should (file-exists-p (ordo-session-file a)))
      (should (eq (ordo-session-status a) 'idle))
      (should (= 1 (asd-count "sessions")))
      ;; The delete itself refuses too, before any row goes.
      (should-error (ordo-session-delete a (file-name-directory (asd-archived a)))
                    :type 'file-already-exists)
      (should (file-exists-p (ordo-session-file a)))
      (should (= 1 (asd-count "sessions")))
      (should (= 1 (asd-count "sources"))))))

(ert-deftest asd-a-buffer-with-unsaved-edits-stops-the-move ()
  (asp-with-sessions ((a "/p/" idle 1.0) (b "/p/" done 2.0))
    (asd-with-store
      (asd-saved a)
      (asd-saved b)
      (let ((edit-a (find-file-noselect (ordo-session-file a)))
            (edit-b (find-file-noselect (ordo-session-file b))))
        (unwind-protect
            (progn
              (with-current-buffer edit-a (insert "mine"))
              (with-current-buffer edit-b (insert "mine"))
              ;; Archive.
              (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
                (ordo-session-distill a)
                (ordo-session-turn-ended a "end_turn")
                (asd-settle))
              (should (buffer-live-p edit-a))
              (should (file-exists-p (ordo-session-file a)))
              (should-not (file-exists-p (asd-archived a)))
              (should (eq (ordo-session-status a) 'idle))
              ;; Delete.
              (asp-with-pane b
                (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
                  (should (string-search
                           (buffer-name edit-b)
                           (cadr (should-error (call-interactively #'ordo-sessions-delete)
                                               :type 'user-error))))))
              (should (buffer-live-p edit-b))
              (should (file-exists-p (ordo-session-file b)))
              (should (eq (ordo-session-get (ordo-session-id b)) b))
              (should (= 2 (asd-count "sessions"))))
          (dolist (buffer (list edit-a edit-b))
            (when (buffer-live-p buffer)
              (with-current-buffer buffer (set-buffer-modified-p nil))
              (kill-buffer buffer))))))))

(ert-deftest asd-archiving-kills-a-buffer-visiting-the-transcript ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (asd-with-store
      (asd-saved a)
      (let ((visit (find-file-noselect (ordo-session-file a))))
        (unwind-protect
            (progn
              (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
                (ordo-session-distill a)
                (ordo-session-turn-ended a "end_turn")
                (ordo-test-wait-until (lambda () (file-exists-p (asd-archived a)))))
              (should-not (buffer-live-p visit)))
          (when (buffer-live-p visit) (kill-buffer visit)))))))

(ert-deftest asd-the-archive-is-not-walked-for-the-index ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (asd-with-store
      (asd-saved a)
      (let ((kept (ordo-session-file a)))
        (make-directory (file-name-directory (asd-archived a)) t)
        (copy-file kept (expand-file-name "s9.md" (file-name-directory (asd-archived a))))
        (let ((walked (ordo--file-list ordo-session-directory)))
          (should (member kept walked))
          (should-not (cl-find-if (lambda (f) (string-search "archive" f)) walked)))))))

;;; Distilling a session the person closes

(defmacro asd-with-close (specs &rest body)
  "Run BODY over sessions made from SPECS, with the distill recorded.
`ordo-session-distill' is replaced, so a close that would start one
pushes (SESSION AUTO) onto `distilled' instead of starting a turn."
  (declare (indent 1))
  `(asp-with-sessions ,specs
     (asd-with-store
       (let ((ordo-session-distill-on-close t)
             distilled)
         (cl-letf (((symbol-function 'ordo-session-distill)
                    (lambda (session &optional auto) (push (list session auto) distilled))))
           ,@body)))))

(defun asd-turns (session n)
  "Give SESSION N user turns, each answered."
  (dotimes (i n)
    (ordo-session-add-entry session (list :type 'user :text (format "turn %d" i)))
    (ordo-session-add-entry session (list :type 'agent :text "ok"))))

(defun asd-close (session)
  "Open SESSION's chat buffer and kill it as a person does, by command.
`call-interactively' leaves `this-command' alone; the command loop sets it."
  (with-current-buffer (ordo-chat-open session)
    (let ((this-command 'kill-current-buffer))
      (call-interactively #'kill-current-buffer)))
  (asd-settle))

(ert-deftest asd-a-closed-session-of-two-turns-is-distilled-once ()
  (asd-with-close ((a "/p/" idle 1.0))
    (asd-turns a 2)
    (asd-close a)
    (should (equal distilled (list (list a t))))))

;; The default leaves a closed session alone: no distill, no archive.
(ert-deftest asd-a-close-distills-nothing-when-the-option-is-off ()
  (asd-with-close ((a "/p/" idle 1.0))
    (asd-turns a 2)
    (let ((ordo-session-distill-on-close nil))
      (asd-close a))
    (should-not distilled)))

(ert-deftest asd-a-closed-session-that-ended-is-still-distilled ()
  "Its entries went at the end, so its turns are counted from the transcript."
  (asd-with-close ((a "/p/" idle 1.0))
    (asd-turns a 2)
    (ordo-chat-open a)
    (ordo-session-end a)
    (should-not (ordo-session-entries a))
    (asd-close a)
    (should (equal distilled (list (list a t))))))

(ert-deftest asd-a-distill-prompt-in-the-transcript-is-not-a-turn ()
  "A distill that failed left its prompt in the transcript as a `You' turn."
  (asd-with-close ((a "/p/" idle 1.0))
    (asd-turns a 1)
    (ordo-session-add-entry
     a (list :type 'user :text (format ordo-session-distill-prompt "/archive/a.md" "")
             :distill t))
    (ordo-chat-open a)
    (ordo-session-end a)
    (should (= 2 (cl-count 'user (ordo-session-transcript-tail a most-positive-fixnum)
                           :key (lambda (e) (plist-get e :type)))))
    (asd-close a)
    (should-not distilled)))

(ert-deftest asd-a-closed-crew-session-is-not-distilled ()
  (asd-with-close ((a "/p/" idle 1.0))
    (asd-turns a 2)
    (setf (ordo-session-crew a) t)
    (asd-close a)
    (should-not distilled)))

(ert-deftest asd-a-closed-session-of-one-turn-is-not-distilled ()
  (asd-with-close ((a "/p/" idle 1.0))
    (asd-turns a 1)
    ;; The distill prompt is ordo speaking, not the person.
    (ordo-session-add-entry a '(:type user :text "record it" :distill t))
    (asd-close a)
    (should-not distilled)))

(ert-deftest asd-a-closed-session-distilled-before-is-not-distilled-again ()
  (asd-with-close ((a "/p/" idle 1.0))
    (asd-turns a 2)
    (setf (ordo-session-distilled a) 1.0)
    (asd-close a)
    (should-not distilled)))

(ert-deftest asd-waking-a-finished-session-kills-its-buffer-undistilled ()
  (asd-with-close ((a "/p/" done 1.0))
    (asd-turns a 2)
    (let ((buffer (ordo-chat-open a)))
      (cl-letf (((symbol-function 'ordo-session--resume) #'ignore))
        (ordo-sessions--wake a))
      (asd-settle)
      (should-not (buffer-live-p buffer))
      (should-not distilled))))

(ert-deftest asd-removing-a-session-kills-its-buffer-undistilled ()
  (asd-with-close ((a "/p/" done 1.0))
    (asd-turns a 2)
    (asd-saved a)
    (let ((buffer (ordo-chat-open a)))
      (ordo-sessions--remove a)
      (asd-settle)
      (should-not (buffer-live-p buffer))
      (should-not distilled))))

(ert-deftest asd-a-completed-distill-marks-the-record-whatever-the-answer ()
  (dolist (answer '(nil t))
    (asp-with-sessions ((a "/p/" idle 1.0))
      (asd-with-store
        (asd-saved a)
        (let ((asked 0))
          (cl-letf (((symbol-function 'y-or-n-p)
                     (lambda (&rest _) (cl-incf asked) (or (= asked 1) answer))))
            (ordo-session-distill a)
            (ordo-session-turn-ended a "end_turn")
            (ordo-test-wait-until (lambda () (= asked 2)))))
        (should (numberp (ordo-session-distilled a)))
        (unless answer
          ;; Kept, so the mark is on the stored row and outlives Emacs.
          (should (sqlite-select (ordo-db) "SELECT 1 FROM sessions
WHERE distilled IS NOT NULL;")))))))

(ert-deftest asd-a-distill-on-close-asks-nothing-and-archives ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (asd-with-store
      (asd-saved a)
      (cl-letf (((symbol-function 'y-or-n-p)
                 (lambda (&rest _) (ert-fail "asked"))))
        (ordo-session-distill a t)
        (ordo-session-turn-ended a "end_turn")
        (ordo-test-wait-until (lambda () (file-exists-p (asd-archived a))))))))

(ert-deftest asd-a-failed-distill-marks-nothing ()
  (asp-with-sessions ((a "/p/" idle 1.0))
    (asd-with-store
      (asd-saved a)
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
        (ordo-session-distill a)
        (ordo-session-turn-ended a "cancelled")
        (asd-settle))
      (should-not (ordo-session-distilled a)))))

(ert-deftest asd-a-kill-with-no-command-running-is-not-a-close ()
  "A timer or a program killing the buffer is not the person closing it."
  (asd-with-close ((a "/p/" idle 1.0))
    (asd-turns a 2)
    (with-current-buffer (ordo-chat-open a)
      (let ((this-command nil))
        (kill-buffer)))
    (asd-settle)
    (should-not distilled)))

(ert-deftest asd-a-buffer-that-failed-to-draw-is-discarded-undistilled ()
  (asd-with-close ((a "/p/" idle 1.0))
    (asd-turns a 2)
    (let ((this-command 'ordo-sessions-open))
      (cl-letf (((symbol-function 'ordo-ui-mode)
                 (lambda (&rest _) (error "Drawing failed"))))
        (should-error (ordo-chat-open a))))
    (asd-settle)
    (should-not (ordo-chat-buffer a))
    (should-not distilled)))

;;; Closing many sessions in one command

(defun asd-close-together (sessions)
  "Kill the chat buffers of SESSIONS within one command, then let it end."
  (let ((buffers (mapcar #'ordo-chat-open sessions))
        (this-command 'kill-some-buffers))
    (mapc #'kill-buffer buffers))
  (asd-settle))

(defmacro asd-with-batch (n answer &rest body)
  "Run BODY over N sessions of two turns each, the question answered ANSWER.
`sessions' holds them, `asked' the questions asked, `distilled' as for
`asd-with-close'."
  (declare (indent 2))
  `(asd-with-close ()
     (let* ((sessions (cl-loop for i below ,n
                               collect (let ((s (ordo-session-create
                                                 backend "/p/" (format "s%d" i))))
                                         (setf (ordo-session-status s) 'idle)
                                         (asd-turns s 2)
                                         s)))
            asked)
       (cl-letf (((symbol-function 'y-or-n-p)
                  (lambda (prompt) (push prompt asked) ,answer)))
         ,@body))))

(ert-deftest asd-three-closes-in-one-command-distill-without-asking ()
  (asd-with-batch 3 nil
    (asd-close-together sessions)
    (should-not asked)
    (should (= 3 (length distilled)))))

(ert-deftest asd-four-closes-in-one-command-ask-once ()
  (asd-with-batch 4 t
    (asd-close-together sessions)
    (should (equal asked '("Distill 4 closed sessions? ")))
    (should (= 4 (length distilled)))
    (should (cl-every (lambda (d) (eq (cadr d) t)) distilled))))

(ert-deftest asd-a-no-to-the-batch-question-distills-none ()
  (asd-with-batch 4 nil
    (asd-close-together sessions)
    (should (= 1 (length asked)))
    (should-not distilled)))

(ert-deftest asd-ineligible-closes-are-not-counted-in-the-batch ()
  (asd-with-batch 3 t
    (let ((crew (ordo-session-create backend "/p/" "crew"))
          (short (ordo-session-create backend "/p/" "short"))
          (resumed (ordo-session-create backend "/p/" "resumed")))
      (setf (ordo-session-crew crew) t)
      (asd-turns crew 2)
      (asd-turns short 1)
      (asd-turns resumed 2)
      (let ((buffer (ordo-chat-open resumed)))
        (let ((this-command 'kill-some-buffers))
          (let ((ordo-session--internal-kill t)) (kill-buffer buffer))
          (asd-close-together (append sessions (list crew short))))))
    (should-not asked)
    (should (= 3 (length distilled)))))

(ert-deftest asd-the-batch-question-can-be-turned-off ()
  (let ((ordo-session-distill-ask-above nil))
    (asd-with-batch 5 nil
      (asd-close-together sessions)
      (should-not asked)
      (should (= 5 (length distilled))))))
