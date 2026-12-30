;;; test-ordo-native-crew.el --- native crew members -*- lexical-binding: t; -*-
;;; Commentary:
;; A crew member started on a native provider, against the fake
;; chat-completions server.  Its model calls the crew tools by scripted
;; tool calls, and the crew's queue is read back.
;;; Code:
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(add-to-list 'load-path (expand-file-name ".." (file-name-directory
                                                (or load-file-name buffer-file-name))))
(require 'ert)
(require 'cl-lib)
(require 'ordo-test-helpers)
(require 'ordo-crew)
(require 'ordo-native)
(require 'fake-openai-server)

(defmacro anc-with (spec &rest body)
  "Run BODY in a scratch crew whose members may run on provider \"fake\".
SPEC is (ROOT SERVER BINDINGS SCENARIO).  ROOT is the crew's project,
named my-app.  BINDINGS are `let*' bindings made once ROOT exists, so
SCENARIO, the fake server's script, can name the items they create.
Role \"dev\" has the brief \"Dev brief text.\" and the protocol is
\"Protocol text.\"."
  (declare (indent 1))
  (let ((root (nth 0 spec)) (server (nth 1 spec))
        (bindings (nth 2 spec)) (scenario (nth 3 spec)))
    `(ordo-test-with-temp-db
       (let* ((ordo-crew-directory (file-name-as-directory (make-temp-file "crew-n" t)))
              (,root (let ((d (expand-file-name "my-app/" (make-temp-file "crew-root" t))))
                       (make-directory d t) d))
              (ordo-session-directory (make-temp-file "crew-sessions" t))
              ;; A native member takes the global MCP list as its own
              ;; (ordo-crew.el); these tests are about the crew's tools, so
              ;; it starts none.
              (ordo-session-mcp-servers nil)
              (ordo-crew--members (make-hash-table :test #'equal))
              (ordo-crew--sleepers nil)
              (ordo-crew--wake-queue nil)
              (ordo-crew--wake-expected nil)
              (ordo-crew--failed-starts nil)
              (ordo-crew-roles '(("dev" :brief "Dev brief text.")))
              (ordo-crew-protocol "Protocol text.")
              ,@bindings
              (,server (fake-openai-start ,scenario))
              (ordo-session-providers (list (list "fake" :url (fake-openai-url ,server)))))
         (unwind-protect (progn ,@body)
           (dolist (s (ordo-crew--member-sessions)) (ordo-session-end s))
           (fake-openai-stop ,server)
           (dolist (b (buffer-list))
             (when (or (provided-mode-derived-p (buffer-local-value 'major-mode b) 'ordo-chat-mode)
                       (and (buffer-file-name b)
                            (string-prefix-p ordo-crew-directory (buffer-file-name b))))
               (kill-buffer b)))
           (delete-directory ordo-session-directory t))))))

(defun anc-item (root owner title)
  "Create item TITLE for OWNER in ROOT's queue, as the human; return its id."
  (ordo-crew-queue-create root "human" :title title :owner owner))

(defun anc-calls (&rest calls)
  "Return a reply asking for CALLS, each (ID NAME ARGS-PLIST)."
  (append (cl-loop for (id name args) in calls
                   for i from 0
                   collect (list :tool-call i id name (json-serialize args)))
          '((:finish "tool_calls"))))

(defun anc-requests-until (server n)
  "Wait until SERVER has answered N chat requests; return their bodies."
  (ordo-test-wait-until (lambda () (>= (length (fake-openai-requests server)) n)))
  (fake-openai-requests server))

(defun anc-user-texts (body)
  "Return the user messages' texts of request BODY."
  (cl-loop for m in (plist-get body :messages)
           when (equal (plist-get m :role) "user") collect (plist-get m :content)))

(defun anc-results (body)
  "Return request BODY's tool results as (ID . CONTENT)."
  (cl-loop for m in (plist-get body :messages)
           when (equal (plist-get m :role) "tool")
           collect (cons (plist-get m :tool_call_id) (plist-get m :content))))

(defun anc-idle (s)
  "Wait until S is idle with at least one turn behind it."
  (ordo-test-wait-until (lambda () (and (eq (ordo-session-status s) 'idle)
                                        (ordo-session-last-entry s 'user)))))

(defun anc-start (root &rest keys)
  "Start crew member dev of ROOT on provider \"fake\" with model m1, and KEYS."
  (apply #'ordo-crew--start-member root "dev" :backend "fake" :model "m1" keys))

(ert-deftest anc-a-native-member-works-its-item-as-itself ()
  (anc-with (root server
              ((id (anc-item root "dev@my-app" "Job"))
               (other (anc-item root "qa@my-app" "Not yours")))
              `(:replies
                (,(anc-calls `("c1" "crew_claim" (:id ,id))
                             ;; The model names an actor: it is ignored.
                             `("c2" "crew_note" (:id ,id :text "started" :actor "human"))
                             `("c3" "crew_note" (:id ,other :text "hijack" :actor "human"))
                             '("c4" "crew_show" (:id "nope")))
                 ,(anc-calls `("c5" "crew_done" (:id ,id :reason "finished")))
                 ((:text "done") (:finish "stop")))))
    (let ((s (anc-start root)))
      (should (ordo-native-backend-p (ordo-session-backend s)))
      (should (equal (ordo-session-model s) "m1"))
      (let* ((bodies (anc-requests-until server 3))
             (first (car bodies))
             (intro (car (anc-user-texts first)))
             (results (anc-results (nth 1 bodies))))
        (anc-idle s)
        ;; The intro is the first prompt, as for an ACP member.
        (should (= 1 (length (anc-user-texts first))))
        (should (string-match-p "You are dev@my-app, the dev" intro))
        (should (string-match-p "Dev brief text\\." intro))
        (should (string-match-p "Protocol text\\." intro))
        (should (equal (mapcar (lambda (d) (plist-get (plist-get d :function) :name))
                               (plist-get first :tools))
                       (append '("read" "write" "edit" "shell" "grep" "find"
                                 "web_fetch" "web_search" "history" "delegate")
                               ordo-native-tools-crew-tools)))
        (should (equal (json-parse-string (cdr (assoc "c1" results)) :object-type 'alist)
                       '((done . t))))
        ;; The other member's item: a note as the human would pass, but
        ;; the call acts as dev@my-app, who does not own it.
        (should (string-match-p "dev@my-app" (cdr (assoc "c3" results))))
        (should (string-match-p "nope" (cdr (assoc "c4" results))))
        (should (equal (mapcar (lambda (e) (cons (plist-get e :toolCallId) (plist-get e :status)))
                               (cl-remove-if-not (lambda (e) (eq (plist-get e :type) 'tool))
                                                 (ordo-session-entries s)))
                       '(("c1" . "completed") ("c2" . "completed") ("c3" . "failed")
                         ("c4" . "failed") ("c5" . "completed")))))
      ;; Crew tools never ask, and the session starts in ask mode.
      (should (equal (ordo-backend-mode (ordo-session-backend s) s) "ask"))
      (should-not (ordo-session-last-entry s 'permission))
      (should (ordo-crew--get s :heard))
      (let ((item (ordo-crew-queue-get root id)))
        (should (equal (plist-get item :state) "DONE"))
        (should (cl-some (lambda (l) (string-match-p "note by dev@my-app: started" l))
                         (plist-get item :log)))
        (should (cl-some (lambda (l) (string-match-p "done by dev@my-app" l))
                         (plist-get item :log))))
      (should-not (cl-some (lambda (l) (string-match-p "hijack" l))
                           (plist-get (ordo-crew-queue-get root other) :log))))))

(ert-deftest anc-a-member-is-heard-before-its-first-tool-call ()
  ;; A member that has nothing to do calls no crew tool; it must not look
  ;; like one whose crew tools never loaded.
  (anc-with (root server nil '(:replies (((:text "nothing to do") (:finish "stop")))))
    (let ((s (anc-start root)))
      (anc-requests-until server 1)
      (anc-idle s)
      (should (ordo-crew--get s :heard))
      (should-not (ordo-crew--member-stuck s)))))

(ert-deftest anc-a-fresh-native-member-sleeps-and-wakes-on-its-provider ()
  (anc-with (root server
              ((id (anc-item root "dev@my-app" "Job")))
              `(:replies
                (,(anc-calls `("c1" "crew_claim" (:id ,id))
                             `("c2" "crew_done" (:id ,id :reason "finished")))
                 ((:text "done") (:finish "stop")))))
    (let ((s (anc-start root :fresh t)))
      (anc-requests-until server 2)
      (ordo-test-wait-until (lambda () (eq (ordo-session-status s) 'done)))
      (should (ordo-crew--asleep "dev@my-app" root))
      (ordo-crew--notify "dev@my-app" root "New item X for you.")
      (let ((new (ordo-crew-member-session "dev@my-app" root)))
        (should new)
        (should-not (eq new s))
        (should (ordo-native-backend-p (ordo-session-backend new)))
        (should (equal (ordo-native-backend-name (ordo-session-backend new)) "fake"))
        (should (equal (ordo-session-model new) "m1"))
        (let ((woken (nth 2 (anc-requests-until server 3))))
          (should (equal (plist-get woken :model) "m1"))
          (should (string-match-p "You are dev@my-app" (car (anc-user-texts woken))))
          (should (member "crew_claim" (mapcar (lambda (d) (plist-get (plist-get d :function) :name))
                                               (plist-get woken :tools)))))
        (ordo-test-wait-until
         (lambda () (cl-some (lambda (b) (member "New item X for you." (anc-user-texts b)))
                             (fake-openai-requests server))))))))

(ert-deftest anc-a-fresh-native-member-is-refreshed-with-what-it-still-owns ()
  (anc-with (root server
              ((a (anc-item root "dev@my-app" "A"))
               (b (anc-item root "dev@my-app" "B")))
              `(:replies
                (,(anc-calls `("c1" "crew_claim" (:id ,a))
                             `("c2" "crew_done" (:id ,a :reason "finished")))
                 ((:text "done") (:finish "stop")))))
    (let ((s (anc-start root :fresh t)))
      (anc-requests-until server 2)
      (ordo-test-wait-until (lambda () (eq (ordo-session-status s) 'done)))
      (let ((new (ordo-crew-member-session "dev@my-app" root)))
        (should (ordo-native-backend-p (ordo-session-backend new)))
        (should (equal (ordo-session-model new) "m1"))
        (let ((intro (car (anc-user-texts (nth 2 (anc-requests-until server 3))))))
          (should (string-match-p "You are dev@my-app" intro))
          (should (string-match-p (format "You already own: %s" (regexp-quote b)) intro)))))))

(ert-deftest anc-used-tokens-past-fresh-at-context-ask-for-a-checkpoint ()
  (anc-with (root server
              ((id (anc-item root "dev@my-app" "Job")))
              `(:replies
                (,(anc-calls `("c1" "crew_claim" (:id ,id)))
                 ((:text "working") (:usage (:prompt_tokens 1500 :completion_tokens 10))
                  (:finish "stop")))))
    (let ((s (anc-start root :fresh-at-context 1000)))
      (anc-requests-until server 2)
      (let ((next (nth 2 (anc-requests-until server 3))))
        (should (string-match-p "over the crew's limit of 1k"
                                (car (last (anc-user-texts next))))))
      ;; Once it has checkpointed and ended that turn, it starts afresh.
      (ordo-test-wait-until (lambda () (not (eq (ordo-crew-member-session "dev@my-app" root) s))))
      (should (ordo-native-backend-p
               (ordo-session-backend (ordo-crew-member-session "dev@my-app" root)))))))

(ert-deftest anc-a-native-lead-session-has-the-leads-four-crew-tools ()
  "R11 on the native backend: the tool list, and a call the list left out."
  (anc-with (root server
              ;; A slot's directory is a git worktree of its own.
              ((slot (let* ((d (expand-file-name "../wt-1/" root))
                            (default-directory d))
                       (make-directory d t)
                       (call-process "git" nil nil nil "init" "-q")
                       d))
               (ordo-crew-profiles
                `(("p" :root ,root
                   :pool (:size 1 :directory ,(expand-file-name "../wt-%d/" root)))))
               (ordo-crew--leads (make-hash-table :test #'equal))
               (ordo-crew--pools nil)
               (ordo-session-default-backend "fake")
               (ordo-session-project-backends nil))
              `(:replies
                (,(anc-calls '("c1" "crew_create" (:title "Add it" :brief "Done when x."
                                                   :owner "pool" :kind "build" :ref "PRL-9"))
                             '("c2" "crew_claim" (:id "any"))
                             '("c3" "crew_create" (:title "Ask" :brief "b" :owner "human")))
                 ((:text "filed") (:finish "stop")))))
    (ignore slot)
    ;; A lead session names no model, so the provider's own list gives one.
    (let* ((ordo-session-providers
            (list (list "fake" :url (fake-openai-url server) :models '("m1"))))
           (s (ordo-crew-lead "p")))
      (unwind-protect
          (let* ((bodies (anc-requests-until server 2))
                 (first (car bodies))
                 (results (anc-results (nth 1 bodies))))
            (anc-idle s)
            (should (ordo-native-backend-p (ordo-session-backend s)))
            (should-not (ordo-session-mcp-servers s))
            (should-not (ordo-crew--member-sessions root))
            (should (string-match-p "ONE ITEM PER UNIT" (car (anc-user-texts first))))
            (should (equal (mapcar (lambda (d) (plist-get (plist-get d :function) :name))
                                   (plist-get first :tools))
                           '("read" "write" "edit" "shell" "grep" "find"
                             "web_fetch" "web_search" "history" "delegate"
                             "crew_list" "crew_show" "crew_create" "crew_note")))
            (should (string-match-p "crew_claim is refused: a lead session has only"
                                    (cdr (assoc "c2" results))))
            (should (string-match-p "A lead session creates items for `pool` only"
                                    (cdr (assoc "c3" results))))
            (let* ((items (ordo-crew-queue-list root))
                   (item (car items)))
              (should (= (length items) 1))
              (should (equal (plist-get item :id)
                             (alist-get 'id (json-parse-string (cdr (assoc "c1" results))
                                                               :object-type 'alist))))
              (should (ordo-crew-waiting-pool-item-p item))
              (should (equal (plist-get item :from) "lead"))
              (should (equal (plist-get item :ref) "PRL-9"))))
        (ordo-session-end s)))))

(provide 'test-ordo-native-crew)
;;; test-ordo-native-crew.el ends here
