;;; test-ordo-native-api.el --- native loop: providers and keys -*- lexical-binding: t; -*-
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(add-to-list 'load-path (expand-file-name ".." (file-name-directory
                                                (or load-file-name buffer-file-name))))
(require 'ert)
(require 'ordo-native-api)
(require 'fake-openai-server)

(defmacro ana-with-key-file (contents &rest body)
  "Run BODY with `file' bound to a temporary JSON file holding CONTENTS."
  (declare (indent 1))
  `(let ((file (make-temp-file "ordo-key-" nil ".json" ,contents)))
     (unwind-protect (progn ,@body)
       (delete-file file))))

(ert-deftest ana-a-key-is-read-from-its-json-file ()
  (ana-with-key-file "{\"or\":{\"type\":\"api\",\"key\":\"SECRET\"}}"
    (should (equal (ordo-native-api-key
                    `(:name "or" :url "https://x/v1"
                      :key (:file ,file :path ("or" "key"))))
                   "SECRET"))))

(ert-deftest ana-a-missing-key-names-the-file-not-the-secret ()
  (ana-with-key-file "{\"or\":{\"type\":\"api\",\"key\":\"SECRET\"}}"
    (let ((msg (error-message-string
                (should-error
                 (ordo-native-api-key
                  `(:name "or" :url "https://x/v1"
                    :key (:file ,file :path ("or" "nokey"))))
                 :type 'user-error))))
      (should (string-match-p (regexp-quote file) msg))
      (should (string-match-p "nokey" msg))
      (should-not (string-match-p "SECRET" msg)))))

(ert-deftest ana-a-provider-without-a-key-has-none ()
  (should-not (ordo-native-api-key '(:name "gonk" :url "http://h/v1"))))

(ert-deftest ana-a-provider-is-found-by-name ()
  (let ((ordo-session-providers '(("g" :url "http://h/v1" :models ("m") :context 9))))
    (should (equal (ordo-native-api-provider "g")
                   '(:name "g" :url "http://h/v1" :key nil :models ("m") :context 9)))
    (should-not (ordo-native-api-provider "nope"))))

(ert-deftest ana-the-root-url-drops-v1 ()
  (should (equal (ordo-native-api--root-url '(:url "http://h:8080/v1")) "http://h:8080"))
  (should (equal (ordo-native-api--root-url '(:url "http://h:8080/v1/")) "http://h:8080")))

;;; The streaming client, against the fake server

(defun ana-chat (&optional provider body)
  "Send BODY to PROVIDER (default \"fake\") and record every callback.
Return a plist whose :calls holds (CALLBACK . ARG) newest first, and :proc
the curl process."
  (let* ((rec (list :calls nil))
         (note (lambda (name) (lambda (arg) (push (cons name arg) (plist-get rec :calls))))))
    (setf (plist-get rec :proc)
          (ordo-native-api-chat (or provider (ordo-native-api-provider "fake"))
                               (or body '(:model "m" :messages [(:role "user" :content "hi")]))
                               :on-text (funcall note 'text)
                               :on-reasoning (funcall note 'reasoning)
                               :on-done (funcall note 'done)
                               :on-error (funcall note 'error)))
    rec))

(defun ana-ended (rec)
  "Wait until REC's chat ends, and return (CALLBACK . ARG) of its end."
  (ordo-test-wait-until
   (lambda () (cl-find-if (lambda (c) (memq (car c) '(done error)))
                          (plist-get rec :calls)))))

(defun ana-reply (rec)
  "Wait until REC's chat calls ON-DONE, and return the reply."
  (let ((end (ana-ended rec)))
    (should (eq (car end) 'done))
    (cdr end)))

(ert-deftest ana-text-and-reasoning-stream-in-order ()
  (fake-openai-with (srv '(:replies (((:reasoning "r1") (:text "He") (:text "llo")
                                      (:finish "stop")))))
    (let* ((rec (ana-chat)) (reply (ana-reply rec)))
      (should (equal (reverse (cl-remove 'done (plist-get rec :calls) :key #'car))
                     '((reasoning . "r1") (text . "He") (text . "llo"))))
      (should (equal (plist-get reply :content) "Hello"))
      (should (equal (plist-get reply :reasoning) "r1"))
      (should (equal (plist-get reply :finish) "stop")))))

(ert-deftest ana-llama-reasoning-content-is-reasoning ()
  (fake-openai-with (srv '(:replies (((:split "{\"choices\":[{\"delta\":{\"reasoning_content\":\"é1\"}}]}")
                                      (:finish "stop")))))
    (should (equal (plist-get (ana-reply (ana-chat)) :reasoning) "é1"))))

(ert-deftest ana-a-delta-arrives-before-the-stream-ends ()
  (fake-openai-with (srv '(:replies (((:text "x") (:pause 1) (:finish "stop")))))
    (let ((rec (ana-chat)))
      (ordo-test-wait-until (lambda () (assq 'text (plist-get rec :calls))) 0.5)
      (should-not (assq 'done (plist-get rec :calls)))
      (ana-reply rec))))

(ert-deftest ana-a-tool-call-is-assembled-across-deltas ()
  (fake-openai-with (srv '(:replies (((:tool-call 0 "call-1" "read" "{\"pa")
                                      (:tool-call 0 nil nil "th\":\"a.el\"}")
                                      (:tool-call 1 nil "shell" "{}")
                                      (:finish "tool_calls")))))
    (let ((reply (ana-reply (ana-chat))))
      (should (equal (plist-get reply :tool-calls)
                     '((:id "call-1" :name "read" :arguments "{\"path\":\"a.el\"}")
                       (:id "call_1" :name "shell" :arguments "{}"))))
      (should (equal (plist-get reply :finish) "tool_calls")))))

(ert-deftest ana-a-character-split-across-chunks-decodes ()
  (fake-openai-with (srv '(:replies (((:split "{\"choices\":[{\"delta\":{\"content\":\"a—b\"}}]}")
                                      (:finish "stop")))))
    (should (equal (plist-get (ana-reply (ana-chat)) :content) "a—b"))))

(ert-deftest ana-usage-is-returned ()
  (fake-openai-with (srv '(:replies (((:text "x")
                                      (:usage (:prompt_tokens 10 :completion_tokens 5 :cost 0.001))
                                      (:finish "stop")))))
    (let ((usage (plist-get (ana-reply (ana-chat)) :usage)))
      (should (equal (plist-get usage :prompt_tokens) 10))
      (should (equal (plist-get usage :cost) 0.001)))))

(ert-deftest ana-the-request-carries-auth-and-stream ()
  (fake-openai-with (srv '(:replies (((:finish "stop")))))
    (ana-with-key-file "{\"or\":{\"key\":\"SECRET\"}}"
      (let ((provider (plist-put (copy-sequence (ordo-native-api-provider "fake"))
                                 :key `(:file ,file :path ("or" "key")))))
        (ana-reply (ana-chat provider))
        (let ((req (car (fake-openai-log srv)))
              (body (car (fake-openai-requests srv))))
          (should (equal (cdr (assoc "authorization" (plist-get req :headers)))
                         "Bearer SECRET"))
          (should (eq (plist-get body :stream) t))
          (should (equal (plist-get body :stream_options) '(:include_usage t)))
          (should (equal (plist-get body :model) "m")))))))

(ert-deftest ana-an-http-error-calls-on-error-with-the-message ()
  (fake-openai-with (srv '(:replies (((:http 500 "{\"error\":{\"message\":\"boom\"}}")))))
    (let* ((rec (ana-chat)) (end (ana-ended rec)))
      (should (eq (car end) 'error))
      (should (equal (plist-get (cdr end) :code) 500))
      (should (equal (plist-get (cdr end) :message) "boom"))
      (accept-process-output nil 0.2)
      (should-not (assq 'done (plist-get rec :calls))))))

(ert-deftest ana-a-dropped-stream-is-an-error-with-the-partial ()
  (fake-openai-with (srv '(:replies (((:text "par") (:drop)))))
    (let* ((rec (ana-chat)) (end (ana-ended rec)))
      (should (eq (car end) 'error))
      (should (equal (plist-get (plist-get (cdr end) :partial) :content) "par"))
      (accept-process-output nil 0.2)
      (should (= 1 (cl-count-if (lambda (c) (memq (car c) '(done error)))
                                (plist-get rec :calls)))))))

(ert-deftest ana-a-refused-connection-is-an-error ()
  (let* ((closed (make-network-process :name "ana-closed" :server t :service t
                                       :host "127.0.0.1" :family 'ipv4))
         (port (process-contact closed :service)))
    (delete-process closed)
    (let* ((rec (ana-chat (list :name "x" :url (format "http://127.0.0.1:%d/v1" port))))
           (end (ana-ended rec)))
      (should (eq (car end) 'error))
      (should (eq (plist-get (cdr end) :code) 'curl)))))

(ert-deftest ana-cancelling-calls-nothing ()
  (fake-openai-with (srv '(:replies (((:pause 1) (:text "x") (:finish "stop")))))
    (let ((rec (ana-chat)))
      (accept-process-output nil 0.2)
      (ordo-native-api-cancel (plist-get rec :proc))
      (let ((deadline (+ (float-time) 1.5)))
        (while (< (float-time) deadline) (accept-process-output nil 0.05)))
      (should-not (plist-get rec :calls)))))

(ert-deftest ana-cancelling-after-curl-exits-calls-nothing ()
  ;; curl has exited and `plz' has its answer queued on a timer.
  (fake-openai-with (srv '(:replies (((:text "x") (:finish "stop")))))
    (let ((rec (ana-chat)))
      ;; Cancel inside the sentinel: `plz' has queued its answer on a
      ;; timer that has not run yet.
      (add-function :after (process-sentinel (plist-get rec :proc))
                    (lambda (p _) (ordo-native-api-cancel p)))
      (ordo-test-wait-until (lambda () (not (process-live-p (plist-get rec :proc)))))
      (let ((deadline (+ (float-time) 0.5)))
        (while (< (float-time) deadline) (accept-process-output nil 0.05)))
      (should-not (cl-find-if (lambda (c) (memq (car c) '(done error)))
                              (plist-get rec :calls))))))

(ert-deftest ana-a-curl-killed-from-outside-is-an-error-once ()
  (fake-openai-with (srv '(:replies (((:text "x") (:pause 1) (:finish "stop")))))
    (let ((rec (ana-chat)))
      (ordo-test-wait-until (lambda () (assq 'text (plist-get rec :calls))) 0.5)
      (signal-process (plist-get rec :proc) 'SIGKILL)
      (let ((end (ana-ended rec)))
        (should (eq (car end) 'error))
        (should (equal (plist-get (plist-get (cdr end) :partial) :content) "x")))
      (let ((deadline (+ (float-time) 1.5)))
        (while (< (float-time) deadline) (accept-process-output nil 0.05)))
      (should (= 1 (cl-count-if (lambda (c) (memq (car c) '(done error)))
                                (plist-get rec :calls)))))))

(ert-deftest ana-an-error-chunk-in-the-stream-is-an-error ()
  (fake-openai-with (srv '(:replies (((:text "par")
                                      (:event "{\"error\":{\"code\":502,\"message\":\"overloaded\"}}")
                                      (:finish "stop")))))
    (let* ((rec (ana-chat)) (end (ana-ended rec)))
      (should (eq (car end) 'error))
      (should (equal (plist-get (cdr end) :code) 502))
      (should (equal (plist-get (cdr end) :message) "overloaded"))
      (should (equal (plist-get (plist-get (cdr end) :partial) :content) "par"))
      (accept-process-output nil 0.3)
      (should (= 1 (cl-count-if (lambda (c) (memq (car c) '(done error)))
                                (plist-get rec :calls)))))))

(ert-deftest ana-nothing-streams-after-an-error-chunk ()
  ;; The error chunk and a later text line arrive in one write, so one
  ;; filter call handles both: the text must not reach ON-TEXT once
  ;; ON-ERROR has run.
  (fake-openai-with (srv '(:replies (((:raw "data: {\"error\":{\"code\":502,\"message\":\"overloaded\"}}\n\ndata: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"late\"}}]}\n\n")
                                      (:finish "stop")))))
    (let* ((rec (ana-chat)) (end (ana-ended rec)))
      (should (eq (car end) 'error))
      (accept-process-output nil 0.3)
      (should-not (assq 'text (plist-get rec :calls)))
      (should (= 1 (cl-count-if (lambda (c) (memq (car c) '(done error)))
                                (plist-get rec :calls)))))))

(ert-deftest ana-an-error-chunk-without-a-numeric-code-is-a-stream-error ()
  ;; A server's error is not a transport failure, so it is not `curl'.
  (fake-openai-with (srv '(:replies (((:event "{\"error\":{\"code\":\"rate_limited\",\"message\":\"slow down\"}}")
                                      (:finish "stop")))))
    (let* ((rec (ana-chat)) (end (ana-ended rec)))
      (should (eq (car end) 'error))
      (should (eq (plist-get (cdr end) :code) 'stream))
      (should (equal (plist-get (cdr end) :message) "slow down")))))

(ert-deftest ana-models-come-from-the-server-and-paths-shorten ()
  (fake-openai-with (srv '(:models ("m1" "/x/Qwen.gguf")))
    (let (got)
      (ordo-native-api-models (ordo-native-api-provider "fake")
                             (lambda (ids) (setq got (list ids))))
      (should (equal (car (ordo-test-wait-until (lambda () got))) '("m1" "Qwen")))
      (should (equal (plist-get (car (fake-openai-log srv)) :path) "/v1/models")))))

(ert-deftest ana-models-fail-to-nil ()
  (fake-openai-with (srv nil)
    (let (got)
      (ordo-native-api-models (ordo-native-api-provider "fake")
                             (lambda (ids) (setq got (list ids))))
      (should (equal (ordo-test-wait-until (lambda () got)) '(nil))))))

(ert-deftest ana-configured-models-need-no-request ()
  (fake-openai-with (srv '(:models ("server")))
    (let ((provider (plist-put (copy-sequence (ordo-native-api-provider "fake"))
                               :models '("a/b")))
          got)
      (ordo-native-api-models provider (lambda (ids) (setq got (list ids))))
      (should (equal (car (ordo-test-wait-until (lambda () got))) '("a/b")))
      (accept-process-output nil 0.2)
      (should-not (fake-openai-log srv)))))

(ert-deftest ana-the-context-comes-from-props ()
  (fake-openai-with (srv '(:props (:n_ctx 4096)))
    (let (got)
      (ordo-native-api-context (ordo-native-api-provider "fake")
                              (lambda (n) (setq got (list n))))
      (should (equal (car (ordo-test-wait-until (lambda () got))) 4096))
      (should (equal (plist-get (car (fake-openai-log srv)) :path) "/props")))))

(ert-deftest ana-a-configured-context-wins ()
  (fake-openai-with (srv '(:props (:n_ctx 4096)))
    (let ((provider (plist-put (copy-sequence (ordo-native-api-provider "fake"))
                               :context 32000))
          got)
      (ordo-native-api-context provider (lambda (n) (setq got (list n))))
      (should (equal (car (ordo-test-wait-until (lambda () got))) 32000))
      (should-not (fake-openai-log srv)))))

(provide 'test-ordo-native-api)
;;; test-ordo-native-api.el ends here
