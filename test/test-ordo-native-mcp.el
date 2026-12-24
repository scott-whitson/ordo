;;; test-ordo-native-mcp.el --- native loop: the MCP client -*- lexical-binding: t; -*-
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(add-to-list 'load-path (expand-file-name ".." (file-name-directory
                                                (or load-file-name buffer-file-name))))
(require 'ert)
(require 'cl-lib)
(require 'ordo-native)
(require 'ordo-native-mcp)
(require 'ordo-sessions)
(require 'ordo-test-helpers)
(require 'fake-openai-server)

(defun anm-servers (dir scenario servers)
  "Write SCENARIO into DIR, and return the MCP server plists of SERVERS.
Each of SERVERS is a plist merged over the fake server's own command, and
gets its own log in DIR, named log-INDEX.jsonl."
  (with-temp-file (expand-file-name "scenario.json" dir) (insert scenario))
  (cl-loop for spec in servers
           for i from 0
           ;; The spec's own keys come first: `plist-get' takes the
           ;; first of two, so a server that names its own command wins.
           collect (append spec
                           (list :command "python3"
                                 :args (list (expand-file-name "fake-mcp-server.py"
                                                               ordo-test--dir)
                                             (expand-file-name "scenario.json" dir)
                                             (expand-file-name
                                              (format "log-%d.jsonl" i) dir))))))

(defun anm-log (dir &optional index)
  "Return the messages the INDEXth fake server of DIR received, in order."
  (let ((file (expand-file-name (format "log-%d.jsonl" (or index 0)) dir)))
    (when (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (let (msgs)
          (while (not (eobp))
            (push (json-parse-string
                   (buffer-substring (line-beginning-position) (line-end-position))
                   :object-type 'plist :array-type 'list
                   :null-object nil :false-object nil)
                  msgs)
            (forward-line 1))
          (nreverse msgs))))))

(defmacro anm-with (spec &rest body)
  "Run BODY with a session and scripted MCP servers, as SPEC says.
SPEC is (S SERVERS SCENARIO).  SERVERS is a list of plists for
`ordo-session-mcp-servers', each getting its own log; SCENARIO is the
JSON text they all play.  The session has no model behind it, so these
tests exercise the MCP client alone.  `anm-dir' and `anm-project' are the
temporary directories the scenario, the logs and the project live in."
  (declare (indent 1))
  (let ((s (nth 0 spec)) (servers (nth 1 spec)) (scenario (nth 2 spec)))
    `(let* ((anm-dir (file-name-as-directory (make-temp-file "anm" t)))
            (anm-project (file-name-as-directory (make-temp-file "anm-proj" t)))
            (ordo-session-directory (file-name-as-directory (make-temp-file "anm-sess" t)))
            (ordo-session--registry (make-hash-table :test #'equal))
            (ordo-session-events-functions nil)
            (ordo-acp--mcp-reported nil)
            (ordo-session-mcp-servers (anm-servers anm-dir ,scenario ',servers))
            (,s (ordo-session-create (make-ordo-native-backend :name "fake") anm-project "t")))
       (unwind-protect (progn ,@body)
         (ordo-native-mcp-stop ,s)
         (delete-directory anm-dir t)
         (delete-directory anm-project t)
         (delete-directory ordo-session-directory t)))))

(defun anm-tool-names (s)
  "Return the MCP tool names session S offers the model, in order."
  (mapcar (lambda (d) (plist-get (plist-get d :function) :name))
          (ordo-native-mcp-definitions s)))

(defun anm-call (s tool &optional args)
  "Run MCP TOOL with ARGS for session S, and return its result plist."
  (let (result)
    (ordo-native-tools-run s tool args nil (lambda (r) (setq result r)))
    (ordo-test-wait-until (lambda () result))))

(defun anm-ready (s)
  "Give S the window `ordo-native--open' would have given it.
A recall is cut to a share of it, so a test that recalls without starting
a backend has to say what the window is."
  (ordo-native--put s :window ordo-native--default-window))

(defun anm-tool-messages (s)
  "Return session S's tool result messages, in order."
  (cl-remove-if-not (lambda (m) (equal (plist-get m :role) "tool"))
                    (ordo-native--state s :messages)))

(defun anm-notices (s)
  "Return session S's notice entries."
  (cl-remove-if-not (lambda (e) (eq (plist-get e :type) 'notice))
                    (ordo-session-entries s)))

;;;; Starting and listing

(ert-deftest anm-the-handshake-then-the-tool-list ()
  "MCP requires `initialize', then the initialized notification, then work."
  (anm-with (s ((:name "fake"))
                "{\"tools\":[{\"name\":\"recall\",\"description\":\"Recall\",\"inputSchema\":{\"type\":\"object\"}}]}")
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (should (equal (mapcar (lambda (m) (plist-get m :method)) (anm-log anm-dir))
                   '("initialize" "notifications/initialized" "tools/list")))
    (should (equal (anm-tool-names s) '("mcp__fake__recall")))
    ;; The schema the server gave is what the model is offered.
    (should (equal (plist-get (plist-get (car (ordo-native-mcp-definitions s))
                                         :function)
                              :description)
                   "Recall"))))

(ert-deftest anm-a-name-a-provider-would-refuse-is-cleaned ()
  (anm-with (s ((:name "my server"))
                "{\"tools\":[{\"name\":\"weird name!\"},{\"name\":\"fine-name\"}]}")
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (should (equal (anm-tool-names s)
                   '("mcp__my_server__weird_name_" "mcp__my_server__fine-name")))))

(ert-deftest anm-a-long-name-is-cut-and-marked-with-a-hash ()
  (let ((long (make-string 90 ?a)))
    (anm-with (s ((:name "fake")) (format "{\"tools\":[{\"name\":\"%s\"}]}" long))
      (ordo-native-mcp-start s)
      (ordo-native-mcp-wait s)
      (let ((name (car (anm-tool-names s))))
        (should (<= (length name) 64))
        (should (string-prefix-p "mcp__fake__" name))
        (should (string-match-p "_[0-9a-f]\\{8\\}\\'" name))
        ;; Two different long names do not collapse onto one.
        (should-not (equal name (ordo-native-mcp--full-name "fake" (concat long "b"))))))))

(ert-deftest anm-two-servers-that-offer-the-same-name-leave-one ()
  "Two servers whose names clean alike cannot both keep a tool name."
  (anm-with (s ((:name "a b") (:name "a_b"))
                "{\"tools\":[{\"name\":\"x\"}]}")
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (should (equal (anm-tool-names s) '("mcp__a_b__x")))))

(ert-deftest anm-an-unusable-server-is-left-out-before-it-starts ()
  (anm-with (s ((:name "fake" :command "ordo-no-such-program"))
                "{\"tools\":[{\"name\":\"x\"}]}")
    (should-not (ordo-native-mcp-servers s))
    (should-not (ordo-native-mcp-start s))
    (should-not (anm-tool-names s))))

(ert-deftest anm-a-server-that-never-lists-its-tools-is-left-out ()
  (let ((ordo-native-mcp--startup-timeout 1))
    (anm-with (s ((:name "fake")) "{\"toolsListDelay\":30,\"tools\":[{\"name\":\"x\"}]}")
      (ordo-native-mcp-start s)
      (ordo-native-mcp-wait s)
      (should-not (anm-tool-names s))
      (should (string-match-p "did not"
                              (ordo-native-mcp--server-why
                               (car (ordo-native-mcp--servers s)))))
      ;; It is left out for the session, and its process is gone.
      (should-not (ordo-native-mcp--server-process (car (ordo-native-mcp--servers s)))))))

;;;; Calling

(ert-deftest anm-a-call-reaches-the-server-with-its-arguments ()
  (anm-with (s ((:name "fake"))
                "{\"tools\":[{\"name\":\"echo\"}],\"defaultCall\":{\"echo\":true}}")
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (let ((result (anm-call s "mcp__fake__echo" '(:a 1 :b "two"))))
      (should-not (plist-get result :failed))
      (should (equal (plist-get result :text) "{\"a\": 1, \"b\": \"two\"}")))
    ;; The server's own tool name is what went on the wire.
    (should (equal (plist-get (plist-get (car (last (anm-log anm-dir))) :params) :name)
                   "echo"))))

(ert-deftest anm-an-error-result-is-a-failed-result ()
  (anm-with (s ((:name "fake"))
                "{\"tools\":[{\"name\":\"boom\"}],\"defaultCall\":{\"text\":\"went wrong\",\"isError\":true}}")
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (let ((result (anm-call s "mcp__fake__boom")))
      (should (plist-get result :failed))
      (should (equal (plist-get result :text) "went wrong")))))

(ert-deftest anm-a-server-that-dies-mid-call-fails-that-call ()
  (anm-with (s ((:name "fake"))
                "{\"tools\":[{\"name\":\"die\"}],\"defaultCall\":{\"exit\":3}}")
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (let ((result (anm-call s "mcp__fake__die")))
      (should (plist-get result :failed))
      (should (string-match-p "failed" (plist-get result :text))))
    (ordo-test-wait-until (lambda () (null (ordo-native-mcp--server-connection
                                            (car (ordo-native-mcp--servers s))))))
    ;; A second call to the same dead server is a failed result too.
    (let ((again (anm-call s "mcp__fake__die")))
      (should (plist-get again :failed))
      (should (string-match-p "not running" (plist-get again :text))))))

(ert-deftest anm-an-unknown-mcp-tool-is-an-error-result ()
  (anm-with (s ((:name "fake")) "{\"tools\":[{\"name\":\"x\"}]}")
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (let ((result (anm-call s "mcp__fake__nope")))
      (should (plist-get result :failed))
      (should (string-match-p "No tool named" (plist-get result :text))))))

(ert-deftest anm-what-a-server-prints-on-stderr-does-not-reach-the-stream ()
  (anm-with (s ((:name "fake"))
                "{\"stderr\":\"starting up\",\"tools\":[{\"name\":\"echo\"}],\"defaultCall\":{\"stderr\":\"noise\",\"echo\":true}}")
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (should (equal (plist-get (anm-call s "mcp__fake__echo" '(:a 1)) :text)
                   "{\"a\": 1}"))))

(ert-deftest anm-the-secret-environment-is-not-passed-to-a-server ()
  (let ((process-environment (cons "ORDO_TEST_SECRET=hunter2" process-environment)))
    (anm-with (s ((:name "fake"))
                  "{\"tools\":[{\"name\":\"env\"}],\"defaultCall\":{\"env\":\"ORDO_TEST_SECRET\"}}")
      (ordo-native-mcp-start s)
      (ordo-native-mcp-wait s)
      (should (equal (plist-get (anm-call s "mcp__fake__env") :text) "")))))

(ert-deftest anm-a-servers-own-environment-is-added ()
  (anm-with (s ((:name "fake" :env (("ORDO_TEST_OWN" . "yes"))))
                "{\"tools\":[{\"name\":\"env\"}],\"defaultCall\":{\"env\":\"ORDO_TEST_OWN\"}}")
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (should (equal (plist-get (anm-call s "mcp__fake__env") :text) "yes"))))

;;;; Permission

(ert-deftest anm-a-trusted-server-s-tools-never-ask ()
  (anm-with (s ((:name "unidex" :trust t))
                "{\"tools\":[{\"name\":\"unidex_recall\"}]}")
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (dolist (mode '("ask" "edit" "auto"))
      (should-not (ordo-native-tools-call-asks-p
                   s "mcp__unidex__unidex_recall" '(:query "x") mode)))
    ;; A name that server does not offer still asks in ask mode: trust
    ;; covers its own tools, and nothing else.
    (should (ordo-native-tools-call-asks-p s "mcp__unidex__other" '(:x 1) "ask"))
    (should (ordo-native-tools-call-asks-p s "mcp__other__x" '(:x 1) "ask"))))

(ert-deftest anm-an-untrusted-server-s-tools-follow-the-shell-rule ()
  (anm-with (s ((:name "fake"))
                "{\"tools\":[{\"name\":\"x\"}]}")
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (should (ordo-native-tools-call-asks-p s "mcp__fake__x" '() "ask"))
    (should (ordo-native-tools-call-asks-p s "mcp__fake__x" '() "edit"))
    (should-not (ordo-native-tools-call-asks-p s "mcp__fake__x" '() "auto"))))

;;;; Memory

(defconst anm-recall-scenario
  "{\"tools\":[{\"name\":\"unidex_recall\"},{\"name\":\"unidex_remember\"}],
    \"calls\":{\"unidex_recall\":{\"text\":\"ordo is an Emacs agent client\"}}}"
  "A fake unidex that recalls one belief, for the memory tests.")

(ert-deftest anm-the-memory-section-names-the-tools-and-the-transcript ()
  (anm-with (s ((:name "unidex" :trust t)) anm-recall-scenario)
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (let ((prompt (ordo-native-system-prompt s)))
      (should (string-match-p "mcp__unidex__unidex_recall" prompt))
      (should (string-match-p "mcp__unidex__unidex_remember" prompt))
      (should (string-match-p (regexp-quote (ordo-session-file s)) prompt)))))

(ert-deftest anm-no-unidex-server-no-memory-section ()
  (anm-with (s ((:name "other")) "{\"tools\":[{\"name\":\"x\"}]}")
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (should-not (string-match-p "unidex" (ordo-native-system-prompt s)))
    (should-not (ordo-native--recall-note s "anything"))))

(ert-deftest anm-recall-at-the-start-goes-into-the-system-message ()
  (anm-with (s ((:name "unidex" :trust t)) anm-recall-scenario)
    (anm-ready s)
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (ordo-native--put s :messages (list (list :role "system" :content "ordo's own prompt")))
    (ordo-native--recall-start s)
    (let ((system (plist-get (car (ordo-native--state s :messages)) :content)))
      (should (string-match-p "ordo is an Emacs agent client" system))
      (should (string-match-p "What unidex already believes" system)))
    ;; It asks with the project directory's name, and once.
    (let* ((calls (cl-remove-if-not (lambda (m) (equal (plist-get m :method) "tools/call"))
                                    (anm-log anm-dir)))
           (args (plist-get (plist-get (car calls) :params) :arguments)))
      (should (= (length calls) 1))
      (should (equal (plist-get args :query)
                     (file-name-nondirectory (directory-file-name anm-project))))
      (should (= (plist-get args :limit) ordo-native--recall-limit))
      ;; ordo's own recalls are not uses, so they cannot keep a claim alive.
      ;; The log reads JSON false as nil, so the key must be present and nil.
      (should (plist-member args :touch))
      (should-not (plist-get args :touch)))
    (ordo-native--recall-start s)
    (should (= (length (cl-remove-if-not (lambda (m) (equal (plist-get m :method) "tools/call"))
                                         (anm-log anm-dir)))
               1))))

(ert-deftest anm-the-note-before-a-prompt-holds-what-was-recalled ()
  (anm-with (s ((:name "unidex" :trust t)) anm-recall-scenario)
    (anm-ready s)
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (let ((note (ordo-native--recall-note s "what is ordo")))
      (should (string-match-p "ordo is an Emacs agent client" note))
      (should (string-match-p "What unidex recalls" note)))
    (should (equal (plist-get (plist-get (plist-get (car (last (anm-log anm-dir))) :params)
                                         :arguments)
                              :query)
                   "what is ordo"))))

(ert-deftest anm-the-note-asks-with-the-reply-the-prompt-answers ()
  "A short reply is recalled with the assistant text it answers: only the
text since the last user message, cut to its end and lowercased, with the
prompt on both sides."
  (anm-with (s ((:name "unidex" :trust t)) anm-recall-scenario)
    (anm-ready s)
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (ordo-native--put s :messages
                      (list (list :role "system" :content "ordo's own prompt")
                            (list :role "assistant" :content "Older Turn")
                            (list :role "user" :content "deploy it")
                            (list :role "assistant" :content :null :tool_calls [])
                            (list :role "tool" :tool_call_id "1" :content "Tool Output")
                            (list :role "assistant"
                                  :content (concat (make-string 2000 ?x) "Shall I build The Cache?"))))
    (ordo-native--recall-note s "yes build it")
    (let ((query (plist-get (plist-get (plist-get (car (last (anm-log anm-dir))) :params)
                                       :arguments)
                            :query)))
      (should (string-prefix-p "yes build it\n\n" query))
      (should (string-suffix-p "shall i build the cache?\n\nyes build it" query))
      (should-not (string-match-p "older\\|tool output" query))
      (should (= (length query) (+ 1500 (* 2 (length "yes build it\n\n"))))))
    ;; A capitalised first word stays first, and its repeat is lowercased:
    ;; past the first word unidex reads it as a name it has never stored.
    (ordo-native--recall-note s "Update billing owner")
    (let ((query (plist-get (plist-get (plist-get (car (last (anm-log anm-dir))) :params)
                                       :arguments)
                            :query)))
      (should (string-prefix-p "Update billing owner\n\n" query))
      (should (string-suffix-p "\n\nupdate billing owner" query)))))

(ert-deftest anm-an-error-result-is-not-a-belief-and-is-said-once ()
  "A recall that fails is skipped after one notice per session."
  (anm-with (s ((:name "unidex" :trust t))
                "{\"tools\":[{\"name\":\"unidex_recall\"}],\"calls\":{\"unidex_recall\":{\"text\":\"database is locked\",\"isError\":true}}")
    (anm-ready s)
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (ordo-native--put s :messages (list (list :role "system" :content "ordo's own prompt")))
    (ordo-native--recall-start s)
    (should-not (string-match-p "database is locked"
                                (plist-get (car (ordo-native--state s :messages)) :content)))
    (should (= (length (anm-notices s)) 1))
    ;; A later recall that fails too does not say it again.
    (should-not (ordo-native--recall-note s "again"))
    (should (= (length (anm-notices s)) 1))))

(ert-deftest anm-an-oversized-recall-is-cut ()
  "A server that answers with a book cannot fill the window."
  (let ((book (make-string 100000 ?x)))
    (anm-with (s ((:name "unidex" :trust t))
                  (format "{\"tools\":[{\"name\":\"unidex_recall\"}],\"calls\":{\"unidex_recall\":{\"text\":\"%s\"}}}"
                          book))
      (anm-ready s)
      (ordo-native-mcp-start s)
      (ordo-native-mcp-wait s)
      (ordo-native--put s :messages (list (list :role "system" :content "ordo's own prompt")))
      (ordo-native--recall-start s)
      (let ((system (plist-get (car (ordo-native--state s :messages)) :content)))
        (should (string-match-p "characters cut" system))
        (should (< (length system) (* 2 (ordo-native--output-limit s))))))))

(ert-deftest anm-a-late-answer-to-a-cancelled-call-is-dropped ()
  "The design's Cancel: a call in flight when the turn is cancelled is
abandoned, and its late answer is dropped."
  (fake-openai-with (server '(:replies (((:tool-call 0 "call-1" "mcp__fake__slow" "{}")
                                         (:finish "tool_calls")))))
    (let* ((dir (file-name-as-directory (make-temp-file "anm" t)))
           (ordo-session-mcp-servers
            (anm-servers dir
                         "{\"tools\":[{\"name\":\"slow\"}],\"defaultCall\":{\"text\":\"too late\",\"delay\":1.0}}"
                         '((:name "fake"))))
           (s (ordo-session-create (make-ordo-native-backend :name "fake")
                                   fake-openai-project "t")))
      (unwind-protect
          (progn
            (setf (ordo-session-model s) "m1")
            (ordo-backend-start (ordo-session-backend s) s)
            ;; The call runs without asking, so it can be caught in flight.
            (ordo-backend-set-mode (ordo-session-backend s) s "auto")
            (ordo-session-send s "go")
            (ordo-test-wait-until
             (lambda () (cl-find "in_progress" (ordo-session-entries s)
                                 :key (lambda (e) (plist-get e :status))
                                 :test #'equal)))
            (ordo-session-cancel s)
            (should (equal (plist-get (car (anm-tool-messages s)) :content)
                           "cancelled by the user"))
            (should (= (length (anm-tool-messages s)) 1))
            ;; The server answers a second later; the turn it belonged to
            ;; is over, so its answer is dropped rather than appended as a
            ;; second result for the same call.
            (accept-process-output nil 1.5)
            (should (= (length (anm-tool-messages s)) 1))
            (should-not (string-match-p "too late"
                                        (mapconcat (lambda (m)
                                                     (if (stringp (plist-get m :content))
                                                         (plist-get m :content) ""))
                                                   (anm-tool-messages s) "\n"))))
        (ordo-native-mcp-stop s)
        (delete-directory dir t)))))

(ert-deftest anm-a-prompt-carries-the-note-and-the-history-does-not ()
  "The recalled note goes with the first request of the turn and nowhere
else: not into the stored history, and not into the tool rounds after it."
  (fake-openai-with (server '(:replies (((:tool-call 0 "call-1" "mcp__unidex__unidex_recall" "{}")
                                         (:finish "tool_calls"))
                                        ((:text "done") (:finish "stop")))))
    (let* ((dir (file-name-as-directory (make-temp-file "anm" t)))
           (ordo-session-mcp-servers (anm-servers dir anm-recall-scenario
                                                  '((:name "unidex" :trust t))))
           (s (ordo-session-create (make-ordo-native-backend :name "fake")
                                   fake-openai-project "t")))
      (unwind-protect
          (progn
            (setf (ordo-session-model s) "m1")
            (ordo-backend-start (ordo-session-backend s) s)
            (ordo-session-send s "hello")
            (ordo-test-wait-until (lambda () (eq (ordo-session-status s) 'idle)))
            (should (= 2 (length (fake-openai-requests server))))
            (let* ((first (plist-get (nth 0 (fake-openai-requests server)) :messages))
                   (second (plist-get (nth 1 (fake-openai-requests server)) :messages)))
              ;; The system message carries the memory section and the recall.
              (should (string-match-p "mcp__unidex__unidex_remember"
                                      (plist-get (car first) :content)))
              (should (string-match-p "ordo is an Emacs agent client"
                                      (plist-get (car first) :content)))
              ;; The note is the last thing the first request sends.
              (should (equal (plist-get (car (last first)) :role) "user"))
              (should (string-match-p "What unidex recalls"
                                      (plist-get (car (last first)) :content)))
              ;; The tool round that follows is not a new prompt, so it
              ;; carries no note; it does carry the call's result.
              (should (equal (mapcar (lambda (m) (plist-get m :role)) second)
                             '("system" "user" "assistant" "tool")))
              (should-not (string-match-p "What unidex recalls"
                                          (mapconcat (lambda (m)
                                                       (if (stringp (plist-get m :content))
                                                           (plist-get m :content) ""))
                                                     second "\n")))
              ;; ... and the note is in no stored message.
              (should (equal (nth 1 (ordo-native--state s :messages))
                             '(:role "user" :content "hello")))
              (should-not
               (cl-some (lambda (m)
                          (and (stringp (plist-get m :content))
                               (string-match-p "What unidex recalls"
                                               (plist-get m :content))))
                        (ordo-native--state s :messages)))))
        (ordo-native-mcp-stop s)
        (delete-directory dir t)))))

(ert-deftest anm-distill-does-not-refuse-a-native-session ()
  "`m' on a native session: part 1 refused it, part 2 gives it the tools."
  (fake-openai-with (_server nil)
    (let ((ordo-session-mcp-servers nil)
          (s (ordo-session-create (make-ordo-native-backend :name "fake")
                                  fake-openai-project "t")))
      (setf (ordo-session-model s) "m1")
      (ordo-backend-start (ordo-session-backend s) s)
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) nil)))
        ;; The part 1 refusal is gone: no `user-error', and no distill.
        (should (condition-case nil (progn (ordo-session-distill s) t)
                  (user-error nil)))))))

;;;; Buffers

(defun anm-buffers (s)
  "Return the names of the buffers `jsonrpc.el' made for S's servers."
  (cl-remove-if-not (lambda (n) (string-search (format "ordo-mcp fake %s" (ordo-session-id s)) n))
                    (mapcar #'buffer-name (buffer-list))))

(ert-deftest anm-a-running-server-logs-no-events ()
  "`jsonrpc.el' makes the events buffer whatever it is told; it stays empty."
  (anm-with (s ((:name "fake")) "{\"tools\":[]}")
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (let ((events (get-buffer (format "*ordo-mcp fake %s events*" (ordo-session-id s)))))
      (should events)
      (should (zerop (buffer-size events))))))

(ert-deftest anm-stopping-kills-the-servers-buffers ()
  (anm-with (s ((:name "fake")) "{\"tools\":[]}")
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (should (anm-buffers s))
    (ordo-native-mcp-stop s)
    ;; The sentinel may log its last line after the kill.
    (accept-process-output nil 0.2)
    (should-not (anm-buffers s))))

;;;; Distill before compaction (design 2026-12-22, part 6)

(defconst anm-distill-unidex
  "{\"tools\":[{\"name\":\"unidex_recall\"},{\"name\":\"unidex_remember\"}],
    \"calls\":{\"unidex_recall\":{\"text\":\"\"},\"unidex_remember\":{\"text\":\"stored\"}}}"
  "A fake unidex that recalls nothing and stores what it is told.")

(defconst anm-big (concat (make-string 5000 ?z) " EARLY")
  "A first prompt of about 1,700 tokens: worth a summary, and not trimmable.")

(defmacro anm-distilling (spec history replies &rest body)
  "Run BODY after a turn whose request must compact, as SPEC (S SERVER DIR) says.
The session has a trusted unidex server; its history after the system
message is HISTORY, and the model plays REPLIES.  The window leaves
1,300 tokens for history, and nothing retries."
  (declare (indent 3))
  (let ((s (nth 0 spec)) (server (nth 1 spec)) (dir (nth 2 spec)))
    `(fake-openai-with (,server (list :replies ,replies))
       (let* ((,dir (file-name-as-directory (make-temp-file "anm" t)))
              (ordo-session-mcp-servers
               (anm-servers ,dir anm-distill-unidex '((:name "unidex" :trust t))))
              (ordo-native-retry-waits nil)
              (,s (ordo-session-create (make-ordo-native-backend :name "fake")
                                       fake-openai-project "t")))
         (unwind-protect
             (progn
               (setf (ordo-session-model ,s) "m1")
               (ordo-backend-start (ordo-session-backend ,s) ,s)
               (ordo-native-mcp-wait ,s)
               (ordo-native--put ,s :messages
                                 (cons (car (ordo-native--state ,s :messages)) ,history))
               (ordo-native--put ,s :window
                                 (ceiling (+ (ordo-native--fixed-size ,s) 1300) 0.8))
               (ordo-session-send ,s "go")
               (ordo-test-wait-until (lambda () (eq (ordo-session-status ,s) 'idle)))
               ,@body)
           (ordo-native-mcp-stop ,s)
           (delete-directory ,dir t))))))

(defconst anm-distill-history
  `((:role "user" :content ,anm-big) (:role "assistant" :content "noted"))
  "A history that only a summary can shrink.")

(defun anm-text (body)
  "Return the messages of request BODY as one string."
  (mapconcat (lambda (m) (format "%s" (plist-get m :content))) (plist-get body :messages) "\n"))

(defun anm-remembers (dir)
  "Return how many `unidex_remember' calls the fake unidex in DIR received."
  (cl-count-if (lambda (m) (and (equal (plist-get m :method) "tools/call")
                                (equal (plist-get (plist-get m :params) :name) "unidex_remember")))
               (anm-log dir)))

(ert-deftest anm-a-summary-is-preceded-by-one-distill-round ()
  ;; R6.1 to R6.4 and R6.6: the round asks with the history and the
  ;; instruction, runs unidex_remember, answers shell "not run", ends on
  ;; a reply without calls, and leaves the history as it was.
  (anm-distilling (s server dir) anm-distill-history
      '(((:tool-call 0 "r1" "mcp__unidex__unidex_remember" "{\"subject\":\"x\"}")
         (:tool-call 1 "x1" "shell" "{\"command\":\"touch nope\"}")
         (:finish "tool_calls"))
        ((:text "done") (:finish "stop"))
        ((:text "SUMMARY") (:finish "stop"))
        ((:text "ok") (:finish "stop")))
    (let ((requests (fake-openai-requests server)))
      (should (= 4 (length requests)))
      (should (string-search "durable fact" (anm-text (nth 0 requests))))
      (should (string-search "EARLY" (anm-text (nth 0 requests))))
      (should (plist-get (nth 0 requests) :tools))
      (should (string-search "not run: only unidex tools run while distilling"
                             (anm-text (nth 1 requests))))
      (should-not (plist-get (nth 2 requests) :tools))
      (should (string-search "SUMMARY" (anm-text (nth 3 requests))))
      (should-not (string-search "durable fact" (anm-text (nth 3 requests)))))
    (should (= 1 (anm-remembers dir)))
    (should-not (file-exists-p (expand-file-name "nope" fake-openai-project)))
    (should-not (string-search "durable fact" (format "%S" (ordo-native--state s :messages))))
    (should (string-match-p "Distilled 1 facts"
                            (mapconcat (lambda (e) (or (plist-get e :text) ""))
                                       (ordo-session-entries s) "\n")))
    ;; The round is in the log, and a resume leaves it out of the history.
    (let ((log (with-temp-buffer (insert-file-contents (ordo-session-native-log s))
                                 (buffer-string))))
      (should (string-search "\"distill\"" log))
      (should-not (string-search "durable fact"
                                 (format "%S" (cdr (ordo-native-log-read
                                                    (ordo-session-native-log s)))))))))

(ert-deftest anm-a-failed-distill-still-compacts ()
  ;; R6.5: the failure is a notice, and the summary follows.
  (anm-distilling (s server _dir) anm-distill-history
      '(((:http 500 "{\"error\":{\"message\":\"distill broke\"}}"))
        ((:text "SUMMARY") (:finish "stop"))
        ((:text "ok") (:finish "stop")))
    (should (= 3 (length (fake-openai-requests server))))
    (should (equal (ordo-session-stop-reason s) "end_turn"))
    (should (string-search "SUMMARY" (anm-text (nth 2 (fake-openai-requests server)))))
    (should (cl-find-if (lambda (e) (string-match-p "distill before compaction did not finish"
                                                    (or (plist-get e :text) "")))
                        (ordo-session-entries s)))))

(ert-deftest anm-a-cancel-during-the-distill-does-not-compact ()
  ;; R6.5: a cancel ends the turn; nothing is summarized or compacted.
  (fake-openai-with (server '(:replies (((:pause 2) (:text "late") (:finish "stop")))))
    (let* ((dir (file-name-as-directory (make-temp-file "anm" t)))
           (ordo-session-mcp-servers
            (anm-servers dir anm-distill-unidex '((:name "unidex" :trust t))))
           (s (ordo-session-create (make-ordo-native-backend :name "fake")
                                   fake-openai-project "t")))
      (unwind-protect
          (progn
            (setf (ordo-session-model s) "m1")
            (ordo-backend-start (ordo-session-backend s) s)
            (ordo-native-mcp-wait s)
            (ordo-native--put s :messages
                              (cons (car (ordo-native--state s :messages)) anm-distill-history))
            (ordo-native--put s :window (ceiling (+ (ordo-native--fixed-size s) 1300) 0.8))
            (ordo-session-send s "go")
            (ordo-test-wait-until (lambda () (= 1 (length (fake-openai-requests server)))))
            (ordo-session-cancel s)
            (accept-process-output nil 0.3)
            (should (eq (ordo-session-status s) 'idle))
            (should (= 1 (length (fake-openai-requests server))))
            (should (string-search "EARLY" (format "%S" (ordo-native--state s :messages)))))
        (ordo-native-mcp-stop s)
        (delete-directory dir t)))))

(ert-deftest anm-a-trim-alone-sends-no-distill ()
  ;; A trim that is enough makes no summary, so no distill either.
  (anm-distilling (s server _dir)
      `((:role "user" :content "first")
        (:role "assistant" :content :null
         :tool_calls [(:id "old" :type "function" :function (:name "read" :arguments "{}"))])
        (:role "tool" :tool_call_id "old" :content ,anm-big)
        (:role "assistant" :content "read"))
      '(((:text "ok") (:finish "stop")))
    (should (= 1 (length (fake-openai-requests server))))
    (should-not (string-search "durable fact" (anm-text (car (fake-openai-requests server)))))
    (ignore s)))

(ert-deftest anm-who-distills ()
  ;; R6.1: only with the option on, a running unidex, outside the crew,
  ;; and not as another session's delegate.
  (anm-with (s ((:name "unidex" :trust t)) anm-distill-unidex)
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (should (ordo-native--distill-p s))
    (let ((ordo-native-distill-at-compaction nil))
      (should-not (ordo-native--distill-p s)))
    (setf (ordo-session-crew s) t)
    (should-not (ordo-native--distill-p s))
    (setf (ordo-session-crew s) nil)
    (ordo-native-tools-mark-delegated s)
    (should-not (ordo-native--distill-p s)))
  (anm-with (s ((:name "other")) anm-distill-unidex)
    (ordo-native-mcp-start s)
    (ordo-native-mcp-wait s)
    (should-not (ordo-native--distill-p s))))

(provide 'test-ordo-native-mcp)
;;; test-ordo-native-mcp.el ends here
