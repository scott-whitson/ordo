;;; test-ordo-acp.el --- the ACP session backend, against the fake agent -*- lexical-binding: t; -*-
(require 'ert)
(defvar aac-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path aac-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'ordo-acp)
(require 'ordo-chat-elicit)
(require 'ordo-test-helpers)

(defvar aac--log nil "Log file of the running test's fake agent.")
(defvar aac--sessions nil "Sessions started by the running test.")

(defun aac--scenario (plist)
  "Write PLIST to a temp file and return its name."
  (let ((f (make-temp-file "aac-scenario")))
    (with-temp-file f (prin1 plist (current-buffer)))
    f))

(defvar aac--setup nil "Function called with each new session before it starts.")

(defun aac--start (scenario)
  "Start a session against the fake agent running SCENARIO, and return it."
  (let* ((backend (make-ordo-acp-backend
                   :name "fake"
                   :command (ordo-test-fake-agent (aac--scenario scenario) aac--log)))
         (session (ordo-session-create backend "/tmp" "t")))
    (push session aac--sessions)
    (when aac--setup (funcall aac--setup session))
    (ordo-backend-start backend session)
    session))

(defmacro aac--with-session (spec &rest body)
  "Run BODY with the variable of SPEC bound to a session on the fake agent.
SPEC is (VAR SCENARIO).  The agent is stopped afterwards."
  (declare (indent 2))
  `(let* ((aac--log (make-temp-file "aac-log"))
          (aac--sessions nil)
          (ordo-session-events-functions nil)
          (,(car spec) (aac--start ,(cadr spec))))
     (unwind-protect (progn ,@body)
       (dolist (s aac--sessions)
         (ignore-errors
           (when-let* ((p (plist-get (ordo-session-state s) :process)))
             (set-process-sentinel p #'ignore)
             (delete-process p)))))))

(defun aac--wait-status (session status)
  "Wait until SESSION has STATUS."
  (ordo-test-wait-until (lambda () (eq (ordo-session-status session) status))))

(defun aac--methods ()
  "Return the methods the fake agent has received, in order."
  (delq nil (mapcar (lambda (m) (plist-get m :method)) (ordo-test-fake-log aac--log))))

(defun aac--replies ()
  "Return the replies the fake agent has received from the client."
  (cl-remove-if (lambda (m) (plist-get m :method)) (ordo-test-fake-log aac--log)))

(defun aac--entries (session type)
  "Return SESSION's entries of TYPE."
  (cl-remove-if-not (lambda (e) (eq (plist-get e :type) type))
                    (ordo-session-entries session)))

(defun aac--update (kind &rest plist)
  "Return a scenario step for a session/update of KIND with PLIST."
  (list :update (append (list :sessionUpdate kind) plist)))

(defun aac--chunk (kind text)
  "Return a step sending a TEXT chunk of KIND."
  (aac--update kind :content (list :type "text" :text text)))

(defun aac--permission-line (id option-id kind &optional second)
  "Return a raw JSON request line asking permission, with request ID.
The options are OPTION-ID of KIND and, when SECOND, a last option \"no\".
SECOND is that option's kind, or t for `reject_once'."
  (json-serialize
   `(:jsonrpc "2.0" :id ,id :method "session/request_permission"
              :params (:sessionId "fake-1"
                       :toolCall (:toolCallId ,(format "t%d" id) :title ,(format "run %d" id))
                       :options ,(vconcat
                                  (list (list :optionId option-id :name "x" :kind kind))
                                  (when second
                                    (list (list :optionId "no" :name "n"
                                                :kind (if (stringp second) second "reject_once")))))))))

(defun aac--buffers-of (session)
  "Return the names of live buffers whose name contains SESSION's id."
  (cl-remove-if-not (lambda (n) (string-search (ordo-session-id session) n))
                    (mapcar #'buffer-name (buffer-list))))

(defun aac--prompt (session &optional text)
  "Send TEXT to SESSION once it is idle."
  (aac--wait-status session 'idle)
  (ordo-session-send session (or text "go")))

(ert-deftest aac-start-initializes-and-opens-a-session ()
  (aac--with-session (s '(:turns nil))
    (aac--wait-status s 'idle)
    (should (equal (aac--methods) '("initialize" "session/new")))
    (should (equal (plist-get (plist-get (nth 1 (ordo-test-fake-log aac--log)) :params)
                              :cwd)
                   "/tmp"))
    (should (equal (ordo-session-backend-id s) "fake-1"))))

(ert-deftest aac-a-home-relative-project-reaches-the-agent-absolute ()
  (aac--with-session (s '(:turns nil))
    (aac--wait-status s 'idle)
    (let* ((backend (ordo-session-backend s))
           (s2 (ordo-session-create backend "~/x/" "t")))
      (push s2 aac--sessions)
      (should (equal (ordo-session-project s2) (expand-file-name "~/x/")))
      (should (file-name-absolute-p (ordo-session-project s2)))
      (ordo-backend-start backend s2)
      (aac--wait-status s2 'idle)
      (let ((cwds (delq nil (mapcar (lambda (m) (plist-get (plist-get m :params) :cwd))
                                    (ordo-test-fake-log aac--log)))))
        (should (equal (car (last cwds)) (expand-file-name "~/x/")))
        (should (cl-every #'file-name-absolute-p cwds))))))

(ert-deftest aac-initialize-sends-the-client-capabilities ()
  (aac--with-session (s '(:capabilities (:loadSession t)))
    (aac--wait-status s 'idle)
    (let ((params (plist-get (car (ordo-test-fake-log aac--log)) :params)))
      (should (equal (plist-get params :protocolVersion) 1))
      (should (equal (plist-get params :clientCapabilities)
                     '(:fs (:readTextFile t :writeTextFile t) :terminal :json-false
                           :auth (:terminal t)
                           :elicitation (:form nil))))
      (should (equal (plist-get (plist-get params :clientInfo) :name) "ordo")))
    (should (equal (ordo-acp-capabilities s) '(:loadSession t)))))

(defconst aac--auth-methods
  '((:id "claude-ai-login" :name "Claude Subscription" :type "terminal"
         :args ["--cli" "auth" "login" "--claudeai"]
         :_meta (:terminal-auth (:command "/n/node" :args ["/x/index.js"]
                                          :label "Claude Login")))
    (:id "console-login" :name "Anthropic Console" :type "terminal"
         :args ["--cli" "auth" "login" "--console"]))
  "Terminal auth methods, as claude-agent-acp advertises them.")

(ert-deftest aac-auth-methods-are-kept-from-initialize ()
  (aac--with-session (s `(:capabilities (:loadSession t)
                          :auth-methods ,aac--auth-methods))
    (aac--wait-status s 'idle)
    (should (equal (ordo-backend-auth-methods (ordo-session-backend s) s)
                   aac--auth-methods))))

(ert-deftest aac-login-command-uses-the-backends-own-command ()
  (aac--with-session (s `(:capabilities (:loadSession t)
                          :auth-methods ,aac--auth-methods))
    (aac--wait-status s 'idle)
    ;; The backend's command, not the adapter's own node path, so the Nix
    ;; wrapper's oom guard and node pinning still apply.
    (let ((command (ordo-backend-login-command (ordo-session-backend s) s)))
      (should (equal command (append (ordo-acp-backend-command (ordo-session-backend s))
                                     '("--cli" "auth" "login" "--claudeai")))))
    ;; A method id picks that method.
    (should (member "--console"
                    (ordo-backend-login-command (ordo-session-backend s) s
                                                "console-login")))))

(ert-deftest aac-login-command-is-nil-without-terminal-methods ()
  (aac--with-session (s '(:capabilities (:loadSession t)))
    (aac--wait-status s 'idle)
    (should-not (ordo-backend-login-command (ordo-session-backend s) s))))

(defun aac--elicit-params (&optional schema)
  "Return the params of an `elicitation/create' asking a question.
SCHEMA is the `requestedSchema', a single string question by default."
  (list :sessionId "fake-1" :mode "form" :message "Which colour?" :toolCallId "t1"
        :requestedSchema (or schema
                             '(:type "object"
                               :properties
                               (:question_0
                                (:type "string" :title "Colour"
                                 :oneOf [(:const "red" :title "Red")
                                         (:const "blue" :title "Blue")])
                                :question_0_custom
                                (:type "string" :title "Other"))))))

(ert-deftest aac-an-elicitation-is-held-not-refused ()
  (aac--with-session (s `(:turns (((:request "elicitation/create" ,(aac--elicit-params))))))
    (aac--prompt s)
    (aac--wait-status s 'needs-you)
    ;; Held for the person, so nothing is refused or answered yet.
    (should-not (aac--replies))
    (should (equal (plist-get (car (aac--entries s 'elicitation)) :message)
                   "Which colour?"))
    (should (= 1 (length (ordo-session-elicitations s))))
    (ordo-session-answer-elicitation s "accept" '(:question_0 "red"))
    (aac--wait-status s 'idle)
    (should (equal (plist-get (car (aac--replies)) :result)
                   '(:action "accept" :content (:question_0 "red"))))
    (should-not (ordo-session-elicitations s))))

(ert-deftest aac-an-elicitation-decline-and-cancel-reply-their-action ()
  (aac--with-session (s `(:turns (((:request "elicitation/create" ,(aac--elicit-params))
                                   (:request "elicitation/create" ,(aac--elicit-params))))))
    (aac--prompt s)
    (aac--wait-status s 'needs-you)
    (should (= 1 (length (aac--entries s 'elicitation))))
    (ordo-session-answer-elicitation s "decline" nil)
    ;; The agent asks its second question once the first is answered.
    (ordo-test-wait-until (lambda () (= 2 (length (aac--entries s 'elicitation)))))
    (should (equal (plist-get (car (aac--replies)) :result) '(:action "decline")))
    (should (= 1 (length (ordo-session-elicitations s))))
    (ordo-session-cancel s)
    (aac--wait-status s 'idle)
    (should (equal (plist-get (cadr (aac--replies)) :result) '(:action "cancel")))
    (should (member "session/cancel" (aac--methods)))))

(ert-deftest aac-a-multi-select-elicitation-replies-an-array ()
  (let ((schema '(:type "object"
                  :properties
                  (:question_0
                   (:type "array" :title "Colours"
                    :items (:anyOf [(:const "red" :title "Red")
                                    (:const "blue" :title "Blue")]))
                   :question_0_custom (:type "string" :title "Other")))))
    (aac--with-session (s `(:turns (((:request "elicitation/create"
                                       ,(aac--elicit-params schema))))))
      (aac--prompt s)
      (aac--wait-status s 'needs-you)
      (ordo-session-answer-elicitation s "accept"
                                       '(:question_0 ["red" "blue"]
                                         :question_0_custom "teal"))
      (aac--wait-status s 'idle)
      (should (equal (plist-get (car (aac--replies)) :result)
                     '(:action "accept"
                       :content (:question_0 ["red" "blue"]
                                 :question_0_custom "teal")))))))

(ert-deftest aac-a-url-elicitation-is-declined ()
  (aac--with-session (s `(:turns (((:request "elicitation/create"
                                    (:sessionId "fake-1" :mode "url"
                                     :message "Open this" :url "https://x"))))))
    (aac--prompt s)
    (aac--wait-status s 'idle)
    (should-not (ordo-session-elicitations s))
    (should (equal (plist-get (car (aac--replies)) :result) '(:action "decline")))))

(ert-deftest aac-an-agent-death-answers-the-cards-it-left ()
  ;; A card left unanswered would keep its menu or prompt opening for a
  ;; request nobody can hear the answer to.
  (let* ((ordo-session-events-functions nil)
         (s (ordo-session-create (make-ordo-acp-backend :name "fake") "/tmp" "t")))
    (ordo-session-set-status s 'working)
    (ordo-acp--put s :ended t)
    (ordo-session-request-permission s '(:request (:id 1) :title "run" :options nil))
    (ordo-session-request-elicitation s '(:request (:id 2) :message "which?"))
    (ordo-acp--shutdown s)
    (should (eq 'cancelled (plist-get (ordo-session-last-entry s 'permission) :answer)))
    (should (eq 'cancelled (plist-get (ordo-session-last-entry s 'elicitation) :answer)))
    (should-not (ordo-session-permissions s))
    (should-not (ordo-session-elicitations s))))

(ert-deftest aacp-an-agent-dying-at-a-default-keeps-the-queue ()
  ;; Its death must not be taken for an answer and the startup gone on
  ;; with: that sent the queued prompt to a dead agent and lost it.
  (let ((aac--setup (lambda (s)
                      (setf (ordo-session-model s) "m1")
                      (ordo-session-send s "waiting"))))
    (aac--with-session (s '(:turns nil :config-exit 3))
      (aac--wait-status s 'failed)
      (should (equal (ordo-session-queue s) '("waiting")))
      (should-not (aac--entries s 'user)))))

(defun aac--elicit-item (session)
  "Return the elicitation item of SESSION's head entry."
  (ordo-chat-elicit--item-make
   session (car (last (ordo-session-entries session)))))

(ert-deftest aac-a-quit-cancels-the-held-elicitation ()
  ;; The C-g path must reply and release the held id, or the agent waits
  ;; forever for an answer that will never come.
  (aac--with-session (s `(:turns (((:request "elicitation/create" ,(aac--elicit-params))))))
    (aac--prompt s)
    (aac--wait-status s 'needs-you)
    (should (= 1 (length (ordo-session-elicitations s))))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) (signal 'quit nil))))
      (ordo-chat-elicit--prompt (aac--elicit-item s)))
    (aac--wait-status s 'idle)
    (should (equal (plist-get (car (aac--replies)) :result) '(:action "cancel")))
    (should-not (ordo-session-elicitations s))
    (should-not (ordo-acp--get s :held-elicitations))))

(ert-deftest aac-an-error-cancels-the-held-elicitation ()
  (aac--with-session (s `(:turns (((:request "elicitation/create" ,(aac--elicit-params))))))
    (aac--prompt s)
    (aac--wait-status s 'needs-you)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) (error "reader blew up"))))
      (ordo-chat-elicit--prompt (aac--elicit-item s)))
    (aac--wait-status s 'idle)
    (should (equal (plist-get (car (aac--replies)) :result) '(:action "cancel")))
    (should-not (ordo-session-elicitations s))
    (should-not (ordo-acp--get s :held-elicitations))))

(ert-deftest aac-mcp-servers-drop-an-entry-with-no-command ()
  ;; A half-written entry has no command, and `executable-find' signals
  ;; on nil.  This runs while the session opens, outside the
  ;; `condition-case' that would turn a failure into a failed session,
  ;; so the entry is left out and said once like any other it cannot
  ;; start.
  (let ((ordo-acp--mcp-reported nil)
        (reported nil))
    (cl-letf (((symbol-function 'message)
               (lambda (fmt &rest args) (push (apply #'format fmt args) reported))))
      (should-not (ordo-acp--usable-mcp-servers
                   (list (list :name "nocommand")
                         (list :name "empty" :command ""))))
      (should (= 2 (length reported)))
      (should (cl-every (lambda (text) (string-match-p "has no command" text))
                        reported)))))

(ert-deftest aac-passes-the-mcp-servers ()
  ;; A server that can start here, so the list under test is the list
  ;; sent: a server whose command is not on PATH, or whose socket is not
  ;; there, is left out, and the default would be on a host with no ordo
  ;; daemon.  See `ordo-acp--usable-mcp-servers'.
  (let ((ordo-session-mcp-servers '((:name "ordo" :command "sh" :args ("mcp")
                                           :env (("ORDO_SOCKET" . "ordo")))))
        (server-socket-dir (make-temp-file "aac-sockets" t)))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "ordo" server-socket-dir))
          (aac--with-session (s '(:turns nil))
            (aac--wait-status s 'idle)
            (let ((servers (plist-get (plist-get (nth 1 (ordo-test-fake-log aac--log))
                                                :params)
                                      :mcpServers)))
              (should (= 1 (length servers)))
              (should (equal (aref servers 0)
                             '(:name "ordo" :command "sh" :args ["mcp"]
                                     :env [(:name "ORDO_SOCKET" :value "ordo")]))))))
      (delete-directory server-socket-dir t))))

(ert-deftest aac-mcp-servers-drop-only-what-cannot-start ()
  "A server the agent cannot start is not handed to it at all."
  (let ((ordo-acp--mcp-reported nil)
        (server-socket-dir (make-temp-file "aac-sockets" t))
        (reported nil)
        (socket (list :name "ordo" :command "sh" :args '("mcp")
                      :env '(("ORDO_SOCKET" . "ordo"))))
        (missing (list :name "gone" :command "no-such-program-xyz" :args nil)))
    (unwind-protect
        (cl-letf (((symbol-function 'message)
                   (lambda (fmt &rest args) (push (apply #'format fmt args) reported))))
          ;; No daemon socket yet, and no such command.
          (should (equal (ordo-acp--usable-mcp-servers (list socket missing)) nil))
          (should (= 2 (length reported)))
          (should (cl-some (lambda (text) (string-match-p "no Emacs daemon" text)) reported))
          (should (cl-some (lambda (text) (string-match-p "not on PATH" text)) reported))
          ;; Each is said once, however many sessions ask.
          (ordo-acp--usable-mcp-servers (list socket missing))
          (should (= 2 (length reported)))
          ;; With the daemon's socket there, the server is kept.
          (with-temp-file (expand-file-name "ordo" server-socket-dir))
          (should (equal (ordo-acp--usable-mcp-servers (list socket)) (list socket))))
      (delete-directory server-socket-dir t))))

(ert-deftest aac-chunks-coalesce-into-one-agent-entry ()
  (aac--with-session (s `(:turns ((,(aac--chunk "agent_message_chunk" "Hel")
                                   ,(aac--chunk "agent_message_chunk" "lo, ")
                                   ,(aac--chunk "agent_message_chunk" "world")))))
    (aac--prompt s)
    (ordo-test-wait-until (lambda () (and (eq (ordo-session-status s) 'idle)
                                         (aac--entries s 'agent))))
    (let ((agents (aac--entries s 'agent)))
      (should (= 1 (length agents)))
      (should (equal (plist-get (car agents) :text) "Hello, world")))))

(ert-deftest aac-thought-and-agent-chunks-are-separate-entries ()
  (aac--with-session (s `(:turns ((,(aac--chunk "agent_thought_chunk" "hm")
                                   ,(aac--chunk "agent_message_chunk" "ok")))))
    (aac--prompt s)
    (ordo-test-wait-until (lambda () (aac--entries s 'agent)))
    (should (equal (plist-get (car (aac--entries s 'thought)) :text) "hm"))
    (should (equal (plist-get (car (aac--entries s 'agent)) :text) "ok"))))

(ert-deftest aac-a-tool-call-update-merges ()
  (aac--with-session (s `(:turns ((,(aac--update "tool_call" :toolCallId "c1"
                                                 :title "Read" :status "pending")
                                   ,(aac--update "tool_call_update" :toolCallId "c1"
                                                 :status "completed")))))
    (aac--prompt s)
    (aac--wait-status s 'working)
    (aac--wait-status s 'idle)
    (let ((tools (aac--entries s 'tool)))
      (should (= 1 (length tools)))
      (should (equal (plist-get (car tools) :status) "completed"))
      (should (equal (plist-get (car tools) :title) "Read")))))

(ert-deftest aac-a-plan-replaces-the-previous-plan ()
  (aac--with-session (s `(:turns ((,(aac--update "plan" :entries [(:content "a")])
                                   ,(aac--update "plan" :entries [(:content "b")])))))
    (aac--prompt s)
    (ordo-test-wait-until (lambda () (aac--entries s 'plan)))
    (aac--wait-status s 'idle)
    (should (= 1 (length (aac--entries s 'plan))))
    (should (equal (plist-get (car (aac--entries s 'plan)) :entries)
                   [(:content "b")]))))

(defun aac--json-update (json)
  "Apply the session/update JSON text to a fresh session, and return the session."
  (let* ((ordo-session-events-functions nil)
         (s (ordo-session-create (make-ordo-test-backend) "/tmp" "t")))
    (ordo-acp--update s (json-parse-string json :object-type 'plist))
    s))

(ert-deftest aac-a-tool-call-from-json-keeps-the-acp-names ()
  (let* ((s (aac--json-update
             "{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"c1\",\"title\":\"Edit\",
\"kind\":\"edit\",\"status\":\"in_progress\",\"locations\":[{\"path\":\"/a\"}],
\"content\":[{\"type\":\"diff\",\"path\":\"/a\",\"oldText\":\"x\",\"newText\":\"y\"}],
\"rawInput\":{\"path\":\"/a\"}}"))
         (e (ordo-session-last-entry s 'tool)))
    (should (equal (plist-get e :toolCallId) "c1"))
    (should (equal (plist-get (aref (plist-get e :locations) 0) :path) "/a"))
    (should (equal (plist-get (aref (plist-get e :content) 0) :type) "diff"))
    (should (plist-get e :rawInput))))

(ert-deftest aac-an-update-cannot-rewrite-the-entry-id-or-type ()
  (let* ((s (aac--json-update
             "{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"c1\",\"status\":\"in_progress\"}"))
         (before (ordo-session-last-entry s 'tool))
         (id (plist-get before :id)))
    (ordo-acp--update
     s (json-parse-string "{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"c1\",
\"id\":99,\"type\":\"notice\",\"title\":\"renamed\"}" :object-type 'plist))
    (let ((e (ordo-session-last-entry s 'tool)))
      (should (eq (plist-get e :id) id))
      (should (eq (plist-get e :type) 'tool))
      (should (equal (plist-get e :title) "renamed"))
      (should (= 1 (length (ordo-session-entries s)))))))

(ert-deftest aac-a-plan-from-json-keeps-its-entries ()
  (let* ((s (aac--json-update
             "{\"sessionUpdate\":\"plan\",\"entries\":[{\"content\":\"a\",\"status\":\"pending\"}]}"))
         (e (ordo-session-last-entry s 'plan)))
    (should (equal (plist-get (aref (plist-get e :entries) 0) :content) "a"))))

(ert-deftest aac-commands-and-mode-are-kept ()
  (aac--with-session (s `(:turns ((,(aac--update "available_commands_update"
                                                 :availableCommands [(:name "x")])
                                   ,(aac--update "current_mode_update"
                                                 :currentModeId "plan")
                                   ,(aac--update "something_new" :x 1)))))
    (aac--prompt s)
    (aac--wait-status s 'working)
    (aac--wait-status s 'idle)
    (should (equal (ordo-session-commands s) [(:name "x")]))
    (should (equal (ordo-backend-mode (ordo-session-backend s) s) "plan"))))

(ert-deftest aac-a-mode-update-runs-info-changed-and-does-not-save ()
  (let* ((seen nil) (saves 0)
         (ordo-session-events-functions
          (list (lambda (_s event _entry) (push event seen))
                #'ordo-session--persist))
         (s (ordo-session-create (make-ordo-test-backend) "/tmp" "t")))
    (setf (ordo-session-status s) 'idle)
    (setq seen nil)
    (cl-letf (((symbol-function 'ordo-session-save) (lambda (_s) (cl-incf saves))))
      (ordo-acp--update s '(:sessionUpdate "current_mode_update" :currentModeId "plan")))
    (should (equal seen '(info-changed)))
    (should (= saves 0))))

(ert-deftest aac-permission-allow-replies-with-the-allow-option ()
  (aac--with-session (s `(:turns (((:request "session/request_permission"
                                             (:sessionId "fake-1"
                                              :toolCall (:toolCallId "t1" :title "Run ls")
                                              :options [(:optionId "ok" :name "Allow"
                                                         :kind "allow_once")
                                                        (:optionId "no" :name "Deny"
                                                         :kind "reject_once")]))))))
    (aac--prompt s)
    (aac--wait-status s 'needs-you)
    (should (equal (plist-get (car (aac--entries s 'permission)) :title) "Run ls"))
    (ordo-session-answer s 'allow)
    (aac--wait-status s 'idle)
    (should (equal (plist-get (car (aac--replies)) :result)
                   '(:outcome (:outcome "selected" :optionId "ok"))))))

(ert-deftest aac-answer-falls-back-when-no-option-has-the-kind ()
  (aac--with-session (s `(:turns (((:raw ,(aac--permission-line 901 "first" "weird" t))
                                   (:raw ,(aac--permission-line 902 "first" "weird" "other"))
                                   (:raw ,(aac--permission-line 903 "only" "weird"))
                                   (:sleep 30)))))
    (aac--prompt s)
    (ordo-test-wait-until (lambda () (= 3 (length (ordo-session-permissions s)))))
    (ordo-session-answer s 'always)      ; no allow_always: the first
    (ordo-session-answer s 'deny)        ; no reject_once at all: the last
    (ordo-session-answer s 'deny)        ; a single option is both
    (ordo-test-wait-until (lambda () (= 3 (length (aac--replies)))))
    (should (equal (mapcar (lambda (r) (plist-get (plist-get (plist-get r :result)
                                                             :outcome)
                                                  :optionId))
                           (aac--replies))
                   '("first" "no" "only")))))

(ert-deftest aac-a-second-permission-waits-its-turn ()
  (aac--with-session (s `(:turns (((:raw ,(aac--permission-line 901 "ok" "allow_once" t))
                                   (:raw ,(aac--permission-line 902 "ok" "allow_once" t))
                                   (:sleep 30)))))
    (aac--prompt s)
    (ordo-test-wait-until (lambda () (= 2 (length (ordo-session-permissions s)))))
    (should (= 1 (length (aac--entries s 'permission))))
    (should-not (aac--replies))
    (ordo-session-answer s 'allow)
    (ordo-test-wait-until (lambda () (= 1 (length (aac--replies)))))
    (should (equal (plist-get (car (aac--replies)) :id) 901))
    (should (= 2 (length (aac--entries s 'permission))))
    (should (eq (ordo-session-status s) 'needs-you))
    (ordo-session-answer s 'deny)
    (ordo-test-wait-until (lambda () (= 2 (length (aac--replies)))))
    (should (equal (plist-get (cadr (aac--replies)) :id) 902))
    (should (equal (plist-get (plist-get (plist-get (cadr (aac--replies)) :result)
                                         :outcome)
                              :optionId)
                   "no"))
    (should (eq (ordo-session-status s) 'working))))

(ert-deftest aac-cancel-sends-cancel-and-answers-permissions-cancelled ()
  (aac--with-session (s `(:turns (((:raw ,(aac--permission-line 901 "ok" "allow_once"))
                                   (:raw ,(aac--permission-line 902 "ok" "allow_once"))
                                   (:sleep 30)))))
    (aac--prompt s)
    (ordo-test-wait-until (lambda () (= 2 (length (ordo-session-permissions s)))))
    (ordo-session-cancel s)
    (aac--wait-status s 'idle)
    (should (= 2 (length (aac--replies))))
    (dolist (r (aac--replies))
      (should (equal (plist-get r :result) '(:outcome (:outcome "cancelled")))))
    (should (member "session/cancel" (aac--methods)))
    (should (equal (plist-get (car (last (ordo-test-fake-log aac--log))) :method)
                   "session/cancel"))))

;; The agent ends its turn with a request unanswered.  The request must not
;; stay pending in an idle session, and the agent gets exactly one reply.
(ert-deftest aac-a-request-left-over-at-turn-end-is-cancelled ()
  (aac--with-session (s `(:turns (((:raw ,(aac--permission-line 901 "ok" "allow_once"))
                                   (:stop "cancelled")))))
    (aac--prompt s)
    (ordo-test-wait-until (lambda () (aac--replies)))
    (aac--wait-status s 'idle)
    (should-not (ordo-session-permissions s))
    (should (eq (plist-get (car (aac--entries s 'permission)) :answer) 'cancelled))
    (accept-process-output nil 0.3)
    (should (equal (mapcar (lambda (r) (plist-get r :id)) (aac--replies)) '(901)))
    (should (equal (plist-get (car (aac--replies)) :result)
                   '(:outcome (:outcome "cancelled"))))))

(ert-deftest aac-a-prompt-before-the-session-exists-is-queued ()
  (aac--with-session (s '(:turns nil))
    (should (eq (ordo-session-status s) 'starting))
    (ordo-session-send s "early")
    (should (equal (ordo-session-queue s) '("early")))
    (ordo-test-wait-until (lambda () (member "session/prompt" (aac--methods))))
    (should (equal (aac--methods) '("initialize" "session/new" "session/prompt")))
    (should (equal (plist-get (plist-get (nth 2 (ordo-test-fake-log aac--log)) :params)
                              :prompt)
                   [(:type "text" :text "early")]))
    (aac--wait-status s 'idle)
    (should-not (ordo-session-queue s))))

(ert-deftest aac-a-dead-agent-fails-the-session ()
  (aac--with-session (s '(:turns (((:exit 3)))))
    (aac--prompt s "one")
    (ordo-session-send s "two")
    (aac--wait-status s 'failed)
    (should (cl-some (lambda (e) (string-match-p "exit status 3" (plist-get e :text)))
                     (aac--entries s 'notice)))
    (should (equal (ordo-session-queue s) '("two")))))

(ert-deftest aac-junk-on-stdout-becomes-a-truncated-notice ()
  (aac--with-session (s `(:turns (((:raw ,(make-string 300 ?x))))))
    (aac--prompt s)
    (ordo-test-wait-until (lambda () (aac--entries s 'notice)))
    (let ((text (plist-get (car (aac--entries s 'notice)) :text)))
      (should (string-match-p (make-string 200 ?x) text))
      (should-not (string-match-p (make-string 201 ?x) text)))
    (aac--wait-status s 'idle)))

(ert-deftest aac-an-unknown-client-method-is-refused ()
  (aac--with-session (s '(:turns (((:request "terminal/create"
                                             (:sessionId "fake-1" :command "ls"))))))
    (aac--prompt s)
    (aac--wait-status s 'idle)
    (should (equal (plist-get (plist-get (car (aac--replies)) :error) :code) -32601))))

(ert-deftest aac-start-failure-fails-the-session-with-a-notice ()
  (let* ((ordo-session-events-functions nil) ; no save: this test has no database
         (s (ordo-session-create
             (make-ordo-acp-backend :name "none" :command '("false")) "/tmp" "t")))
    (ordo-backend-start (ordo-session-backend s) s)
    (aac--wait-status s 'failed)
    (should (aac--entries s 'notice))))

(ert-deftest aac-end-kills-the-process ()
  (aac--with-session (s '(:turns nil))
    (aac--wait-status s 'idle)
    (let ((proc (plist-get (ordo-session-state s) :process)))
      (should (process-live-p proc))
      (ordo-session-end s)
      (ordo-test-wait-until (lambda () (not (process-live-p proc))))
      (accept-process-output nil 0.2)
      (should (eq (ordo-session-status s) 'done))
      (should-not (aac--entries s 'notice))
      (ordo-test-wait-until (lambda () (not (aac--buffers-of s)))))))

(ert-deftest aac-a-dead-agent-keeps-only-its-stderr-buffer ()
  (ordo-test-with-temp-store
    (aac--with-session (s '(:turns (((:exit 3)))))
      (aac--prompt s)
      (aac--wait-status s 'failed)
      (ordo-test-wait-until
       (lambda () (equal (aac--buffers-of s)
                         (list (format " *ordo-acp %s stderr*" (ordo-session-id s))))))
      (ordo-session-end s)
      (should-not (aac--buffers-of s)))))

(ert-deftest aac-an-ended-session-lets-go-of-its-process ()
  "Emacs keeps every session, and a dead process keeps its killed buffers."
  (aac--with-session (s '(:turns nil))
    (aac--wait-status s 'idle)
    (ordo-session-end s)
    (ordo-test-wait-until
     (lambda () (not (or (plist-get (ordo-session-state s) :process)
                         (plist-get (ordo-session-state s) :conn)))))))

(ert-deftest aac-a-failed-session-lets-go-of-its-process-when-ended ()
  "Until then its process leads to the stderr buffer kept for diagnosis."
  (ordo-test-with-temp-store
    (aac--with-session (s '(:turns (((:exit 3)))))
      (aac--prompt s)
      (aac--wait-status s 'failed)
      (accept-process-output nil 0.2)
      (should (plist-get (ordo-session-state s) :process))
      (ordo-session-end s)
      (should-not (plist-get (ordo-session-state s) :process))
      (should-not (plist-get (ordo-session-state s) :conn)))))

(ert-deftest aac-a-blank-session-resumes-as-new ()
  ;; It was never saved, so no transcript says it holds no message.
  (aac--with-session (s '(:turns nil))
    (aac--wait-status s 'idle)
    (ordo-session-end s)
    (ordo-backend-resume (ordo-session-backend s) s)
    (aac--wait-status s 'idle)
    (should (equal (aac--methods)
                   '("initialize" "session/new" "initialize" "session/new")))
    (should (ordo-session-blank-p s))))

(ert-deftest aac-ending-a-failed-session-saves-it-as-done ()
  (let* ((seen nil) (saved nil)
         (ordo-session-events-functions
          (list (lambda (_s event _entry) (push event seen))
                #'ordo-session--persist))
         (s (ordo-session-create
             (make-ordo-acp-backend :name "none" :command '("false")) "/tmp" "t")))
    (setf (ordo-session-status s) 'failed
          ;; A blank session is not saved, and a crew member's is never blank.
          (ordo-session-crew s) t)
    (setq seen nil)
    (cl-letf (((symbol-function 'ordo-session-save)
               (lambda (s) (push (ordo-session-status s) saved))))
      (ordo-session-end s))
    (should (equal (reverse seen) '(status-changed ended)))
    (should (equal saved '(done)))))

(ert-deftest aac-a-failed-spawn-leaves-no-buffer ()
  (let* ((ordo-session-events-functions nil) ; no save: this test has no database
         (s (ordo-session-create
            (make-ordo-acp-backend :name "none" :command '("/nonexistent/agent"))
            "/tmp" "t")))
    (ordo-backend-start (ordo-session-backend s) s)
    (should (eq (ordo-session-status s) 'failed))
    (should-not (aac--buffers-of s))))

(ert-deftest aac-a-running-agent-logs-no-events ()
  "`jsonrpc.el' makes the events buffer whatever it is told; it stays empty."
  (aac--with-session (s '(:turns nil))
    (aac--wait-status s 'idle)
    (let ((events (get-buffer (format "*ordo-acp %s events*" (ordo-session-id s)))))
      (should events)
      (should (zerop (buffer-size events))))))

;;; test-ordo-acp.el ends here

;;;; Per-session MCP servers, model and usage

(defun aac--new-params ()
  "Return the params of the `session/new' the fake agent received."
  (plist-get (cl-find "session/new" (ordo-test-fake-log aac--log)
                      :key (lambda (m) (plist-get m :method)) :test #'equal)
             :params))

(ert-deftest aacp-session-mcp-servers-override ()
  ;; A command that is on PATH, so the list under test is the list sent.
  (let ((aac--setup (lambda (s) (setf (ordo-session-mcp-servers s)
                                      '((:name "only" :command "sh"))))))
    (aac--with-session (s '(:turns nil))
      (aac--wait-status s 'idle)
      (let ((servers (plist-get (aac--new-params) :mcpServers)))
        (should (= 1 (length servers)))
        (should (equal (plist-get (aref servers 0) :name) "only")))))
  ;; nil falls back to the defcustom.  Its default names an Emacs daemon's
  ;; socket, which this machine may not have, so the fallback is given a
  ;; server that needs none.
  (let ((ordo-session-mcp-servers '((:name "fallback" :command "sh"))))
    (aac--with-session (s '(:turns nil))
      (aac--wait-status s 'idle)
      (should (equal (plist-get (aref (plist-get (aac--new-params) :mcpServers) 0) :name)
                     "fallback")))))

(ert-deftest aacp-session-mcp-servers-override-on-load ()
  (let* ((aac--log (make-temp-file "aac-log"))
         (aac--sessions nil)
         (ordo-session-events-functions nil)
         (backend (make-ordo-acp-backend
                   :name "fake"
                   :command (ordo-test-fake-agent
                             (aac--scenario '(:capabilities (:loadSession t))) aac--log)))
         (s (ordo-session-create backend "/tmp" "t")))
    (push s aac--sessions)
    (setf (ordo-session-backend-id s) "fake-1"
          (ordo-session-status s) 'done
          (ordo-session-stale s) t
          (ordo-session-mcp-servers s) '((:name "only" :command "sh")))
    (unwind-protect
        (progn
          (ordo-backend-resume backend s)
          (aac--wait-status s 'idle)
          (let* ((load (cl-find "session/load" (ordo-test-fake-log aac--log)
                                :key (lambda (m) (plist-get m :method)) :test #'equal))
                 (servers (plist-get (plist-get load :params) :mcpServers)))
            (should (= 1 (length servers)))
            (should (equal (plist-get (aref servers 0) :name) "only"))))
      (when-let* ((p (plist-get (ordo-session-state s) :process)))
        (set-process-sentinel p #'ignore)
        (delete-process p)))))

(ert-deftest aacp-model-set-after-new ()
  (let ((aac--setup (lambda (s) (setf (ordo-session-model s) "m1"))))
    (aac--with-session (s '(:turns nil
                            :config-result (:configOptions [(:id "model" :currentValue "m1")])))
      (aac--wait-status s 'idle)
      (let ((methods (aac--methods)))
        (should (< (cl-position "session/new" methods :test #'equal)
                   (cl-position "session/set_config_option" methods :test #'equal))))
      (let ((set (cl-find "session/set_config_option" (ordo-test-fake-log aac--log)
                          :key (lambda (m) (plist-get m :method)) :test #'equal)))
        (should (equal (plist-get set :params)
                       '(:sessionId "fake-1" :configId "model" :value "m1"))))
      (should (equal (ordo-session-model s) "m1")))))

(ert-deftest aacp-model-recorded-from-new ()
  (aac--with-session (s '(:turns nil
                          :new-result (:sessionId "fake-1"
                                       :configOptions [(:id "mode" :currentValue "x")
                                                       (:id "model" :currentValue "m0")])))
    (aac--wait-status s 'idle)
    (should (equal (ordo-session-model s) "m0"))
    (should-not (member "session/set_config_option" (aac--methods)))))

(ert-deftest aacp-model-recorded-from-set-config-result ()
  (let ((aac--setup (lambda (s) (setf (ordo-session-model s) "m1"))))
    (aac--with-session (s '(:turns nil
                            :new-result (:sessionId "fake-1"
                                         :configOptions [(:id "model" :currentValue "m0")])
                            :config-result (:configOptions [(:id "model" :currentValue "m1x")])))
      (aac--wait-status s 'idle)
      (should (equal (ordo-session-model s) "m1x")))))

(ert-deftest aacp-usage-update-stored ()
  (let* ((seen nil)
         (ordo-session-events-functions (list (lambda (_s event _e) (push event seen))))
         (s (ordo-session-create (make-ordo-test-backend) "/tmp" "t")))
    (setq seen nil)
    (ordo-acp--update s '(:sessionUpdate "usage_update" :used 5 :size 100))
    (should (equal (ordo-session-usage s) '(:sessionUpdate "usage_update" :used 5 :size 100)))
    (should (equal seen '(info-changed)))))

(ert-deftest aacp-set-model-failure-is-a-startup-step ()
  ;; As agent-shell: a refused default is shown in the bootstrap block,
  ;; and the session starts on what the agent chose.
  (let ((aac--setup (lambda (s) (setf (ordo-session-model s) "m1"))))
    (aac--with-session (s '(:turns nil :config-error t))
      (aac--wait-status s 'idle)
      (should-not (aac--entries s 'notice))
      (should (member '(:setting "model" :value "m1") (ordo-session-startup s)))
      (should (member '(:unapplied "model" :value "m1" :message "bad model")
                      (ordo-session-startup s)))
      (should-not (member '(:set "model") (ordo-session-startup s))))))

(ert-deftest aacp-a-new-session-reports-its-steps ()
  (aac--with-session (s '(:turns nil :capabilities (:loadSession t)))
    (aac--wait-status s 'idle)
    (should (equal (ordo-session-startup s)
                   '((:step "Creating client...") (:step "Subscribing...")
                     (:step "Initializing...") (:capabilities (:loadSession t))
                     (:step "Creating session...") (:ready t))))))

(ert-deftest aacp-a-failed-start-stops-at-its-step ()
  (aac--with-session (s '(:turns nil :new-error (-32603 "nope")))
    (aac--wait-status s 'failed)
    (should (equal (car (last (ordo-session-startup s))) '(:step "Creating session...")))
    (should (equal (plist-get (car (aac--entries s 'notice)) :error)
                   '(:code -32603 :message "nope")))))

;;;; Data agent-shell renders

(defmacro aac--with-unit (spec &rest body)
  "Run BODY with (SESSION EVENTS) of SPEC bound to a test-backend session.
EVENTS names a variable holding the events seen, newest first."
  (declare (indent 1))
  `(let* ((,(cadr spec) nil)
          (ordo-session-events-functions
           (list (lambda (_s event _e) (push event ,(cadr spec)))))
          (,(car spec) (ordo-session-create (make-ordo-test-backend) "/tmp" "t")))
     (setq ,(cadr spec) nil)
     ,@body))

(ert-deftest aacp-message-id-splits ()
  (aac--with-unit (s seen)
    (ordo-acp--update s '(:sessionUpdate "agent_message_chunk" :messageId "m1"
                         :content (:type "text" :text "a")))
    (ordo-acp--update s '(:sessionUpdate "agent_message_chunk" :messageId "m2"
                         :content (:type "text" :text "b")))
    (ordo-acp--update s '(:sessionUpdate "agent_message_chunk" :messageId "m2"
                         :content (:type "text" :text "c")))
    (let ((agents (aac--entries s 'agent)))
      (should (equal (mapcar (lambda (e) (plist-get e :text)) agents) '("a" "bc")))
      (should (equal (mapcar (lambda (e) (plist-get e :messageId)) agents) '("m1" "m2"))))))

(ert-deftest aacp-image-content-kept ()
  (aac--with-unit (s seen)
    (let ((image '(:type "image" :mimeType "image/png" :data "iVBO")))
      (ordo-acp--update s '(:sessionUpdate "agent_message_chunk"
                           :content (:type "text" :text "a")))
      (ordo-acp--update s `(:sessionUpdate "agent_message_chunk" :content ,image))
      (ordo-acp--update s '(:sessionUpdate "agent_message_chunk"
                           :content (:type "text" :text "b")))
      (let ((agents (aac--entries s 'agent)))
        (should (= 1 (length agents)))
        (should (equal (plist-get (car agents) :text) "ab"))
        (should (equal (plist-get (car agents) :content)
                       `((:type "text" :text "a") ,image (:type "text" :text "b"))))))))

(ert-deftest aacp-permission-keeps-tool-call ()
  (aac--with-unit (s seen)
    (ordo-acp--hold-permission
     s 7 '(:sessionId "fake-1"
           :toolCall (:toolCallId "t1" :title "Edit /a" :kind "edit"
                      :rawInput (:path "/a")
                      :content [(:type "diff" :path "/a" :oldText "x" :newText "y")])
           :options [(:optionId "ok" :name "Allow" :kind "allow_once")]))
    (let* ((entry (ordo-session-last-entry s 'permission))
           (call (plist-get entry :toolCall)))
      (should (equal (plist-get entry :title) "Edit /a"))
      (should (equal (plist-get call :kind) "edit"))
      (should (equal (plist-get (aref (plist-get call :content) 0) :newText) "y")))))

(ert-deftest aacp-session-info-title ()
  (aac--with-unit (s seen)
    (ordo-acp--update s '(:sessionUpdate "session_info_update" :title "Fix the parser"))
    (should (equal (ordo-session-title s) "Fix the parser"))
    (should (equal seen '(info-changed)))))

(ert-deftest aacp-crew-session-keeps-its-title ()
  (aac--with-unit (s seen)
    (setf (ordo-session-crew s) t)
    (ordo-acp--update s '(:sessionUpdate "session_info_update" :title "Fix the parser"))
    (should (equal (ordo-session-title s) "t"))
    (should-not seen)))

(ert-deftest aacp-empty-title-kept ()
  (aac--with-unit (s seen)
    (ordo-acp--update s '(:sessionUpdate "session_info_update" :title ""))
    (should (equal (ordo-session-title s) "t"))
    (ordo-acp--update s '(:sessionUpdate "tool_call" :toolCallId "c1" :title "Read /a"))
    (ordo-acp--update s '(:sessionUpdate "tool_call_update" :toolCallId "c1" :title ""
                         :status "in_progress"))
    (let ((tool (ordo-session-last-entry s 'tool)))
      (should (equal (plist-get tool :title) "Read /a"))
      (should (equal (plist-get tool :status) "in_progress")))))

(ert-deftest aacp-config-option-update ()
  (aac--with-unit (s seen)
    (ordo-acp--update s '(:sessionUpdate "config_option_update"
                         :configOptions [(:id "model" :category "model" :currentValue "m2")
                                         (:id "effort" :category "thought_level"
                                          :currentValue "low")]))
    (should (equal (mapcar (lambda (o) (plist-get o :id)) (ordo-session-config-options s))
                   '("model" "effort")))
    (should (equal (ordo-session-model s) "m2"))
    (should (memq 'info-changed seen))))

(defconst aac--modes
  '(:currentModeId "default"
    :availableModes [(:id "default" :name "Default") (:id "auto" :name "Auto")])
  "A `modes' object as `session/new' sends it.")

(ert-deftest aacp-modes-kept ()
  (aac--with-session (s `(:turns nil :new-result (:sessionId "fake-1" :modes ,aac--modes)))
    (aac--wait-status s 'idle)
    (should (equal (ordo-session-modes s) aac--modes))
    (should (equal (ordo-backend-mode (ordo-session-backend s) s) "default"))
    (ordo-acp--update s '(:sessionUpdate "current_mode_update" :currentModeId "auto"))
    (should (equal (plist-get (ordo-session-modes s) :currentModeId) "auto")))
  ;; `session/load' keeps them too.
  (let* ((aac--log (make-temp-file "aac-log"))
         (ordo-session-events-functions nil)
         (backend (make-ordo-acp-backend
                   :name "fake"
                   :command (ordo-test-fake-agent
                             (aac--scenario `(:capabilities (:loadSession t)
                                              :load-result (:modes ,aac--modes)))
                             aac--log)))
         (s (ordo-session-create backend "/tmp" "t")))
    (setf (ordo-session-backend-id s) "fake-1"
          (ordo-session-status s) 'done
          (ordo-session-stale s) t)
    (unwind-protect
        (progn
          (ordo-backend-resume backend s)
          (aac--wait-status s 'idle)
          (should (equal (ordo-session-modes s) aac--modes)))
      (when-let* ((p (plist-get (ordo-session-state s) :process)))
        (set-process-sentinel p #'ignore)
        (delete-process p)))))

(defun aac--sent (method)
  "Return the params of the last METHOD request the fake agent received."
  (plist-get (cl-find method (reverse (ordo-test-fake-log aac--log))
                      :key (lambda (m) (plist-get m :method)) :test #'equal)
             :params))

(ert-deftest aacp-set-mode-sends ()
  (aac--with-session (s `(:turns nil :new-result (:sessionId "fake-1" :modes ,aac--modes)))
    (aac--wait-status s 'idle)
    (ordo-session-set-mode s "auto")
    (ordo-test-wait-until (lambda () (equal (ordo-backend-mode (ordo-session-backend s) s) "auto")))
    (should (equal (aac--sent "session/set_mode") '(:sessionId "fake-1" :modeId "auto")))))

(ert-deftest aacp-set-thought-level-sends ()
  (aac--with-session (s '(:turns nil
                          :new-result (:sessionId "fake-1"
                                       :configOptions [(:id "effort" :category "thought_level"
                                                        :currentValue "low")])
                          :config-result (:configOptions [(:id "effort" :category "thought_level"
                                                           :currentValue "high")])))
    (aac--wait-status s 'idle)
    (ordo-session-set-thought-level s "high")
    (ordo-test-wait-until
     (lambda () (equal (plist-get (car (ordo-session-config-options s)) :currentValue) "high")))
    (should (equal (aac--sent "session/set_config_option")
                   '(:sessionId "fake-1" :configId "effort" :value "high")))))

(ert-deftest aacp-default-mode-applied ()
  (let* ((ordo-session-default-modes '(("claude" . "auto")))
         (aac--log (make-temp-file "aac-log"))
         (ordo-session-events-functions nil)
         (backend (make-ordo-acp-backend
                   :name "claude"
                   :command (ordo-test-fake-agent
                             (aac--scenario `(:turns nil :new-result (:sessionId "fake-1"
                                                                      :modes ,aac--modes)))
                             aac--log)))
         (s (ordo-session-create backend "/tmp" "t")))
    (unwind-protect
        (progn
          (ordo-backend-start backend s)
          (aac--wait-status s 'idle)
          (should (equal (aac--methods) '("initialize" "session/new" "session/set_mode")))
          (should (equal (aac--sent "session/set_mode") '(:sessionId "fake-1" :modeId "auto")))
          (should (equal (ordo-backend-mode backend s) "auto"))
          (should (equal (last (ordo-session-startup s) 2)
                         '((:setting "session mode" :value "auto") (:set "session mode")))))
      (when-let* ((p (plist-get (ordo-session-state s) :process)))
        (set-process-sentinel p #'ignore)
        (delete-process p)))))

(ert-deftest aacp-default-mode-sent-when-current ()
  ;; As agent-shell, which asks for its default mode whatever the agent is in.
  (let* ((ordo-session-default-modes '(("claude" . "plan")))
         (aac--log (make-temp-file "aac-log"))
         (ordo-session-events-functions nil)
         (backend (make-ordo-acp-backend
                   :name "claude"
                   :command (ordo-test-fake-agent
                             (aac--scenario '(:turns nil :new-result
                                                     (:sessionId "fake-1"
                                                      :modes (:currentModeId "plan"
                                                              :availableModes [(:id "plan")]))))
                             aac--log)))
         (s (ordo-session-create backend "/tmp" "t")))
    (unwind-protect
        (progn
          (ordo-backend-start backend s)
          (aac--wait-status s 'idle)
          (should (member "session/set_mode" (aac--methods))))
      (when-let* ((p (plist-get (ordo-session-state s) :process)))
        (set-process-sentinel p #'ignore)
        (delete-process p)))))

(ert-deftest aacp-default-mode-applied-on-resume ()
  ;; As agent-shell, which sets its defaults after a load too.
  (let* ((ordo-session-default-modes '(("claude" . "plan")))
         (aac--log (make-temp-file "aac-log"))
         (ordo-session-events-functions nil)
         (backend (make-ordo-acp-backend
                   :name "claude"
                   :command (ordo-test-fake-agent
                             (aac--scenario '(:capabilities (:loadSession t)))
                             aac--log)))
         (s (ordo-session-create backend "/tmp" "t")))
    (setf (ordo-session-backend-id s) "fake-1"
          (ordo-session-status s) 'done
          (ordo-session-stale s) t)
    (unwind-protect
        (progn
          (ordo-backend-resume backend s)
          (aac--wait-status s 'idle)
          (should (equal (aac--methods) '("initialize" "session/load" "session/set_mode")))
          (should (member '(:set "session mode") (ordo-session-startup s))))
      (when-let* ((p (plist-get (ordo-session-state s) :process)))
        (set-process-sentinel p #'ignore)
        (delete-process p)))))

(ert-deftest aacp-resume-of-unprompted-session-starts-afresh ()
  ;; Claude Code stores nothing until the first prompt, so `session/load'
  ;; of such a session fails with "Resource not found".  A transcript with
  ;; no message is that session: it gets `session/new' instead.
  (let* ((ordo-session-directory (make-temp-file "aac-sessions" t))
         (aac--log (make-temp-file "aac-log"))
         (ordo-session-events-functions nil)
         (backend (make-ordo-acp-backend
                   :name "fake"
                   :command (ordo-test-fake-agent
                             (aac--scenario '(:capabilities (:loadSession t)))
                             aac--log)))
         (s (ordo-session-create backend "/tmp" "t")))
    (setf (ordo-session-backend-id s) "never-stored"
          (ordo-session-status s) 'done)
    (ordo-session--write-transcript s)
    (unwind-protect
        (progn
          (ordo-backend-resume backend s)
          (aac--wait-status s 'idle)
          (should (equal (aac--methods) '("initialize" "session/new")))
          (should (equal (ordo-session-backend-id s) "fake-1")))
      (when-let* ((p (plist-get (ordo-session-state s) :process)))
        (set-process-sentinel p #'ignore)
        (delete-process p))
      (delete-directory ordo-session-directory t))))

(ert-deftest aacp-model-found-by-category ()
  (aac--with-unit (s seen)
    (ordo-acp--update s '(:sessionUpdate "config_option_update"
                         :configOptions [(:id "effort" :category "thought_level"
                                          :currentValue "low")
                                         (:id "llm" :category "model" :currentValue "m3")]))
    (should (equal (ordo-session-model s) "m3"))
    (should (equal (ordo-acp--model-id s) "llm"))))

(ert-deftest aacp-model-found-by-id-without-category ()
  (aac--with-unit (s seen)
    (ordo-acp--update s '(:sessionUpdate "config_option_update"
                         :configOptions [(:id "mode" :currentValue "x")
                                         (:id "model" :currentValue "m4")]))
    (should (equal (ordo-session-model s) "m4"))
    (should (equal (ordo-acp--model-id s) "model"))))

(ert-deftest aacp-set-model-uses-the-category-option ()
  (aac--with-session (s '(:turns nil
                          :new-result (:sessionId "fake-1"
                                       :configOptions [(:id "llm" :category "model"
                                                        :currentValue "m0")])
                          :config-result (:configOptions [(:id "llm" :category "model"
                                                           :currentValue "m1")])))
    (aac--wait-status s 'idle)
    (ordo-session-set-model s "m1")
    (ordo-test-wait-until (lambda () (equal (ordo-session-model s) "m1")))
    (should (equal (aac--sent "session/set_config_option")
                   '(:sessionId "fake-1" :configId "llm" :value "m1")))))
