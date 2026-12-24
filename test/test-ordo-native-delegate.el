;;; test-ordo-native-delegate.el --- native loop: the delegate tool -*- lexical-binding: t; -*-
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(add-to-list 'load-path (expand-file-name ".." (file-name-directory
                                                (or load-file-name buffer-file-name))))
(require 'ert)
(require 'cl-lib)
(require 'ordo-native)
(require 'ordo-native-delegate)
(require 'ordo-sessions)
(require 'fake-openai-server)

(defun and-git (dir &rest args)
  "Run git with ARGS in DIR, and signal when it fails."
  (with-temp-buffer
    (unless (zerop (apply #'process-file "git" nil t nil "-C" dir args))
      (error "git %s failed: %s" (string-join args " ") (string-trim (buffer-string))))))

(defun and-git-project ()
  "Make a temporary git repository with one commit, and return its path."
  (let ((dir (file-name-as-directory (make-temp-file "and-proj" t))))
    (and-git dir "init" "-q")
    (and-git dir "config" "user.email" "test@example.com")
    (and-git dir "config" "user.name" "Test")
    (with-temp-file (expand-file-name "README.md" dir) (insert "hello\n"))
    (and-git dir "add" "-A")
    (and-git dir "commit" "-q" "-m" "init")
    dir))

(defmacro and-with (spec &rest body)
  "Run BODY with a started native parent session in a temporary git repository.
SPEC is (S SERVER SCENARIO).  S is a session on provider \"fake\" with
model \"m1\"; its project is a git repository with one commit, so a
delegation can make a worktree.  `ordo-native-delegate-directory' is a
fresh temporary directory."
  (declare (indent 1))
  (let ((s (nth 0 spec)) (server (nth 1 spec)) (scenario (nth 2 spec)))
    `(fake-openai-with (,server ,scenario)
       (let* ((ordo-session-mcp-servers nil)
              (ordo-native-delegate-directory (file-name-as-directory (make-temp-file "and-wt" t)))
              (project (and-git-project))
              (,s (ordo-session-create (make-ordo-native-backend :name "fake")
                                       project "parent")))
         (setf (ordo-session-model ,s) "m1")
         (ordo-backend-start (ordo-session-backend ,s) ,s)
         (unwind-protect (progn ,@body)
           (dolist (b (buffer-list))
             (when (string-prefix-p "*ordo: " (buffer-name b))
               (kill-buffer b)))
           (delete-directory ordo-native-delegate-directory t)
           (delete-directory project t))))))

(defun and-child (s)
  "Return S's delegation child, alive or ended, or nil.
The child is found from S: while the delegation is live it is the live
delegation record's child, and once the answer is read it is the child
the tool named in S's newest tool entry."
  (or (plist-get (cl-find s ordo-native-delegate--live
                          :key (lambda (r) (plist-get r :parent)))
                 :child)
      (when-let* ((entry (ordo-session-last-entry s 'tool))
                  (title (plist-get entry :title))
                  (name (and (stringp title)
                             (string-match "Delegate to \\(delegate-[0-9]+\\)\\'" title)
                             (match-string 1 title))))
        (cl-find name (ordo-session-all)
                 :key #'ordo-session-title :test #'equal))))

(defun and-calls (&rest calls)
  "Return a fake reply that asks for CALLS, each (ID NAME ARGS), then finishes."
  (append (cl-loop for (id name args) in calls
                   for i from 0
                   collect (list :tool-call i id name
                                 (if (stringp args) args (json-serialize args))))
          '((:finish "tool_calls"))))

(defun and-names (defs)
  "Return the tool names of DEFS."
  (mapcar (lambda (d) (plist-get (plist-get d :function) :name)) defs))

(defun and-tool-entries (s)
  "Return S's tool entries."
  (cl-remove-if-not (lambda (e) (eq (plist-get e :type) 'tool)) (ordo-session-entries s)))

(defun and-run (s tool args &optional limit)
  "Run TOOL with ARGS on session S, and return its result plist.
A tool entry is added first, as `ordo-native--run-call' does, so a tool
that names something in its entry has one to name."
  (ordo-session-add-entry s (append (list :type 'tool :toolCallId "and-call"
                                          :status "pending")
                                    (ordo-native-tools-entry tool args s)))
  (let (result)
    (ordo-native-tools-run s tool args limit (lambda (r) (setq result r)))
    (ordo-test-wait-until (lambda () result))))

(defun and-idle (s)
  "Wait until S is idle."
  (ordo-test-wait-until (lambda () (eq (ordo-session-status s) 'idle))))

;;; The tool

(ert-deftest and-a-delegate-answers-with-the-child-s-text ()
  (and-with (s _server '(:replies (((:text "child answer") (:finish "stop")))))
    (let ((result (and-run s "delegate" '(:task "do it") nil)))
      (should-not (plist-get result :failed))
      (should (equal (plist-get result :text) "child answer")))
    (should (eq (ordo-session-status (and-child s)) 'done))))

(ert-deftest and-the-child-works-in-its-own-worktree ()
  (and-with (s _server `(:replies (,(and-calls (list "w1" "write" '(:path "child.txt" :content "made")))
                                  ((:text "done") (:finish "stop")))))
    (ordo-session-set-mode s "auto")
    (let ((result (and-run s "delegate" '(:task "write a file") nil)))
      (should-not (plist-get result :failed)))
    (let ((child (and-child s)))
      (should-not (equal (file-name-as-directory (ordo-session-project child))
                         (file-name-as-directory project)))
      (should (file-exists-p (expand-file-name "child.txt" (ordo-session-project child))))
      (should-not (file-exists-p (expand-file-name "child.txt" project))))))

(ert-deftest and-the-child-is-an-ordinary-session ()
  (and-with (s _server '(:replies (((:text "ok") (:finish "stop")))))
    (and-run s "delegate" '(:task "x") nil)
    (let ((child (and-child s)))
      (should (string-match-p "\\`delegate-[0-9]+\\'" (ordo-session-title child)))
      (should-not (ordo-sessions--crew-p (ordo-session-title child))))))

(ert-deftest and-the-child-inherits-the-parent-s-mode ()
  (and-with (s _server '(:replies (((:text "ok") (:finish "stop")))))
    (ordo-session-set-mode s "auto")
    (and-run s "delegate" '(:task "x") nil)
    (let ((child (and-child s)))
      (should (equal (plist-get (ordo-session-modes child) :currentModeId)
                     (plist-get (ordo-session-modes s) :currentModeId))))))

(ert-deftest and-the-child-s-buffer-is-open-and-its-entry-names-it ()
  (and-with (s _server `(:replies (,(and-calls (list "c1" "delegate" '(:task "x")))
                                  ((:text "child") (:finish "stop"))
                                  ((:text "parent") (:finish "stop")))))
    (ordo-session-set-mode s "auto")
    (ordo-session-send s "go")
    (let (child)
      (ordo-test-wait-until (lambda () (setq child (and-child s))))
      (should (ordo-chat-buffer child)))
    (and-idle s)
    (let ((entry (car (and-tool-entries s))))
      (should (string-match-p "delegate-[0-9]+" (plist-get entry :title))))))

(ert-deftest and-a-child-cannot-delegate ()
  (and-with (s _server '(:replies (((:text "ok") (:finish "stop")))))
    (and-run s "delegate" '(:task "x") nil)
    (let ((child (and-child s)))
      (should (member "delegate" (and-names (ordo-native-tools-definitions s))))
      (should-not (member "delegate" (and-names (ordo-native-tools-definitions child)))))))

(ert-deftest and-a-child-s-system-message-lists-the-nine-it-is-offered ()
  (and-with (s server '(:replies (((:text "ok") (:finish "stop")))))
    (and-run s "delegate" '(:task "x") nil)
    ;; The child has ended, and its state went with it, so its system
    ;; message is read from the request it sent.
    (let* ((sent (plist-get (car (fake-openai-requests server)) :messages))
           (child-prompt (plist-get (car sent) :content))
           (parent-prompt (plist-get (car (ordo-native--state s :messages)) :content)))
      (should (string-search "You have 9 of the base tools" child-prompt))
      (should-not (string-search "\n- delegate:" child-prompt))
      (should (string-search "You have 10 of the base tools" parent-prompt))
      (should (string-search "\n- delegate:" parent-prompt)))))

(ert-deftest and-the-ceiling-says-still-running-and-wait-resumes ()
  (and-with (s _server '(:replies (((:pause 1) (:text "child answer") (:finish "stop")))))
    (let* ((ordo-native-delegate-timeout 0.2)
           (result (and-run s "delegate" '(:task "slow") nil))
           (name (ordo-session-title (and-child s))))
      (should (string-match-p "still running" (plist-get result :text)))
      (should (string-match-p name (plist-get result :text)))
      (let ((child (and-child s)))
        (ordo-test-wait-until (lambda () (eq (ordo-session-status child) 'idle)))
        (let ((answer (and-run s "delegate" (list :wait name) nil)))
          (should (equal (plist-get answer :text) "child answer")))))))

(ert-deftest and-an-error-turn-answers-with-the-failure ()
  (and-with (s _server '(:replies (((:text "par") (:drop)))))
    (let ((result (and-run s "delegate" '(:task "x") nil)))
      (should (plist-get result :failed))
      (should (string-match-p "failed" (plist-get result :text))))))

(ert-deftest and-cancelling-the-parent-stops-the-child ()
  (and-with (s _server `(:replies (,(and-calls (list "c1" "delegate" '(:task "x")))
                                  ((:pause 5) (:text "late") (:finish "stop")))))
    (ordo-session-set-mode s "auto")
    (ordo-session-send s "go")
    (let (child)
      (ordo-test-wait-until (lambda () (setq child (and-child s))))
      (should (eq (ordo-session-status child) 'working))
      (ordo-session-cancel s)
      (should (eq (ordo-session-status s) 'idle))
      (should (eq (ordo-session-status child) 'done)))))

(ert-deftest and-the-child-s-session-ends-and-its-worktree-remains ()
  (and-with (s _server '(:replies (((:text "ok") (:finish "stop")))))
    (and-run s "delegate" '(:task "x") nil)
    (let ((child (and-child s)))
      (should (eq (ordo-session-status child) 'done))
      (should (file-directory-p (ordo-session-project child))))))

(ert-deftest and-a-cancelled-child-answers-with-that ()
  (and-with (s _server '(:replies (((:pause 5) (:text "late") (:finish "stop")))))
    (let (result)
      (ordo-native-tools-run s "delegate" '(:task "x") nil (lambda (r) (setq result r)))
      (let ((child (and-child s)))
        (should (eq (ordo-session-status child) 'working))
        (ordo-session-cancel child)
        (ordo-test-wait-until (lambda () result))
        (should (plist-get result :failed))
        (should (string-match-p "cancelled" (plist-get result :text)))))))

(ert-deftest and-a-call-with-neither-task-nor-wait-is-an-error ()
  (and-with (s _server nil)
    (let ((result (and-run s "delegate" '() nil)))
      (should (plist-get result :failed))
      (should (string-match-p ":task" (plist-get result :text))))))

;;; The permission rule

(ert-deftest and-the-permission-rule-asks-in-ask-and-edit-and-not-auto ()
  (and-with (s _server nil)
    (should (ordo-native-tools-call-asks-p s "delegate" '(:task "x") "ask"))
    (should (ordo-native-tools-call-asks-p s "delegate" '(:task "x") "edit"))
    (should-not (ordo-native-tools-call-asks-p s "delegate" '(:task "x") "auto"))))


(ert-deftest and-an-ended-child-closes-a-buffer-no-window-shows ()
  (and-with (s _server '(:replies (((:text "ok") (:finish "stop")))))
    (let ((display-buffer-overriding-action
           '(display-buffer-no-window (allow-no-window . t))))
      (and-run s "delegate" '(:task "x") nil))
    (let ((child (and-child s)))
      (should (eq (ordo-session-status child) 'done))
      (should-not (ordo-chat-buffer child)))))

(ert-deftest and-a-wait-answers-after-the-person-ended-the-child ()
  "The answer is kept on the delegation: the child's entries go at its end."
  (and-with (s _server '(:replies (((:pause 1) (:text "child answer") (:finish "stop")))))
    (let* ((ordo-native-delegate-timeout 0.2)
           (result (and-run s "delegate" '(:task "slow") nil))
           (child (and-child s))
           (name (ordo-session-title child)))
      (should (string-match-p "still running" (plist-get result :text)))
      (ordo-test-wait-until (lambda () (eq (ordo-session-status child) 'idle)))
      (ordo-session-end child)
      (should-not (ordo-session-entries child))
      (let ((answer (and-run s "delegate" (list :wait name) nil)))
        (should-not (plist-get answer :failed))
        (should (equal (plist-get answer :text) "child answer"))))))
