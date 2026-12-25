;;; ordo-test-helpers.el --- shared test isolation helpers -*- lexical-binding: t; -*-
(require 'ert)
(require 'ordo)
(require 'ordo-session)

(defmacro ordo-test-with-temp-db (&rest body)
  "Run BODY against a throwaway ordo database.
Binds `ordo-db-directory' to a fresh temp directory and `ordo--db' to
nil, so BODY can never read or write the user's real ordo.sqlite, then
cleans up unconditionally, regardless of how BODY exits."
  `(let* ((ordo-db-directory (make-temp-file "ordo-test" t))
          (ordo--db nil)
          ;; A fresh database must not see a previous test's cached stats or
          ;; freshness report: both caches are keyed by the write generation,
          ;; and opening a new temp DB does not move it.  Without these the
          ;; tool tests read whichever report the last suite left behind.
          (ordo-index--stats-cache nil))
     (unwind-protect (progn ,@body)
       (ordo-close-db)
       (delete-directory ordo-db-directory t))))

(defmacro ordo-test-with-temp-store (&rest body)
  "Run BODY against a throwaway database and transcript directory.
For a test that ends a session holding entries: the end saves it."
  (declare (indent 0))
  `(ordo-test-with-temp-db
    (let ((ordo-session-directory (file-name-as-directory (make-temp-file "ordo-test-sessions" t))))
      (unwind-protect (progn ,@body)
        (delete-directory ordo-session-directory t)))))

(defconst ordo-test--dir (file-name-directory (or load-file-name buffer-file-name))
  "Directory holding the test helpers and the fake agent.")

(defun ordo-test-fake-agent (scenario-file log-file)
  "Return the command list that runs the fake ACP agent on SCENARIO-FILE.
The agent appends each message it receives to LOG-FILE; see
test/fake-acp-agent.el for the scenario format."
  (list (expand-file-name invocation-name invocation-directory)
        "-Q" "-batch"
        "-l" (expand-file-name "fake-acp-agent.el"
                               ordo-test--dir)
        scenario-file log-file))

(defun ordo-test-fake-log (log-file)
  "Return the message plists the fake agent logged to LOG-FILE, in order."
  (when (file-exists-p log-file)
    (with-temp-buffer
      (insert-file-contents log-file)
      (goto-char (point-min))
      (let (msgs)
        (condition-case nil
            (while t (push (read (current-buffer)) msgs))
          (end-of-file nil))
        (nreverse msgs)))))

(defun ordo-test-wait-until (pred &optional seconds)
  "Run process output until PRED returns non-nil, and return its value.
Give up after SECONDS (default 5) by failing the running test, so a
test waiting on an agent that never answers reports what it waited for
instead of hanging."
  (let ((deadline (+ (float-time) (or seconds 5)))
        value)
    (while (and (not (setq value (funcall pred)))
                (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (or value (ert-fail (format "timed out after %ss waiting for %S"
                                (or seconds 5) pred)))))

;;; A stub session backend.  Every `ordo-backend-*' method records
;; (METHOD . ARGS) on `calls', newest first, so a test can assert what the
;; session model asked of its backend without any agent behind it.
;; `can-steer' makes `ordo-backend-steer' succeed instead of returning nil.
;; AUTH-METHODS, when non-nil, is what `ordo-backend-auth-methods' returns,
;; and LOGIN-COMMAND what `ordo-backend-login-command' returns.
(cl-defstruct ordo-test-backend calls can-steer auth-methods login-command)

(defun ordo-test-backend--note (backend method &rest args)
  "Record METHOD and ARGS on BACKEND's call log."
  (push (cons method args) (ordo-test-backend-calls backend)))

(defun ordo-test-backend-methods (backend method)
  "Return BACKEND's logged calls to METHOD, oldest first, as argument lists."
  (cl-loop for call in (reverse (ordo-test-backend-calls backend))
           when (eq (car call) method) collect (cdr call)))

(cl-defmethod ordo-backend-name ((_b ordo-test-backend)) "test")
(cl-defmethod ordo-backend-start ((b ordo-test-backend) s)
  (ordo-test-backend--note b 'start s))
(cl-defmethod ordo-backend-prompt ((b ordo-test-backend) s text)
  (ordo-test-backend--note b 'prompt s text))
(cl-defmethod ordo-backend-cancel ((b ordo-test-backend) s)
  (ordo-test-backend--note b 'cancel s))
(cl-defmethod ordo-backend-answer ((b ordo-test-backend) s request choice)
  (ordo-test-backend--note b 'answer s request choice))
(cl-defmethod ordo-backend-answer-elicitation ((b ordo-test-backend) s request action content)
  (ordo-test-backend--note b 'answer-elicitation s request action content))
(cl-defmethod ordo-backend-stop ((b ordo-test-backend) s)
  (ordo-test-backend--note b 'stop s))
(cl-defmethod ordo-backend-steer ((b ordo-test-backend) s text)
  (ordo-test-backend--note b 'steer s text)
  (ordo-test-backend-can-steer b))
(cl-defmethod ordo-backend-auth-methods ((b ordo-test-backend) s)
  (ignore s)
  (ordo-test-backend-auth-methods b))
(cl-defmethod ordo-backend-login-command ((b ordo-test-backend) s &optional method-id)
  (ignore s)
  (ordo-test-backend--note b 'login-command method-id)
  (ordo-test-backend-login-command b))

(provide 'ordo-test-helpers)
;;; ordo-test-helpers.el ends here
