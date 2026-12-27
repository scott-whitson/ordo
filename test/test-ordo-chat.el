;;; test-ordo-chat.el --- the session buffer -*- lexical-binding: t; -*-
(require 'ert)
(defvar ach-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path ach-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'ordo-chat)
(require 'ordo-test-helpers)
(require 'ordo-acp)
(require 'ordo-chat-parity)

(defvar ach--shell-root (make-temp-file "ordo-chat-shell" t)
  "Scratch `ordo-shell-root-path', so the input ring is not written to the
real `user-emacs-directory'.")

(defmacro ach--with-chat (vars &rest body)
  "Run BODY with (SESSION BACKEND BUFFER) bound by VARS, the buffer current.
The hook is bound to nil so no other subscriber sees the events."
  (declare (indent 1))
  `(let* ((ordo-session-events-functions nil)
          (ordo-shell-root-path ach--shell-root)
          ;; Streamed text is drawn at once, so a test sees it.
          (ordo-chat--stream-render-interval nil)
          (,(cadr vars) (make-ordo-test-backend))
          (,(car vars) (let ((s (ordo-session-create ,(cadr vars) "/proj" "t")))
                         ;; Ready, so entries are drawn as they come.
                         (setf (ordo-session-status s) 'idle)
                         s))
          (,(caddr vars) (ordo-chat-open ,(car vars))))
     (unwind-protect (with-current-buffer ,(caddr vars) ,@body)
       (when (buffer-live-p ,(caddr vars)) (kill-buffer ,(caddr vars))))))

(defun ach--text ()
  "Return the buffer text without properties."
  (buffer-substring-no-properties (point-min) (point-max)))

(defun ach--transcript ()
  "Return the buffer text after agent-shell's bootstrap block."
  (let ((text (ach--text)))
    (substring text (+ (string-search "Available /commands\n\n" text)
                       (length "Available /commands\n\n")))))

(defun ach--input ()
  "Return the text typed at the prompt."
  (buffer-substring-no-properties (ordo-chat--input-start) (point-max)))

(defun ach--count (string)
  "Return how many times STRING occurs in the buffer."
  (let ((case-fold-search nil) (n 0))
    (save-excursion
      (goto-char (point-min))
      (while (search-forward string nil t) (cl-incf n)))
    n))

(defun ach--message-order ()
  "Return the `msg-N' markers in the buffer, in buffer order."
  (let (found)
    (save-excursion
      (goto-char (point-min))
      (while (re-search-forward "msg-[0-9]+" nil t)
        (push (match-string-no-properties 0) found)))
    (nreverse found)))

(defmacro ach--with-stored-chat (vars entries &rest body)
  "Run BODY with (SESSION BUFFER) bound by VARS, the buffer current.
The session is saved holding ENTRIES, forgotten, and loaded back from
storage as the pane loads one, so it has no entries in memory: only its
transcript has the conversation."
  (declare (indent 2))
  `(ordo-test-with-temp-db
     (let* ((ordo-session-directory (make-temp-file "ach-store" t))
            (ordo-session--registry (make-hash-table :test #'equal))
            (ordo-session-events-functions nil)
            (ordo-shell-root-path ach--shell-root)
            (ordo-chat--stream-render-interval nil)
            (live (ordo-session-create (make-ordo-test-backend) "/proj" "t")))
       (unwind-protect
           (progn
             (dolist (entry ,entries) (ordo-session-add-entry live entry))
             (setf (ordo-session-status live) 'idle)
             (ordo-session-save live)
             (clrhash ordo-session--registry)
             (cl-letf (((symbol-function 'ordo-session-make-backend) (lambda (_name) (make-ordo-test-backend))))
               (ordo-session-load-stored))
             (let* ((,(car vars) (ordo-session-get (ordo-session-id live)))
                    (,(cadr vars) (ordo-chat-open ,(car vars))))
               (unwind-protect (with-current-buffer ,(cadr vars) ,@body)
                 (when (buffer-live-p ,(cadr vars)) (kill-buffer ,(cadr vars))))))
         (delete-directory ordo-session-directory t)))))

(ert-deftest ach-an-added-entry-appears ()
  (ach--with-chat (s b buf)
    (should (eq (ordo-chat-buffer s) buf))
    (should (equal (buffer-name buf) "*ordo: t*"))
    (ordo-session-add-entry s '(:type agent :text "hello there"))
    (should (string-match-p "hello there" (ach--text)))))

(ert-deftest ach-the-buffer-and-the-header-carry-the-session-title ()
  (ordo-test-with-temp-db
    (let ((ordo-session-directory (make-temp-file "ach-titled" t)))
      (unwind-protect
          (ach--with-chat (s b buf)
            (should (equal (buffer-name buf) "*ordo: t*"))
            (should (string-prefix-p " t ➤ Test ➤ " header-line-format))
            (ordo-session-rename s "renamed")
            ;; The pane, the buffer and the header agree, with no copy of
            ;; the old name left behind.
            (should (equal (ordo-session-title s) "renamed"))
            (should (equal (buffer-name buf) "*ordo: renamed*"))
            (should (string-prefix-p " renamed ➤ Test ➤ " header-line-format)))
        (delete-directory ordo-session-directory t)))))

(ert-deftest ach-a-stored-session-shows-the-last-five-messages ()
  ;; Five messages, not five entries: the tool call between them is not
  ;; one, and neither is the earlier conversation, a thought or a notice.
  (ach--with-stored-chat (s buf)
      '((:type user :text "msg-1")
        (:type agent :text "msg-2")
        (:type tool :title "tool-A")
        (:type user :text "msg-3")
        (:type agent :text "msg-4")
        (:type user :text "msg-5")
        (:type thought :text "msg-thought")
        (:type tool :title "tool-B")
        (:type notice :text "msg-notice")
        (:type agent :text "msg-6")
        (:type user :text "msg-7")
        (:type agent :text "msg-8"))
    (should (equal (ach--message-order)
                   '("msg-4" "msg-5" "msg-6" "msg-7" "msg-8")))
    (should-not (string-match-p "tool-" (ach--text)))
    ;; Two of the five are prompts, echoed, and the live prompt is one more.
    (should (= 3 (ach--count "Test> ")))))

(ert-deftest ach-a-stored-session-with-fewer-messages-shows-them-all ()
  (ach--with-stored-chat (s buf)
      '((:type user :text "msg-1") (:type agent :text "msg-2"))
    (should (equal (ach--message-order) '("msg-1" "msg-2")))
    (should (= 2 (ach--count "Test> ")))))

(ert-deftest ach-the-tail-stands-in-when-no-conversation-is-drawn ()
  (ach--with-chat (s b buf)
    ;; Nothing in memory: the buffer shows no conversation yet.
    (should-not (ordo-chat--shows-conversation-p))
    (let* ((entry (ordo-session-add-entry s '(:type user :text "one" :replayed t)))
           (id (plist-get entry :id)))
      ;; A replay the restore verbosity left out shows nothing either.
      (puthash id '(:skipped t) ordo-chat--drawn)
      (should-not (ordo-chat--shows-conversation-p))
      ;; One the buffer drew is the conversation.
      (puthash id '(:fresh t) ordo-chat--drawn)
      (should (ordo-chat--shows-conversation-p))
      ;; And an entry that is not a replay is drawn below, so it counts.
      (remhash id ordo-chat--drawn)
      (plist-put entry :replayed nil)
      (should (ordo-chat--shows-conversation-p)))))

(ert-deftest ach-a-stored-session-with-no-messages-shows-none ()
  (ach--with-stored-chat (s buf) nil
    (should-not (ordo-session-transcript-tail s))
    (should (equal (ach--message-order) nil))
    ;; The live prompt is the only one in the buffer.
    (should (= 1 (ach--count "Test> ")))))

(ert-deftest ach-an-updated-entry-redraws-only-its-node ()
  (ach--with-chat (s b buf)
    (ordo-session-add-entry s '(:type agent :text "first"))
    (let ((second (ordo-session-add-entry s '(:type agent :text "second")))
          (mark (copy-marker (save-excursion
                               (goto-char (point-min))
                               (search-forward "first")
                               (1- (point))))))
      (ordo-session-update-entry s (plist-get second :id) '(:text "second, grown"))
      (should (string-match-p "second, grown" (ach--text)))
      (should-not (string-match-p "second$" (ach--text)))
      (should (= mark (save-excursion (goto-char (point-min))
                                      (search-forward "first")
                                      (1- (point))))))))

(ert-deftest ach-text-before-the-prompt-is-read-only ()
  (ach--with-chat (s b buf)
    (ordo-session-add-entry s '(:type agent :text "locked"))
    (goto-char (point-min))
    (search-forward "loc")
    (should-error (insert "x") :type 'text-read-only)
    (should-error (delete-region (point-min) (point)) :type 'text-read-only)
    (goto-char (point-max))
    (insert "typed")
    (should (equal (ach--input)
                   "typed"))))

(ert-deftest ach-the-prompt-keeps-point-as-the-transcript-grows ()
  (ach--with-chat (s b buf)
    (goto-char (point-max))
    (insert "abc")
    (ordo-session-add-entry s '(:type agent :text "more"))
    (should (= (point) (point-max)))
    (should (equal (ach--input)
                   "abc"))))

(ert-deftest ach-send-takes-the-prompt-text-and-clears-it ()
  (ach--with-chat (s b buf)
    (setf (ordo-session-status s) 'idle)
    (goto-char (point-max))
    (insert "do the thing")
    (ordo-chat-send)
    (should (equal (ach--input) ""))
    (should (equal (ordo-test-backend-methods b 'prompt) (list (list s "do the thing"))))
    (should (string-match-p "do the thing" (ach--text)))))

(ert-deftest ach-send-to-an-ended-session-keeps-the-typed-text ()
  (ach--with-chat (s b buf)
    (setf (ordo-session-status s) 'done)
    (goto-char (point-max))
    (insert "do the thing")
    (should-error (ordo-chat-send) :type 'user-error)
    (should (equal (ach--input) "do the thing"))
    (should-not (ordo-test-backend-methods b 'prompt))))

(ert-deftest ach-draft-p-sees-unsent-prompt-text ()
  (ach--with-chat (s b buf)
    (should-not (ordo-chat-draft-p s))
    (goto-char (point-max))
    (insert "  \n")
    (should-not (ordo-chat-draft-p s))
    (insert "half a thought")
    (should (ordo-chat-draft-p s))
    (kill-buffer buf)
    (should-not (ordo-chat-draft-p s))))

(defconst ach--options
  [(:optionId "always" :name "Always allow" :kind "allow_always")
   (:optionId "allow" :name "Allow" :kind "allow_once")
   (:optionId "reject" :name "Reject" :kind "reject_once")]
  "Permission options in the agent's order, which the card reorders.")

;; Neomacs's `recenter' signals when it cannot lay out the text around
;; point.  comint calls it after dropping the old prompt, so the error left
;; the buffer with no prompt and every later key failed.
(ert-deftest ach-a-failing-recenter-does-not-lose-the-prompt ()
  (ach--with-chat (_s _b buf)
    (save-window-excursion
      (set-window-buffer (selected-window) buf)
      (goto-char (point-max))
      (set-window-point (selected-window) (point-max))
      (cl-letf (((symbol-function 'recenter)
                 (lambda (&rest _) (error "Recenter point is outside measured coverage"))))
        (ordo-chat-send))
      (should (ordo-chat--live-prompt-p))
      (should (equal (ach--input) "")))))

(defun ach--permission (session)
  "Ask SESSION's permission to run ls."
  (ordo-session-request-permission
   session (list :request 'r1 :title "Run ls" :options ach--options
                 :toolCall '(:toolCallId "t1" :title "Run ls" :kind "execute"
                             :rawInput (:command "ls")))))

(ert-deftest ach-y-on-a-permission-answers-allow ()
  (ach--with-chat (s b buf)
    (ach--permission s)
    (should (string-match-p "⚠ Tool Permission ⚠" (ach--text)))
    (should (string-match-p (regexp-quote "[ Allow (y) ] [ Reject (C-c C-c) ] [ Always allow (!) ]")
                            (ach--text)))
    (goto-char (point-min))
    (search-forward "Allow (y)")
    (should (eq (key-binding "y") #'ordo-chat-allow))
    (should (eq (key-binding "!") #'ordo-chat-always))
    (call-interactively (key-binding "y"))
    (should (equal (cddr (car (ordo-test-backend-methods b 'answer))) '(allow)))
    ;; The answered card is gone, as agent-shell deletes it.
    (should-not (string-match-p "Tool Permission" (ach--text)))))

(ert-deftest achat-permission-reject-cancels ()
  (ach--with-chat (s b buf)
    (ordo-session-set-status s 'working)
    (ach--permission s)
    (goto-char (point-min))
    (search-forward "Reject")
    (call-interactively (key-binding (kbd "C-c C-c")))
    (should (equal (cddr (car (ordo-test-backend-methods b 'answer))) '(deny)))
    (should (ordo-test-backend-methods b 'cancel))
    (should-not (string-match-p "Tool Permission" (ach--text)))))

(ert-deftest ach-y-in-the-prompt-types-a-y ()
  (ach--with-chat (s b buf)
    (ordo-session-request-permission s '(:request r1 :title "Run ls"))
    (goto-char (point-max))
    (should (eq (key-binding "y") 'self-insert-command))))

(defun ach--entry (type json)
  "Return an entry of TYPE built from JSON text, as the ACP backend does.
JSON arrays arrive as vectors, so the entry's shape is the wire's."
  (cons :type (cons type (json-parse-string json :object-type 'plist))))

(ert-deftest ach-a-tool-entry-toggles ()
  (ach--with-chat (s b buf)
    (let ((e (ordo-session-add-entry
              s (ach--entry 'tool "{\"toolCallId\":\"t1\",\"title\":\"Read it\",\"kind\":\"read\",
\"status\":\"pending\",\"locations\":[{\"path\":\"/a\"}]}"))))
      (ordo-session-update-entry
       s (plist-get e :id)
       (list :status "completed"
             :content [(:type "content" :content (:type "text" :text "file body"))])))
    (should (string-match-p "▶ ✓ Read it" (ach--text)))
    (goto-char (point-min))
    (search-forward "file body")
    (should (invisible-p (match-beginning 0)))
    (search-backward "Read it")
    (ordo-ui-toggle-fragment)
    (should-not (invisible-p (save-excursion (search-forward "file body")
                                             (match-beginning 0))))))

(ert-deftest ach-a-diff-renders-as-a-diff ()
  (ach--with-chat (s b buf)
    (let ((e (ordo-session-add-entry
              s (ach--entry 'tool "{\"toolCallId\":\"t1\",\"title\":\"Edit\",\"kind\":\"edit\",
\"status\":\"pending\",
\"content\":[{\"type\":\"diff\",\"path\":\"a.txt\",\"oldText\":\"one\\n\",\"newText\":\"two\\n\"}]}"))))
      (ordo-session-update-entry s (plist-get e :id) '(:status "completed")))
    (should (string-match-p (regexp-quote "Edit Edit +1 -1") (ach--text)))
    (should (string-match-p "^-one" (ach--text)))
    (should (string-match-p "^\\+two" (ach--text)))
    (goto-char (point-min))
    (search-forward "+two")
    (should (eq (get-text-property (match-beginning 0) 'font-lock-face) 'diff-added))))

(ert-deftest ach-a-plan-draws-its-entries ()
  (ach--with-chat (s b buf)
    (ordo-session-add-entry
     s (ach--entry 'plan "{\"entries\":[{\"content\":\"write it\",\"status\":\"completed\"},
{\"content\":\"test it\",\"status\":\"pending\"}]}"))
    (should (string-match-p "▼ Plan\n\n✓ write it\n◔ test it" (ach--transcript)))))

(ert-deftest ach-killing-the-buffer-unsubscribes-and-keeps-the-session ()
  (let ((ordo-session-events-functions nil)
        (ordo-shell-root-path ach--shell-root)
        (b (make-ordo-test-backend)))
    (let* ((s (ordo-session-create b "/proj" "k"))
           (buf (ordo-chat-open s)))
      (should (= (length ordo-session-events-functions) 1))
      (kill-buffer buf)
      (should-not ordo-session-events-functions)
      (should-not (ordo-chat-buffer s))
      (ordo-session-add-entry s '(:type agent :text "still fine"))
      (should (ordo-session-get (ordo-session-id s))))))

(ert-deftest ach-the-chat-runs-in-the-session-project ()
  "As agent-shell: the chat buffer's directory is the session's project,
whichever buffer opened it."
  (let* ((ordo-session-events-functions nil)
         (ordo-shell-root-path ach--shell-root)
         (project (make-temp-file "ach-proj" t))
         (elsewhere (file-name-as-directory (make-temp-file "ach-else" t)))
         (s (ordo-session-create (make-ordo-test-backend) project "p"))
         buf)
    (unwind-protect
        (progn
          (with-temp-buffer
            (setq default-directory elsewhere)
            (setq buf (ordo-chat-open s)))
          (should (equal (buffer-local-value 'default-directory buf)
                         (file-name-as-directory project))))
      (when (buffer-live-p buf) (kill-buffer buf))
      (delete-directory project t)
      (delete-directory elsewhere t))))

(ert-deftest ach-a-subscriber-error-is-reported-not-raised ()
  (ach--with-chat (s b buf)
    (let ((messages nil))
      (cl-letf (((symbol-function 'ordo-chat--handle) (lambda (&rest _) (error "bang")))
                ((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
        (should (ordo-session-add-entry s '(:type agent :text "x"))))
      (should (cl-some (lambda (m) (string-match-p "bang" m)) messages)))))

;;;; The mode and the prompt

(ert-deftest achat-public-surface ()
  (dolist (f '(ordo-chat-open ordo-chat-buffer ordo-chat-draft-p
               ordo-chat--render
               ordo-chat-send ordo-chat-cancel ordo-chat-steer
               ordo-chat-allow ordo-chat-always ordo-chat-deny
               ordo-chat-conflict-keep ordo-chat-conflict-take ordo-chat-conflict-diff
               ordo-chat-send-region ordo-chat-mode))
    (should (fboundp f)))
  (should (boundp 'ordo-chat-before-send-hook))
  (ach--with-chat (s b buf)
    (should (eq major-mode 'ordo-chat-mode))
    (should (eq (current-local-map) ordo-chat-mode-map))
    (should (eq (key-binding (kbd "M-RET")) #'ordo-chat-steer))
    (should (eq (key-binding (kbd "C-c C-c")) #'ordo-chat-cancel))
    (should (eq (key-binding (kbd "RET")) #'ordo-chat-send))))

(ert-deftest achat-the-prompt-names-the-backend ()
  (should (equal (ordo-chat--prompt "claude") "Claude> "))
  (should (equal (ordo-chat--prompt "openrouter") "Openrouter> "))
  (ach--with-chat (s b buf)
    (should (string-suffix-p "\n\nTest> " (ach--text)))
    (should (equal (ach--transcript) "Test> "))))

(ert-deftest achat-submit-calls-session-send ()
  (ach--with-chat (s b buf)
    (setf (ordo-session-status s) 'idle)
    (goto-char (point-max))
    (insert "  do the thing \n")
    (let ((sent nil))
      (cl-letf* ((orig (symbol-function 'ordo-session-send))
                 ((symbol-function 'ordo-session-send)
                  (lambda (session text)
                    (push (list session text (ach--input)) sent)
                    (funcall orig session text))))
        (call-interactively (key-binding (kbd "RET"))))
      ;; Sent trimmed, once, with the prompt already cleared.
      (should (equal sent (list (list s "do the thing" ""))))
      (should (equal (ordo-test-backend-methods b 'prompt) (list (list s "do the thing"))))
      (should (equal (ring-ref comint-input-ring 0) "do the thing")))))

(ert-deftest achat-user-entry-drawn-once ()
  (ach--with-chat (s b buf)
    (setf (ordo-session-status s) 'idle)
    ;; Typed at the prompt.
    (goto-char (point-max))
    (insert "typed one")
    (ordo-chat-send)
    (should (= (ach--count "Test> typed one\n") 1))
    ;; Sent by the crew, never through the prompt; queued while working.
    (ordo-session-send s "crew nudge")
    (should (= (ach--count "crew nudge") 0))
    (ordo-session-turn-ended s "end_turn")
    (should (= (ach--count "Test> crew nudge\n") 1))
    ;; Sent while idle by the crew.
    (ordo-session-turn-ended s "end_turn")
    (ordo-session-send s "direct")
    (should (= (ach--count "Test> direct\n") 1))
    ;; The echo is comint's: prompt face, input face, then the hidden marker.
    (goto-char (point-min))
    (search-forward "Test> typed one")
    (should (equal (get-text-property (match-beginning 0) 'font-lock-face)
                   '(comint-highlight-prompt comint-highlight-prompt)))
    (should (eq (get-text-property (- (point) 1) 'font-lock-face) 'comint-highlight-input))
    (should (looking-at "\n<ordo-shell-end-of-prompt>\n"))
    (should (get-text-property (1+ (point)) 'invisible))
    (should (get-text-property (1+ (point)) 'ordo-shell--marker))
    ;; The live prompt is still last, and empty.
    (should (string-suffix-p "Test> " (ach--text)))
    (should (equal (ach--input) ""))))

(ert-deftest achat-an-updated-user-entry-redraws-in-place ()
  ;; A `session/load' replay grows a user entry chunk by chunk.
  (ach--with-chat (s b buf)
    (let ((e (ordo-session-add-entry s '(:type user :text "hel"))))
      (ordo-session-add-entry s '(:type agent :text "reply"))
      (ordo-session-update-entry s (plist-get e :id) '(:text "hello"))
      (should (= (ach--count "Test> ") 2))
      (should (string-match-p "\\`Test> hello\n<ordo-shell-end-of-prompt>\nreply" (ach--transcript))))))

(ert-deftest achat-busy-follows-status ()
  (ach--with-chat (s b buf)
    (let ((finished 0))
      (add-hook 'ordo-shell-finish-output-hook (lambda () (cl-incf finished)) nil t)
      (should-not ordo-shell--busy)
      (ordo-session-set-status s 'working)
      (should ordo-shell--busy)
      (should (= finished 0))
      (ordo-session-set-status s 'needs-you)
      (should-not ordo-shell--busy)
      (should (= finished 1))
      (ordo-session-set-status s 'working)
      (should ordo-shell--busy)
      (ordo-session-set-status s 'idle)
      (should-not ordo-shell--busy)
      (should (= finished 2))
      ;; One live prompt, at the end.
      (should (= (ach--count "Test> ") 1))
      (should (string-suffix-p "Test> " (ach--text))))))

(ert-deftest achat-a-chat-opened-mid-turn-is-busy ()
  (let ((ordo-session-events-functions nil)
        (ordo-shell-root-path ach--shell-root)
        (b (make-ordo-test-backend)))
    (let* ((s (ordo-session-create b "/proj" "mid"))
           (_ (ordo-session-set-status s 'working))
           (buf (ordo-chat-open s)))
      (unwind-protect (with-current-buffer buf (should ordo-shell--busy))
        (kill-buffer buf)))))

(ert-deftest achat-draft-survives-stream ()
  (ach--with-chat (s b buf)
    (setf (ordo-session-status s) 'idle)
    (goto-char (point-max))
    (insert "sent")
    (ordo-chat-send)
    (goto-char (point-max))
    (insert "half a thought")
    (backward-char 7)
    (let ((from-end (- (point-max) (point)))
          (e (ordo-session-add-entry s '(:type agent :text "a"))))
      (dotimes (i 20)
        (ordo-session-update-entry s (plist-get e :id)
                                  (list :text (make-string (+ 2 i) ?a))))
      (ordo-session-add-entry s '(:type tool :title "Read" :kind "read" :status "pending"))
      (should (equal (ach--input) "half a thought"))
      (should (= (- (point-max) (point)) from-end))
      (should (ordo-chat-draft-p s))
      (should (equal (ordo-test-backend-methods b 'prompt) (list (list s "sent"))))
      (should (string-match-p (concat (make-string 21 ?a) "\n") (ach--text))))))

(ert-deftest achat-before-send-hook-runs ()
  (ach--with-chat (s b buf)
    (setf (ordo-session-status s) 'idle)
    (let* ((seen nil)
           (ordo-chat-before-send-hook
            (list (lambda ()
                    (push (list (current-buffer)
                                (ordo-test-backend-methods b 'prompt))
                          seen)))))
      (goto-char (point-max))
      (insert "go")
      (ordo-chat-send)
      (should (equal seen (list (list buf nil))))
      (should (equal (ordo-test-backend-methods b 'prompt) (list (list s "go")))))))

(ert-deftest achat-steer-takes-the-prompt ()
  (ach--with-chat (s b buf)
    (setf (ordo-test-backend-can-steer b) t)
    (ordo-session-set-status s 'working)
    (goto-char (point-max))
    (insert "do this instead")
    (call-interactively (key-binding (kbd "M-RET")))
    (should (equal (ordo-test-backend-methods b 'steer) (list (list s "do this instead"))))
    (should (equal (ach--input) ""))
    (should (= (ach--count "Test> do this instead\n") 1))))

(defmacro achat--in-file (lines &rest body)
  "Run BODY in a file buffer holding LINES, inside the session's project.
Binds `s', `b' and `buf' as `ach--with-chat' does."
  (declare (indent 1))
  `(ach--with-chat (s b buf)
     (let* ((dir (make-temp-file "achat-region" t))
            (file (expand-file-name "a.el" dir)))
       (setf (ordo-session-project s) (file-name-as-directory dir))
       (unwind-protect
           (with-current-buffer (find-file-noselect file)
             (insert (mapconcat #'identity ,lines "\n") "\n")
             (unwind-protect (progn ,@body)
               (set-buffer-modified-p nil)
               (kill-buffer)))
         (delete-directory dir t)))))

(ert-deftest achat-send-region ()
  (achat--in-file (mapcar (lambda (i) (format "line%d" i)) (number-sequence 1 7))
    (ordo-chat-send-region (point-min) (point-max))
    (with-current-buffer buf
      (should (equal (ach--input)
                     (concat "\n\na.el:1-7\n\n"
                             "   1: line1\n   2: line2\n   3: line3\n"
                             "   4: line4\n   5: line5\n\n   [ Expand... ]")))
      ;; The label is a link that opens the file.
      (let ((pos (+ (ordo-chat--input-start) 2)))
        (should (eq (get-text-property pos 'font-lock-face) 'ordo-link))
        (should (lookup-key (get-text-property pos 'keymap) (kbd "RET"))))
      (should-not (ordo-test-backend-methods b 'prompt)))))

(ert-deftest achat-send-region-needs-a-region ()
  ;; With no active region, "r" would read a stale mark: point and mark
  ;; on the empty last line gave "a.el:3-2".
  (achat--in-file '("one" "two")
    (goto-char (point-max))
    (push-mark (point-max) t)
    (should-error (call-interactively #'ordo-chat-send-region) :type 'user-error)
    (with-current-buffer buf (should (equal (ach--input) "")))))

(ert-deftest achat-send-region-one-line-keeps-its-faces ()
  (achat--in-file '("one" "two")
    (put-text-property 1 4 'face 'bold)
    (ordo-chat-send-region 1 4)
    (with-current-buffer buf
      (should (equal (ach--input) "\n\na.el:1\n\none"))
      (should (eq (get-text-property (- (point-max) 2) 'face) 'bold)))))

(defun achat--undo ()
  "Undo once, as a command would, after the command loop's boundary."
  (undo-boundary)
  (let ((last-command nil)) (undo))
  (undo-boundary))

(ert-deftest achat-undo-touches-only-the-prompt ()
  (ach--with-chat (s b buf)
    (goto-char (point-max))
    (undo-boundary)
    (insert "abc")
    (undo-boundary)
    (let ((e (ordo-session-add-entry s '(:type agent :text "streamed"))))
      (ordo-session-update-entry s (plist-get e :id) '(:text "streamed reply text")))
    (achat--undo)
    (should (equal (ach--input) ""))
    (should (equal (ach--transcript) "streamed reply text\n\nTest> "))))

(ert-deftest achat-undo-chain-survives-redraws ()
  ;; As agent-shell: a redraw leaves the input as one undoable insertion,
  ;; and undo never reaches the transcript.
  (ach--with-chat (s b buf)
    (let ((e (ordo-session-add-entry s '(:type agent :text "r"))))
      (goto-char (point-max))
      (dolist (part '("abc" "def" "ghi"))
        (undo-boundary)
        (insert part))
      (achat--undo)
      (should (equal (ach--input) "abcdef"))
      (ordo-session-update-entry s (plist-get e :id) '(:text "r1"))
      (achat--undo)
      (should (equal (ach--input) ""))
      (dolist (part '("xyz" "uvw"))
        (undo-boundary)
        (insert part))
      (achat--undo)
      (should (equal (ach--input) "xyz"))
      (ordo-session-update-entry s (plist-get e :id) '(:text "r2"))
      (achat--undo)
      (should (equal (ach--input) ""))
      (should (equal (ach--transcript) "r2\n\nTest> ")))))

(ert-deftest achat-undo-after-clear-keeps-it-clear ()
  (ach--with-chat (s b buf)
    (ordo-session-add-entry s '(:type agent :text "old reply"))
    (ordo-session-set-status s 'idle)
    (goto-char (point-max))
    (insert "clear")
    (ordo-chat-send)
    (undo-boundary)
    (insert "x")
    (achat--undo)
    (should-not (string-match-p "old reply" (ach--text)))
    (should (equal (ach--input) ""))))

(ert-deftest achat-a-long-region-is-sent-whole ()
  (achat--in-file (mapcar (lambda (i) (format "line%d" i)) (number-sequence 1 7))
    (ordo-chat-send-region (point-min) (point-max))
    (with-current-buffer buf
      (ordo-session-set-status s 'idle)
      (ordo-chat-send)
      (let ((sent (cadr (car (ordo-test-backend-methods b 'prompt)))))
        (should (string-match-p "   7: line7" sent))
        (should-not (string-match-p "\\[ Expand" sent))))))

(ert-deftest achat-builtins-while-idle ()
  (ach--with-chat (s b buf)
    (ordo-session-set-status s 'idle)
    (dolist (input '("help" "config"))
      (goto-char (point-max))
      (insert input)
      (ordo-chat-send)
      (should (equal (ach--input) ""))
      (should (string-suffix-p "Test> " (ach--text))))
    (should (string-match-p "ordo-chat" (ach--text)))
    (should-not (ordo-test-backend-methods b 'prompt))
    (should-not (ordo-session-entries s))))

(ert-deftest achat-clear-while-idle ()
  (ach--with-chat (s b buf)
    (let ((e (ordo-session-add-entry s '(:type agent :text "old reply"))))
      (ordo-session-set-status s 'idle)
      (goto-char (point-max))
      (insert "clear")
      (ordo-chat-send)
      (should-not (string-match-p "old reply" (ach--text)))
      (should-not (ordo-test-backend-methods b 'prompt))
      (should (= (length (ordo-session-entries s)) 1))
      ;; An update to an entry no longer shown is drawn anew, above the prompt.
      (ordo-session-update-entry s (plist-get e :id) '(:text "old reply, grown"))
      (should (string-match-p "old reply, grown\n\nTest> \\'" (ach--text))))))

(ert-deftest achat-help-while-busy-queues ()
  (ach--with-chat (s b buf)
    (ordo-session-set-status s 'working)
    (goto-char (point-max))
    (insert "help")
    (ordo-chat-send)
    (should (equal (ordo-session-queue s) '("help")))
    (should (equal (ach--input) ""))))

;;;; Drawing as agent-shell does

(ert-deftest achat-long-stream-batched ()
  ;; Review Focus 2: 2,000 chunks are drawn in a few batches, not one
  ;; render each, and the text is the chunks joined.
  (ach--with-chat (s b buf)
    (let* ((ordo-chat--stream-render-interval 0.05)
           (renders 0)
           (orig (symbol-function 'ordo-chat--render-chunk))
           (chunks (mapcar (lambda (i) (format "word%d " i)) (number-sequence 1 2000)))
           (start (float-time)))
      (cl-letf (((symbol-function 'ordo-chat--render-chunk)
                 (lambda (chunk) (cl-incf renders) (funcall orig chunk))))
        (let ((e (ordo-session-add-entry s (list :type 'agent :text (car chunks))))
              (text (car chunks)))
          (dolist (chunk (cdr chunks))
            (setq text (concat text chunk))
            (ordo-session-update-entry s (plist-get e :id) (list :text text)))
          (ordo-test-wait-until (lambda () (not ordo-chat--stream-pending)) 5)))
      (should (< (- (float-time) start) 2))
      (should (< renders 10))
      (should (string-prefix-p (string-trim (apply #'concat chunks)) (ach--transcript))))))

(ert-deftest achat-unclosed-fence ()
  ;; Review Focus 3: a fence still open mid-stream draws without error,
  ;; and renders as a code block once it closes.
  (ach--with-chat (s b buf)
    (let ((errors nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) errors))))
        (let ((e (ordo-session-add-entry s '(:type agent :text "Code:\n\n```elisp\n(defun f ()"))))
          (ordo-session-update-entry s (plist-get e :id)
                                    '(:text "Code:\n\n```elisp\n(defun f ()\n  1)"))
          (ordo-session-update-entry s (plist-get e :id)
                                    '(:text "Code:\n\n```elisp\n(defun f ()\n  1)\n```\nafter"))))
      (should-not (cl-some (lambda (m) (string-prefix-p "ordo-chat" m)) errors))
      (let ((text (ach--transcript)))
        (should-not (string-match-p "```" text))
        (should (string-match-p "elisp ⧉" text))
        (should (string-match-p "(defun f ()\n  1)" text))
        (should (string-match-p "after" text))))))

(ert-deftest achat-reopen-300-entries ()
  ;; Review Focus 4: a chat opened on a session that has entries draws
  ;; each once, in order, ...
  (let ((ordo-session-events-functions nil)
        (ordo-shell-root-path ach--shell-root)
        (b (make-ordo-test-backend)))
    (let ((s (ordo-session-create b "/proj" "many")))
      (setf (ordo-session-status s) 'idle)
      (dotimes (i 75)
        (ordo-session-add-entry s (list :type 'user :text (format "ask %d" i)))
        (ordo-session-add-entry s (list :type 'thought :text (format "think %d" i)))
        (ordo-session-add-entry s (list :type 'tool :toolCallId (format "c%d" i)
                                       :title (format "Read f%d.el" i) :kind "read"
                                       :status "completed"))
        (ordo-session-add-entry s (list :type 'agent :text (format "answer %d" i))))
      (should (= (length (ordo-session-entries s)) 300))
      (let ((buf (ordo-chat-open s)))
        (unwind-protect
            (with-current-buffer buf
              (let ((pos (point-min)))
                (dotimes (i 75)
                  (dolist (text (list (format "Test> ask %d\n" i) (format "f%d.el" i)
                                      (format "answer %d\n" i)))
                    (should (= (ach--count text) 1))
                    (goto-char pos)
                    (should (search-forward text nil t))
                    (setq pos (point))))))
          (kill-buffer buf)))))
  ;; ... and draws as a live run does.
  (require 'ordo-chat-parity)
  (dolist (name '("tools" "message" "thought" "plan"))
    (let ((golden (ordo-chat-parity-read-golden name))
          (actual (ordo-chat-parity-ordo name :reopen t)))
      (should (equal (plist-get actual :text) (plist-get golden :text)))
      (should (equal (plist-get actual :faces) (plist-get golden :faces)))
      (should (equal (plist-get actual :invisible) (plist-get golden :invisible))))))

(ert-deftest achat-conflict-keys ()
  (ach--with-chat (s b buf)
    (let* ((choices nil)
           (e (ordo-session-add-entry
               s (list :type 'conflict :path "/proj/a.txt" :incoming "theirs\n"
                       :resolve (lambda (choice) (push choice choices))))))
      (should (string-match-p "File Conflict" (ach--text)))
      (should (string-match-p (regexp-quote "[ Keep mine (k) ] [ Take theirs (t) ] [ Diff (d) ]")
                              (ach--text)))
      (goto-char (text-property-any (point-min) (point-max) 'ordo-entry-id (plist-get e :id)))
      (should (eq (key-binding "k") #'ordo-chat-conflict-keep))
      (should (eq (key-binding "t") #'ordo-chat-conflict-take))
      (should (eq (key-binding "d") #'ordo-chat-conflict-diff))
      (call-interactively (key-binding "d"))
      (should (equal choices '(diff)))
      ;; The person's answer is the backend's to record; once it is, the
      ;; keys go.
      (ordo-session-update-entry s (plist-get e :id) '(:answer take))
      (should (string-match-p "✓ /proj/a.txt (take)" (ach--text)))
      (should-not (get-text-property
                   (text-property-any (point-min) (point-max) 'ordo-entry-id (plist-get e :id))
                   'keymap)))))

(defun achat--replay-scenario (name)
  "Return a scenario file that replays scenario NAME's turn on `session/load'."
  (let* ((scenario (with-temp-buffer
                     (insert-file-contents (ordo-chat-parity-scenario-file name))
                     (read (current-buffer))))
         (updates (cl-loop for step in (car (plist-get scenario :turns))
                           when (eq (car step) :update) collect (cadr step)))
         (file (make-temp-file "achat-replay" nil ".eld")))
    (with-temp-file file
      (prin1 (list :capabilities '(:loadSession t)
                   :load-updates
                   (cons (list :sessionUpdate "user_message_chunk"
                               :content (list :type "text" :text (plist-get scenario :prompt)))
                         updates))
             (current-buffer)))
    file))

(ert-deftest achat-load-replay-matches-live ()
  ;; A session resumed through `session/load' draws as agent-shell's does:
  ;; its load steps, "Resuming session", and the replayed prompt drawn as
  ;; agent-shell draws one.
  (require 'ordo-chat-parity)
  (let ((golden (ordo-chat-parity-read-golden "load"))
        (replay (ordo-chat-parity-ordo "load")))
    (should (string-match-p "Loading session SID\\.\\.\\." (plist-get replay :text)))
    (should (equal (plist-get replay :text) (plist-get golden :text)))
    (should (equal (plist-get replay :faces) (plist-get golden :faces)))
    (should (equal (plist-get replay :invisible) (plist-get golden :invisible)))))

(ert-deftest achat-image-cached ()
  (require 'ordo-chat-parity)
  (let* ((ordo-session-directory (make-temp-file "achat-sessions" t))
         (scenario (with-temp-buffer
                     (insert-file-contents (ordo-chat-parity-scenario-file "image"))
                     (read (current-buffer))))
         ;; The second step of its one turn: (:update (... :content IMAGE)).
         (image (plist-get (cadr (nth 1 (car (plist-get scenario :turns)))) :content))
         (file (expand-file-name (format "images/%s.png" (md5 (plist-get image :data)))
                                 ordo-session-directory)))
    (unwind-protect
        (ach--with-chat (s b buf)
          (ordo-session-add-entry s (list :type 'agent :text "Here it is:\n"
                                         :content (list '(:type "text" :text "Here it is:\n")
                                                        image)))
          (should (file-exists-p file))
          (should (string-match-p (regexp-quote file) (ach--text)))
          (should (equal (ordo-chat--image-directory)
                         (file-name-as-directory
                          (expand-file-name "images" ordo-session-directory)))))
      (delete-directory ordo-session-directory t))))

(ert-deftest achat-stop-reason-line ()
  (ach--with-chat (s b buf)
    (dolist (case '(("refusal" . "Refused") ("cancelled" . "Cancelled")
                    ("max_tokens" . "Max token limit reached")))
      (ordo-session-send s "go")
      (ordo-session-turn-ended s (car case))
      (should (= (ach--count (cdr case)) 1))
      ;; Ending the session after the turn draws no second line.
      (ordo-session-set-status s 'done)
      (should (= (ach--count (cdr case)) 1))
      (setf (ordo-session-status s) 'idle))
    (ordo-session-send s "go")
    (ordo-session-turn-ended s "end_turn")
    (should (= (ach--count "Finished") 0))))

(ert-deftest achat-resume-lists-options-before-history ()
  ;; A `session/load' reply's modes are known at Ready, so they are listed
  ;; above the replayed conversation, as agent-shell lists them.
  (require 'ordo-chat-parity)
  (let* ((file (achat--replay-scenario "message"))
         (scenario (with-temp-buffer (insert-file-contents file) (read (current-buffer)))))
    (with-temp-file file
      (prin1 (plist-put scenario :load-result
                        '(:modes (:currentModeId "default"
                                  :availableModes [(:id "default" :name "Default")])))
             (current-buffer)))
    (let ((text (plist-get (ordo-chat-parity-ordo "message" :file file :resume t) :text)))
      (should (string-match-p "▶ Available modes\n\nDefault (id: default)\n\n  Available /commands\n\nFake> Show me"
                              text)))))

(ert-deftest achat-options-are-listed-once ()
  ;; As agent-shell: modes that change after Ready show in the header,
  ;; and the bootstrap block keeps what it listed.
  (ach--with-chat (s b buf)
    (setf (ordo-session-modes s) '(:availableModes [(:id "plan" :name "Plan")]))
    (ordo-session-info-changed s)
    (should-not (string-match-p "Available modes" (ach--text)))
    (setf (ordo-session-commands s) [(:name "init" :description "Write it")])
    (ordo-session-info-changed s)
    (should (string-match-p "▶ Available /commands\n\n/init\nWrite it" (ach--text)))))

(ert-deftest achat-startup-steps-drawn-as-they-come ()
  (let ((ordo-session-events-functions nil)
        (ordo-shell-root-path ach--shell-root)
        (b (make-ordo-test-backend)))
    (let* ((s (ordo-session-create b "/proj" "steps"))
           (buf (ordo-chat-open s)))
      (unwind-protect
          (with-current-buffer buf
            (should-not (string-match-p "Starting agent" (ach--text)))
            (ordo-session-startup-step s '(:step "Creating client..."))
            (should (string-match-p "◔ Starting agent\n\nCreating client...\n\nTest> \\'"
                                    (ach--text)))
            (ordo-session-startup-step s '(:step "Initializing..."))
            (should (string-match-p "Creating client...\n\nInitializing...\n\nTest> \\'"
                                    (ach--text)))
            ;; A failed start does not say Ready, and its notice shows.
            (ordo-session-add-entry s '(:type notice :text "boom"
                                       :error (:code 1 :message "boom")))
            (ordo-session-set-status s 'failed)
            (should-not (string-match-p "Ready" (ach--text)))
            (should (string-match-p "Error (1)" (ach--text))))
        (kill-buffer buf)))))

(defun achat--replayed-session (backend capabilities)
  "Return an idle session on BACKEND resumed from three replayed turns.
CAPABILITIES are the agent's, as its startup reported them."
  (let ((s (ordo-session-create backend "/proj" "resumed")))
    (dolist (step `((:capabilities ,capabilities) (:loading "fake-1")
                    (:resumed "fake-1") (:ready t)))
      (ordo-session-startup-step s step))
    (dotimes (i 3)
      (ordo-session-add-entry s (list :type 'user :text (format "ask %d" i) :replayed t))
      (ordo-session-add-entry s (list :type 'agent :text (format "answer %d" i) :replayed t)))
    (setf (ordo-session-status s) 'idle)
    s))

(ert-deftest achat-restore-verbosity ()
  ;; As agent-shell's restore verbosity, over the same three turns.
  (dolist (case '((minimal (:loadSession t :sessionCapabilities (:resume nil)) () nil)
                  (minimal (:loadSession t) (0 2) "first and last only")
                  (last (:loadSession t) (2) "last only")
                  (first-last (:loadSession t) (0 2) "first and last only")
                  (full (:loadSession t) (0 1 2) nil)))
    (pcase-let ((`(,verbosity ,capabilities ,shown ,note) case))
      (let* ((ordo-session-events-functions nil)
             (ordo-shell-root-path ach--shell-root)
             (ordo-chat-session-restore-verbosity verbosity)
             (s (achat--replayed-session (make-ordo-test-backend) capabilities))
             (buf (ordo-chat-open s)))
        (unwind-protect
            (with-current-buffer buf
              (dotimes (i 3)
                (should (eq (and (memq i shown) t)
                            (and (string-match-p (format "answer %d" i) (ach--text)) t))))
              (should (eq (and note t)
                          (and (string-match-p "truncated history" (ach--text)) t)))
              (when note (should (string-match-p note (ach--text)))))
          (kill-buffer buf))))))

;;;; Header, keymap and session settings

(ert-deftest achat-header-text ()
  ;; The usage scenario's header: mode, project and context used.
  (require 'ordo-chat-parity)
  (should (equal (plist-get (ordo-chat-parity-ordo "usage") :header)
                 (plist-get (ordo-chat-parity-read-golden "usage") :header))))

(defun achat--select (id name category current values)
  "Return a `select' config option plist with VALUES, (VALUE . NAME) pairs."
  (list :id id :name name :category category :type "select" :currentValue current
        :options (vconcat (mapcar (lambda (v) (list :value (car v) :name (cdr v))) values))))

(ert-deftest achat-header-parts ()
  ;; Every part of agent-shell's text header, in its order.
  (ach--with-chat (s b buf)
    (setf (ordo-session-backend-id s) "sid-1"
          (ordo-session-modes s) '(:currentModeId "plan"
                                  :availableModes [(:id "default" :name "Default")
                                                   (:id "plan" :name "Plan")])
          (ordo-session-config-options s)
          (list (achat--select "model" "Model" "model" "sonnet"
                               '(("sonnet" . "Sonnet") ("opus" . "Opus")))
                (achat--select "effort" "Effort" "thought_level" "high"
                               '(("low" . "Low") ("high" . "High")))
                (achat--select "speed" "Speed" "speed" "fast" '(("fast" . "Fast"))))
          (ordo-session-usage s) '(:used 68000 :size 1000000
                                  :cost (:amount 0.4237 :currency "USD")))
    (let ((ordo-show-session-id t))
      (ordo-chat--update-header)
      ;; The cost is the mode line's, not the header's.
      (should (equal (substring-no-properties header-line-format)
                     " t ➤ Test ➤ Sonnet ➤ High ➤ Plan (+1) ➤ proj ➤ sid-1 ➤ 68k/1m (7%%)"))
      ;; Model, thought level, mode and the count open menus on a click.
      (dolist (label '("Sonnet" "High" "Plan" "(+1)"))
        (let ((map (get-text-property (string-search label header-line-format)
                                      'local-map header-line-format)))
          (should (keymapp (keymap-lookup map "<header-line> <mouse-1>")))))
      (should (string-match-p "C-c C-v"
                              (get-text-property (string-search "Sonnet" header-line-format)
                                                 'help-echo header-line-format)))
      ;; While the agent works, the busy frame ends the header.
      (setq ordo-chat--busy-beat 1)
      (ordo-chat--update-header)
      (should (string-suffix-p "(7%%) ░░  " header-line-format)))))

(ert-deftest achat-mode-line-shows-the-cost ()
  ;; The session's cost has one display, the mode line, and none while the
  ;; agent has reported none.
  ;; `format-mode-line' renders nothing in batch, so the segment is checked
  ;; for its place in the mode line and for its text separately.
  (ach--with-chat (s b buf)
    (should (member '(:eval (ordo-chat--mode-line-cost)) mode-line-misc-info))
    (should-not (ordo-chat--mode-line-cost))
    (setf (ordo-session-usage s) '(:cost (:amount 0.4237 :currency "USD")))
    (should (equal (substring-no-properties (ordo-chat--mode-line-cost))
                   "  Cost: $0.43"))
    (should-not (boundp 'ordo-show-cost-indicator))
    (should-not (fboundp 'ordo--cost-indicator))))

(ert-deftest achat-save-project-buffers-saves-only-under-root ()
  ;; A chat buffer's `default-directory' is one project, and saving every
  ;; modified buffer would commit unrelated work.  The two files live in
  ;; different directories, so a check that ignored the root would fail.
  (let* ((root (make-temp-file "ordo-chat-root-" t))
         (inside (expand-file-name "inside.txt" root))
         (outside (make-temp-file "ordo-chat-outside-" nil ".txt" "b\n")))
    (unwind-protect
        (progn
          (write-region "a\n" nil inside)
          (dolist (f (list inside outside))
            (with-current-buffer (find-file-noselect f)
              (goto-char (point-max))
              (insert "edited\n")))
          (let ((saved (ordo-chat--save-project-buffers root)))
            (should (member inside saved))
            (should-not (member outside saved)))
          (with-current-buffer (find-file-noselect inside)
            (should-not (buffer-modified-p)))
          (with-current-buffer (find-file-noselect outside)
            (should (buffer-modified-p))))
      (dolist (f (list inside outside))
        (when-let* ((b (find-buffer-visiting f)))
          (with-current-buffer b (set-buffer-modified-p nil))
          (kill-buffer b)))
      (delete-directory root t)
      (delete-file outside))))

(ert-deftest achat-send-saves-the-project-first ()
  ;; The agent reads from disk, so a prompt is sent after the project's
  ;; unsaved edits are written, and not when the setting is off.
  (let* ((root (file-name-as-directory (make-temp-file "ordo-chat-send-" t)))
         (file (expand-file-name "f.txt" root)))
    (unwind-protect
        (dolist (save '(nil t))
          (write-region "a\n" nil file)
          (let ((visiting (find-file-noselect file)))
            (with-current-buffer visiting (insert "edited\n"))
            (ach--with-chat (s b buf)
              (setq default-directory root)
              (goto-char (point-max))
              (insert "go")
              (let ((ordo-chat-save-before-prompt save))
                (ordo-chat-send))
              (should (eq (buffer-modified-p visiting) (not save))))
            (with-current-buffer visiting (set-buffer-modified-p nil))
            (kill-buffer visiting)))
      (delete-directory root t))))

(ert-deftest achat-heartbeat-follows-status ()
  ;; The busy indicator runs while the session works and stops after.
  (ach--with-chat (s b buf)
    (ordo-session-send s "go")
    (should (timerp ordo-chat--busy-timer))
    (ordo-session-turn-ended s "end_turn")
    (should-not ordo-chat--busy-timer)
    (should-not ordo-chat--busy-beat)
    (ordo-session-send s "go")
    (let ((timer ordo-chat--busy-timer))
      (kill-buffer buf)
      (should-not (memq timer timer-list)))))

(ert-deftest achat-keymap-complete ()
  ;; The spec's keymap table.  Motion (n, p, TAB, <backtab>, C-M-u) is
  ;; checked by `achat-motion-next-item'; C-c C-p is Task 8's.
  (dolist (binding '(("r" . ordo-chat-quote-region)
                     ("+" . ordo-chat-image-scale-increase)
                     ("-" . ordo-chat-image-scale-decrease)
                     ("0" . ordo-chat-image-scale-reset)
                     ("C-<tab>" . ordo-chat-cycle-mode)
                     ("C-c C-m" . ordo-chat-set-mode)
                     ("C-c C-v" . ordo-chat-set-model)
                     ("C-c C-t" . ordo-chat-set-thought-level)
                     ("C-c C-s" . ordo-chat-set-config-option)
                     ("C-c C-o" . ordo-chat-other-buffer)
                     ("C-c C-c" . ordo-chat-cancel)
                     ("<remap> <comint-send-input>" . ordo-chat-send)
                     ("M-RET" . ordo-chat-steer)
                     ("M-<return>" . ordo-chat-steer)))
    (should (eq (keymap-lookup ordo-chat-mode-map (car binding)) (cdr binding))))
  (should (eq ordo-markdown-image-scale-increase-command #'ordo-chat-image-scale-increase)))

(ert-deftest achat-single-keys-type-at-the-prompt ()
  ;; At the prompt the single-letter keys type; in the transcript they act.
  (ach--with-chat (s b buf)
    (ordo-session-add-entry s '(:type agent :text "quote me"))
    ;; Keyboard macros run in the selected window's buffer.
    (switch-to-buffer buf)
    (goto-char (point-max))
    (execute-kbd-macro "r+0")
    (should (equal (ach--input) "r+0"))
    (let ((inhibit-read-only t)) (delete-region (ordo-chat--input-start) (point-max)))
    (goto-char (point-min))
    (search-forward "quote me")
    (transient-mark-mode 1)
    (set-mark (match-beginning 0))
    (activate-mark)
    (execute-kbd-macro "r")
    (should (= (point) (point-max)))
    (should (equal (ach--input) "\n\n> quote me\n\n"))))

(defmacro achat--with-agent (scenario vars &rest body)
  "Run BODY in a chat whose session runs the fake agent on SCENARIO.
VARS is (SESSION LOG): the session, started and idle, and the file the
agent logs what it receives to."
  (declare (indent 2))
  `(let* ((ordo-session-events-functions nil)
          (ordo-shell-root-path ach--shell-root)
          (ordo-chat--stream-render-interval nil)
          (tmp (make-temp-file "achat-agent" t))
          (ordo-session-directory (expand-file-name "sessions" tmp))
          (,(cadr vars) (expand-file-name "fake.log" tmp))
          (backend (make-ordo-acp-backend
                    :name "fake"
                    :command (ordo-test-fake-agent (ordo-chat-parity-scenario-file ,scenario)
                                                  ,(cadr vars))))
          (,(car vars) (ordo-session-create backend tmp "t"))
          (chat (ordo-chat-open ,(car vars))))
     (unwind-protect
         (with-current-buffer chat
           (ordo-backend-start backend ,(car vars))
           (ordo-test-wait-until (lambda () (eq (ordo-session-status ,(car vars)) 'idle)))
           ,@body)
       (ordo-chat-parity--stop-agent ,(car vars))
       (kill-buffer chat)
       (delete-directory tmp t))))

(defun achat--sent (log method)
  "Return the params of the last METHOD request the fake agent logged to LOG."
  (plist-get (car (last (cl-remove-if-not (lambda (m) (equal (plist-get m :method) method))
                                          (ordo-test-fake-log log))))
             :params))

(defun achat--header ()
  "Return the chat's header line as shown."
  (ordo-chat-parity--batch-mode-line header-line-format))

(defmacro achat--answering (answers &rest body)
  "Run BODY with `completing-read' answering ANSWERS in turn.
An answer is a string prefix: the first candidate it starts is chosen."
  (declare (indent 1))
  `(let ((answers ,answers))
     (cl-letf (((symbol-function 'completing-read)
                (lambda (_prompt collection &rest _)
                  (let ((prefix (pop answers)))
                    (or (seq-find (lambda (c) (string-prefix-p prefix c))
                                  (all-completions "" collection))
                        (error "No candidate for %s" prefix))))))
       ,@body)))

(defmacro achat--echoes (vars &rest body)
  "Run BODY with the car of VARS bound to the messages echoed, newest first."
  (declare (indent 1))
  `(let ((,(car vars) nil))
     (cl-letf* ((orig (symbol-function 'message))
                ((symbol-function 'message)
                 (lambda (fmt &rest args)
                   (when fmt (push (apply #'format-message fmt args) ,(car vars)))
                   (apply orig fmt args))))
       ,@body)))

(ert-deftest achat-set-mode-command ()
  (require 'ordo-chat-parity)
  (achat--with-agent "usage" (s log)
    (should (string-prefix-p " t ➤ Fake ➤ Default ➤ achat-agent" (achat--header)))
    (achat--echoes (echoes)
      (achat--answering '("Plan") (ordo-chat-set-mode))
      (ordo-test-wait-until (lambda () (equal (ordo-backend-mode (ordo-session-backend s) s) "plan")))
      (ordo-test-wait-until (lambda () (member "Session mode: Plan" echoes)))
      ;; As agent-shell: a set the agent agrees to echoes once.
      (accept-process-output nil 0.2)
      (should (= (cl-count "Session mode: Plan" echoes :test #'equal) 1)))
    (should (equal (plist-get (achat--sent log "session/set_mode") :modeId) "plan"))
    (should (string-prefix-p " t ➤ Fake ➤ Plan ➤ " (achat--header)))
    ;; Cycling goes on to the next mode, round to the first.
    (ordo-chat-cycle-mode)
    (ordo-test-wait-until (lambda () (equal (ordo-backend-mode (ordo-session-backend s) s) "default")))
    (should (string-prefix-p " t ➤ Fake ➤ Default ➤ " (achat--header)))))

(ert-deftest achat-set-model-command ()
  (require 'ordo-chat-parity)
  (achat--with-agent "options" (s log)
    (should (string-prefix-p " t ➤ Fake ➤ Sonnet ➤ High ➤ " (achat--header)))
    (achat--echoes (echoes)
      (achat--answering '("Opus") (ordo-chat-set-model))
      (ordo-test-wait-until (lambda () (member "Model: Opus" echoes))))
    (should (equal (ordo-session-model s) "opus"))
    (should (equal (achat--sent log "session/set_config_option")
                   '(:sessionId "fake-1" :configId "model" :value "opus")))
    ;; The agent did not echo its options, so the local option follows.
    (should (string-prefix-p " t ➤ Fake ➤ Opus ➤ High ➤ " (achat--header)))
    (achat--echoes (echoes)
      (achat--answering '("Low") (ordo-chat-set-thought-level))
      (ordo-test-wait-until (lambda () (member "Thought level: Low" echoes))))
    (should (string-prefix-p " t ➤ Fake ➤ Opus ➤ Low ➤ " (achat--header)))
    (should (equal (plist-get (achat--sent log "session/set_config_option") :configId) "effort"))
    (achat--echoes (echoes)
      (achat--answering '("Effort" "High") (ordo-chat-set-config-option))
      (ordo-test-wait-until (lambda () (member "Effort: High" echoes))))
    (should (string-prefix-p " t ➤ Fake ➤ Opus ➤ High ➤ " (achat--header)))))

(ert-deftest achat-agent-mode-change-echoes ()
  ;; As agent-shell on `current_mode_update': the agent switching mode
  ;; itself echoes once.  The modes listed at start echo nothing.
  (require 'ordo-chat-parity)
  (achat--echoes (echoes)
    (achat--with-agent "usage" (s log)
      (should-not (cl-some (lambda (m) (string-prefix-p "Session mode" m)) echoes))
      (goto-char (point-max))
      (insert "Switch mode.")
      (ordo-chat-send)
      (ordo-test-wait-until (lambda () (eq (ordo-session-status s) 'idle)))
      (should (equal (cl-remove-if-not (lambda (m) (string-prefix-p "Session mode" m)) echoes)
                     '("Session mode: Plan"))))))

(ert-deftest achat-refused-set-echoes-nothing ()
  ;; The echo is for a set the agent agreed to.
  (require 'ordo-chat-parity)
  (let ((file (make-temp-file "achat-refuse" nil ".eld")))
    (unwind-protect
        (progn
          (with-temp-file file
            (prin1 (list :mode-error '(-32602 "no")
                         :new-result '(:sessionId "fake-1"
                                       :modes (:currentModeId "default"
                                               :availableModes [(:id "default" :name "Default")
                                                                (:id "plan" :name "Plan")])))
                   (current-buffer)))
          (cl-letf (((symbol-function 'ordo-chat-parity-scenario-file) (lambda (_) file)))
            (achat--with-agent "refuse" (s log)
              (achat--echoes (echoes)
                (achat--answering '("Plan") (ordo-chat-set-mode))
                (ordo-test-wait-until (lambda () (achat--sent log "session/set_mode")))
                (accept-process-output nil 0.2)
                (should-not (cl-some (lambda (m) (string-prefix-p "Session mode" m)) echoes))))))
      (delete-file file))))

(ert-deftest achat-other-buffer ()
  (ach--with-chat (s b buf)
    (should-error (ordo-chat-other-buffer) :type 'user-error)
    (let ((other (ordo-chat-open (ordo-session-create b "/proj" "u"))))
      (unwind-protect
          (progn
            (achat--answering (list (buffer-name other)) (ordo-chat-other-buffer))
            (should (eq (current-buffer) other)))
        (kill-buffer other)))))

;;;; Yank, busy prompt and copy filter

(defmacro achat--in-project (vars &rest body)
  "Run BODY in a chat on a session in a new git project.
VARS is (SESSION DIRECTORY)."
  (declare (indent 1))
  `(let* ((ordo-session-events-functions nil)
          (ordo-shell-root-path ach--shell-root)
          (,(cadr vars) (file-name-as-directory (make-temp-file "achat-project" t)))
          (,(car vars) (let ((s (ordo-session-create (make-ordo-test-backend) ,(cadr vars) "t")))
                         (setf (ordo-session-status s) 'idle)
                         s))
          (chat (ordo-chat-open ,(car vars))))
     (unwind-protect
         (with-current-buffer chat
           (let ((default-directory ,(cadr vars)))
             (call-process "git" nil nil nil "init" "-q"))
           ,@body)
       (kill-buffer chat)
       (delete-directory ,(cadr vars) t))))

(ert-deftest achat-yank-saves-clipboard-image ()
  ;; As agent-shell-yank-dwim: a clipboard image is saved under the
  ;; project's .ordo/screenshots/, which git is told to ignore, and the
  ;; prompt gets an @ mention of it.
  (achat--in-project (s dir)
    (let ((ordo-clipboard-image-handlers
           (list (list (cons :command "true")
                       (cons :save (lambda (file) (write-region "png" nil file nil 'silent)))))))
      (cl-letf (((symbol-function 'window-system) (lambda (&rest _) 'x)))
        (goto-char (point-max))
        (ordo-chat-yank-dwim))
      (let ((files (directory-files (expand-file-name ".ordo/screenshots" dir) t "\\`clipboard-.*\\.png\\'")))
        (should (= (length files) 1))
        (should (equal (ach--input) (concat "\n\n@" (car files)))))
      (should (string-match-p "^/\\.ordo/$"
                              (with-temp-buffer
                                (insert-file-contents (expand-file-name ".git/info/exclude" dir))
                                (buffer-string)))))))

(ert-deftest achat-yank-without-an-image-yanks ()
  (achat--in-project (s dir)
    (let ((ordo-clipboard-image-handlers
           (list (list (cons :command "true")
                       (cons :save (lambda (_file) (error "No image")))))))
      (kill-new "plain text")
      (cl-letf (((symbol-function 'window-system) (lambda (&rest _) 'x)))
        (goto-char (point-max))
        (ordo-chat-yank-dwim))
      (should (equal (ach--input) "plain text"))
      (should (eq (keymap-lookup ordo-chat-mode-map "<remap> <yank>") #'ordo-chat-yank-dwim)))))

(ert-deftest achat-busy-prompt ()
  ;; While the agent works, the frame is drawn before the prompt's
  ;; chevron: "Test|> ".  It goes when the turn ends.
  (ach--with-chat (s b buf)
    (ordo-session-send s "go")
    (setq ordo-chat--busy-beat 2)
    (ordo-chat--animate-busy-prompt)
    (let ((overlay ordo-chat--busy-prompt-overlay))
      (should (equal (overlay-get overlay 'before-string) "-"))
      (should (equal (buffer-substring-no-properties (overlay-start overlay) (overlay-end overlay))
                     "> ")))
    (ordo-session-turn-ended s "end_turn")
    (should-not ordo-chat--busy-prompt-overlay)
    (should-not (cl-some (lambda (o) (overlay-get o 'before-string))
                         (overlays-in (point-min) (point-max))))))

(ert-deftest achat-copy-filter ()
  ;; As agent-shell's copy: no properties, no hidden markers, quotes
  ;; without "> ", and a collapsed fold copied pointing down.
  (ach--with-chat (s b buf)
    (let ((inhibit-read-only t))
      (goto-char (point-min))
      (insert (propertize "▶" 'ordo-ui-section 'indicator) " Thought ▶\n"
              "ask" (propertize "<ordo-shell-end-of-prompt>" 'ordo-shell--marker t)
              " <ordo-shell-x>\n"
              (ordo-chat--block-quote "quoted\nlines") "\n> kept\n"))
    (let ((copy (filter-buffer-substring (point) (point-min))))
      (should (equal copy "▼ Thought ▶\nask <ordo-shell-x>\nquoted\nlines\n> kept\n"))
      (should-not (text-properties-at 0 copy)))))

;;;; Task 7: motion, diff view, queue and completion

(ert-deftest achat-motion-next-item ()
  ;; As agent-shell-next-item: n and p walk the blocks and the prompts,
  ;; and type themselves at the prompt.
  (dolist (binding '(("n" . ordo-chat-next-item) ("p" . ordo-chat-previous-item)
                     ("TAB" . ordo-chat-next-item) ("<backtab>" . ordo-chat-previous-item)
                     ("C-M-u" . ordo-chat-backward-up-item)))
    (should (eq (keymap-lookup ordo-chat-mode-map (car binding)) (cdr binding))))
  (ach--with-chat (s b buf)
    (ordo-session-send s "first prompt")
    (ordo-session-add-entry s '(:type tool :toolCallId "t1" :title "Run ls" :kind "execute"
                               :status "completed" :rawInput (:command "ls")))
    (ordo-session-turn-ended s "end_turn")
    (switch-to-buffer buf)
    (goto-char (point-min))
    (search-forward "Available /commands")
    (let ((stops nil))
      (dotimes (_ 3)
        (execute-kbd-macro "n")
        (push (buffer-substring-no-properties (point) (min (point-max) (+ (point) 12))) stops))
      (setq stops (nreverse stops))
      ;; The submitted prompt's input, the tool call, then the live prompt.
      (should (string-prefix-p "first prompt" (nth 0 stops)))
      (should (string-prefix-p "▶ Ran" (nth 1 stops)))
      (should (= (point) (ordo-chat--input-start)))
      (execute-kbd-macro "n")
      (should (equal (ach--input) "n"))
      (let ((inhibit-read-only t)) (delete-region (ordo-chat--input-start) (point-max)))
      (goto-char (point-max))
      (forward-line -1)
      (execute-kbd-macro "p")
      (should (string-prefix-p "▶ Ran"
                               (buffer-substring-no-properties (point) (+ (point) 12)))))
    ;; C-M-a moves by block, as agent-shell's `beginning-of-defun-function'.
    (should (eq beginning-of-defun-function #'ordo--beginning-of-block))))

(defun achat--diff-permission (session)
  "Ask SESSION's permission to write src/new.el, with its diff."
  (ordo-session-request-permission
   session (list :request 'r1 :title "Write src/new.el" :options ach--options
                 :toolCall '(:toolCallId "w1" :title "Write src/new.el" :kind "edit"
                             :content [(:type "diff" :path "/proj/src/new.el"
                                        :oldText "old\n" :newText "new\n")]))))

(ert-deftest achat-diff-view-accept-answers ()
  ;; v on the card opens agent-shell's diff buffer; y there answers allow.
  (ach--with-chat (s b buf)
    (ordo-session-set-status s 'working)
    (achat--diff-permission s)
    (goto-char (point-min))
    (search-forward "View (v)")
    (should (eq (key-binding "v") #'ordo-chat-diff-view))
    (call-interactively #'ordo-chat-diff-view)
    (let ((diff (current-buffer)))
      (should (derived-mode-p 'ordo-diff-mode))
      (should (string-match-p "^-old$" (buffer-substring-no-properties (point-min) (point-max))))
      (should (string-match-p "^\\+new$" (buffer-substring-no-properties (point-min) (point-max))))
      (should (string-match-p "new.el" (format "%s" header-line-format)))
      (should (eq (key-binding "y") #'ordo-diff-accept-all))
      (call-interactively #'ordo-diff-accept-all)
      (should-not (buffer-live-p diff)))
    (should (equal (cddr (car (ordo-test-backend-methods b 'answer))) '(allow)))
    (with-current-buffer buf
      (should-not (string-match-p "Tool Permission" (ach--text))))))

(ert-deftest achat-diff-view-reject-denies-and-cancels ()
  (ach--with-chat (s b buf)
    (ordo-session-set-status s 'working)
    (achat--diff-permission s)
    (goto-char (point-min))
    (search-forward "View (v)")
    (call-interactively #'ordo-chat-diff-view)
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
      (call-interactively #'ordo-diff-reject-all))
    (should (equal (cddr (car (ordo-test-backend-methods b 'answer))) '(deny)))
    (should (ordo-test-backend-methods b 'cancel))))

(ert-deftest achat-diff-view-acts-at-point ()
  ;; Point on a tool call's block shows that call's diff, not the pending card's.
  (ach--with-chat (s b buf)
    (ordo-session-set-status s 'working)
    (ordo-session-add-entry s '(:type tool :toolCallId "e1" :title "Edit a.el" :kind "edit"
                               :status "completed"
                               :content [(:type "diff" :path "/proj/a.el"
                                          :oldText "alpha\n" :newText "beta\n")]))
    (achat--diff-permission s)
    (goto-char (point-min))
    (search-forward "Edit a.el")
    (call-interactively #'ordo-chat-diff-view)
    (unwind-protect
        (let ((text (buffer-substring-no-properties (point-min) (point-max))))
          (should (string-match-p "^-alpha$" text))
          (should-not (string-match-p "^\\+new$" text)))
      (ordo-diff-kill-buffer (current-buffer)))))

(ert-deftest achat-pending-block-shows-queue ()
  ;; As agent-shell: prompts queued while busy are echoed, and a turn that
  ;; does not finish keeps them and lists them in a pending block.
  (ach--with-chat (s b buf)
    (ordo-session-send s "running")
    (dolist (text '("just the filenames" "sorted by size"))
      (goto-char (point-max))
      (insert text)
      (ordo-chat-send))
    (should (equal (ordo-session-queue s) '("just the filenames" "sorted by size")))
    (should (equal (ach--input) ""))
    ;; Queued prompts join the input ring only when they are sent.
    (should-not (member "sorted by size" (ring-elements comint-input-ring)))
    (ordo-session-turn-ended s "max_tokens")
    (should (equal (ordo-session-queue s) '("just the filenames" "sorted by size")))
    (should (string-match-p (regexp-quote "Pending prompts: 2

  1: \"just the filenames\"
  2: \"sorted by size\"

Resume: M-x ordo-chat-queue-resume
Remove: M-x ordo-chat-queue-remove")
                            (ach--text)))
    (ordo-chat-queue-resume)
    (should (equal (cadr (car (last (ordo-test-backend-methods b 'prompt))))
                   "just the filenames\n\nsorted by size"))
    (should (equal (ring-ref comint-input-ring 0) "just the filenames\n\nsorted by size"))))

(ert-deftest achat-queue-drains-on-end-turn ()
  (ach--with-chat (s b buf)
    (ordo-session-send s "running")
    (goto-char (point-max))
    (insert "later")
    (ordo-chat-send)
    (ordo-session-turn-ended s "end_turn")
    (should-not (ordo-session-queue s))
    (should-not (string-match-p "Pending prompts" (ach--text)))
    (should (equal (ring-ref comint-input-ring 0) "later"))))

(ert-deftest achat-queue-remove ()
  (ach--with-chat (s b buf)
    (ordo-session-set-status s 'working)
    (setf (ordo-session-queue s) (list "a" "b" "c"))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
      (ordo-chat-queue-remove 1)
      (should (equal (ordo-session-queue s) '("a" "c")))
      (ordo-chat-queue-remove)
      (should-not (ordo-session-queue s)))))

(ert-deftest achat-empty-steer-reroutes-the-last-queued-prompt ()
  ;; M-RET at an empty prompt mid-turn steers the last queued prompt.
  (ach--with-chat (s b buf)
    (setf (ordo-test-backend-can-steer b) t)
    (ordo-session-send s "running")
    (setf (ordo-session-queue s) (list "a" "meant as a steer"))
    (goto-char (point-max))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
      (call-interactively (key-binding (kbd "M-RET"))))
    (should (equal (ordo-test-backend-methods b 'steer) (list (list s "meant as a steer"))))
    (should (equal (ordo-session-queue s) '("a")))))

(ert-deftest achat-at-completion-lists-project-files ()
  (ach--with-chat (s b buf)
    (let ((dir (make-temp-file "achat-proj" t))
          (project-find-functions (list (lambda (dir) (cons 'transient dir)))))
      (unwind-protect
          (progn
            (make-directory (expand-file-name "src" dir))
            (write-region "" nil (expand-file-name "src/main.el" dir))
            (setf (ordo-session-project s) (file-name-as-directory dir))
            (goto-char (point-max))
            (insert "look at @src/ma")
            (let ((capf (run-hook-wrapped 'completion-at-point-functions
                                          (lambda (f) (funcall f)))))
              (should capf)
              (should (member "src/main.el" (all-completions "src/ma" (nth 2 capf))))))
        (delete-directory dir t)))))

(ert-deftest achat-slash-completion-lists-commands ()
  (ach--with-chat (s b buf)
    (setf (ordo-session-commands s) [(:name "compact" :description "Compact the context")
                                     (:name "review" :description "Review")])
    (goto-char (point-max))
    (insert "/co")
    (let ((capf (ordo--command-completion-at-point)))
      (should capf)
      (should (equal (all-completions "co" (nth 2 capf)) '("compact")))
      (should (equal (funcall (plist-get (nthcdr 3 capf) :annotation-function) "compact")
                     "  Compact the context")))
    ;; Only at the start of the input.
    (insert " /re")
    (should-not (ordo--command-completion-at-point))))

(ert-deftest achat-cancel-asks-about-the-queue-continue ()
  ;; R18: as agent-shell when a cancelled turn has prompts queued behind
  ;; it, the person is asked; yes sends them as the next turn.
  (ach--with-chat (s b buf)
    (ordo-session-send s "running")
    (setf (ordo-session-queue s) (list "just the filenames" "sorted by size"))
    (let (asked)
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (q) (push q asked) t)))
        (call-interactively (key-binding (kbd "C-c C-c"))))
      (should (equal asked (list "Pending prompts: 2

  1: \"just the filenames\"
  2: \"sorted by size\"

Continue?"))))
    (should (ordo-test-backend-methods b 'cancel))
    (ordo-session-turn-ended s "cancelled")
    (should (equal (cadr (car (last (ordo-test-backend-methods b 'prompt))))
                   "just the filenames\n\nsorted by size"))
    (should-not (ordo-session-queue s))))

(ert-deftest achat-cancel-asks-about-the-queue-decline ()
  ;; No keeps the queue and shows only how to resume or remove it, as
  ;; agent-shell's `:skip-summary' block.
  (ach--with-chat (s b buf)
    (ordo-session-send s "running")
    (setf (ordo-session-queue s) (list "later"))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) nil)))
      (ordo-chat-cancel))
    (should (ordo-test-backend-methods b 'cancel))
    (ordo-session-turn-ended s "cancelled")
    (should (= (length (ordo-test-backend-methods b 'prompt)) 1))
    (should (equal (ordo-session-queue s) '("later")))
    (should (string-match-p (regexp-quote "Cancelled

Resume: M-x ordo-chat-queue-resume
Remove: M-x ordo-chat-queue-remove")
                            (ach--text)))
    (should-not (string-match-p "Pending prompts" (ach--text)))
    ;; The crew does not resume what the person declined.
    (should-not (ordo-session-queue-held-p s))
    ;; The next finished turn sends it, as agent-shell's.
    (ordo-session-send s "another")
    (ordo-session-turn-ended s "end_turn")
    (should (equal (cadr (car (last (ordo-test-backend-methods b 'prompt)))) "later"))))

(ert-deftest achat-cancel-without-a-queue-asks-nothing ()
  (ach--with-chat (s b buf)
    (ordo-session-send s "running")
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) (error "Asked"))))
      (ordo-chat-cancel))
    (should (ordo-test-backend-methods b 'cancel))))

(ert-deftest ordo-chat-gitignore-works-in-a-linked-worktree ()
  (let* ((base (make-temp-file "ordo-wt" t))
         (main (file-name-as-directory (expand-file-name "main" base)))
         (wt (file-name-as-directory (expand-file-name "wt" base)))
         (id '("-c" "user.name=t" "-c" "user.email=t@t")))
    (unwind-protect
        (progn
          (make-directory main)
          (let ((default-directory main))
            (call-process "git" nil nil nil "init" "-q")
            (apply #'call-process "git" nil nil nil
                   (append id '("commit" "-q" "--allow-empty" "-m" "x")))
            (call-process "git" nil nil nil "worktree" "add" "-q" (directory-file-name wt)))
          (let ((default-directory wt))
            (make-directory (expand-file-name ".ordo" wt))
            (write-region "" nil (expand-file-name ".ordo/f" wt))
            (should (string-match-p "\\.ordo" (shell-command-to-string "git status --porcelain")))
            (ordo-chat--ensure-gitignore wt)
            (should-not (string-match-p "\\.ordo" (shell-command-to-string "git status --porcelain")))))
      (delete-directory base t))))

;;;; Review fixes: stream cost, late updates, failed draws

(ert-deftest achat-paused-stream-renders-its-raw-tail ()
  ;; A render held back is drawn when its throttle window ends, with no
  ;; other event; killing the buffer cancels a timer still waiting.
  (ach--with-chat (s b buf)
    (ordo-session-set-status s 'working)
    (let* ((ordo-chat--stream-render-interval 0.05)
           (key (cons ordo-chat--turn "m")))
      (ordo-chat--render-chunk (list (car key) "m" "one " t))
      (setq ordo-chat--render-cost (list key (float-time) 0.02))
      (ordo-chat--render-chunk (list (car key) "m" "**two**\n" nil))
      (should (string-match-p (regexp-quote "**two**") (ach--text)))
      (should (timerp ordo-chat--stale-timer))
      (ordo-test-wait-until (lambda () (not ordo-chat--stale-bodies)) 2)
      (should-not (string-match-p (regexp-quote "**two**") (ach--text)))
      (should-not ordo-chat--stale-timer)
      (setq ordo-chat--render-cost (list key (float-time) 5.0))
      (ordo-chat--render-chunk (list (car key) "m" "**three**\n" nil))
      (let ((timer ordo-chat--stale-timer))
        (should (memq timer timer-list))
        (kill-buffer buf)
        (should-not (memq timer timer-list))))))

(ert-deftest achat-costly-stream-render-is-spaced ()
  ;; A body whose last render was costly is not rendered again on the
  ;; next flush: the text is inserted raw, and the turn's end renders it.
  (ach--with-chat (s b buf)
    (ordo-session-set-status s 'working)
    (let* ((ordo-chat--stream-render-interval 0.05)
           (key (cons ordo-chat--turn "m"))
           (renders 0)
           (orig (symbol-function 'ordo-markdown-replace-markup)))
      (ordo-chat--render-chunk (list (car key) "m" "| a | b |\n|---|---|\n| 1 | 2 |\n" t))
      (should (string-match-p "│ 1 │ 2 │" (ach--text)))
      (setq ordo-chat--render-cost (list key (float-time) 5.0))
      (cl-letf (((symbol-function 'ordo-markdown-replace-markup)
                 (lambda (&rest args) (cl-incf renders) (apply orig args))))
        (ordo-chat--render-chunk (list (car key) "m" "| 3 | 4 |\n" nil))
        (should (= renders 0))
        (should (string-match-p "^| 3 | 4 |$" (ach--text)))
        (should (equal ordo-chat--stale-bodies (list key)))
        (ordo-chat--turn-over)
        (should (> renders 0)))
      (should (string-match-p "│ 3 │ 4 │" (ach--text)))
      (should-not ordo-chat--stale-bodies))))

(ert-deftest achat-cheap-stream-render-is-not-spaced ()
  (ach--with-chat (s b buf)
    (ordo-session-set-status s 'working)
    (let* ((ordo-chat--stream-render-interval 0.05)
           (key (cons ordo-chat--turn "m")))
      (ordo-chat--render-chunk (list (car key) "m" "one " t))
      (setq ordo-chat--render-cost (list key (float-time) 0.001))
      (ordo-chat--render-chunk (list (car key) "m" "**two**\n" nil))
      (should-not ordo-chat--stale-bodies)
      (should-not (string-match-p (regexp-quote "**two**") (ach--text))))))

(ert-deftest achat-deferred-markup-starts-at-the-settled-mark ()
  ;; The turn-end pass does not walk the turns it already settled, and a
  ;; block updated above the mark is due the pass again.
  (ach--with-chat (s b buf)
    (ordo-session-set-status s 'working)
    (ordo-session-add-entry s '(:type agent :text "first answer"))
    (ordo-session-turn-ended s "end_turn")
    (save-excursion
      (goto-char (point-min))
      (search-forward "first answer")
      (let ((inhibit-read-only t))
        (insert-and-inherit "\n- raw item")))
    (ordo-chat--render-deferred-markup)
    (should (string-match-p "^- raw item$" (ach--text)))
    (ordo-chat--update-fragment :namespace-id ordo-chat--turn
                               :block-id "1-agent_message_chunk"
                               :body "first answer\n- raw item"
                               :navigation 'never)
    (ordo-chat--render-deferred-markup)
    (should-not (string-match-p "^- raw item$" (ach--text)))))

(ert-deftest achat-late-tool-update-finds-its-card ()
  ;; A tool call still running when the next prompt is drawn keeps its
  ;; card: the update that ends it redraws that card, not a second one.
  (ach--with-chat (s b buf)
    (ordo-session-set-status s 'working)
    (let ((tool (ordo-session-add-entry
                 s '(:type tool :toolCallId "t1" :title "Run job"
                     :kind "execute" :status "pending"))))
      (ordo-session-add-entry s '(:type user :text "next"))
      (ordo-session-update-entry s (plist-get tool :id) '(:status "completed"))
      (should (= (ach--count "Run job") 1))
      (should (string-match-p "✓ Command Run job" (ach--text)))
      (should-not (string-match-p "◔" (ach--transcript))))))

(ert-deftest achat-open-that-fails-leaves-no-buffer ()
  (let* ((ordo-session-events-functions nil)
         (ordo-shell-root-path ach--shell-root)
         (s (ordo-session-create (make-ordo-test-backend) "/proj" "t")))
    (setf (ordo-session-status s) 'idle)
    (cl-letf (((symbol-function 'ordo-chat--draw-startup)
               (lambda () (error "boom"))))
      (should-error (ordo-chat-open s)))
    (should-not (ordo-chat-buffer s))
    (should-not ordo-session-events-functions)
    (let ((buf (ordo-chat-open s)))
      (unwind-protect (should (buffer-live-p buf))
        (kill-buffer buf)))))

(ert-deftest achat-failed-chunk-is-drawn-again ()
  ;; A batch that fails to draw is not counted as drawn: the message's
  ;; next change draws its whole text.
  (ach--with-chat (s b buf)
    (ordo-session-set-status s 'working)
    (let* ((ordo-chat--stream-render-interval 0.05)
           (e (ordo-session-add-entry s '(:type agent :text "Hello"))))
      (cl-letf (((symbol-function 'ordo-ui-update-fragment)
                 (lambda (&rest _) (error "boom"))))
        (should-error (ordo-chat--flush-stream)))
      (ordo-session-update-entry s (plist-get e :id) '(:text "Hello world"))
      (ordo-chat--flush-stream)
      (should (= (ach--count "Hello world") 1)))))

(ert-deftest achat-mode-change-unsubscribes ()
  (ach--with-chat (s b buf)
    (should (memq ordo-chat--subscriber ordo-session-events-functions))
    (fundamental-mode)
    (should-not ordo-session-events-functions)))

;;; A session that ended

(ert-deftest ach-an-ended-crew-session-closes-its-hidden-buffer ()
  (ach--with-chat (s _b buf)
    (setf (ordo-session-crew s) t)
    (ordo-session-end s)
    (should-not (buffer-live-p buf))
    (should-not ordo-session-events-functions)))

(ert-deftest ach-an-ended-crew-session-keeps-a-buffer-a-window-shows ()
  (ach--with-chat (s _b buf)
    (setf (ordo-session-crew s) t)
    (save-window-excursion
      (set-window-buffer (selected-window) buf)
      (ordo-session-end s)
      (should (buffer-live-p buf)))))

(ert-deftest ach-an-ended-session-of-the-person-s-keeps-its-buffer ()
  (ach--with-chat (s _b buf)
    (ordo-session-end s)
    (should (buffer-live-p buf))))

;;;; Logging in

(ert-deftest achat-an-auth-required-notice-offers-log-in ()
  ;; ACP's authRequired is code -32000; the agent's terminal methods are what
  ;; the button runs, so it shows only when the backend offers one.
  (ach--with-chat (s b buf)
    (setf (ordo-test-backend-login-command b) '("true"))
    (ordo-chat--render
     (ordo-session-add-entry
      s '(:type notice :text "The prompt failed: Authentication required"
          :error (:code -32000 :message "Authentication required")))
     t)
    (should (string-match-p "Log in" (ach--text)))
    (should (string-match-p "Error (-32000)" (ach--text)))))

(ert-deftest achat-an-auth-required-notice-with-no-login-has-no-button ()
  (ach--with-chat (s _b buf)
    (ordo-chat--render
     (ordo-session-add-entry
      s '(:type notice :text "The prompt failed: Authentication required"
          :error (:code -32000 :message "Authentication required")))
     t)
    (should-not (string-match-p "Log in" (ach--text)))))

(ert-deftest achat-an-other-error-offers-no-log-in ()
  (ach--with-chat (s b buf)
    (setf (ordo-test-backend-login-command b) '("true"))
    (ordo-chat--render
     (ordo-session-add-entry
      s '(:type notice :text "The prompt failed: boom"
          :error (:code -32603 :message "boom")))
     t)
    (should-not (string-match-p "Log in" (ach--text)))))

(ert-deftest achat-login-without-a-command-refuses-before-starting ()
  (ach--with-chat (s _b buf)
    (should-error (call-interactively (key-binding (kbd "C-c C-l")))
                  :type 'user-error)))

(ert-deftest achat-login-runs-the-command-in-a-comint-buffer-and-restarts ()
  (ach--with-chat (s b buf)
    (setf (ordo-test-backend-login-command b)
          (list shell-file-name shell-command-switch "echo signing-in"))
    (let ((resumed nil) (new-buf nil))
      (cl-letf (((symbol-function 'ordo-backend-resume)
                 (lambda (_backend session)
                   (setq resumed session)
                   (setf (ordo-session-status session) 'idle)))
                ((symbol-function 'pop-to-buffer)
                 (lambda (b &rest _) (setq new-buf b))))
        (call-interactively (key-binding (kbd "C-c C-l")))
        (let ((login-buffer (get-buffer "*ordo-login-test*")))
          (should (buffer-live-p login-buffer))
          (should (with-current-buffer login-buffer
                    (derived-mode-p 'comint-mode)))
          (ordo-test-wait-until
           (lambda () (and (not (buffer-live-p buf)) (buffer-live-p new-buf))))
          (should (eq resumed s))
          ;; The login's output stays readable.
          (should (string-match-p "signing-in"
                                  (with-current-buffer login-buffer
                                    (buffer-substring-no-properties
                                     (point-min) (point-max)))))
          (when (buffer-live-p login-buffer) (kill-buffer login-buffer))
          (when (buffer-live-p new-buf) (kill-buffer new-buf)))))))

(ert-deftest ordo-chat/a-remote-diff-path-is-refused-when-opened ()
  "A tool call's diff path is agent text; opening it must not reach a remote handler."
  (let* ((touched nil)
         (visited (buffer-list))
         (default-directory "/tmp/")
         (file-name-handler-alist
          (list (cons "\\`/diffremote:"
                      (lambda (op &rest args)
                        (if (eq op 'file-remote-p)
                            "/diffremote:h:"
                          (push op touched)
                          (let ((file-name-handler-alist nil)) (apply op args))))))))
    (dolist (path '("/diffremote:h:/etc/shadow" "/x/../diffremote:h:/y" "../diffremote:h:/y"))
      (with-temp-buffer
        (setq-local ordo-diff--file path)
        (let ((err (should-error (ordo-diff-open-file) :type 'user-error)))
          (should (string-search path (cadr err))))))
    (should-not touched)
    (should-not (seq-difference (buffer-list) visited))))

(provide 'test-ordo-chat)
