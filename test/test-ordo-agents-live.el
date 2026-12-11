;;; test-ordo-agents-live.el --- the real agents, opt in -*- lexical-binding: t; -*-
;; Every other suite runs against the fake agent.  The first two start the
;; real `pi-bolt' and `claude-agent-acp' and make one small model call each,
;; through whatever provider the agent is configured with, so they cost money
;; and need credentials.  The `alive-gonk' tests run native sessions on a
;; local llama.cpp server at http://127.0.0.1:8080/v1 (Gonk), and skip when
;; it does not answer.  They all run only with ORDO_LIVE_AGENTS=1, and CI
;; does not set it.
(require 'ert)
(defvar aal-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path aal-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'ordo-acp)
(require 'ordo-native)
(require 'ordo-test-helpers)

(defun aal--live-p (program)
  "Return non-nil when live tests are enabled and PROGRAM is on `exec-path'."
  (and (equal (getenv "ORDO_LIVE_AGENTS") "1") (executable-find program)))

(defun aal--ready-p (session)
  "Return non-nil when SESSION is idle and an agent entry says \"ready\"."
  (and (eq (ordo-session-status session) 'idle)
       (cl-some (lambda (e)
                  (and (eq (plist-get e :type) 'agent)
                       (string-match-p "ready" (downcase (or (plist-get e :text) "")))))
                (ordo-session-entries session))))

(defun aal--answers (name command)
  "Start backend NAME running COMMAND and check it answers a prompt.
On failure the agent's stderr buffer is included in the error."
  (ordo-test-with-temp-db
   (let* ((ordo-session-directory (make-temp-file "aal-sessions" t))
          (ordo-session-events-functions nil)
          ;; The default server runs `ordo mcp', which needs a daemon.
          (ordo-session-mcp-servers nil)
          (project (make-temp-file "aal-project" t))
          (backend (make-ordo-acp-backend :name name :command command))
          (session (ordo-session-create backend project name)))
     (unwind-protect
         (progn
           (ordo-backend-start backend session)
           ;; The session is `starting', so the prompt waits in the queue.
           (ordo-session-send session "reply with the single word ready")
           (condition-case err
               (ordo-test-wait-until (lambda () (aal--ready-p session)) 120)
             (ert-test-failed
              (let ((stderr (get-buffer (format "*ordo-acp %s stderr*" (ordo-session-id session)))))
                (ert-fail (list (cadr err) (ordo-session-status session)
                                (ordo-session-entries session)
                                (and stderr (with-current-buffer stderr (buffer-string)))))))))
       (ignore-errors (ordo-session-end session))
       (delete-directory project t)
       (delete-directory ordo-session-directory t)))))

(ert-deftest alive-pi-answers-a-prompt ()
  (skip-unless (aal--live-p "pi-bolt"))
  (aal--answers "pi" '("pi-bolt" "--acp")))

(ert-deftest alive-claude-answers-a-prompt ()
  (skip-unless (aal--live-p "claude-agent-acp"))
  (aal--answers "claude" '("claude-agent-acp")))

;;;; Native sessions on Gonk

(defconst aal-gonk-url "http://127.0.0.1:8080/v1"
  "Gonk's OpenAI-compatible endpoint, a local llama.cpp server.")

(defun aal--gonk-p ()
  "Return non-nil when live tests are enabled and Gonk lists its models within 2 s."
  (and (equal (getenv "ORDO_LIVE_AGENTS") "1")
       (ignore-errors
         (plz 'get (concat aal-gonk-url "/models")
           :as 'string :then 'sync :connect-timeout 2 :timeout 2))))

(defvar aal--report nil
  "Lines saying what each step of a Gonk test did, newest first.")

(defvar aal--bodies nil
  "The bodies of the chat requests sent during a Gonk test, newest first.")

(defun aal--record-body (_provider body &rest _)
  "Keep BODY, a chat request's body, in `aal--bodies'."
  (push body aal--bodies))

(defun aal--write-project (dir)
  "Write the scratch project's files into DIR."
  (cl-flet ((put (name text)
              (let ((file (expand-file-name name dir)))
                (make-directory (file-name-directory file) t)
                (with-temp-file file (insert text)))))
    (put "AGENTS.md" "# Scratch project\n\nThis is a scratch project for a live test. Keep replies short.\n")
    (put "notes.txt" "colour: red\n")
    ;; Long enough that its read result alone is worth a summary.
    (put "src/util.el"
         (concat "(defun frobnicate (x)\n  \"Return X times seven.\"\n  (* x 7))\n\n"
                 (mapconcat (lambda (n)
                              (format ";; Padding line %d, which makes this file long enough to be worth summarizing.\n" n))
                            (number-sequence 1 75) "")))))

(defmacro aal-with-gonk (spec &rest body)
  "Run BODY with S, a native session on Gonk in PROJECT, as SPEC (S PROJECT) says.
The project, database and session directory are temporary.
Every chat request's body is kept in `aal--bodies', and `aal--report'
is printed at the end, also when BODY fails."
  (declare (indent 1))
  (let ((s (car spec)) (project (cadr spec)))
    `(ordo-test-with-temp-db
      (let* ((ordo-session-directory (make-temp-file "aal-sessions" t))
             (ordo-session-events-functions nil)
             (ordo-session--registry (make-hash-table :test #'equal))
             (ordo-native-global-instructions nil)
             (ordo-session-default-modes nil)
             (ordo-session-providers (list (list "gonk" :url aal-gonk-url)))
             (,project (make-temp-file "aal-project" t))
             (aal--report nil)
             (aal--bodies nil)
             (,s (progn (aal--write-project ,project)
                        (ordo-session-create (make-ordo-native-backend :name "gonk")
                                             ,project "gonk"))))
        (advice-add 'ordo-native-api-chat :before #'aal--record-body)
        (unwind-protect
            (progn
              (ordo-backend-start (ordo-session-backend ,s) ,s)
              (ordo-test-wait-until (lambda () (eq (ordo-session-status ,s) 'idle)) 30)
              ;; The window comes from /props after the start.
              (ordo-test-wait-until
               (lambda () (/= (ordo-native--state ,s :window) ordo-native--default-window)) 10)
              (push (format "start: model %s, window %d (from /props)"
                            (ordo-session-model ,s) (ordo-native--state ,s :window))
                    aal--report)
              ,@body)
          (advice-remove 'ordo-native-api-chat #'aal--record-body)
          (message "GONK REPORT\n%s" (string-join (reverse aal--report) "\n"))
          (maphash (lambda (_id session)
                     (when (ordo-session-running-p session)
                       (ignore-errors (ordo-session-end session))))
                   ordo-session--registry)
          (delete-directory ,project t)
          (delete-directory ordo-session-directory t))))))

(defun aal--errors (s)
  "Return session S's notices that carry an error."
  (cl-remove-if-not (lambda (e) (and (eq (plist-get e :type) 'notice) (plist-get e :error)))
                    (ordo-session-entries s)))

(defun aal--note (s name start &optional extra)
  "Add a line to `aal--report' for step NAME of session S, begun at START.
It gives the time taken, the usage ordo recorded, the reply in brief
and EXTRA."
  (let ((usage (ordo-session-usage s))
        (text (plist-get (ordo-session-last-entry s 'agent) :text)))
    (push (format "%s: %.1f s, used %s of %s tokens, reply %S%s"
                  name (- (float-time) start) (plist-get usage :used) (plist-get usage :size)
                  (truncate-string-to-width
                   (replace-regexp-in-string "\n+" " " (string-trim (or text "")))
                   160 nil nil "...")
                  (if extra (concat ", " extra) ""))
          aal--report)))

(defun aal--turn (s text &optional on-ask)
  "Send TEXT to session S and wait up to 300 s for its turn to end.
Each permission it asks is allowed through the session's shared answer
path, after ON-ASK, when given, is called with the asking tool call."
  (ordo-session-send s text)
  (ordo-test-wait-until
   (lambda ()
     (when (eq (ordo-session-status s) 'needs-you)
       (when on-ask
         (funcall on-ask (plist-get (ordo-session-last-entry s 'permission) :toolCall)))
       (ordo-session-answer s 'allow))
     (eq (ordo-session-status s) 'idle))
   300))

(defun aal--tools (s &optional kind status)
  "Return session S's tool entries, of KIND and STATUS when given."
  (cl-remove-if-not (lambda (e)
                      (and (eq (plist-get e :type) 'tool)
                           (or (null kind) (equal (plist-get e :kind) kind))
                           (or (null status) (equal (plist-get e :status) status))))
                    (ordo-session-entries s)))

(defun aal--last-turn-request ()
  "Return the messages of the newest chat request that offered tools.
A summary request offers none."
  (append (plist-get (cl-find-if (lambda (b) (plist-get b :tools)) aal--bodies) :messages)
          nil))

(defun aal--contents (messages)
  "Return the text contents of MESSAGES, joined."
  (mapconcat (lambda (m) (format "%s" (plist-get m :content))) messages "\n"))

(defun aal--file (project name)
  "Return the text of file NAME in PROJECT."
  (with-temp-buffer (insert-file-contents (expand-file-name name project)) (buffer-string)))

(ert-deftest alive-gonk-reads-and-edits ()
  (skip-unless (aal--gonk-p))
  (aal-with-gonk (s project)
    (ordo-session-set-mode s "auto")
    (let ((start (float-time)))
      (aal--turn s "Read notes.txt, then change red to blue in it with the edit tool. Reply done.")
      (aal--note s "reads-and-edits (auto)" start
                 (format "thinking fields %S %S"
                         (plist-get (car (last aal--bodies)) :chat_template_kwargs)
                         (plist-get (car (last aal--bodies)) :reasoning))))
    (should (string-match-p "blue" (aal--file project "notes.txt")))
    (should (aal--tools s "edit" "completed"))
    (should-not (aal--errors s))))

(ert-deftest alive-gonk-a-session-from-start-to-compaction ()
  "A plain reply, read and grep, an edit allowed, a cancel, a resume, a compaction."
  (skip-unless (aal--gonk-p))
  (aal-with-gonk (s project)
    (let ((first-prompt "Reply with exactly the word: pong")
          start asks)
      ;; 1. A plain reply.
      (setq start (float-time))
      (aal--turn s first-prompt)
      (aal--note s "1 plain reply" start)
      (should (plist-get (ordo-session-last-entry s 'agent) :text))
      (should-not (aal--errors s))
      ;; 2. read and grep, which ask in no mode.
      (setq start (float-time))
      (aal--turn s "Use the grep tool to find which file defines frobnicate, then read that file with the read tool. Reply with the file's path and what frobnicate returns.")
      (aal--note s "2 read and grep" start
                 (format "tools %S" (mapcar (lambda (e) (plist-get e :title)) (aal--tools s))))
      (should (aal--tools s "search" "completed"))
      (should (aal--tools s "read" "completed"))
      (should-not (aal--errors s))
      ;; 3. An edit in Ask mode asks, and is allowed.
      (setq start (float-time))
      (aal--turn s "Change red to blue in notes.txt with the edit tool. Reply done."
                 (lambda (call) (push call asks)))
      (aal--note s "3 edit, asked and allowed" start
                 (format "asked for %S" (mapcar (lambda (c) (plist-get c :kind)) asks)))
      (should (member "edit" (mapcar (lambda (c) (plist-get c :kind)) asks)))
      (should (string-match-p "blue" (aal--file project "notes.txt")))
      (should (aal--tools s "edit" "completed"))
      (should-not (aal--errors s))
      ;; 4. A cancel while the reply streams ends the turn idle.
      (setq start (float-time))
      (let ((before (length (ordo-session-entries s))))
        (ordo-session-send s "Write a 500-word story about a lighthouse keeper.")
        (ordo-test-wait-until
         (lambda ()
           (cl-some (lambda (e)
                      (and (memq (plist-get e :type) '(agent thought))
                           (>= (length (or (plist-get e :text) "")) 20)))
                    (nthcdr before (ordo-session-entries s))))
         120)
        (let ((streamed (- (float-time) start)))
          (ordo-session-cancel s)
          (ordo-test-wait-until (lambda () (eq (ordo-session-status s) 'idle)) 5)
          (sleep-for 1)
          (aal--note s "4 cancel" start (format "cancelled after %.1f s of the turn" streamed))))
      (should (eq (ordo-session-status s) 'idle))
      (should (equal (ordo-session-stop-reason s) "cancelled"))
      (should-not (ordo-native--state s :turn))
      (should-not (ordo-native--state s :request))
      (should-not (cl-some (lambda (p) (and (process-live-p p)
                                            (equal (car (process-command p)) "curl")))
                           (process-list)))
      ;; 5. End, reload from the store, resume from the log, and go on.
      (setq start (float-time))
      (ordo-session-end s)
      (ordo-session-save s)
      (clrhash ordo-session--registry)
      (ordo-session-load-stored)
      (let ((r (ordo-session-get (ordo-session-id s))))
        (should-not (eq r s))
        (should (eq (ordo-session-status r) 'done))
        (ordo-backend-resume (ordo-session-backend r) r)
        (ordo-test-wait-until (lambda () (eq (ordo-session-status r) 'idle)) 30)
        (should (cl-find first-prompt (ordo-session-entries r)
                         :key (lambda (e) (plist-get e :text)) :test #'equal))
        (should (cl-every (lambda (e) (plist-get e :replayed)) (ordo-session-entries r)))
        (aal--turn r "According to our conversation so far, which colour did notes.txt change to? One word.")
        (let ((sent (aal--last-turn-request)))
          (aal--note r "5 end and resume" start
                     (format "%d messages sent after the resume" (length sent)))
          (should (string-match-p (regexp-quote first-prompt) (aal--contents sent)))
          (should (cl-some (lambda (m) (plist-get m :tool_calls)) sent)))
        (should-not (aal--errors r))
        ;; 6. A window small enough that the next request passes 80 %.
        (setq start (float-time))
        (ordo-session-end r)
        (let* ((prompt "Which file defines frobnicate, and what colour is in notes.txt now? One line.")
               (fixed (ordo-native--fixed-size r))
               (total (+ fixed (ordo-native-context-estimate
                                (vconcat (cdr (ordo-native--state r :messages))
                                         (list (list :role "user" :content prompt))))))
               (window (floor total 0.85)))
          (should (< fixed (* 0.8 window)))
          (setq ordo-session-providers
                (list (list "gonk" :url aal-gonk-url :context window)))
          (ordo-backend-resume (ordo-session-backend r) r)
          (ordo-test-wait-until (lambda () (eq (ordo-session-status r) 'idle)) 30)
          (should (= (ordo-native--state r :window) window))
          (aal--turn r prompt)
          (let ((sent (aal--last-turn-request))
                (notice (cl-find-if (lambda (e)
                                      (string-match-p "\\`Compacted [0-9]+ earlier messages"
                                                      (or (plist-get e :text) "")))
                                    (ordo-session-entries r))))
            (aal--note r "6 compaction" start
                       (format "window %d, estimate before %d, %S, %d messages sent"
                               window total (plist-get notice :text) (length sent)))
            (should notice)
            (should (string-prefix-p ordo-native--summary-prefix
                                     (format "%s" (plist-get (nth 1 sent) :content))))
            (should-not (string-match-p (regexp-quote first-prompt) (aal--contents (cdr sent))))
            (should (string-match-p "\"compact\""
                                    (with-temp-buffer
                                      (insert-file-contents (ordo-session-native-log r))
                                      (buffer-string))))
            (should-not (plist-get (ordo-session-last-entry r 'agent) :replayed))
            (should-not (aal--errors r))))))))

(provide 'test-ordo-agents-live)
