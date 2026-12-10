;;; test-ordo-sessions.el --- the session commands -*- lexical-binding: t; -*-
(require 'ert)
(defvar asn-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path asn-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'ordo-sessions)
(require 'ordo-test-helpers)

;; The pane loads stored sessions the first time it is shown, which opens
;; the database.  These tests are about the pane, so they start loaded.
(setq ordo-sessions--loaded t)

(ert-deftest asn-the-project-picks-the-backend ()
  (let ((ordo-session-default-backend "pi")
        (ordo-session-project-backends '(("~/work/x" . "claude"))))
    (should (equal (ordo-session-backend-for (expand-file-name "~/work/x/")) "claude"))
    (should (equal (ordo-session-backend-for "~/work/x") "claude"))
    (should (equal (ordo-session-backend-for "/elsewhere/") "pi"))))

(ert-deftest asn-a-prefix-argument-asks ()
  (let ((ordo-session-backends '(("pi" "p") ("claude" "c")))
        (ordo-session-project-backends nil)
        (ordo-session-default-backend "pi")
        asked)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt collection &rest _)
                 (setq asked (mapcar #'car collection))
                 "claude")))
      (should (equal (ordo-session--choose-backend "/x/" t) "claude"))
      (should (equal asked '("pi" "claude")))
      (setq asked nil)
      (should (equal (ordo-session--choose-backend "/x/" nil) "pi"))
      (should-not asked))))

(ert-deftest asn-an-unknown-backend-is-named ()
  (let ((ordo-session-backends '(("pi" "p"))))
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
  (asess-with-agents '(("claude" . t) ("pi" . t))
    (let ((session (asess-start)))
      (should (equal (asess-agent-model session) '("claude" "opus")))
      (should (equal (ordo-session-project session) asess-dir))
      (should (equal (ordo-session-title session)
                     (file-name-nondirectory (directory-file-name asess-dir)))))))

(ert-deftest asess-plain-call-respects-the-project-backend ()
  (asess-with-agents '(("claude" . t) ("pi" . t))
    (let ((ordo-session-project-backends (list (cons asess-dir "pi"))))
      (should (equal (car (asess-agent-model (asess-start))) "pi")))))

(ert-deftest asess-models-are-cached-and-last-used-survives-restart ()
  (asess-with-agents '(("claude" . t) ("pi" . t))
    (let (picked)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (setq picked (all-completions "" collection))
                   "pi · default"))
                ((symbol-function 'read-directory-name)
                 (lambda (_prompt dir &rest _) dir)))
        ;; Nothing cached yet: one bare default per agent.
        (should (equal (asess-agent-model (asess-start '(4))) '("pi" "opus")))
        (should (equal picked '("claude · default" "pi · default"))))
      (let ((file (expand-file-name ".agents.eld" ordo-session-directory)))
        (should (file-exists-p file))
        (let ((data (with-temp-buffer (insert-file-contents file)
                                      (read (current-buffer)))))
          (should (equal (assoc "pi" (plist-get data :models))
                         '("pi" "opus" "sonnet")))))
      (should (equal (asess-agent-model (asess-start)) '("pi" "opus"))))))

(ert-deftest asess-picking-a-pair-starts-that-agent-and-model ()
  (asess-with-agents '(("claude" . t) ("pi" . t))
    (asess-start)                       ; caches claude's models, not pi's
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
                              "pi · default"))))
    (should (equal (asess-agent-model (asess-start)) '("claude" "sonnet")))))

(ert-deftest asess-the-picker-hides-a-missing-agent ()
  (asess-with-agents '(("claude" . t) ("pi" . "asess-no-such-program"))
    (let (picked)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (setq picked (all-completions "" collection))
                   (user-error "stop"))))
        (should-error (asess-start '(4)) :type 'user-error))
      (should (equal picked '("claude · default"))))))

(ert-deftest asess-a-model-change-updates-last-used ()
  (asess-with-agents '(("claude" . t))
    (let ((session (asess-start)))
      (ordo-session-set-model session "sonnet")
      (ordo-test-wait-until (lambda () (equal (ordo-session-model session) "sonnet")))
      (should (equal (asess-agent-model (asess-start)) '("claude" "sonnet"))))))

(ert-deftest asess-naming-a-missing-agent-is-refused ()
  (asess-with-agents '(("pi" . "asess-no-such-program"))
    (should (string-match-p "Cannot start pi: .asess-no-such-program. is not on PATH"
                            (error-message-string
                             (should-error (ordo-session-new nil "pi")
                                           :type 'user-error))))
    (should-not (ordo-session-all))))

;; The cache is a convenience: a bad file or a failed write never stops a
;; session from starting.

(ert-deftest asess-a-malformed-cache-reads-as-empty ()
  (dolist (text '("42" "\"str\"" "[1 2]" "(a b c)" "(:last)"
                  "(:last (\"claude\" . 5))" "(:last 5)" "(:models 7)"))
    (asess-with-agents '(("claude" . t) ("pi" . t))
      (make-directory ordo-session-directory t)
      (with-temp-file (ordo-session--agents-file) (insert text))
      (should-not (ordo-session--agents))
      (should (equal (asess-agent-model (asess-start)) '("claude" "opus")))
      (with-temp-file (ordo-session--agents-file) (insert text))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) "pi · default"))
                ((symbol-function 'read-directory-name)
                 (lambda (_prompt dir &rest _) dir)))
        (should (equal (asess-agent-model (asess-start '(4))) '("pi" "opus")))))))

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
      (prin1 '(:models (("claude" "opus")) :last ("pi" . "x")) (current-buffer)))
    (ordo-session--agents-put :models '(("claude" "opus" "sonnet")))
    (should (equal (ordo-session--agents)
                   '(:models (("claude" "opus" "sonnet")) :last ("pi" . "x"))))))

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
BODY binds one."
  (declare (indent 1))
  `(let ((ordo-session--registry (make-hash-table :test #'equal))
         (ordo-session-events-functions nil)
         (ordo-session-directory asp--no-store)
         (backend (make-ordo-test-backend)))
     (let ,(mapcar (lambda (spec)
                     `(,(nth 0 spec)
                       (let ((s (ordo-session-create backend ,(nth 1 spec)
                                                    ,(symbol-name (nth 0 spec)))))
                         (setf (ordo-session-status s) ',(nth 2 spec)
                               (ordo-session-created s) ,(nth 3 spec))
                         s)))
                   specs)
       ,@body)))

(defun asp-ids ()
  "Return the pane's row ids with sessions shown by title."
  (mapcar (lambda (row) (if (ordo-session-p (car row))
                            (ordo-session-title (car row))
                          (car row)))
          (ordo-sessions--rows)))

(ert-deftest asp-capital-i-starts-a-self-session ()
  (should (eq 'ordo-self-new (lookup-key ordo-sessions-mode-map "I"))))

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
        (ordo-session-backends '(("pi" "p")))
        (gone (expand-file-name "asn-no-such-dir/" temporary-file-directory)))
    (should (string-match-p "asn-no-such-dir"
                            (error-message-string
                             (should-error (ordo-session-new nil "pi" gone)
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
  (let ((ordo-session--registry (make-hash-table :test #'equal))
        (ordo-session-events-functions nil)
        (dir (file-name-as-directory (make-temp-file "asp-proj" t)))
        session chat)
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (setq session (asp-fake-session dir))
          (ordo-session-add-entry session (list :type 'notice :text "hello"))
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
      (delete-directory dir t))))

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
           (while (and (not (eq (tabulated-list-get-id) ,session)) (not (eobp)))
             (forward-line 1))
           (should (eq (tabulated-list-get-id) ,session))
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

(ert-deftest asp-no-crew-sessions-no-crews-heading ()
  (asp-with-sessions ((a "/p/" idle 5.0))
    (should-not (asp--crews-heading))))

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
            ;; The trash the pane's delete makes, an images directory,
            ;; and any other directory: none of them holds a session.
            (make-directory (expand-file-name ".trash/2026-12-06"
                                              ordo-session-directory) t)
            (asp--write-transcript ".trash/2026-12-06/s2.md" "trashed" "/w/" "claude")
            (make-directory (expand-file-name "images" ordo-session-directory) t)
            (asp--write-transcript "images/s3.md" "an image" "/w/" "claude")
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
