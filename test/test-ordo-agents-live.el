;;; test-ordo-agents-live.el --- the real agents, opt in -*- lexical-binding: t; -*-
;; Every other suite runs against the fake agent.  These two start the real
;; `pi-bolt' and `claude-agent-acp' and make one small model call each, through
;; whatever provider the agent is configured with, so they cost money and need
;; credentials.  They run only with ORDO_LIVE_AGENTS=1, and CI does not set it.
(require 'ert)
(defvar aal-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path aal-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'ordo-acp)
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

(provide 'test-ordo-agents-live)
