;;; test-ordo-session.el --- the backend-independent session model -*- lexical-binding: t; -*-
(require 'ert)
(defvar ases-root (expand-file-name ".." (file-name-directory
                                          (or load-file-name buffer-file-name))))
(add-to-list 'load-path ases-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'ordo-session)
(require 'ordo-test-helpers)

(defvar ases--events nil "Events seen by the running test, newest first.")

(defmacro ases--with-session (vars &rest body)
  "Run BODY with (SESSION BACKEND) bound by VARS and the event log reset."
  (declare (indent 1))
  `(let* ((ases--events nil)
          (ordo-session-events-functions
           (list (lambda (s event entry) (push (list s event entry) ases--events))))
          (,(car vars) (make-ordo-test-backend))
          (,(cadr vars) (ordo-session-create ,(car vars) "/proj" "t")))
     ,@body))

(defun ases--names ()
  "Return the event symbols seen so far, oldest first."
  (mapcar #'cadr (reverse ases--events)))

(defun ases--prompts (b)
  "Return the texts prompted to backend B, oldest first."
  (mapcar #'cadr (ordo-test-backend-methods b 'prompt)))

(ert-deftest ases-a-backend-without-modes-reports-none ()
  (ases--with-session (b s)
    (should-not (ordo-backend-mode b s))))

(ert-deftest ases-create-runs-the-created-event ()
  (ases--with-session (b s)
    (should (equal (ases--names) '(created)))
    (should (eq (ordo-session-status s) 'starting))
    (should (eq (ordo-session-get (ordo-session-id s)) s))
    (should (memq s (ordo-session-all)))
    (should (equal (ordo-session-project s) "/proj"))))

(ert-deftest ases-send-while-idle-prompts-the-backend ()
  (ases--with-session (b s)
    (ordo-session-set-status s 'idle)
    (ordo-session-send s "hi")
    (should (eq (ordo-session-status s) 'working))
    (should (equal (ases--prompts b) '("hi")))
    (should (equal (plist-get (ordo-session-last-entry s 'user) :text) "hi"))))

(ert-deftest ases-send-while-working-queues ()
  (ases--with-session (b s)
    (ordo-session-set-status s 'working)
    (ordo-session-send s "later")
    (should (equal (ordo-session-queue s) '("later")))
    (should-not (ases--prompts b))
    (ordo-session-turn-ended s "end_turn")
    (should (equal (ases--prompts b) '("later")))
    (should-not (ordo-session-queue s))
    (should (eq (ordo-session-status s) 'working))))

(ert-deftest ases-a-turn-that-does-not-finish-keeps-the-queue ()
  ;; As agent-shell: only a finished turn sends what was queued behind
  ;; it; otherwise the queue waits to be resumed or removed.
  (ases--with-session (b s)
    (ordo-session-set-status s 'working)
    (ordo-session-send s "later")
    (ordo-session-send s "and this")
    (ordo-session-turn-ended s "max_tokens")
    (should (equal (ordo-session-queue s) '("later" "and this")))
    (should-not (ases--prompts b))
    (ordo-session-send-queue s 1)
    (should (equal (ases--prompts b) '("later")))
    (should (plist-get (ordo-session-last-entry s 'user) :queued))
    (should (equal (ordo-session-queue s) '("and this")))))

(ert-deftest ases-status-changed-fires-only-on-change ()
  (ases--with-session (b s)
    (ordo-session-set-status s 'idle)
    (ordo-session-set-status s 'idle)
    (should (equal (ases--names) '(created status-changed)))))

(ert-deftest ases-a-turn-keeps-its-stop-reason ()
  ;; The chat draws agent-shell's line for it; no notice is added.
  (ases--with-session (b s)
    (ordo-session-set-status s 'working)
    (ordo-session-turn-ended s "refusal")
    (should (eq (ordo-session-status s) 'idle))
    (should (equal (ordo-session-stop-reason s) "refusal"))
    (should-not (ordo-session-last-entry s 'notice))
    ;; A new turn has none until it ends.
    (ordo-session-send s "again")
    (should-not (ordo-session-stop-reason s))
    (ordo-session-turn-ended s "end_turn")
    (should (equal (ordo-session-stop-reason s) "end_turn"))))

(ert-deftest ases-entry-events-and-ids ()
  (ases--with-session (b s)
    (let* ((e1 (ordo-session-add-entry s '(:type agent :text "a")))
           (e2 (ordo-session-add-entry s '(:type agent :text "b"))))
      (should-not (equal (plist-get e1 :id) (plist-get e2 :id)))
      (ordo-session-update-entry s (plist-get e1 :id) '(:text "ab"))
      (should (equal (plist-get (car (ordo-session-entries s)) :text) "ab"))
      (should (equal (plist-get (ordo-session-last-entry s 'agent) :text) "b"))
      (should (equal (ases--names) '(created entry-added entry-added entry-updated)))
      (should (eq (nth 2 (car ases--events)) (car (ordo-session-entries s)))))))

(ert-deftest ases-steer-falls-back-to-cancel-and-front-of-queue ()
  (ases--with-session (b s)
    (ordo-session-set-status s 'working)
    (ordo-session-send s "earlier")
    (ordo-session-steer s "now")
    (should (ordo-test-backend-methods b 'cancel))
    (should (equal (ordo-session-queue s) '("now" "earlier")))
    (ordo-session-turn-ended s "cancelled")
    ;; The queue goes out as one prompt, the steer text first.
    (should (equal (ases--prompts b) '("now\n\nearlier")))
    (should-not (ordo-session-queue s))))

(ert-deftest ases-a-persons-cancel-clears-the-queue ()
  (ases--with-session (b s)
    (ordo-session-turn-ended s nil)
    (ordo-session-send s "A")
    (ordo-session-send s "B")
    (should (equal (ordo-session-queue s) '("B")))
    (ordo-session-cancel s)
    (should-not (ordo-session-queue s))
    (ordo-session-turn-ended s "cancelled")
    (should-not (member "B" (ases--prompts b)))))

(ert-deftest ases-steer-uses-the-backend-when-it-can ()
  (ases--with-session (b s)
    (setf (ordo-test-backend-can-steer b) t)
    (ordo-session-set-status s 'working)
    (ordo-session-steer s "left")
    (should-not (ordo-test-backend-methods b 'cancel))
    (should-not (ordo-session-queue s))
    (should (equal (plist-get (ordo-session-last-entry s 'user) :text) "left"))))

(ert-deftest ases-a-second-permission-waits ()
  (ases--with-session (b s)
    (ordo-session-set-status s 'working)
    (ordo-session-request-permission s '(:request r1 :title "one" :options (a)))
    (ordo-session-request-permission s '(:request r2 :title "two" :options (a)))
    (should (eq (ordo-session-status s) 'needs-you))
    (should (= 1 (length (cl-remove-if-not
                          (lambda (e) (eq (plist-get e :type) 'permission))
                          (ordo-session-entries s)))))
    (ordo-session-answer s 'allow)
    (should (equal (car (ordo-test-backend-methods b 'answer))
                   (list s 'r1 'allow)))
    (let ((perms (cl-remove-if-not
                  (lambda (e) (eq (plist-get e :type) 'permission))
                  (ordo-session-entries s))))
      (should (= 2 (length perms)))
      (should (eq (plist-get (car perms) :answer) 'allow))
      (should-not (plist-get (cadr perms) :answer)))
    (should (eq (ordo-session-status s) 'needs-you))
    (ordo-session-answer s 'deny)
    (should (eq (ordo-session-status s) 'working))
    (should-not (ordo-session-permissions s))))

(ert-deftest ases-cancel-clears-pending-permissions ()
  (ases--with-session (b s)
    (ordo-session-set-status s 'working)
    (ordo-session-request-permission s '(:request r1 :title "one" :options (a)))
    (ordo-session-request-permission s '(:request r2 :title "two" :options (a)))
    (ordo-session-cancel s)
    (should-not (ordo-session-permissions s))
    (should-not (ordo-test-backend-methods b 'answer))
    (should (= 1 (length (ordo-test-backend-methods b 'cancel))))
    (should (eq (plist-get (ordo-session-last-entry s 'permission) :answer) 'deny))))

(ert-deftest ases-end-runs-ended-and-stops-the-backend ()
  (ases--with-session (b s)
    (ordo-session-end s)
    (should (eq (ordo-session-status s) 'done))
    (should (eq (car (last (ases--names))) 'ended))
    (should (ordo-test-backend-methods b 'stop))))

(ert-deftest ases-send-to-a-session-without-an-agent-is-refused ()
  "An ended or failed session is resumed first; nothing reaches its backend."
  (dolist (status '(done failed))
    (ases--with-session (b s)
      (ordo-session-set-status s status)
      (should-error (ordo-session-send s "hi") :type 'user-error)
      (should-not (ases--prompts b))
      (should-not (ordo-session-entries s))
      (should (eq (ordo-session-status s) status)))))

(ert-deftest ases-resume-default-is-a-user-error ()
  (ases--with-session (b s)
    (should-error (ordo-backend-resume b s) :type 'user-error)))

(ert-deftest ases-answer-with-no-pending-request-does-nothing ()
  (ases--with-session (b s)
    (ordo-session-set-status s 'working)
    (let ((before (length ases--events)))
      (ordo-session-answer s 'allow)
      (should-not (ordo-test-backend-methods b 'answer))
      (should (eq (ordo-session-status s) 'working))
      (should (= before (length ases--events))))))

(ert-deftest ases-turn-ended-after-the-session-is-over-does-nothing ()
  (dolist (over '(done failed))
    (ases--with-session (b s)
      (ordo-session-set-status s over)
      (setf (ordo-session-queue s) '("later"))
      (ordo-session-turn-ended s "end_turn")
      (should (eq (ordo-session-status s) over))
      (should (equal (ordo-session-queue s) '("later")))
      (should-not (ordo-test-backend-methods b 'prompt)))))

(ert-deftest ases-turn-ended-drops-a-pending-permission ()
  (ases--with-session (b s)
    (ordo-session-set-status s 'working)
    (ordo-session-request-permission s '(:request r1 :title "one" :options (a)))
    (ordo-session-turn-ended s "cancelled")
    (should (eq (ordo-session-status s) 'idle))
    (should-not (ordo-session-permissions s))
    (should (eq (plist-get (ordo-session-last-entry s 'permission) :answer) 'cancelled))
    (should-not (ordo-test-backend-methods b 'answer))))

(ert-deftest asess-queue-merges ()
  (ases--with-session (b s)
    (ordo-session-set-status s 'working)
    (dolist (text '("a" "b" "c")) (ordo-session-send s text))
    (should (equal (ordo-session-queue s) '("a" "b" "c")))
    (ordo-session-turn-ended s "end_turn")
    (should (equal (ases--prompts b) '("a\n\nb\n\nc")))
    (should (equal (plist-get (ordo-session-last-entry s 'user) :text) "a\n\nb\n\nc"))
    (should-not (ordo-session-queue s))))

(ert-deftest asess-usage-summary ()
  (ases--with-session (b s)
    (should (equal (ordo-session-usage-summary s) '(:used 0 :size 0 :cost nil :currency nil)))
    (setf (ordo-session-usage s)
          '(:sessionUpdate "usage_update" :used 68000 :size 1000000
            :cost (:amount 0.42 :currency "USD")))
    (should (equal (ordo-session-usage-summary s)
                   '(:used 68000 :size 1000000 :cost 0.42 :currency "USD")))
    (setf (ordo-session-usage s)
          '(:sessionUpdate "usage_update" :used 5 :size 10
            :cost (:amount 0.4237 :currency "CHF")))
    (should (equal (ordo-session-usage-summary s)
                   '(:used 5 :size 10 :cost 0.4237 :currency "CHF")))))

(ert-deftest asess-set-mode-unsupported-is-a-user-error ()
  (ases--with-session (b s)
    (should-error (ordo-session-set-mode s "auto") :type 'user-error)
    (should-error (ordo-session-set-thought-level s "high") :type 'user-error)))

(defmacro ases--with-transcript (entries &rest body)
  "Run BODY with S bound to a session whose transcript holds ENTRIES.
The transcript is written to a scratch `ordo-session-directory', and
nothing is read back into the session's own entries."
  (declare (indent 1))
  `(let ((ordo-session-directory (make-temp-file "ases-transcript" t)))
     (unwind-protect
         (ases--with-session (b s)
           (dolist (entry ,entries) (ordo-session-add-entry s entry))
           (ordo-session--write-transcript s)
           ,@body)
       (delete-directory ordo-session-directory t))))

(defun ases--tail-texts (s)
  "Return the texts of S's transcript tail, oldest first."
  (mapcar (lambda (e) (plist-get e :text)) (ordo-session-transcript-tail s)))

(ert-deftest ases-the-transcript-tail-reads-back-what-was-written ()
  (ases--with-transcript
      '((:type agent :text "first\n\nwith a blank line")
        (:type agent :text "second")
        (:type tool :title "Bash")
        (:type thought :text "scratch")
        (:type notice :text "noted")
        (:type user :text "third\n"))
    (should (equal (ases--tail-texts s)
                   '("first\n\nwith a blank line" "second" "third\n")))
    ;; Drawn as history, and never keyed as an entry of its own.
    (let ((tail (ordo-session-transcript-tail s)))
      (should (cl-every (lambda (e) (plist-get e :replayed)) tail))
      (should (cl-every (lambda (e) (cl-plusp (- (plist-get e :id)))) tail)))
    (should (= 2 (length (ordo-session-transcript-tail s 2))))
    (should-not (ordo-session-transcript-tail s 0))))

(ert-deftest ases-the-transcript-tail-keeps-a-message-that-quotes-a-heading ()
  ;; A body line that only begins like a heading is part of the message:
  ;; the boundary is the writer's whole opening, not a prefix of it.
  (ases--with-transcript
      '((:type user :text "read the brief")
        (:type agent :text "It says:\n\n## Your Job\n\nYou verify. Nothing else.")
        (:type user :text "and the rest?")
        (:type agent :text "done"))
    (should (equal (ases--tail-texts s)
                   '("read the brief"
                     "It says:\n\n## Your Job\n\nYou verify. Nothing else."
                     "and the rest?"
                     "done")))))

(ert-deftest ases-the-transcript-tail-cuts-at-a-quoted-tool-line ()
  "The reader's ceiling: a body line that begins \"- Tool: \" reads as a
tool call, because a transcript does not escape one.  A message that
holds such a line comes back cut at it, and the rest is dropped."
  (ases--with-transcript
      '((:type user :text "what did it run?")
        (:type agent :text "It ran:\n\n- Tool: read files\n\nand then stopped.")
        (:type user :text "thanks")
        (:type agent :text "any time"))
    (should (equal (ases--tail-texts s)
                   '("what did it run?" "It ran:" "thanks" "any time")))))

;;;; The status table

(ert-deftest ases-a-move-the-table-does-not-list-is-refused ()
  (ases--with-session (b s)
    (ordo-session-set-status s 'done)
    (let ((before (length ases--events)))
      (should-not (ordo-session-set-status s 'working))
      (should-not (ordo-session-set-status s 'idle))
      (should-not (ordo-session-set-status s 'needs-you))
      (should (eq (ordo-session-status s) 'done))
      (should (= before (length ases--events))))
    ;; A resume is the one way back.
    (should (ordo-session-set-status s 'starting))))

(ert-deftest ases-an-answer-outside-a-turn-does-not-start-one ()
  ;; No turn would end to free a session left `working' here.
  (ases--with-session (b s)
    (ordo-session-set-status s 'idle)
    (ordo-session-request-permission s '(:request r :title "one" :options (a)))
    (should (eq (ordo-session-status s) 'needs-you))
    (ordo-session-answer s 'allow)
    (should (eq (ordo-session-status s) 'idle))))

(ert-deftest ases-an-answer-outside-a-turn-sends-what-was-queued ()
  ;; No turn end will come to send it.
  (ases--with-session (b s)
    (ordo-session-set-status s 'idle)
    (ordo-session-request-permission s '(:request r :title "one" :options (a)))
    (ordo-session-send s "queued while asked")
    (should-not (ases--prompts b))
    (ordo-session-answer s 'allow)
    (should (equal (ases--prompts b) '("queued while asked")))
    (should-not (ordo-session-queue s))
    (should (eq (ordo-session-status s) 'working))))

(ert-deftest ases-a-steer-outside-a-turn-is-sent-once-and-not-cancelled ()
  ;; The session asked from `idle', so there is no turn to cancel: the
  ;; steer text goes out once, after the cancel, not before it.
  (ases--with-session (b s)
    (ordo-session-set-status s 'idle)
    (ordo-session-request-permission s '(:request r :title "one" :options (a)))
    (ordo-session-steer s "instead")
    (should (equal (ases--prompts b) '("instead")))
    (should-not (ordo-session-queue s))
    (should (eq (ordo-session-status s) 'working))
    (let ((calls (reverse (ordo-test-backend-calls b))))
      (should (< (cl-position 'cancel calls :key #'car)
                 (cl-position 'prompt calls :key #'car))))))

(ert-deftest ases-a-conflict-answered-after-its-turn-leaves-the-session-idle ()
  ;; The agent wrote the file itself, so the conflict outlives the turn.
  ;; Answering it then must not leave the session `working' with no turn
  ;; to end: every later prompt would queue for ever.
  (ases--with-session (b s)
    (ordo-session-set-status s 'working)
    (let (conflict)
      (setq conflict
            (ordo-session-add-entry
             s (list :type 'conflict :path "/x" :after-the-fact t :answer nil
                     :resolve (lambda (choice)
                                (ordo-session-update-entry
                                 s (plist-get conflict :id) (list :answer choice))))))
      (ordo-session-set-status s 'needs-you)
      (ordo-session-turn-ended s "end_turn")
      (ordo-session-resolve-conflict s (plist-get conflict :id) 'keep)
      (should (eq (ordo-session-status s) 'idle))
      (ordo-session-send s "next")
      (should (equal (ases--prompts b) '("next"))))))

;;; test-ordo-session.el ends here
