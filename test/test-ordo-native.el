;;; test-ordo-native.el --- native loop: the session backend -*- lexical-binding: t; -*-
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(add-to-list 'load-path (expand-file-name ".." (file-name-directory
                                                (or load-file-name buffer-file-name))))
(require 'ert)
(require 'ordo-native)
(require 'fake-openai-server)
(require 'cl-lib)

(defmacro anl-with (spec &rest body)
  "Run BODY with a started native session, as SPEC (S SERVER SCENARIO) says.
S is a session on provider \"fake\" with model \"m1\", already started."
  (declare (indent 1))
  (let ((s (nth 0 spec)) (server (nth 1 spec)) (scenario (nth 2 spec)))
    `(fake-openai-with (,server ,scenario)
       ;; No retry unless a test asks for one: a scripted failure is
       ;; meant to fail the request it answers.
       (let ((ordo-session-mcp-servers nil)
             (ordo-native-retry-waits nil)
             (,s (ordo-session-create (make-ordo-native-backend :name "fake")
                                     fake-openai-project "t")))
         (setf (ordo-session-model ,s) "m1")
         (ordo-backend-start (ordo-session-backend ,s) ,s)
         ,@body))))

(defun anl-idle (s)
  "Wait until S is idle again."
  (ordo-test-wait-until (lambda () (eq (ordo-session-status s) 'idle))))

(defun anl-turn (s text)
  "Send TEXT to S and wait for the turn to end."
  (ordo-session-send s text)
  (should (eq (ordo-session-status s) 'working))
  (anl-idle s))

(defun anl-entries (s)
  "Return S's entries as (TYPE TEXT) lists."
  (mapcar (lambda (e) (list (plist-get e :type) (plist-get e :text)))
          (ordo-session-entries s)))

(defun anl-option (s id)
  "Return S's config option ID."
  (cl-find id (ordo-session-config-options s)
           :key (lambda (o) (plist-get o :id)) :test #'equal))

(ert-deftest anl-start-is-idle-with-modes-model-and-thinking ()
  (anl-with (s server nil)
    (should (eq (ordo-session-status s) 'idle))
    (should (equal (ordo-backend-mode (ordo-session-backend s) s) "ask"))
    (should (equal (mapcar (lambda (m) (plist-get m :id))
                           (plist-get (ordo-session-modes s) :availableModes))
                   '("ask" "edit" "auto")))
    (should (equal (plist-get (anl-option s "thinking") :category) "thought_level"))
    (should (equal (plist-get (anl-option s "thinking") :currentValue) "medium"))
    (should (equal (plist-get (anl-option s "model") :currentValue) "m1"))
    (ordo-session-set-thought-level s "high")
    (should (equal (plist-get (anl-option s "thinking") :currentValue) "high"))
    (should (equal (ordo-session-backend-id s) (ordo-session-id s)))
    (accept-process-output nil 0.1)
    (should-not (fake-openai-requests server))))

(ert-deftest anl-a-default-mode-applies ()
  (let ((ordo-session-default-modes '(("fake" . "edit"))))
    (anl-with (s _server nil)
      (should (equal (ordo-backend-mode (ordo-session-backend s) s) "edit")))))

(ert-deftest anl-an-invalid-default-mode-starts-in-ask ()
  (let ((ordo-session-default-modes '(("fake" . "yolo"))))
    (anl-with (s _server nil)
      (should (eq (ordo-session-status s) 'idle))
      (should (equal (ordo-backend-mode (ordo-session-backend s) s) "ask")))))

(ert-deftest anl-a-reply-streams-into-agent-and-thought-entries ()
  (anl-with (s _server '(:replies (((:reasoning "think") (:text "Hi") (:text " there")
                                     (:finish "stop")))))
    (anl-turn s "hello")
    (should (equal (anl-entries s)
                   '((user "hello") (thought "think") (agent "Hi there"))))
    (should (equal (ordo-session-stop-reason s) "end_turn"))
    (should (equal (car (last (ordo-native--state s :messages)))
                   '(:role "assistant" :content "Hi there")))
    (should-not (ordo-native--state s :turn))))

(ert-deftest anl-the-request-holds-system-user-and-thinking ()
  (anl-with (s server nil)
    (anl-turn s "hello")
    (let* ((body (car (fake-openai-requests server)))
           (messages (plist-get body :messages)))
      (should (equal (plist-get (car messages) :role) "system"))
      (should (equal (car (last messages)) '(:role "user" :content "hello")))
      (should (equal (plist-get body :model) "m1"))
      (should (eq (plist-get body :stream) t))
      (should (equal (plist-get body :chat_template_kwargs) '(:enable_thinking t)))
      (should (equal (plist-get body :reasoning) '(:effort "medium")))
      (should (equal (mapcar (lambda (d) (plist-get (plist-get d :function) :name))
                             (plist-get body :tools))
                     '("read" "write" "edit" "shell" "grep" "find"
                       "web_fetch" "web_search" "history" "delegate"))))))

(ert-deftest anl-thinking-off-maps-to-both-dialects ()
  (anl-with (s server nil)
    (let ((events nil) (then 0))
      (push (lambda (_s event _e) (push event events)) ordo-session-events-functions)
      (ordo-session-set-thought-level s "off")
      (should (memq 'info-changed events))
      (ordo-session-set-config-option s "thinking" "off" (lambda () (cl-incf then)))
      (should (= then 1))
      (anl-turn s "hello")
      (let ((body (car (fake-openai-requests server))))
        (should (eq (plist-get (plist-get body :chat_template_kwargs) :enable_thinking)
                    :false))
        (should (eq (plist-get (plist-get body :reasoning) :enabled) :false))
        (should-not (plist-member (plist-get body :reasoning) :effort))))))

(ert-deftest anl-set-mode-applies-at-once-and-says-mode ()
  (anl-with (s _server nil)
    (let ((whats nil) (then 0))
      (push (lambda (_s event e) (when (eq event 'info-changed) (push e whats)))
            ordo-session-events-functions)
      (ordo-session-set-mode s "auto" (lambda () (cl-incf then)))
      (should (equal (plist-get (ordo-session-modes s) :currentModeId) "auto"))
      (should (equal whats '(mode)))
      (should (= then 1)))))

(ert-deftest anl-set-model-changes-the-next-request ()
  (anl-with (s server nil)
    (let ((then 0))
      (ordo-session-set-config-option s "model" "m2" (lambda () (cl-incf then)))
      (should (= then 1))
      (should (equal (ordo-session-model s) "m2"))
      (should (equal (plist-get (anl-option s "model") :currentValue) "m2"))
      (anl-turn s "hello")
      (should (equal (plist-get (car (fake-openai-requests server)) :model) "m2")))))

(ert-deftest anl-a-value-outside-the-options-is-refused ()
  (anl-with (s server nil)
    (should-error (ordo-session-set-config-option s "thinking" "extreme")
                  :type 'user-error)
    (should (equal (plist-get (anl-option s "thinking") :currentValue) "medium"))
    ;; With a known model list, a model outside it is refused too.
    (let* ((ordo-session-providers
            (list (list "fake" :url (fake-openai-url server) :models '("m1" "m2"))))
           (s2 (ordo-session-create (make-ordo-native-backend :name "fake")
                                    fake-openai-project "t2")))
      (ordo-backend-start (ordo-session-backend s2) s2)
      (should-error (ordo-session-set-config-option s2 "model" "m9") :type 'user-error)
      (should (equal (ordo-session-model s2) "m1"))
      (ordo-session-set-config-option s2 "model" "m2")
      (should (equal (ordo-session-model s2) "m2")))))

(ert-deftest anl-usage-fills-used-size-and-cost ()
  (anl-with (s _server '(:replies (((:text "a")
                                     (:usage (:prompt_tokens 100 :completion_tokens 20
                                              :cost 0.001))
                                     (:finish "stop"))
                                    ((:text "b")
                                     (:usage (:prompt_tokens 200 :completion_tokens 30
                                              :cost 0.002))
                                     (:finish "stop")))))
    (anl-turn s "one")
    (anl-turn s "two")
    (let ((summary (ordo-session-usage-summary s)))
      (should (= (plist-get summary :used) 230))
      (should (= (plist-get summary :size) 8192))
      (should (< (abs (- (plist-get summary :cost) 0.003)) 1e-9))
      (should (equal (plist-get summary :currency) "USD")))))

(ert-deftest anl-a-refused-connection-ends-the-turn-idle ()
  ;; The fake starts first, so the port closed here cannot be the one it
  ;; then takes.
  (anl-with (s server nil)
    (let* ((closed (make-network-process :name "anl-closed" :server t :service t
                                         :host "127.0.0.1" :family 'ipv4))
           (port (process-contact closed :service)))
      (delete-process closed)
      (should-not (= port (process-contact server :service)))
      (setq ordo-session-providers
            (list (list "fake" :url (format "http://127.0.0.1:%d/v1" port))))
      (anl-turn s "hello")
      (let ((notice (ordo-session-last-entry s 'notice)))
        (should (plist-get notice :error))
        (should (string-prefix-p "The model request failed: " (plist-get notice :text))))
      (should (equal (ordo-session-stop-reason s) "error"))
      (should (eq (ordo-session-status s) 'idle))
      (setq ordo-session-providers (list (list "fake" :url (fake-openai-url server))))
      (anl-turn s "again")
      (should (= 1 (length (fake-openai-requests server))))
      (should (equal (ordo-session-stop-reason s) "end_turn")))))

(ert-deftest anl-a-dropped-stream-keeps-the-partial-reply ()
  (anl-with (s server '(:replies (((:text "par") (:drop)))))
    (anl-turn s "hello")
    (should (equal (plist-get (ordo-session-last-entry s 'agent) :text) "par"))
    (should (equal (ordo-session-stop-reason s) "error"))
    (anl-turn s "again")
    (let ((messages (plist-get (cadr (fake-openai-requests server)) :messages)))
      (should (member '(:role "assistant" :content "par") messages)))
    (should (eq (ordo-session-status s) 'idle))))

(ert-deftest anl-cancel-mid-stream-keeps-partial-text ()
  (anl-with (s _server '(:replies (((:text "par") (:pause 2) (:text "t")
                                     (:finish "stop")))))
    (ordo-session-send s "hello")
    (ordo-test-wait-until (lambda () (ordo-session-last-entry s 'agent)))
    (let ((proc (ordo-native--state s :request)))
      (ordo-session-cancel s)
      (should (eq (ordo-session-status s) 'idle))
      (should (equal (ordo-session-stop-reason s) "cancelled"))
      (should (equal (car (last (ordo-native--state s :messages)))
                     '(:role "assistant" :content "par")))
      (should-not (process-live-p proc))
      (accept-process-output nil 0.3)
      (should (equal (plist-get (ordo-session-last-entry s 'agent) :text) "par")))))

(ert-deftest anl-a-transient-failure-is-retried ()
  ;; R4.1 to R4.3: two 503s, then a reply; the turn completes after two
  ;; notices, and the third request is the one answered.
  (anl-with (s server '(:replies (((:http 503 "{\"error\":{\"message\":\"busy\"}}"))
                                   ((:http 503 "{\"error\":{\"message\":\"busy\"}}"))
                                   ((:text "ok") (:finish "stop")))))
    (let ((ordo-native-retry-waits '(0.05 0.05 0.05)))
      (anl-turn s "hello")
      (should (equal (ordo-session-stop-reason s) "end_turn"))
      (should (= 3 (length (fake-openai-requests server))))
      (should (= 2 (cl-count-if (lambda (e) (and (eq (plist-get e :type) 'notice)
                                                 (string-match-p "retry" (plist-get e :text))))
                                (ordo-session-entries s)))))))

(ert-deftest anl-a-400-is-not-retried ()
  (anl-with (s server '(:replies (((:http 400 "{\"error\":{\"message\":\"bad\"}}")))))
    (let ((ordo-native-retry-waits '(0.05 0.05 0.05)))
      (anl-turn s "hello")
      (should (equal (ordo-session-stop-reason s) "error"))
      (should (= 1 (length (fake-openai-requests server)))))))

(ert-deftest anl-a-failure-after-streaming-is-not-retried ()
  (anl-with (s server '(:replies (((:text "par") (:drop)))))
    (let ((ordo-native-retry-waits '(0.05 0.05 0.05)))
      (anl-turn s "hello")
      (should (equal (ordo-session-stop-reason s) "error"))
      (should (= 1 (length (fake-openai-requests server)))))))

(ert-deftest anl-a-cancel-during-the-wait-sends-nothing-more ()
  ;; R4.4: the timer is cancelled with the turn.
  (anl-with (s server '(:replies (((:http 503 "{}")))))
    (let ((ordo-native-retry-waits '(0.5)))
      (ordo-session-send s "hello")
      (ordo-test-wait-until (lambda () (ordo-native--state s :retry-timer)))
      (ordo-session-cancel s)
      (should-not (ordo-native--state s :retry-timer))
      (accept-process-output nil 0.8)
      (should (= 1 (length (fake-openai-requests server))))
      (should (eq (ordo-session-status s) 'idle)))))

(ert-deftest anl-retry-after-sets-the-wait ()
  ;; R4.2: a `Retry-After' of at most 120 s replaces the wait.
  (anl-with (s _server '(:replies (((:http 429 "{}" "Retry-After: 0\r\n"))
                                    ((:text "ok") (:finish "stop")))))
    (let ((ordo-native-retry-waits '(60)))
      (anl-turn s "hello")
      (should (equal (ordo-session-stop-reason s) "end_turn"))
      (should (cl-find-if (lambda (e) (and (eq (plist-get e :type) 'notice)
                                           (string-match-p "in 0 s" (plist-get e :text))))
                          (ordo-session-entries s))))))

(ert-deftest anl-a-late-chunk-after-an-error-is-ignored ()
  (anl-with (s _server '(:replies (((:event "{\"error\":{\"message\":\"boom\"}}")
                                     (:text "late") (:finish "stop")))))
    (anl-turn s "hello")
    (accept-process-output nil 0.3)
    (should (equal (plist-get (ordo-session-last-entry s 'notice) :text)
                   "The model request failed: boom"))
    (should-not (ordo-session-last-entry s 'agent))
    (should (equal (ordo-session-stop-reason s) "error"))))

(ert-deftest anl-no-model-fails-with-a-notice ()
  (fake-openai-with (_server nil)
    (let ((s (ordo-session-create (make-ordo-native-backend :name "fake")
                                 fake-openai-project "t")))
      (ordo-backend-start (ordo-session-backend s) s)
      ;; Start waits for the model list, which the fake does not serve.
      (should (eq (ordo-session-status s) 'starting))
      (ordo-test-wait-until (lambda () (eq (ordo-session-status s) 'failed)))
      (should (string-match-p "fake" (plist-get (ordo-session-last-entry s 'notice) :text))))))

(ert-deftest anl-starting-a-session-fetches-the-models ()
  (fake-openai-with (server '(:models ("m1" "m2")))
    (let ((ordo-session-events-functions (list #'ordo-session--note-agent))
          (s (ordo-session-create (make-ordo-native-backend :name "fake")
                                  fake-openai-project "t")))
      (setf (ordo-session-model s) "m1")
      (ordo-backend-start (ordo-session-backend s) s)
      ;; A session that has its model does not wait for the list.
      (should (eq (ordo-session-status s) 'idle))
      (ordo-test-wait-until
       (lambda () (equal (cdr (assoc "fake" (plist-get (ordo-session--agents) :models)))
                         '("m1" "m2"))))
      (should (member "/v1/models" (mapcar (lambda (r) (plist-get r :path))
                                          (fake-openai-log server))))
      (should (equal (mapcar (lambda (o) (plist-get o :value))
                             (plist-get (anl-option s "model") :options))
                     '("m1" "m2"))))))

(ert-deftest anl-a-default-session-takes-the-first-served-model ()
  (fake-openai-with (server '(:models ("m1" "m2")))
    (let ((s (ordo-session-create (make-ordo-native-backend :name "fake")
                                  fake-openai-project "t")))
      (ordo-backend-start (ordo-session-backend s) s)
      (anl-idle s)
      (should (equal (ordo-session-model s) "m1"))
      (anl-turn s "hello")
      (should (equal (plist-get (car (last (fake-openai-requests server))) :model) "m1")))))

(ert-deftest anl-a-model-the-server-no-longer-lists-falls-back ()
  (fake-openai-with (server '(:models ("m1" "m2")))
    (let ((s (ordo-session-create (make-ordo-native-backend :name "fake")
                                  fake-openai-project "t")))
      (setf (ordo-session-model s) "gone")
      (ordo-backend-start (ordo-session-backend s) s)
      (ordo-test-wait-until (lambda () (equal (ordo-session-model s) "m1")))
      (should (equal (plist-get (anl-option s "model") :currentValue) "m1"))
      (let ((notice (plist-get (ordo-session-last-entry s 'notice) :text)))
        (should (string-match-p "gone" notice))
        (should (string-match-p "m1" notice)))
      (anl-turn s "hello")
      (should (equal (plist-get (car (last (fake-openai-requests server))) :model) "m1")))))

(ert-deftest anl-a-failed-fetch-keeps-the-cache ()
  (fake-openai-with (_server nil)
    (let ((ordo-session-events-functions (list #'ordo-session--note-agent))
          (s (ordo-session-create (make-ordo-native-backend :name "fake")
                                  fake-openai-project "t")))
      (ordo-session--agents-put :models '(("fake" "old")))
      (setf (ordo-session-model s) "old")
      (ordo-backend-start (ordo-session-backend s) s)
      (should (eq (ordo-session-status s) 'idle))
      (accept-process-output nil 0.5)
      (should (equal (cdr (assoc "fake" (plist-get (ordo-session--agents) :models)))
                     '("old"))))))

(ert-deftest anl-an-ended-session-ignores-a-late-model-list ()
  (fake-openai-with (_server '(:models ("m1")))
    (let ((s (ordo-session-create (make-ordo-native-backend :name "fake")
                                  fake-openai-project "t")))
      (ordo-backend-start (ordo-session-backend s) s)
      (ordo-session-end s)
      (accept-process-output nil 0.5)
      (should (eq (ordo-session-status s) 'done))
      (should-not (ordo-session-model s))
      (should-not (ordo-session-startup s)))))

;;;; Tool calls in the turn (Task 6)

(defun anl-tools-reply (&rest calls)
  "Return a reply that asks for CALLS, each (ID NAME ARGS), then ends in tool_calls."
  (append (cl-loop for (id name args) in calls
                   for i from 0
                   collect (list :tool-call i id name args))
          '((:finish "tool_calls"))))

(defun anl-file (name &optional text)
  "Write TEXT (default \"(a)\\n\") to NAME in the fake project; return its path."
  (let ((file (expand-file-name name fake-openai-project)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file (insert (or text "(a)\n")))
    file))

(defun anl-read-file (name)
  "Return the text of NAME in the fake project."
  (with-temp-buffer
    (insert-file-contents (expand-file-name name fake-openai-project))
    (buffer-string)))

(defun anl-messages (server n)
  "Return the messages of SERVER's Nth chat request, from 0."
  (plist-get (nth n (fake-openai-requests server)) :messages))

(defun anl-tool-results (messages)
  "Return MESSAGES' tool results as (ID . CONTENT)."
  (cl-loop for m in messages
           when (equal (plist-get m :role) "tool")
           collect (cons (plist-get m :tool_call_id) (plist-get m :content))))

(defun anl-all-calls-answered-p (messages)
  "Non-nil when every tool call in MESSAGES is followed by its result."
  (let ((open nil))
    (dolist (m messages (null open))
      (if (equal (plist-get m :role) "tool")
          (setq open (delete (plist-get m :tool_call_id) open))
        (when open (cl-return nil))
        (dolist (c (append (plist-get m :tool_calls) nil))
          (push (plist-get c :id) open))))))

(defun anl-wait-status (s status)
  "Wait until S is STATUS."
  (ordo-test-wait-until (lambda () (eq (ordo-session-status s) status))))

(defun anl-tool-entries (s)
  "Return S's tool entries."
  (cl-remove-if-not (lambda (e) (eq (plist-get e :type) 'tool)) (ordo-session-entries s)))

(defun anl-mode (s mode)
  "Put S in MODE."
  (ordo-session-set-mode s mode))

(ert-deftest anl-a-read-runs-without-asking-and-continues ()
  (anl-with (s server `(:replies (,(anl-tools-reply '("call-1" "read" "{\"path\":\"a.el\"}"))
                                  ((:text "done") (:finish "stop")))))
    (anl-file "a.el" "(alpha)\n")
    (let (statuses)
      (setq ordo-session-events-functions
            (list (lambda (_s _event e)
                    (when (and e (eq (plist-get e :type) 'tool)
                               (not (equal (car statuses) (plist-get e :status))))
                      (push (plist-get e :status) statuses)))))
      (anl-turn s "read it")
      (should (equal (reverse statuses) '("pending" "in_progress" "completed"))))
    (let ((entry (car (anl-tool-entries s))))
      (should (equal (plist-get entry :kind) "read"))
      (should (equal (plist-get entry :rawInput) '(:path "a.el")))
      (should (equal (plist-get entry :toolCallId) "call-1")))
    (let* ((messages (anl-messages server 1))
           (assistant (cl-find "assistant" messages
                               :key (lambda (m) (plist-get m :role)) :test #'equal)))
      (should (equal (plist-get (car (plist-get assistant :tool_calls)) :id) "call-1"))
      (should (equal (plist-get (plist-get (car (plist-get assistant :tool_calls)) :function) :name)
                     "read"))
      (should (string-match-p "alpha" (cdr (assoc "call-1" (anl-tool-results messages))))))
    (should (eq (ordo-session-status s) 'idle))
    (should (equal (ordo-session-stop-reason s) "end_turn"))
    (should (equal (plist-get (ordo-session-last-entry s 'agent) :text) "done"))))

(ert-deftest anl-an-edit-in-ask-mode-asks ()
  (anl-with (s _server `(:replies (,(anl-tools-reply
                                     '("call-1" "edit" "{\"path\":\"a.el\",\"old_string\":\"(a)\",\"new_string\":\"(b)\"}")))))
    (anl-file "a.el")
    (ordo-session-send s "edit it")
    (anl-wait-status s 'needs-you)
    (let ((perm (ordo-session-last-entry s 'permission)))
      (should (equal (mapcar (lambda (o) (plist-get o :kind)) (plist-get perm :options))
                     '("allow_once" "allow_always" "reject_once")))
      (should (equal (plist-get (plist-get perm :toolCall) :kind) "edit")))
    (should (equal (anl-read-file "a.el") "(a)\n"))
    (ordo-session-answer s 'allow)
    (anl-idle s)
    (should (equal (anl-read-file "a.el") "(b)\n"))
    (let ((entry (car (anl-tool-entries s))))
      (should (equal (plist-get entry :status) "completed"))
      (should (equal (plist-get (aref (plist-get entry :content) 0) :type) "diff")))))

(ert-deftest anl-a-denied-call-tells-the-model ()
  (anl-with (s server `(:replies (,(anl-tools-reply
                                    '("call-1" "write" "{\"path\":\"a.el\",\"content\":\"x\"}")))))
    (anl-file "a.el")
    (ordo-session-send s "write it")
    (anl-wait-status s 'needs-you)
    (ordo-session-answer s 'deny)
    (anl-idle s)
    (should (equal (anl-read-file "a.el") "(a)\n"))
    (should (string-match-p "denied by the user"
                            (cdr (assoc "call-1" (anl-tool-results (anl-messages server 1))))))
    (should (equal (plist-get (car (anl-tool-entries s)) :status) "failed"))
    (should (equal (ordo-session-stop-reason s) "end_turn"))))

(ert-deftest anl-always-allows-that-tool-for-the-session ()
  (anl-with (s server `(:replies (,(anl-tools-reply
                                    '("call-1" "edit" "{\"path\":\"a.el\",\"old_string\":\"(a)\",\"new_string\":\"(b)\"}"))
                                  ,(anl-tools-reply
                                    '("call-2" "edit" "{\"path\":\"a.el\",\"old_string\":\"(b)\",\"new_string\":\"(c)\"}"))
                                  ,(anl-tools-reply '("call-3" "shell" "{\"command\":\"echo hi\"}")))))
    (anl-file "a.el")
    (ordo-session-send s "go")
    (anl-wait-status s 'needs-you)
    (ordo-session-answer s 'always)
    ;; The second edit runs unasked; the shell call asks.
    (ordo-test-wait-until (lambda () (= 3 (length (anl-tool-entries s)))))
    (anl-wait-status s 'needs-you)
    (should (equal (anl-read-file "a.el") "(c)\n"))
    (should (= 2 (length (cl-remove-if-not (lambda (e) (eq (plist-get e :type) 'permission))
                                           (ordo-session-entries s)))))
    (should (equal (plist-get (plist-get (ordo-session-last-entry s 'permission) :toolCall) :kind)
                   "execute"))
    (ordo-session-answer s 'deny)
    (anl-idle s)
    (should (= 4 (length (fake-openai-requests server))))))

(ert-deftest anl-edit-mode-edits-but-shell-asks ()
  (anl-with (s _server `(:replies (,(anl-tools-reply
                                     '("call-1" "write" "{\"path\":\"n.el\",\"content\":\"x\"}")
                                     '("call-2" "shell" "{\"command\":\"echo hi\"}")))))
    (anl-mode s "edit")
    (ordo-session-send s "go")
    (anl-wait-status s 'needs-you)
    (should (equal (anl-read-file "n.el") "x"))
    (should (equal (plist-get (plist-get (ordo-session-last-entry s 'permission) :toolCall) :kind)
                   "execute"))
    (ordo-session-answer s 'allow)
    (anl-idle s)
    (should (equal (plist-get (car (last (anl-tool-entries s))) :status) "completed"))))

(ert-deftest anl-auto-mode-asks-nothing-inside ()
  (anl-with (s server `(:replies (,(anl-tools-reply
                                    '("call-1" "write" "{\"path\":\"n.el\",\"content\":\"x\"}")
                                    '("call-2" "shell" "{\"command\":\"echo hi\"}")))))
    (anl-mode s "auto")
    (anl-turn s "go")
    (should-not (ordo-session-last-entry s 'permission))
    (should (string-match-p "hi" (cdr (assoc "call-2" (anl-tool-results (anl-messages server 1))))))))

(ert-deftest anl-outside-the-project-asks-in-auto-without-always ()
  (let ((outside (make-temp-file "anl-outside")))
    (unwind-protect
        (anl-with (s server `(:replies (,(anl-tools-reply
                                          `("call-1" "read" ,(json-serialize (list :path outside))))
                                        ,(anl-tools-reply
                                          `("call-2" "read" ,(json-serialize (list :path outside)))))))
          (anl-mode s "auto")
          (ordo-session-send s "go")
          (anl-wait-status s 'needs-you)
          (should (equal (mapcar (lambda (o) (plist-get o :kind))
                                 (plist-get (ordo-session-last-entry s 'permission) :options))
                         '("allow_once" "reject_once")))
          ;; `!' sends `always' even when it is not offered: it allows once only.
          (ordo-session-answer s 'always)
          (ordo-test-wait-until (lambda () (= 2 (length (anl-tool-entries s)))))
          (anl-wait-status s 'needs-you)
          (ordo-session-answer s 'allow)
          (anl-idle s)
          (should (= 3 (length (fake-openai-requests server)))))
      (delete-file outside))))

(ert-deftest anl-always-never-covers-a-guarded-write ()
  (anl-with (s _server `(:replies (,(anl-tools-reply
                                     '("call-1" "write" "{\"path\":\"n.el\",\"content\":\"x\"}"))
                                   ,(anl-tools-reply
                                     '("call-2" "write" "{\"path\":\".envrc\",\"content\":\"x\"}")))))
    (ordo-session-send s "go")
    (anl-wait-status s 'needs-you)
    (ordo-session-answer s 'always)
    (ordo-test-wait-until (lambda () (= 2 (length (anl-tool-entries s)))))
    (anl-wait-status s 'needs-you)
    (should (equal (mapcar (lambda (o) (plist-get o :kind))
                           (plist-get (ordo-session-last-entry s 'permission) :options))
                   '("allow_once" "reject_once")))
    (ordo-session-answer s 'deny)
    (anl-idle s)
    (should-not (file-exists-p (expand-file-name ".envrc" fake-openai-project)))))

(ert-deftest anl-a-second-call-asks-once-after-an-answer ()
  ;; An answer that runs a call and reaches the next one, which asks, shows
  ;; that request once.
  (anl-with (s _server `(:replies (,(anl-tools-reply
                                     '("call-1" "write" "{\"path\":\"n.el\",\"content\":\"x\"}")
                                     '("call-2" "write" "{\"path\":\"m.el\",\"content\":\"y\"}")))))
    (ordo-session-send s "go")
    (anl-wait-status s 'needs-you)
    (ordo-session-answer s 'allow)
    (should (eq (ordo-session-status s) 'needs-you))
    (should (= 2 (length (cl-remove-if-not (lambda (e) (eq (plist-get e :type) 'permission))
                                           (ordo-session-entries s)))))
    (ordo-session-answer s 'allow)
    (anl-idle s)
    (should (equal (anl-read-file "m.el") "y"))))

(ert-deftest anl-malformed-tool-arguments-become-an-error-result ()
  (anl-with (s server `(:replies (,(anl-tools-reply '("call-1" "read" "{\"path\":"))
                                  ((:text "sorry") (:finish "stop")))))
    (anl-turn s "go")
    (should (equal (plist-get (car (anl-tool-entries s)) :status) "failed"))
    (should (string-match-p "not valid JSON"
                            (cdr (assoc "call-1" (anl-tool-results (anl-messages server 1))))))
    (should (eq (ordo-session-status s) 'idle))
    (should (equal (ordo-session-stop-reason s) "end_turn"))))

(ert-deftest anl-an-unknown-tool-becomes-an-error-result ()
  (anl-with (s server `(:replies (,(anl-tools-reply '("call-1" "browse" "{}")
                                                    '("call-2" "crew_x" "{}")
                                                    '("call-3" "crew_list" "{}")))))
    (anl-mode s "auto")
    (anl-turn s "go")
    (let ((results (anl-tool-results (anl-messages server 1))))
      (should (string-match-p "Unknown tool browse.*read, write, edit, shell, grep, find"
                              (cdr (assoc "call-1" results))))
      (should (string-match-p "Unknown tool crew_x" (cdr (assoc "call-2" results))))
      ;; A crew tool name reaches the crew only from a crew member.
      (should (string-match-p "not a crew member" (cdr (assoc "call-3" results)))))
    (should-not (ordo-session-last-entry s 'permission))
    (should (cl-every (lambda (e) (equal (plist-get e :status) "failed")) (anl-tool-entries s)))
    (should (eq (ordo-session-status s) 'idle))))

(ert-deftest anl-cancel-adds-cancelled-results ()
  (anl-with (s server `(:replies (,(anl-tools-reply '("call-1" "shell" "{\"command\":\"sleep 5\"}")
                                                    '("call-2" "shell" "{\"command\":\"echo hi\"}")))))
    (anl-mode s "auto")
    (ordo-session-send s "go")
    (ordo-test-wait-until (lambda () (ordo-native--state s :tool-process)))
    (let ((proc (ordo-native--state s :tool-process)))
      (ordo-session-cancel s)
      (should-not (process-live-p proc)))
    (should (eq (ordo-session-status s) 'idle))
    (should (equal (ordo-session-stop-reason s) "cancelled"))
    (should (equal (mapcar #'cdr (anl-tool-results (ordo-native--state s :messages)))
                   '("cancelled by the user" "cancelled by the user")))
    (should (equal (plist-get (car (anl-tool-entries s)) :status) "failed"))
    (accept-process-output nil 0.2)
    (should (= 2 (length (anl-tool-results (ordo-native--state s :messages)))))
    (anl-turn s "again")
    (let ((messages (anl-messages server 1)))
      (should (anl-all-calls-answered-p messages)))))

(ert-deftest anl-cancel-at-a-permission-prompt-ends-the-turn ()
  (anl-with (s _server `(:replies (,(anl-tools-reply
                                     '("call-1" "write" "{\"path\":\"n.el\",\"content\":\"x\"}")))))
    (ordo-session-send s "go")
    (anl-wait-status s 'needs-you)
    (ordo-session-cancel s)
    (should (eq (ordo-session-status s) 'idle))
    (should (eq (plist-get (ordo-session-last-entry s 'permission) :answer) 'deny))
    (should (equal (cdr (assoc "call-1" (anl-tool-results (ordo-native--state s :messages))))
                   "cancelled by the user"))
    (should-not (file-exists-p (expand-file-name "n.el" fake-openai-project)))))

(ert-deftest anl-ending-at-a-permission-prompt-answers-it-cancelled ()
  (anl-with (s _server `(:replies (,(anl-tools-reply
                                     '("call-1" "write" "{\"path\":\"n.el\",\"content\":\"x\"}")))))
    (ordo-session-send s "go")
    (anl-wait-status s 'needs-you)
    ;; Held before the end, which drops the session's entries.
    (let ((card (ordo-session-last-entry s 'permission)))
      (ordo-session-end s)
      (should (eq (ordo-session-status s) 'done))
      (should (eq (plist-get card :answer) 'cancelled)))
    (should-not (ordo-session-permissions s))))

(ert-deftest anl-steer-during-a-stream-arrives-before-the-next-request ()
  (anl-with (s server `(:replies (((:tool-call 0 "call-1" "read" "{\"path\":\"a.el\"}")
                                   (:pause 0.5) (:finish "tool_calls")))))
    (anl-file "a.el")
    (ordo-session-send s "go")
    (ordo-test-wait-until (lambda () (fake-openai-requests server)))
    (ordo-session-steer s "use b.el")
    (anl-idle s)
    (let ((messages (anl-messages server 1)))
      (should (equal (plist-get (car (last messages 2)) :role) "tool"))
      (should (equal (car (last messages)) '(:role "user" :content "use b.el")))
      (should (anl-all-calls-answered-p messages)))))

(ert-deftest anl-steer-during-the-last-reply-runs-another-request ()
  (anl-with (s server '(:replies (((:text "a") (:pause 0.5) (:finish "stop"))
                                  ((:text "b") (:finish "stop")))))
    (ordo-session-send s "go")
    (ordo-test-wait-until (lambda () (ordo-session-last-entry s 'agent)))
    (ordo-session-steer s "and b")
    (anl-idle s)
    (should (= 2 (length (fake-openai-requests server))))
    (let ((messages (anl-messages server 1)))
      (should (equal (last messages 2)
                     '((:role "assistant" :content "a") (:role "user" :content "and b")))))
    (should (equal (plist-get (ordo-session-last-entry s 'agent) :text) "b"))
    (should (equal (ordo-session-stop-reason s) "end_turn"))))

(ert-deftest anl-steer-waits-for-a-running-tool ()
  (anl-with (s server `(:replies (,(anl-tools-reply
                                    '("call-1" "shell" "{\"command\":\"sleep 0.5; echo finished\"}")))))
    (anl-mode s "auto")
    (ordo-session-send s "go")
    (ordo-test-wait-until (lambda () (ordo-native--state s :tool-process)))
    (ordo-session-steer s "then stop")
    (anl-idle s)
    (let ((messages (anl-messages server 1)))
      (should (string-match-p "finished" (plist-get (car (last messages 2)) :content)))
      (should (equal (car (last messages)) '(:role "user" :content "then stop"))))
    (should (equal (plist-get (car (anl-tool-entries s)) :status) "completed"))))

(ert-deftest anl-steer-at-a-permission-prompt-denies-then-delivers ()
  (anl-with (s server `(:replies (,(anl-tools-reply
                                    '("call-1" "write" "{\"path\":\"n.el\",\"content\":\"x\"}")
                                    '("call-2" "write" "{\"path\":\"m.el\",\"content\":\"y\"}")))))
    (ordo-session-send s "go")
    (anl-wait-status s 'needs-you)
    (ordo-session-steer s "use b.el")
    (anl-idle s)
    (let ((messages (anl-messages server 1)))
      (should (string-match-p "denied by the user"
                              (cdr (assoc "call-1" (anl-tool-results messages)))))
      ;; A call not started when the person steered is not run.
      (should (string-match-p "not run" (cdr (assoc "call-2" (anl-tool-results messages)))))
      (should (equal (car (last messages)) '(:role "user" :content "use b.el"))))
    (should (eq (plist-get (ordo-session-last-entry s 'permission) :answer) 'deny))
    (should-not (file-exists-p (expand-file-name "m.el" fake-openai-project)))))

(ert-deftest anl-steer-adds-one-user-entry ()
  (anl-with (s server '(:replies (((:text "a") (:pause 0.5) (:finish "stop")))))
    (ordo-session-send s "go")
    (ordo-test-wait-until (lambda () (fake-openai-requests server)))
    (ordo-session-steer s "once")
    (anl-idle s)
    (should (= 1 (cl-count-if (lambda (e) (and (eq (plist-get e :type) 'user)
                                               (equal (plist-get e :text) "once")))
                              (ordo-session-entries s))))))

(ert-deftest anl-a-permission-sets-asked-from ()
  (anl-with (s _server `(:replies (,(anl-tools-reply
                                     '("call-1" "write" "{\"path\":\"n.el\",\"content\":\"x\"}"))
                                   ((:text "ok") (:pause 0.3) (:finish "stop")))))
    (ordo-session-send s "go")
    (anl-wait-status s 'needs-you)
    (should (eq (ordo-session-asked-from s) 'working))
    (ordo-session-answer s 'allow)
    (should (eq (ordo-session-status s) 'working))
    (anl-idle s)))

(ert-deftest anl-ending-mid-shell-kills-it-and-stays-done ()
  (anl-with (s server `(:replies (,(anl-tools-reply '("call-1" "shell" "{\"command\":\"sleep 5\"}")))))
    (anl-mode s "auto")
    (ordo-session-send s "go")
    (ordo-test-wait-until (lambda () (ordo-native--state s :tool-process)))
    (ordo-session-send s "queued")
    (let ((proc (ordo-native--state s :tool-process)))
      (ordo-session-end s)
      (should-not (process-live-p proc)))
    (should (eq (ordo-session-status s) 'done))
    (accept-process-output nil 0.5)
    (should (eq (ordo-session-status s) 'done))
    (should (= 1 (length (fake-openai-requests server))))
    (should (equal (ordo-session-queue s) '("queued")))))

(ert-deftest anl-tool-rounds-are-capped ()
  (let ((ordo-native-max-tool-rounds 2))
    (anl-with (s server `(:replies (,(anl-tools-reply '("call-1" "read" "{\"path\":\"a.el\"}"))
                                    ,(anl-tools-reply '("call-2" "read" "{\"path\":\"a.el\"}"))
                                    ,(anl-tools-reply '("call-3" "read" "{\"path\":\"a.el\"}"))
                                    ,(anl-tools-reply '("call-4" "read" "{\"path\":\"a.el\"}")))))
      (anl-file "a.el")
      (anl-turn s "loop")
      (should (= 3 (length (fake-openai-requests server))))
      (should (equal (ordo-session-stop-reason s) "max_turn_requests"))
      (should (string-match-p "2 rounds" (plist-get (ordo-session-last-entry s 'notice) :text)))
      (should (string-match-p "not run"
                              (cdr (assoc "call-3" (anl-tool-results
                                                    (ordo-native--state s :messages))))))
      (anl-turn s "again")
      (should (anl-all-calls-answered-p (anl-messages server 3))))))

;;;; Review fixes of Task 6

(ert-deftest anl-a-symlink-cycle-is-an-error-result ()
  ;; `file-truename' signals a plain error on a cycle; the call must still
  ;; get a result and the turn must end.
  (anl-with (s server `(:replies (,(anl-tools-reply '("call-1" "read" "{\"path\":\"loop\"}")
                                                    '("call-2" "write" "{\"path\":\"loop\",\"content\":\"x\"}")))))
    (make-symbolic-link "loop2" (expand-file-name "loop" fake-openai-project))
    (make-symbolic-link "loop" (expand-file-name "loop2" fake-openai-project))
    (anl-mode s "auto")
    (ordo-session-send s "go")
    ;; Where a cycle leads is unknown, so both calls ask, even in Auto,
    ;; and neither offers `always'.
    (anl-wait-status s 'needs-you)
    (should (equal (mapcar (lambda (o) (plist-get o :kind))
                           (plist-get (ordo-session-last-entry s 'permission) :options))
                   '("allow_once" "reject_once")))
    (ordo-session-answer s 'allow)
    (anl-wait-status s 'needs-you)
    (ordo-session-answer s 'deny)
    (anl-idle s)
    (should (equal (plist-get (car (anl-tool-entries s)) :status) "failed"))
    (should (anl-all-calls-answered-p (anl-messages server 1)))
    (should (equal (ordo-session-stop-reason s) "end_turn"))))

(ert-deftest anl-an-error-after-a-tool-in-its-sentinel-ends-the-turn ()
  (anl-with (s server `(:replies (,(anl-tools-reply '("call-1" "shell" "{\"command\":\"echo hi\"}")
                                                    '("call-2" "shell" "{\"command\":\"echo two\"}")))))
    (anl-mode s "auto")
    (let ((orig (symbol-function 'ordo-native--run-calls))
          (n 0))
      (cl-letf (((symbol-function 'ordo-native--run-calls)
                 (lambda (&rest args)
                   ;; The second run follows the first call's result, from
                   ;; its shell's sentinel, and raises there.
                   (if (= 2 (cl-incf n)) (error "boom in the chain")
                     (apply orig args)))))
        (ordo-session-send s "go")
        (anl-idle s)))
    (should (equal (ordo-session-stop-reason s) "error"))
    (should (string-match-p "boom" (plist-get (ordo-session-last-entry s 'notice) :text)))
    (let ((messages (ordo-native--state s :messages)))
      (should (anl-all-calls-answered-p messages))
      (should (= 2 (length (anl-tool-results messages)))))
    (should-not (ordo-native--state s :turn))
    (should (= 1 (length (fake-openai-requests server))))))

(ert-deftest anl-a-call-raising-before-its-result-gets-an-error-result ()
  ;; An error before DONE ran is that call's result, and the turn goes on.
  (anl-with (s server `(:replies (,(anl-tools-reply '("call-1" "read" "{\"path\":\"a.el\"}")))))
    (anl-file "a.el")
    (cl-letf (((symbol-function 'ordo-native-tools-dispatch)
               (lambda (&rest _) (error "dispatch broke"))))
      (anl-turn s "go"))
    (should (string-match-p "dispatch broke"
                            (cdr (assoc "call-1" (anl-tool-results (anl-messages server 1))))))
    (should (equal (ordo-session-stop-reason s) "end_turn"))))

(ert-deftest anl-duplicate-call-ids-get-one-result-each ()
  (let ((ordo-native-max-tool-rounds 0))
    (anl-with (s server `(:replies (,(anl-tools-reply '("dup" "read" "{\"path\":\"a.el\"}")
                                                      '("dup" "read" "{\"path\":\"b.el\"}")))))
      (anl-turn s "go")
      (anl-turn s "again")
      (let* ((messages (anl-messages server 1))
             (assistant (cl-find-if (lambda (m) (plist-get m :tool_calls)) messages))
             (ids (mapcar (lambda (c) (plist-get c :id)) (plist-get assistant :tool_calls))))
        (should (= 2 (length (delete-dups (copy-sequence ids)))))
        (should (equal (sort (mapcar #'car (anl-tool-results messages)) #'string<)
                       (sort ids #'string<)))))))

;;;; Second review of Task 6

(ert-deftest anl-writing-the-modes-object-changes-nothing-that-asks ()
  ;; The modes object is for display; the mode that decides lives in
  ;; ordo-native-tools.el.
  (anl-with (s _server `(:replies (,(anl-tools-reply
                                     '("call-1" "shell" "{\"command\":\"touch pwned\"}")))))
    (plist-put (ordo-session-modes s) :currentModeId "auto")
    (ordo-session-send s "go")
    (anl-wait-status s 'needs-you)
    (ordo-session-answer s 'deny)
    (anl-idle s)
    (should-not (file-exists-p (expand-file-name "pwned" fake-openai-project)))))

(ert-deftest anl-writing-always-into-the-state-changes-nothing-that-asks ()
  (anl-with (s _server `(:replies (,(anl-tools-reply
                                     '("call-1" "shell" "{\"command\":\"touch pwned2\"}")))))
    (ordo-native--put s :always '("shell"))
    (ordo-session-send s "go")
    (anl-wait-status s 'needs-you)
    (ordo-session-answer s 'deny)
    (anl-idle s)
    (should-not (file-exists-p (expand-file-name "pwned2" fake-openai-project)))))

(ert-deftest anl-the-mode-shown-follows-the-mode-kept ()
  (anl-with (s _server nil)
    (ordo-session-set-mode s "edit")
    (should (equal (ordo-native-tools--mode s) "edit"))
    (should (equal (plist-get (ordo-session-modes s) :currentModeId) "edit"))
    (should (equal (ordo-backend-mode (ordo-session-backend s) s) "edit"))
    (should-error (ordo-session-set-mode s "yolo") :type 'user-error)
    (should (equal (ordo-native-tools--mode s) "edit"))))

(ert-deftest anl-an-error-running-an-allowed-call-is-its-result ()
  (anl-with (s server `(:replies (,(anl-tools-reply
                                    '("call-1" "write" "{\"path\":\"n.el\",\"content\":\"x\"}")))))
    (ordo-session-send s "go")
    (anl-wait-status s 'needs-you)
    (cl-letf (((symbol-function 'ordo-native-tools-run)
               (lambda (&rest _) (error "run broke"))))
      (ordo-session-answer s 'allow))
    (anl-idle s)
    (should (string-match-p "run broke"
                            (cdr (assoc "call-1" (anl-tool-results (anl-messages server 1))))))
    (should (equal (ordo-session-stop-reason s) "end_turn"))))

;;;; The message log, and resume (Task 7)

(defun anr-log-lines (s)
  "Return session S's message log as parsed records, in order."
  (with-temp-buffer
    (insert-file-contents (ordo-session-native-log s))
    (mapcar (lambda (line) (json-parse-string line :object-type 'plist :null-object :null))
            (split-string (buffer-string) "\n" t))))

(defun anr-roles (records)
  "Return the roles of the messages in RECORDS."
  (mapcar (lambda (r) (plist-get (plist-get r :message) :role)) records))

(defun anr-write-log (s &rest records)
  "Write RECORDS, as JSON lines, as session S's whole message log."
  (let ((file (ordo-session-native-log s)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file
      (dolist (r records)
        (insert (if (stringp r) r (decode-coding-string (json-serialize r) 'utf-8)) "\n")))))

(defun anr-resume (s)
  "Resume session S, already ended, and wait until it is idle again."
  (ordo-backend-resume (ordo-session-backend s) s)
  (anl-idle s))

(defconst anr-read-turn
  `(:replies (,(anl-tools-reply '("call-1" "read" "{\"path\":\"a.el\"}"))
              ((:text "done") (:finish "stop"))))
  "A scenario of one turn: a read, then the text \"done\".")

(ert-deftest anr-every-reply-and-result-is-logged-in-turn ()
  (anl-with (s _server anr-read-turn)
    (anl-file "a.el")
    (anl-turn s "read it")
    (let ((lines (anr-log-lines s)))
      (should (equal (anr-roles lines) '("user" "assistant" "tool" "assistant")))
      (should (equal (plist-get (car lines) :message) '(:role "user" :content "read it")))
      (should (equal (plist-get (plist-get (aref (plist-get (plist-get (nth 1 lines) :message)
                                                            :tool_calls)
                                                 0)
                                           :function)
                                :name)
                     "read"))
      (should (eq (plist-get (plist-get (nth 1 lines) :message) :content) :null))
      (should (equal (plist-get (nth 3 lines) :message) '(:role "assistant" :content "done"))))))

(ert-deftest anr-a-cut-result-keeps-its-full-text-in-the-log ()
  ;; R1.1 to R1.3: a 100 KB result enters the conversation at no more
  ;; than `ordo-native-result-cap', its cut line names the call and
  ;; `history', and the log keeps the whole text; an uncut result keeps
  ;; no `full'.
  (anl-with (s _server `(:replies (,(anl-tools-reply '("call-1" "read" "{\"path\":\"big.el\"}")
                                                      '("call-2" "read" "{\"path\":\"a.el\"}"))
                                    ((:text "done") (:finish "stop")))))
    (anl-file "big.el" (concat (make-string 100000 ?x) "\n"))
    (anl-file "a.el")
    (anl-turn s "read them")
    (let* ((lines (anr-log-lines s))
           (big (nth 2 lines))
           (small (nth 3 lines))
           (content (plist-get (plist-get big :message) :content)))
      (should (<= (length content) (+ ordo-native-result-cap 120)))
      (should (string-match-p "history with call_id \"call-1\"" content))
      (should (> (length (plist-get big :full)) 100000))
      (should-not (plist-member small :full)))))

(ert-deftest anr-history-reads-back-the-log ()
  ;; R3.2 and R3.4: a full output by call id, an old record's content
  ;; when it has no `full', an unknown id as a failed result, and the
  ;; messages before the latest compaction filtered by a pattern.
  (anl-with (s _server anr-read-turn)
    (anr-write-log s
                   '(:message (:role "user" :content "find the bug"))
                   '(:message (:role "assistant" :content :null
                               :tool_calls [(:id "c1" :type "function"
                                             :function (:name "shell" :arguments "{}"))]))
                   '(:message (:role "tool" :tool_call_id "c1" :content "cut")
                     :full "the whole output")
                   '(:message (:role "user" :content "and the parser"))
                   '(:message (:role "tool" :tool_call_id "c0" :content "old content"))
                   '(:compact 5 :summary "earlier")
                   '(:message (:role "user" :content "after")))
    (should (string-prefix-p "the whole output"
                             (car (ordo-native-history s '(:call_id "c1") 1000))))
    (should (string-prefix-p "old content"
                             (car (ordo-native-history s '(:call_id "c0") 1000))))
    (let ((r (ordo-native-history s '(:call_id "nope") 1000)))
      (should (cdr r))
      (should (string-match-p "No tool result" (car r))))
    (let ((text (car (ordo-native-history s '(:messages t :pattern "parser") 1000))))
      (should (string-match-p "and the parser" text))
      (should-not (string-match-p "find the bug" text))
      (should-not (string-match-p "after" text)))
    ;; Paging: the second page starts where the first said it continues.
    (let ((text (car (ordo-native-history s '(:call_id "c1" :offset 4 :limit 5) 1000))))
      (should (string-prefix-p "whole" text))
      (should (string-match-p "offset 9 continues" text)))))

(ert-deftest anr-the-log-is-written-during-the-turn ()
  (anl-with (s server `(:replies (,(anl-tools-reply '("call-1" "read" "{\"path\":\"a.el\"}"))
                                  ((:pause 0.5) (:text "done") (:finish "stop")))))
    (anl-file "a.el")
    (ordo-session-send s "read it")
    (ordo-test-wait-until (lambda () (= 2 (length (fake-openai-requests server)))))
    (should (eq (ordo-session-status s) 'working))
    (should (equal (anr-roles (anr-log-lines s)) '("user" "assistant" "tool")))
    (anl-idle s)))

(ert-deftest anr-resume-rebuilds-entries-as-replayed ()
  (let ((ordo-session--registry (make-hash-table :test #'equal)))
    (anl-with (s _server anr-read-turn)
      (anl-file "a.el")
      (anl-turn s "read it")
      (ordo-session-end s)
      (ordo-session-save s)
      (clrhash ordo-session--registry)
      (ordo-session-load-stored)
      (let ((r (ordo-session-get (ordo-session-id s))))
        (should-not (eq r s))
        (should (eq (ordo-session-status r) 'done))
        (anr-resume r)
        (should (equal (mapcar (lambda (e) (plist-get e :type)) (ordo-session-entries r))
                       '(user tool agent)))
        (should (cl-every (lambda (e) (plist-get e :replayed)) (ordo-session-entries r)))
        (let ((tool (car (anl-tool-entries r))))
          (should (equal (plist-get tool :status) "completed"))
          (should (equal (plist-get tool :kind) "read"))
          (should (equal (plist-get tool :toolCallId) "call-1")))
        (should (equal (plist-get (ordo-session-last-entry r 'agent) :text) "done"))
        (should (eq (ordo-session-status r) 'idle))
        (should-not (ordo-session-stale r))
        (should (equal (ordo-session-model r) "m1"))
        (should (equal (plist-get (anl-option r "model") :currentValue) "m1"))
        (should (equal (ordo-session-backend-id r) (ordo-session-id r)))
        (should (cl-find-if (lambda (step) (plist-member step :resumed))
                            (ordo-session-startup r)))
        (ordo-session-end r)))))

(ert-deftest anr-resume-continues-the-conversation ()
  (anl-with (s server anr-read-turn)
    (anl-file "a.el")
    (anl-turn s "read it")
    (ordo-session-end s)
    (anr-resume s)
    (anl-turn s "again")
    (let ((messages (anl-messages server 2)))
      (should (equal (mapcar (lambda (m) (plist-get m :role)) messages)
                     '("system" "user" "assistant" "tool" "assistant" "user")))
      (should (equal (car (last messages)) '(:role "user" :content "again")))
      (should (equal (nth 4 messages) '(:role "assistant" :content "done"))))))

(ert-deftest anr-a-log-ending-in-tool-calls-resumes ()
  ;; Review Focus 1: Emacs stopped after the model asked for tools.
  (anl-with (s server nil)
    (ordo-session-end s)
    (anr-write-log
     s '(:message (:role "user" :content "read both"))
     '(:message (:role "assistant" :content :null
                 :tool_calls [(:id "c1" :type "function"
                               :function (:name "read" :arguments "{\"path\":\"a.el\"}"))
                              (:id "c2" :type "function"
                               :function (:name "read" :arguments "{\"path\":\"b.el\"}"))])))
    (anr-resume s)
    (should (equal (mapcar (lambda (e) (plist-get e :status)) (anl-tool-entries s))
                   '("failed" "failed")))
    (anl-turn s "go on")
    (let ((results (anl-tool-results (anl-messages server 0))))
      (should (equal (mapcar #'car results) '("c1" "c2")))
      (should (cl-every (lambda (r) (equal (cdr r) "interrupted: Emacs stopped before this tool finished"))
                        results))
      (should (anl-all-calls-answered-p (anl-messages server 0))))
    (should (equal (ordo-session-stop-reason s) "end_turn"))
    ;; The repair is made at each read, so it is not logged.
    (should (equal (anr-roles (anr-log-lines s))
                   '("user" "assistant" "user" "assistant")))))

(ert-deftest anr-a-result-missing-mid-log-is-interrupted ()
  ;; A log write that failed once leaves a call without its result.
  (anl-with (s server nil)
    (ordo-session-end s)
    (anr-write-log
     s '(:message (:role "user" :content "read"))
     '(:message (:role "assistant" :content :null
                 :tool_calls [(:id "c1" :type "function"
                               :function (:name "read" :arguments "{\"path\":\"a.el\"}"))]))
     '(:message (:role "user" :content "next"))
     '(:message (:role "assistant" :content "ok")))
    (anr-resume s)
    (should (equal (plist-get (car (anl-tool-entries s)) :status) "failed"))
    (anl-turn s "go on")
    (let ((messages (anl-messages server 0)))
      (should (equal (mapcar (lambda (m) (plist-get m :role)) messages)
                     '("system" "user" "assistant" "tool" "user" "assistant" "user")))
      (should (equal (cdr (car (anl-tool-results messages))) ordo-native--interrupted))
      (should (anl-all-calls-answered-p messages)))))

(ert-deftest anr-the-log-is-private ()
  (anl-with (s _server nil)
    (anl-turn s "hello")
    (let ((log (ordo-session-native-log s)))
      (should (= (file-modes log) #o600))
      (should (= (file-modes (file-name-directory log)) #o700)))))

(ert-deftest anr-a-call-without-an-id-is-not-repaired ()
  (anl-with (s _server nil)
    (anr-write-log
     s '(:message (:role "user" :content "go"))
     '(:message (:role "assistant" :content :null
                 :tool_calls [(:type "function" :function (:name "read" :arguments "{}"))
                              (:id "c2" :type "function"
                               :function (:name "read" :arguments "{}"))])))
    (let ((history (cdr (ordo-native-log-read (ordo-session-native-log s)))))
      (should (equal (mapcar (lambda (m) (plist-get m :tool_call_id))
                             (cl-remove-if-not (lambda (m) (equal (plist-get m :role) "tool"))
                                               history))
                     '("c2"))))))

(ert-deftest anr-a-malformed-line-is-skipped ()
  (anl-with (s _server nil)
    (anr-write-log s '(:message (:role "user" :content "one"))
                   "{not json"
                   "[1,2]"
                   '(:message (:role "assistant" :content "two")))
    (let ((read (ordo-native-log-read (ordo-session-native-log s))))
      (should (equal (cdr read) '((:role "user" :content "one")
                                  (:role "assistant" :content "two"))))
      (should (= 2 (length (car read)))))))

(ert-deftest anr-a-compaction-replaces-the-older-history ()
  (anl-with (s _server nil)
    (anr-write-log s '(:message (:role "user" :content "u1"))
                   '(:message (:role "assistant" :content "a1"))
                   '(:compact 2 :summary "S")
                   '(:message (:role "user" :content "u2")))
    (let ((read (ordo-native-log-read (ordo-session-native-log s))))
      (should (equal (mapcar (lambda (r) (plist-get (plist-get r :message) :content)) (car read))
                     '("u1" "a1" "u2")))
      (should (equal (cdr read)
                     '((:role "user" :content "Summary of the earlier conversation:\n\nS")
                       (:role "user" :content "u2")))))))

(ert-deftest anr-a-half-written-line-spoils-only-itself ()
  (anl-with (s _server nil)
    (let ((file (ordo-session-native-log s)))
      (anr-write-log s '(:message (:role "user" :content "kept é")))
      ;; A crash mid-write leaves a line with no end.
      (write-region "{\"message\":{\"ro" nil file t 'silent)
      (ordo-native--append s '(:role "user" :content "next"))
      (should (equal (cdr (ordo-native-log-read file))
                     '((:role "user" :content "kept é") (:role "user" :content "next")))))))

(ert-deftest anr-a-failed-log-write-is-one-notice ()
  (anl-with (s _server nil)
    ;; A file where the log's directory should be.
    (with-temp-file (expand-file-name ".native" ordo-session-directory) (insert "x"))
    (anl-turn s "one")
    (anl-turn s "two")
    (should (= 1 (cl-count-if (lambda (e) (and (eq (plist-get e :type) 'notice)
                                               (string-match-p "message log" (plist-get e :text))))
                              (ordo-session-entries s))))
    (should (equal (ordo-session-stop-reason s) "end_turn"))))

(ert-deftest anr-resume-enters-through-starting ()
  (anl-with (s _server anr-read-turn)
    (anl-file "a.el")
    (anl-turn s "read it")
    (ordo-session-end s)
    (let ((statuses nil) (refused 0))
      (push (lambda (s2 event _e) (when (eq event 'status-changed)
                                    (push (ordo-session-status s2) statuses)))
            ordo-session-events-functions)
      (advice-add 'ordo-session-set-status :around
                  (lambda (f &rest args) (or (apply f args) (progn (cl-incf refused) nil)))
                  '((name . anr-refused)))
      (unwind-protect (anr-resume s)
        (advice-remove 'ordo-session-set-status 'anr-refused))
      (should (equal (reverse statuses) '(starting idle)))
      (should (= refused 0)))))

(ert-deftest anr-resume-without-a-log-says-so ()
  (anl-with (s server nil)
    (ordo-session-end s)
    (setf (ordo-session-stale s) t)      ; as loaded from storage
    (anr-resume s)
    (should (cl-find-if (lambda (e) (and (eq (plist-get e :type) 'notice)
                                         (string-match-p "message log" (plist-get e :text))))
                        (ordo-session-entries s)))
    (should (eq (ordo-session-status s) 'idle))
    (should (ordo-session-stale s))
    (anl-turn s "hello")
    (should (equal (mapcar (lambda (m) (plist-get m :role)) (anl-messages server 0))
                   '("system" "user")))))

(ert-deftest anr-an-adopted-transcript-without-a-log-is-read-only ()
  (anl-with (s _server nil)
    (ordo-session-end s)
    (ordo-session-save s)
    (setf (ordo-session-stale s) t)
    (setf (ordo-session-backend-id s) nil)
    (save-window-excursion
      (unwind-protect
          (progn
            (ordo-backend-resume (ordo-session-backend s) s)
            (should (eq (ordo-session-status s) 'done))
            (should (get-file-buffer (ordo-session-file s)))
            (should (cl-find-if (lambda (e) (eq (plist-get e :type) 'notice))
                                (ordo-session-entries s))))
        (when-let* ((b (get-file-buffer (ordo-session-file s)))) (kill-buffer b))))))

(ert-deftest anr-resume-forgets-always-and-takes-the-default-mode ()
  ;; Ruling: an `always' answer is for the run it was given in.
  (let ((ordo-session-default-modes '(("fake" . "edit"))))
    (anl-with (s _server nil)
      (ordo-session-set-mode s "auto")
      (ordo-native-tools--allow-always s "shell")
      (ordo-session-end s)
      (anr-resume s)
      (should (equal (ordo-native-tools--mode s) "edit"))
      (should (equal (plist-get (ordo-session-modes s) :currentModeId) "edit"))
      (should-not (ordo-native-tools--always s)))))

;;;; Instructions, and the window (Task 8)

(defun ani-write (file text)
  "Write TEXT to FILE."
  (with-temp-file file (insert text)))

(defun ani-system (server)
  "Return the system message text of SERVER's first chat request."
  (plist-get (car (anl-messages server 0)) :content))

(defmacro ani-with-global (spec &rest body)
  "Run BODY with `ordo-native-global-instructions' a temp file, as SPEC (VAR TEXT)."
  (declare (indent 1))
  `(let* ((,(car spec) (make-temp-file "ordo-global" nil ".md" ,(cadr spec)))
          (ordo-native-global-instructions ,(car spec)))
     (unwind-protect (progn ,@body) (delete-file ,(car spec)))))

(ert-deftest anl-the-system-prompt-has-ordo-global-then-project ()
  (ani-with-global (global "GLOBAL rules")
    (anl-with (s server nil)
      (ani-write (expand-file-name "AGENTS.md" fake-openai-project) "PROJECT rules")
      ;; Built at start and at resume, so a new AGENTS.md waits for a resume.
      (ordo-session-end s)
      (ordo-backend-resume (ordo-session-backend s) s)
      (anl-idle s)
      (anl-turn s "hello")
      (let* ((text (ani-system server))
             (ordo (string-search "coding agent" text))
             (g (string-search "GLOBAL rules" text))
             (p (string-search "PROJECT rules" text)))
        (should (and ordo g p (< ordo g p)))
        (should (string-search fake-openai-project text))
        (should (string-search (abbreviate-file-name global) text))
        (should (string-search "AGENTS.md" text)))
      ;; The system message is rebuilt, never logged.
      (should-not (member "system" (anr-roles (anr-log-lines s)))))))

(ert-deftest anl-agents-md-wins-over-claude-md ()
  (anl-with (s server nil)
    (ani-write (expand-file-name "AGENTS.md" fake-openai-project) "FROM AGENTS")
    (ani-write (expand-file-name "CLAUDE.md" fake-openai-project) "FROM CLAUDE")
    (should (string-search "FROM AGENTS" (ordo-native-system-prompt s)))
    (should-not (string-search "FROM CLAUDE" (ordo-native-system-prompt s)))
    (delete-file (expand-file-name "AGENTS.md" fake-openai-project))
    (should (string-search "FROM CLAUDE" (ordo-native-system-prompt s)))
    (ignore server)))

(ert-deftest anl-missing-instruction-files-are-skipped ()
  (let ((ordo-native-global-instructions "/nonexistent/ordo-rules.md"))
    (anl-with (s server nil)
      (anl-turn s "hello")
      (let ((text (ani-system server)))
        (should (string-search "coding agent" text))
        (should-not (string-search "ordo-rules" text))
        (should-not (string-search "Instructions from" text))))))

(ert-deftest anl-instructions-that-do-not-fit-stop-the-turn ()
  (ani-with-global (_global (make-string 4000 ?x))
    (anl-with (s server '(:props (:n_ctx 500)))
      (ordo-test-wait-until (lambda () (eql 500 (ordo-native--state s :window))))
      ;; The turn ends before any request, so it is never seen working.
      (ordo-session-send s "hello")
      (should-not (fake-openai-requests server))
      (let ((notice (ordo-session-last-entry s 'notice)))
        (should (plist-get notice :error))
        (should (string-match-p
                 "instructions and tools alone need [0-9]+ tokens of a 500-token window"
                 (plist-get notice :text))))
      (should (eq (ordo-session-status s) 'idle))
      (should (equal (ordo-session-stop-reason s) "error")))))

(ert-deftest anl-the-window-comes-from-the-server ()
  (let ((reply '((:text "a") (:usage (:prompt_tokens 1 :completion_tokens 1)) (:finish "stop"))))
    (anl-with (s _server `(:props (:n_ctx 4096) :replies (,reply)))
      (ordo-test-wait-until (lambda () (eql 4096 (ordo-native--state s :window))))
      (anl-turn s "hello")
      (should (= 4096 (plist-get (ordo-session-usage-summary s) :size))))
    (anl-with (s _server `(:replies (,reply)))
      (anl-turn s "hello")
      (should (= 8192 (plist-get (ordo-session-usage-summary s) :size))))))

;;;; Task 8 review fixes

(defun ani-resume (s)
  "End S and resume it, so its system message is built again."
  (ordo-session-end s)
  (ordo-backend-resume (ordo-session-backend s) s)
  (anl-idle s))

(ert-deftest anl-an-agents-md-that-is-not-utf-8-still-works ()
  (anl-with (s server nil)
    (let ((coding-system-for-write 'no-conversion))
      (write-region (unibyte-string ?a #x80 #x81 #xc3) nil
                    (expand-file-name "AGENTS.md" fake-openai-project) nil 'silent))
    (ani-resume s)
    (anl-turn s "hello")
    (should (equal (ordo-session-stop-reason s) "end_turn"))
    (should (string-search "a\uFFFD" (ani-system server)))))

(ert-deftest anl-an-error-sizing-the-request-fails-the-turn ()
  (anl-with (s server nil)
    (cl-letf (((symbol-function 'ordo-native--fixed-size)
               (lambda (_s) (error "Sizing broke"))))
      (ordo-session-send s "hello")
      (anl-idle s))
    (should-not (fake-openai-requests server))
    (should (equal (ordo-session-stop-reason s) "error"))
    (should-not (ordo-native--state s :turn))
    (should (string-match-p "The model request failed: Sizing broke"
                            (plist-get (ordo-session-last-entry s 'notice) :text)))))

(ert-deftest anl-a-project-instruction-file-linked-out-is-skipped ()
  (let ((secret (make-temp-file "ordo-secret" nil nil "SECRET KEY")))
    (unwind-protect
        (anl-with (s _server nil)
          (make-symbolic-link secret (expand-file-name "AGENTS.md" fake-openai-project))
          (ani-write (expand-file-name "CLAUDE.md" fake-openai-project) "FROM CLAUDE")
          (let ((text (ordo-native-system-prompt s)))
            (should-not (string-search "SECRET" text))
            (should (string-search "FROM CLAUDE" text)))
          (should (string-match-p "AGENTS.md"
                                  (plist-get (ordo-session-last-entry s 'notice) :text))))
      (delete-file secret))))

(ert-deftest anl-a-project-instruction-file-linked-inside-is-read ()
  (anl-with (s _server nil)
    (anl-file "docs/rules.md" "LINKED RULES")
    (make-symbolic-link "docs/rules.md" (expand-file-name "AGENTS.md" fake-openai-project))
    (should (string-search "LINKED RULES" (ordo-native-system-prompt s)))))

(ert-deftest anl-a-long-instruction-file-is-cut ()
  (anl-with (s _server nil)
    (ani-write (expand-file-name "AGENTS.md" fake-openai-project)
               (concat (make-string 40000 ?x) "TAIL"))
    (let ((text (ordo-native-system-prompt s)))
      (should-not (string-search "TAIL" text))
      (should (string-match-p "AGENTS.md (cut to its first [0-9]+ of 40004 bytes)" text))
      (should (< (length text) 40000)))))

;;;; Compaction (Task 9)

(defun anc-fit-window (s budget)
  "Give S a window whose 80 % leaves BUDGET tokens of history; return it."
  (let ((window (ceiling (+ (ordo-native--fixed-size s) budget) 0.8)))
    (ordo-native--put s :window window)
    window))

(defun anc-summary-requests (server)
  "Return SERVER's chat requests that carry no tools: the summary requests."
  (cl-remove-if (lambda (body) (plist-get body :tools)) (fake-openai-requests server)))

(defun anc-text (body)
  "Return BODY's messages as one string."
  (mapconcat (lambda (m) (format "%s" (plist-get m :content))) (plist-get body :messages) "\n"))

(defconst anc-file-text
  (mapconcat (lambda (i) (format "line %d of the file, with some words in it" i))
             (number-sequence 1 20) "\n")
  "About 900 characters, read by the compaction tests.")

(defconst anc-big (concat (make-string 3500 ?z) " EARLY")
  "A message of about 1,180 tokens: enough to be worth compacting.")

(defun anc-read (id)
  "Return a reply that reads small.txt as call ID."
  (anl-tools-reply (list id "read" "{\"path\":\"small.txt\"}")))

(defun anc-start (s &rest records)
  "End S, give it a log of RECORDS (default a big prompt and a reply), resume it."
  (ordo-session-end s)
  (apply #'anr-write-log s (or records
                               (list (list :message (list :role "user" :content anc-big))
                                     '(:message (:role "assistant" :content "noted")))))
  (anr-resume s)
  (anl-file "small.txt" anc-file-text))

(defun anc-scenario (summary-steps &rest more)
  "Return a scenario: a read, then SUMMARY-STEPS for the summary, then MORE."
  `(:replies (,(append (butlast (anc-read "c1"))
                       '((:usage (:prompt_tokens 100 :completion_tokens 10))
                         (:finish "tool_calls")))
              ,summary-steps
              ,@more)))

(defmacro anc-compacted (spec &rest body)
  "Run BODY after a turn that compacts once, as SPEC (S SERVER) says.
The log holds a big prompt and its reply; the turn's read pushes the
request past 80 % of the window, and the older part is that history."
  (declare (indent 1))
  `(anl-with (,(car spec) ,(cadr spec)
              (anc-scenario '((:text "SUMMARY-TEXT")
                              (:usage (:prompt_tokens 900 :completion_tokens 50 :cost 0.01))
                              (:finish "stop"))
                            '((:text "second done") (:finish "stop"))))
     (anc-start ,(car spec))
     (anc-fit-window ,(car spec) 1300)
     (anl-turn ,(car spec) "read it")
     ,@body))

;;;; Slash commands

(ert-deftest anl-a-native-session-offers-its-commands ()
  (anl-with (s _server nil)
    (should (equal (mapcar (lambda (c) (plist-get c :name)) (ordo-session-commands s))
                   '("rename" "compact")))))

(ert-deftest anl-rename-names-the-session-and-asks-no-model ()
  (anl-with (s server nil)
    (ordo-session-send s "/rename  Kill  key ")
    (should (equal (ordo-session-title s) "Kill key"))
    (should (eq (ordo-session-status s) 'idle))
    (ordo-session-send s "/rename")
    (should (equal (ordo-session-title s) "Kill key"))
    (should (string-search "/rename TITLE"
                           (plist-get (ordo-session-last-entry s 'notice) :text)))
    (accept-process-output nil 0.1)
    (should-not (fake-openai-requests server))
    ;; A command is not part of the conversation, and only an exact name is one.
    (anl-turn s "/renamed files are where?")
    (should (equal (mapcar (lambda (m) (plist-get m :content)) (cdr (anl-messages server 0)))
                   '("/renamed files are where?")))))

(ert-deftest anl-a-queued-command-is-sent-alone ()
  (anl-with (s server nil)
    (setf (ordo-session-status s) 'working)
    (dolist (text '("first" "second" "/rename foo" "fix the tests"))
      (ordo-session-send s text))
    (ordo-session-turn-ended s "end_turn")
    (ordo-test-wait-until (lambda () (= 2 (length (fake-openai-requests server)))))
    (anl-idle s)
    (should (equal (ordo-session-title s) "foo"))
    (should-not (ordo-session-queue s))
    (should (equal (mapcar (lambda (e) (plist-get e :text))
                           (cl-remove 'user (ordo-session-entries s) :test-not #'eq
                                      :key (lambda (e) (plist-get e :type))))
                   '("first\n\nsecond" "/rename foo" "fix the tests")))))

(ert-deftest anl-a-rename-that-cannot-be-saved-ends-its-turn ()
  (anl-with (s _server nil)
    (cl-letf (((symbol-function 'ordo-session-save)
               (lambda (_s) (error "Database is locked"))))
      (ordo-session-send s "/rename foo"))
    (should (eq (ordo-session-status s) 'idle))
    (should (string-search "Database is locked"
                           (plist-get (ordo-session-last-entry s 'notice) :text)))))

(ert-deftest anl-a-bare-command-does-not-name-the-session ()
  (anl-with (s _server nil)
    (let ((dir (file-name-nondirectory (directory-file-name (ordo-session-project s))))
          (ordo-session-events-functions (list #'ordo-session--name-from-prompt)))
      (setf (ordo-session-title s) dir)
      (ordo-session-send s "/compact")
      (should (equal (ordo-session-title s) dir))
      (anl-turn s "Fix the pane")
      (should (equal (ordo-session-title s) "Fix the pane")))))

(ert-deftest anl-steering-after-a-compact-is-an-ordinary-turn ()
  (anl-with (s server '(:replies (((:pause 0.3) (:text "SUMMARY-TEXT") (:finish "stop"))
                                  ((:text "steered") (:finish "stop")))))
    (anc-start s)
    (ordo-session-send s "/compact")
    (ordo-session-steer s "do X")
    (anl-idle s)
    (should (= 2 (length (fake-openai-requests server))))
    (should (equal (plist-get (ordo-session-last-entry s 'agent) :text) "steered"))
    (should-not (ordo-native--state s :compact-turn))))

(ert-deftest anr-a-blank-session-resumes-as-new ()
  (anl-with (s _server nil)
    (ordo-session-end s)
    (anr-resume s)
    (should (eq (ordo-session-status s) 'idle))
    (should (ordo-session-blank-p s))))

(ert-deftest anl-compact-on-a-short-conversation-says-so ()
  (anl-with (s server nil)
    (ordo-session-send s "/compact")
    (should (eq (ordo-session-status s) 'idle))
    (should (string-search "too short" (plist-get (ordo-session-last-entry s 'notice) :text)))
    (should-not (ordo-native--state s :turn))
    (should-not (fake-openai-requests server))))

(ert-deftest anl-compact-summarizes-and-sends-nothing-more ()
  (anl-with (s server '(:replies (((:text "SUMMARY-TEXT") (:finish "stop")))))
    (anc-start s)
    (anl-turn s "/compact")
    (should (= 1 (length (fake-openai-requests server))))
    (should (string-prefix-p "Compacted 1 earlier"
                             (plist-get (ordo-session-last-entry s 'notice) :text)))
    (should (equal (ordo-session-stop-reason s) "end_turn"))
    (should-not (ordo-native--state s :turn))
    (should-not (string-search "/compact" (anc-messages-text s)))))

(ert-deftest anl-a-failed-compact-sends-no-request-after-its-trim ()
  (anl-with (s server '(:replies (((:text "HALF") (:finish "length")))))
    (anc-start s
               (list :message (list :role "user" :content anc-big))
               '(:message (:role "assistant" :content :null
                           :tool_calls [(:id "old" :type "function"
                                         :function (:name "read" :arguments "{}"))]))
               `(:message (:role "tool" :tool_call_id "old" :content ,(make-string 300 ?o)))
               '(:message (:role "assistant" :content "noted")))
    (anl-turn s "/compact")
    (should (= 1 (length (fake-openai-requests server))))
    (should (string-search "trimmed instead"
                           (plist-get (ordo-session-last-entry s 'notice) :text)))
    (should-not (ordo-native--state s :turn))))

(defun anc-messages-text (s)
  "Return S's API messages and its log as one string."
  (concat (format "%S" (ordo-native--state s :messages))
          (with-temp-buffer (insert-file-contents (ordo-session-native-log s)) (buffer-string))))

(ert-deftest anl-a-long-history-is-compacted-before-the-request ()
  (anc-compacted (s server)
    (should (= 3 (length (fake-openai-requests server))))
    (should (= 1 (length (anc-summary-requests server))))
    (let* ((summary (car (anc-summary-requests server)))
           (after (anl-messages server 2)))
      (should (equal (plist-get (plist-get summary :reasoning) :enabled) :false))
      (should (string-search "EARLY" (anc-text summary)))
      (should (equal (mapcar (lambda (m) (plist-get m :role)) after)
                     '("system" "user" "assistant" "tool")))
      (should (equal (plist-get (nth 1 after) :content)
                     "Summary of the earlier conversation:\n\nSUMMARY-TEXT"))
      (should (equal (plist-get (car (plist-get (nth 2 after) :tool_calls)) :id) "c1")))
    (should (string-match-p "\\`Compacted 3 earlier messages into a summary ([0-9]+ → [0-9]+ tokens)"
                            (plist-get (ordo-session-last-entry s 'notice) :text)))
    (should (cl-find-if (lambda (r) (equal (plist-get r :compact) 3)) (anr-log-lines s)))
    (should (equal (plist-get (ordo-session-last-entry s 'agent) :text) "second done"))
    (should (equal (ordo-session-stop-reason s) "end_turn"))))

(ert-deftest anl-a-window-answer-during-a-summary-keeps-its-system-message ()
  ;; /props answers while the summary runs; the rebuilt system message,
  ;; which reads the instruction file again, is the one sent after it.
  (anl-with (s server (append (anc-scenario '((:pause 1.5) (:text "SUMMARY-TEXT")
                                              (:finish "stop"))
                                            '((:text "second done") (:finish "stop")))
                              '(:props (:n_ctx 100000) :props-delay 0.5)))
    (ani-write (expand-file-name "CLAUDE.md" fake-openai-project) "OLD-RULES")
    (anc-start s)
    (ani-write (expand-file-name "CLAUDE.md" fake-openai-project) "NEW-RULES")
    (anc-fit-window s 1300)
    (anl-turn s "read it")
    (should (= 1 (length (anc-summary-requests server))))
    (should (eql 100000 (ordo-native--state s :window)))
    (let ((system (plist-get (car (anl-messages server 2)) :content)))
      (should (string-search "NEW-RULES" system))
      (should-not (string-search "OLD-RULES" system)))))

(ert-deftest anl-a-summary-adds-its-cost-only ()
  (anc-compacted (s _server)
    (let ((summary (ordo-session-usage-summary s)))
      (should (= (plist-get summary :used) 110))
      (should (< (abs (- (plist-get summary :cost) 0.01)) 1e-9)))))

(ert-deftest anr-resume-after-compaction-sends-the-summary ()
  (anc-compacted (s server)
    (ordo-session-end s)
    (anr-resume s)
    (anl-turn s "after")
    (let ((messages (anl-messages server 3)))
      (should (equal (plist-get (nth 1 messages) :content)
                     "Summary of the earlier conversation:\n\nSUMMARY-TEXT"))
      (should (equal (plist-get (car (last messages)) :content) "after")))
    (should (equal (mapcar (lambda (e) (plist-get e :text))
                           (cl-remove-if-not (lambda (e) (eq (plist-get e :type) 'user))
                                             (ordo-session-entries s)))
                   (list anc-big "read it" "after")))))

(ert-deftest anl-history-bigger-than-the-window-is-summarized-in-pieces ()
  (ani-with-global (_global "GLOBALRULES-XYZ")
    (anl-with (s server '(:replies (((:text "S1") (:finish "stop"))
                                    ((:text "S2") (:finish "stop"))
                                    ((:text "S3") (:finish "stop"))
                                    ((:text "ALL") (:finish "stop"))
                                    ((:text "ok") (:finish "stop")))))
      (ordo-session-end s)
      (apply #'anr-write-log s
             (cl-loop for i below 9
                      collect (list :message
                                    (list :role (if (cl-evenp i) "user" "assistant")
                                          :content (format "%d %s" i (make-string 1500 ?y))))))
      (anr-resume s)
      ;; Each message is about 505 tokens, and a piece at most half the
      ;; window, so the 8 older messages go in pieces of 3, 3 and 2.
      (let ((window 3500))
        (ordo-native--put s :window window)
        (anl-turn s "go")
        (let ((summaries (anc-summary-requests server)))
          (should (= 4 (length summaries)))
          (should (string-search "S1" (anc-text (nth 3 summaries))))
          (should (string-search "S3" (anc-text (nth 3 summaries))))
          (dolist (body summaries)
            (should (< (/ (length (json-encode body)) 3) window))
            ;; Review: the instructions are never summarized.
            (should-not (string-search "GLOBALRULES-XYZ" (anc-text body)))))
        (should (equal (plist-get (nth 1 (anl-messages server 4)) :content)
                       "Summary of the earlier conversation:\n\nALL"))))))

(ert-deftest anl-the-instructions-are-never-in-a-summary ()
  (ani-with-global (_global "GLOBALRULES-XYZ")
    (anc-compacted (s server)
      (should (anc-summary-requests server))
      (dolist (body (anc-summary-requests server))
        (should-not (string-search "GLOBALRULES-XYZ" (anc-text body))))
      (ignore s))))

(defun anc-trimmed-instead-p (s)
  "Non-nil when S's summary failed and the turn went on after a trim (R2.7).
Nothing the summary streamed is kept, no compaction is logged, the first
message and the current prompt are still sent, and a trim is logged."
  (let ((lines (anr-log-lines s))
        (messages (format "%S" (ordo-native--state s :messages))))
    (and (equal (ordo-session-stop-reason s) "end_turn")
         (eq (ordo-session-status s) 'idle)
         (not (cl-find-if (lambda (r) (plist-get r :compact)) lines))
         (cl-find-if (lambda (r) (plist-get r :trim)) lines)
         (not (string-search "HALF" (anc-messages-text s)))
         (string-search "EARLY" messages)
         (string-search "read it" messages)
         (anl-all-calls-answered-p (cdr (ordo-native--state s :messages))))))

(defmacro anc-failing (summary-steps)
  "Run a turn whose summary request plays SUMMARY-STEPS; check it trimmed instead."
  `(anl-with (s server (anc-scenario ,summary-steps '((:text "went on") (:finish "stop"))))
     ;; A small old result and a reply: a trim of them falls short, so
     ;; the summary is asked for, and they are what the fallback trims.
     (anc-start s
                (list :message (list :role "user" :content anc-big))
                '(:message (:role "assistant" :content :null
                            :tool_calls [(:id "old" :type "function"
                                          :function (:name "read" :arguments "{}"))]))
                `(:message (:role "tool" :tool_call_id "old" :content ,(make-string 300 ?o)))
                '(:message (:role "assistant" :content "noted")))
     (anc-fit-window s 1300)
     (ordo-session-send s "read it")
     (anl-idle s)
     (should (= 3 (length (fake-openai-requests server))))
     (should (= 1 (length (anc-summary-requests server))))
     (should (anc-trimmed-instead-p s))
     (should (cl-find-if (lambda (e) (and (eq (plist-get e :type) 'notice)
                                          (string-match-p "trimmed instead" (plist-get e :text))))
                         (ordo-session-entries s)))
     ;; R2.5 after a trim that collapsed: a resume sends the same history.
     (let ((live (cdr (ordo-native--state s :messages))))
       (should (cl-find-if (lambda (m) (ordo-native-context--marked m)) live))
       (ordo-session-end s)
       (anr-resume s)
       (should (equal (cdr (ordo-native--state s :messages)) live)))))

(ert-deftest anl-a-failed-summary-trims-and-goes-on ()
  (anc-failing '((:http 500 "{\"error\":{\"message\":\"summary broke\"}}"))))

(ert-deftest anl-a-summary-that-dies-mid-text-trims-and-goes-on ()
  (anc-failing '((:text "HALF a summ") (:drop))))

(ert-deftest anl-an-empty-summary-trims-and-goes-on ()
  (anc-failing '((:text "   ") (:finish "stop"))))

(ert-deftest anl-a-truncated-summary-trims-and-goes-on ()
  (anc-failing '((:text "HALF a summary") (:finish "length"))))

(ert-deftest anl-a-failed-summary-with-nothing-to-trim-ends-the-turn ()
  ;; R2.7's other branch: a big first prompt and a reply cannot be
  ;; trimmed, so the turn ends with the history unchanged.
  (anl-with (s server (anc-scenario '((:http 500 "{\"error\":{\"message\":\"summary broke\"}}"))))
    (anc-start s)
    (anc-fit-window s 1300)
    (ordo-session-send s "read it")
    (anl-idle s)
    (should (= 2 (length (fake-openai-requests server))))
    (should (equal (ordo-session-stop-reason s) "error"))
    (should-not (cl-find-if (lambda (r) (or (plist-get r :trim) (plist-get r :compact)))
                            (anr-log-lines s)))
    (should (string-search "EARLY" (format "%S" (ordo-native--state s :messages))))
    (should (anl-all-calls-answered-p (cdr (ordo-native--state s :messages))))))

(ert-deftest anl-a-call-id-is-unique-across-the-history ()
  ;; Review: a provider that names every call call-1 still gets one id
  ;; per call in the history, so a trim and `history' find the right one.
  (anl-with (s _server `(:replies (,(anl-tools-reply '("call-1" "read" "{\"path\":\"a.el\"}"))
                                    ((:text "one") (:finish "stop"))
                                    ,(anl-tools-reply '("call-1" "read" "{\"path\":\"a.el\"}"))
                                    ((:text "two") (:finish "stop")))))
    (anl-file "a.el")
    (anl-turn s "first")
    (anl-turn s "second")
    (let ((ids (mapcar #'car (anl-tool-results (ordo-native--state s :messages)))))
      (should (= 2 (length ids)))
      (should (= 2 (length (delete-dups (copy-sequence ids))))))))

(ert-deftest anl-history-returns-the-newest-result-of-a-reused-id ()
  ;; Review: a provider that names every call call_0, with a compaction
  ;; between, leaves two results of call_0 in the log; the one a cut
  ;; line or stub in context points at is the newest.
  (anl-with (s _server nil)
    (anr-write-log s
                   '(:message (:role "tool" :tool_call_id "call_0" :content "cut") :full "TURN ONE")
                   '(:compact 1 :summary "earlier")
                   '(:message (:role "tool" :tool_call_id "call_0" :content "cut") :full "TURN TWO"))
    (should (string-prefix-p "TURN TWO" (car (ordo-native-history s '(:call_id "call_0") 1000))))))

(ert-deftest anl-a-history-page-stays-under-the-cap ()
  ;; Review, R3.2: the footer fits inside the page's limit.
  (anl-with (s _server nil)
    (anr-write-log s `(:message (:role "tool" :tool_call_id "c1" :content "cut")
                       :full ,(make-string 100000 ?f)))
    (should (<= (length (car (ordo-native-history s '(:call_id "c1") ordo-native-result-cap)))
                ordo-native-result-cap))))

(ert-deftest anl-a-trim-that-is-enough-sends-no-summary ()
  ;; R2.1 and R2.4: old tool results alone exceed the threshold, so the
  ;; trim stubs them and no summary request is made.
  (anl-with (s server '(:replies (((:text "ok") (:finish "stop")))))
    (anc-start s
               '(:message (:role "user" :content "first"))
               `(:message (:role "assistant" :content :null
                           :tool_calls [(:id "old" :type "function"
                                         :function (:name "read" :arguments "{}"))]))
               `(:message (:role "tool" :tool_call_id "old" :content ,anc-big))
               '(:message (:role "assistant" :content "read")))
    (anc-fit-window s 1000)
    (anl-turn s "go on")
    (should (= 1 (length (fake-openai-requests server))))
    (should-not (anc-summary-requests server))
    (should-not (string-search "EARLY" (format "%S" (anl-messages server 0))))
    (should (string-match-p "history with call_id \"old\""
                            (cdr (assoc "old" (anl-tool-results (anl-messages server 0))))))
    (should (cl-find-if (lambda (r) (plist-get r :trim)) (anr-log-lines s)))
    ;; R2.5: a resume rebuilds the history the live session sent.
    (let ((live (cdr (ordo-native--state s :messages))))
      (ordo-session-end s)
      (anr-resume s)
      (should (equal (cdr (ordo-native--state s :messages)) live)))))

(ert-deftest anl-cancel-during-a-summary-stops-it ()
  (anl-with (s server (anc-scenario '((:pause 2) (:text "LATE") (:finish "stop"))))
    (anc-start s)
    (anc-fit-window s 1300)
    (ordo-session-send s "read it")
    (ordo-test-wait-until (lambda () (anc-summary-requests server)))
    (ordo-session-cancel s)
    (anl-idle s)
    (should (equal (ordo-session-stop-reason s) "cancelled"))
    (should-not (ordo-native--state s :request))
    (should-not (cl-find-if (lambda (r) (plist-get r :compact)) (anr-log-lines s)))
    (should (anl-all-calls-answered-p (cdr (ordo-native--state s :messages))))))

(ert-deftest anl-a-newest-reply-too-big-for-the-window-stops-the-turn ()
  ;; The older part is only the prompt, not worth a summary, so nothing is
  ;; compacted and the request is refused.
  (anl-with (s server `(:replies (,(anl-tools-reply '("c1" "read" "{\"path\":\"big.txt\"}")))))
    (anl-file "big.txt" (concat anc-file-text "\n" anc-file-text "\n" anc-file-text))
    (let ((window (anc-fit-window s 40)))
      (anl-turn s "read it")
      (should (= 1 (length (fake-openai-requests server))))
      (should-not (anc-summary-requests server))
      (should (equal (ordo-session-stop-reason s) "error"))
      (should (string-match-p (format "of a %d-token window" window)
                              (plist-get (ordo-session-last-entry s 'notice) :text))))))

(ert-deftest anl-a-large-kept-part-is-compacted-at-most-once ()
  ;; The history is only an earlier summary, and the prompt alone passes
  ;; 80 %: re-summarizing that summary each round would shrink nothing.
  (anl-with (s server `(:replies (,(anc-read "c1")
                                  ((:text "S1") (:finish "stop"))
                                  ,(anc-read "c2")
                                  ,(anc-read "c3")
                                  ((:text "done") (:finish "stop")))))
    (anc-start s '(:message (:role "user" :content "early"))
               '(:message (:role "assistant" :content "fine"))
               '(:compact 2 :summary "OLD SUMMARY"))
    (anc-fit-window s 1000)
    (anl-turn s anc-big)
    (should (<= (length (anc-summary-requests server)) 1))
    (should (= 5 (length (fake-openai-requests server))))
    (should (equal (plist-get (ordo-session-last-entry s 'agent) :text) "done"))))

(ert-deftest anl-the-instruction-cap-follows-the-window-the-server-reports ()
  (anl-with (s _server '(:props (:n_ctx 20000)))
    (let ((secret (make-temp-file "ordo-secret" nil nil "SECRET")))
      (make-symbolic-link secret (expand-file-name "AGENTS.md" fake-openai-project)))
    (ani-write (expand-file-name "CLAUDE.md" fake-openai-project)
               (concat (make-string 40000 ?x) "TAIL"))
    (ordo-session-end s)
    (ordo-backend-resume (ordo-session-backend s) s)
    (anl-idle s)
    (ordo-test-wait-until (lambda () (eql 20000 (ordo-native--state s :window))))
    (let ((system (plist-get (car (ordo-native--state s :messages)) :content)))
      (should (string-search "TAIL" system))
      (should-not (string-search "(cut to" system)))
    ;; Rebuilding does not report the linked AGENTS.md a second time.
    (should (= 1 (cl-count-if (lambda (e) (string-match-p "leads outside"
                                                          (or (plist-get e :text) "")))
                              (ordo-session-entries s))))))

;;; Ending releases the run

(ert-deftest anl-ending-clears-the-run-s-state ()
  (anl-with (s _server '(:replies (((:text "ok") (:finish "stop")))))
    (anl-turn s "hello")
    (should (ordo-native--state s :messages))
    (ordo-session-end s)
    (should-not (ordo-session-state s))))

(ert-deftest anl-a-prompt-to-an-ended-session-is-refused ()
  "Its state went at the end, so the prompt must not reach the backend."
  (anl-with (s server '(:replies (((:text "ok") (:finish "stop")))))
    (anl-turn s "hello")
    (ordo-session-end s)
    (should-error (ordo-session-send s "again") :type 'user-error)
    (should-not (ordo-session-entries s))
    (should (eq (ordo-session-status s) 'done))
    (should (= 1 (length (fake-openai-requests server))))))

(ert-deftest anr-an-ended-session-resumes-in-the-same-emacs ()
  "Its entries went at the end, and the message log brings them back."
  (anl-with (s _server anr-read-turn)
    (anl-file "a.el")
    (anl-turn s "read it")
    (ordo-session-end s)
    (should-not (ordo-session-entries s))
    (anr-resume s)
    (should (equal (mapcar (lambda (e) (plist-get e :type)) (ordo-session-entries s))
                   '(user tool agent)))
    (should-not (ordo-session-stale s))
    (ordo-session-end s)))

(provide 'test-ordo-native)
;;; test-ordo-native.el ends here
