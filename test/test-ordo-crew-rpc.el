;;; ordo-crew-rpc-test.el --- RPC tests -*- lexical-binding: t; -*-
;;; Commentary:
;; Drives `ordo-crew-mcp-dispatch' exactly as `ordo crew-mcp' does: one
;; JSON-RPC line, with the member and project beside it, never in it.
;;; Code:
(require 'ert)
(require 'json)
(require 'ordo-crew-rpc)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-crew-test-git)

(defmacro crew-rpc-test--with (root &rest body)
  "Fresh queue dir and project ROOT; notifications captured in `crew-rpc-test--notified'."
  (declare (indent 1))
  `(let* ((ordo-crew-directory (file-name-as-directory (make-temp-file "crew-r" t)))
          (,root (let ((d (expand-file-name "my-app/" (make-temp-file "crew-root" t))))
                   (make-directory d t) d))
          (crew-rpc-test--notified nil)
          (ordo-crew-rpc-notify-function
           (lambda (m r tx &optional urgent) (push (list m r tx urgent) crew-rpc-test--notified)))
          (ordo-crew-rpc-members-function
           (lambda (_r) '("human" "owner@my-app" "check@my-app"))))
     (ignore crew-rpc-test--notified)
     (unwind-protect (progn ,@body)
       (dolist (b (buffer-list))
         (when (and (buffer-file-name b)
                    (string-prefix-p ordo-crew-directory (buffer-file-name b)))
           (kill-buffer b))))))

(defvar crew-rpc-test--notified nil)

(defun crew-rpc-test--call (actor root verb &optional args)
  "Call tool crew_VERB as ACTOR in ROOT with ARGS; return the decoded reply.
The reply is ((ok . t) (result . RESULT)), or ((ok . :false) (error . TEXT))
when the tool result is an error."
  (let* ((line (json-encode `((jsonrpc . "2.0") (id . 1) (method . "tools/call")
                              (params . ((name . ,(concat "crew_" verb))
                                         (arguments . ,(or args (make-hash-table))))))))
         (result (alist-get 'result
                            (json-parse-string
                             (decode-coding-string
                              (ordo-crew-mcp-dispatch (encode-coding-string line 'utf-8) actor root)
                              'utf-8)
                             :object-type 'alist :null-object nil :false-object :false)))
         (text (alist-get 'text (aref (alist-get 'content result) 0))))
    (if (eq (alist-get 'isError result) t)
        `((ok . :false) (error . ,text))
      `((ok . t) (result . ,(json-parse-string text :object-type 'alist
                                               :null-object nil :false-object :false))))))

(ert-deftest crew-rpc-create-show-list ()
  (crew-rpc-test--with root
    (let* ((reply (crew-rpc-test--call "owner@my-app" root "create"
                                       '((title . "Check it") (brief . "b") (owner . "check@my-app"))))
           (id (alist-get 'id (alist-get 'result reply))))
      (should (eq (alist-get 'ok reply) t))
      (should (stringp id))
      (should (equal (car (car crew-rpc-test--notified)) "check@my-app"))
      (should (string-match-p (regexp-quote id) (nth 2 (car crew-rpc-test--notified))))
      (let ((shown (alist-get 'result (crew-rpc-test--call "check@my-app" root "show" `((id . ,id))))))
        (should (equal (alist-get 'owner shown) "check@my-app"))
        (should (equal (alist-get 'from shown) "owner@my-app")))
      (should (= (length (alist-get 'result (crew-rpc-test--call "check@my-app" root "mine"))) 1))
      (should (= (length (alist-get 'result (crew-rpc-test--call "owner@my-app" root "mine"))) 0))
      (should (= (length (alist-get 'result (crew-rpc-test--call "owner@my-app" root "list"))) 1)))))

(ert-deftest crew-rpc-mine-and-list-are-open-summaries ()
  "A closed item is not listed, and a listed one carries no brief or log."
  (crew-rpc-test--with root
    (let ((open (alist-get 'id (alist-get 'result (crew-rpc-test--call "human" root "create"
                                                                     '((title . "Open") (brief . "b") (owner . "owner@my-app")))))))
      (let ((closed (alist-get 'id (alist-get 'result (crew-rpc-test--call "human" root "create"
                                                                        '((title . "Closed") (brief . "b") (owner . "owner@my-app")))))))
        (ordo-crew-queue-done root "owner@my-app" closed "done" t))
      (dolist (verb '("mine" "list"))
        (let ((items (alist-get 'result (crew-rpc-test--call "owner@my-app" root verb))))
          (should (equal (mapcar (lambda (i) (alist-get 'id i)) items) (list open)))
          (should-not (assq 'log (aref items 0)))
          (should-not (assq 'brief (aref items 0))))))))

(ert-deftest crew-rpc-actor-is-the-request-actor-not-an-arg ()
  (crew-rpc-test--with root
    (let* ((id (alist-get 'id (alist-get 'result (crew-rpc-test--call "human" root "create"
                                                                    '((title . "T") (owner . "owner@my-app")))))))
      ;; An `actor' smuggled into args is ignored: check@ still does not own it.
      (let ((reply (crew-rpc-test--call "check@my-app" root "claim" `((id . ,id) (actor . "owner@my-app")))))
        (should (eq (alist-get 'ok reply) :false))
        (should (string-match-p "does not own" (alist-get 'error reply)))))))

(ert-deftest crew-rpc-membership ()
  (crew-rpc-test--with root
    (let ((reply (crew-rpc-test--call "owner@my-app" root "create"
                                      '((title . "T") (owner . "stranger@my-app")))))
      (should (eq (alist-get 'ok reply) :false))
      (should (string-match-p "not a member" (alist-get 'error reply))))))

(ert-deftest crew-rpc-full-cycle ()
  (crew-rpc-test--with root
    (let* ((id (alist-get 'id (alist-get 'result (crew-rpc-test--call "human" root "create"
                                                                    '((title . "T") (owner . "owner@my-app")))))))
      (crew-rpc-test--call "owner@my-app" root "claim" `((id . ,id)))
      (crew-rpc-test--call "owner@my-app" root "note" `((id . ,id) (text . "started")))
      (let* ((reply (crew-rpc-test--call "owner@my-app" root "handoff"
                                         `((id . ,id) (to . "check@my-app") (summary . "ITEM t | HANDED | branch crew/x | sha 1 | tests 1p/0f | next: check"))))
             (new (alist-get 'id (alist-get 'result reply))))
        (should (eq (alist-get 'ok reply) t))
        (should (equal (car (car crew-rpc-test--notified)) "check@my-app"))
        (crew-rpc-test--call "check@my-app" root "claim" `((id . ,new)))
        (should (eq (alist-get 'ok (crew-rpc-test--call "check@my-app" root "park"
                                                        `((id . ,new) (question . "OK? (1) yes; (2) no")))) t))
        (should (eq (alist-get 'ok (crew-rpc-test--call "check@my-app" root "done"
                                                        `((id . ,new) (reason . "x"))))
                    :false))))))

(ert-deftest crew-rpc-unknown-verb ()
  (crew-rpc-test--with root
    (let ((reply (crew-rpc-test--call "owner@my-app" root "rm-rf")))
      (should (eq (alist-get 'ok reply) :false))
      (should (string-match-p "Unknown tool" (alist-get 'error reply))))))

(ert-deftest crew-rpc-unicode-round-trip ()
  (crew-rpc-test--with root
    (let* ((title "Fix “quotes” and \"these\" and \\ and 日本 and 🚀")
           (id (alist-get 'id (alist-get 'result (crew-rpc-test--call "human" root "create"
                                                                    `((title . ,title) (owner . "owner@my-app")))))))
      (should (equal (alist-get 'title (alist-get 'result (crew-rpc-test--call "owner@my-app" root "show" `((id . ,id)))))
                     title)))))

;;; Durable ideas (2026-10-07): request ids, cancel cascade, checkpoints

(defun crew-rpc-test--create (actor root owner &rest more)
  "Create an item as ACTOR for OWNER in ROOT, with MORE args; return its id."
  (alist-get 'id (alist-get 'result
                            (crew-rpc-test--call actor root "create"
                                                 (append `((title . "T") (brief . "b") (owner . ,owner))
                                                         more)))))

(ert-deftest crew-rpc-a-repeated-request-id-returns-the-first-item ()
  (crew-rpc-test--with root
    (let* ((first (crew-rpc-test--call "owner@my-app" root "create"
                                       '((title . "T") (brief . "b") (owner . "check@my-app")
                                         (request_id . "r-1"))))
           (again (crew-rpc-test--call "owner@my-app" root "create"
                                       '((title . "T") (brief . "b") (owner . "check@my-app")
                                         (request_id . "r-1")))))
      (should (equal (alist-get 'id (alist-get 'result again))
                     (alist-get 'id (alist-get 'result first))))
      (should (eq (alist-get 'duplicate (alist-get 'result again)) t))
      (should (= (length (ordo-crew-queue-list root)) 1))
      (should (= (length crew-rpc-test--notified) 1)))))

(ert-deftest crew-rpc-the-same-request-id-from-another-actor-is-a-new-item ()
  (crew-rpc-test--with root
    (crew-rpc-test--create "owner@my-app" root "check@my-app" '(request_id . "r-1"))
    (crew-rpc-test--create "check@my-app" root "owner@my-app" '(request_id . "r-1"))
    (should (= (length (ordo-crew-queue-list root)) 2))))

(ert-deftest crew-rpc-a-repeated-handoff-is-not-handed-twice ()
  (crew-rpc-test--with root
    (let ((id (crew-rpc-test--create "human" root "owner@my-app")))
      (crew-rpc-test--call "owner@my-app" root "claim" `((id . ,id)))
      (let* ((args `((id . ,id) (to . "check@my-app") (summary . "ITEM t | HANDED | branch crew/x | sha 1 | tests 1p/0f | next: check") (request_id . "h-1")))
             (one (crew-rpc-test--call "owner@my-app" root "handoff" args))
             (two (crew-rpc-test--call "owner@my-app" root "handoff" args)))
        (should (eq (alist-get 'ok two) t))
        (should (equal (alist-get 'id (alist-get 'result two))
                       (alist-get 'id (alist-get 'result one))))
        (should (= (length (ordo-crew-queue-list root)) 2))))))

(ert-deftest crew-rpc-the-creator-may-cancel-and-the-owner-is-told ()
  (crew-rpc-test--with root
    (let ((id (crew-rpc-test--create "owner@my-app" root "check@my-app")))
      (setq crew-rpc-test--notified nil)
      (let ((reply (crew-rpc-test--call "owner@my-app" root "done"
                                        `((id . ,id) (reason . "withdrawn") (canceled . t)))))
        (should (eq (alist-get 'ok reply) t)))
      (should (equal (plist-get (ordo-crew-queue-get root id) :state) "CANCELED"))
      (should (equal (car (car crew-rpc-test--notified)) "check@my-app"))
      (should (string-match-p "canceled by owner@my-app" (nth 2 (car crew-rpc-test--notified)))))))

(ert-deftest crew-rpc-a-stranger-may-not-cancel ()
  (crew-rpc-test--with root
    (let ((id (crew-rpc-test--create "owner@my-app" root "owner@my-app")))
      (let ((reply (crew-rpc-test--call "check@my-app" root "done"
                                        `((id . ,id) (reason . "x") (canceled . t)))))
        (should-not (eq (alist-get 'ok reply) t))
        (should (string-match-p "does not own" (alist-get 'error reply)))))))

(ert-deftest crew-rpc-the-creator-may-not-close-as-done ()
  (crew-rpc-test--with root
    (let ((id (crew-rpc-test--create "owner@my-app" root "check@my-app")))
      (should-not (eq (alist-get 'ok (crew-rpc-test--call "owner@my-app" root "done"
                                                          `((id . ,id) (reason . "x"))))
                      t)))))

(ert-deftest crew-rpc-cancel-cascades-to-open-children-deepest-first ()
  (crew-rpc-test--with root
    (let* ((top (crew-rpc-test--create "human" root "owner@my-app"))
           (child (crew-rpc-test--create "owner@my-app" root "check@my-app" `(parent . ,top)))
           (grandchild (crew-rpc-test--create "check@my-app" root "owner@my-app" `(parent . ,child)))
           (closed (crew-rpc-test--create "owner@my-app" root "owner@my-app" `(parent . ,top))))
      (crew-rpc-test--call "owner@my-app" root "done" `((id . ,closed) (reason . "built")))
      (let* ((reply (crew-rpc-test--call "human" root "done"
                                         `((id . ,top) (reason . "dropped") (canceled . t))))
             (children (append (alist-get 'canceled_children (alist-get 'result reply)) nil)))
        (should (equal children (list grandchild child))))
      (dolist (id (list top child grandchild))
        (should (equal (plist-get (ordo-crew-queue-get root id) :state) "CANCELED")))
      (should (equal (plist-get (ordo-crew-queue-get root closed) :state) "DONE"))
      (should (seq-find (lambda (line) (string-match-p (format "canceled with parent %s" top) line))
                        (plist-get (ordo-crew-queue-get root child) :log))))))

(ert-deftest crew-rpc-checkpoint-replaces-and-is-shown ()
  (crew-rpc-test--with root
    (let ((id (crew-rpc-test--create "human" root "owner@my-app")))
      (crew-rpc-test--call "owner@my-app" root "checkpoint" `((id . ,id) (text . "phase 1")))
      (crew-rpc-test--call "owner@my-app" root "checkpoint" `((id . ,id) (text . "phase 2 next: tests")))
      (let ((shown (alist-get 'result (crew-rpc-test--call "owner@my-app" root "show" `((id . ,id))))))
        (should (equal (alist-get 'checkpoint shown) "phase 2 next: tests")))
      (should-not (eq (alist-get 'ok (crew-rpc-test--call "check@my-app" root "checkpoint"
                                                          `((id . ,id) (text . "x"))))
                      t)))))

(ert-deftest crew-rpc-closing-tells-the-session-side ()
  (crew-rpc-test--with root
    (let* ((closed nil)
           (ordo-crew-rpc-closed-function (lambda (a r i) (push (list a r i) closed)))
           (id (crew-rpc-test--create "human" root "owner@my-app")))
      (crew-rpc-test--call "owner@my-app" root "done" `((id . ,id) (reason . "built")))
      (should (equal closed (list (list "owner@my-app" root id)))))))

(ert-deftest crew-rpc-cancel-notices-are-urgent-new-work-is-not-unless-asked ()
  (crew-rpc-test--with root
    (let ((id (crew-rpc-test--create "owner@my-app" root "check@my-app")))
      (should-not (nth 3 (car crew-rpc-test--notified)))
      (crew-rpc-test--create "owner@my-app" root "check@my-app" '(urgent . t))
      (should (eq (nth 3 (car crew-rpc-test--notified)) t))
      (crew-rpc-test--call "owner@my-app" root "done" `((id . ,id) (reason . "x") (canceled . t)))
      (should (eq (nth 3 (car crew-rpc-test--notified)) t)))))

(ert-deftest crew-rpc-usage-adds-up-on-the-item ()
  (crew-rpc-test--with root
    (let ((id (crew-rpc-test--create "human" root "owner@my-app")))
      (ordo-crew-queue-record-usage root id 1.234 45863)
      (ordo-crew-queue-record-usage root id 0.5)
      (let ((item (ordo-crew-queue-get root id)))
        (should (= (plist-get item :cost) 1.73))
        (should (seq-find (lambda (l) (string-match-p "usage: 1.23, context 46k" l))
                          (plist-get item :log)))))))

(ert-deftest crew-rpc-a-nudge-carries-the-brief ()
  "The member reads its work in the nudge, not in a second call."
  (crew-rpc-test--with root
    (let* ((id (alist-get 'id (alist-get 'result
                (crew-rpc-test--call "human" root "create"
                                     '((title . "Fix it") (brief . "Line one.\nLine two.")
                                       (owner . "owner@my-app"))))))
           (text (nth 2 (car crew-rpc-test--notified))))
      (should (string-prefix-p (format "New crew item %s for you: Fix it." id) text))
      (should (string-match-p "Line one\\.\nLine two\\." text))
      (should-not (string-match-p "crew_show" text)))))

(ert-deftest crew-rpc-a-handoff-nudge-carries-the-summary ()
  (crew-rpc-test--with root
    (let ((id (alist-get 'id (alist-get 'result
               (crew-rpc-test--call "human" root "create"
                                    '((title . "T") (brief . "b") (owner . "owner@my-app")))))))
      (crew-rpc-test--call "owner@my-app" root "claim" `((id . ,id)))
      (crew-rpc-test--call "owner@my-app" root "handoff"
                           `((id . ,id) (to . "check@my-app") (summary . "ITEM t | HANDED | branch crew/x | sha 1 | tests 1p/0f | next: check")))
      (let ((text (nth 2 (car crew-rpc-test--notified))))
        (should (equal (car (car crew-rpc-test--notified)) "check@my-app"))
        (should (string-match-p (regexp-quote "branch crew/x") text))))))

(ert-deftest crew-rpc-a-long-brief-is-cut-and-points-at-crew-show ()
  (crew-rpc-test--with root
    (let* ((ordo-crew-nudge-max-chars 20)
           (id (alist-get 'id (alist-get 'result
                (crew-rpc-test--call "human" root "create"
                                     `((title . "T") (brief . ,(make-string 100 ?x))
                                       (owner . "owner@my-app"))))))
           (text (nth 2 (car crew-rpc-test--notified))))
      (should (string-match-p (regexp-quote (make-string 20 ?x)) text))
      (should-not (string-match-p (regexp-quote (make-string 21 ?x)) text))
      (should (string-match-p (format "Call crew_show with id %s" (regexp-quote id)) text)))))

(ert-deftest crew-rpc-a-nudge-carries-the-checkpoint ()
  (crew-rpc-test--with root
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app"
                                             :brief "b")))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-checkpoint root "owner@my-app" id "phase 2 | next: tests")
      (should (string-match-p "Checkpoint: phase 2 | next: tests"
                              (ordo-crew--nudge-text root id))))))

(provide 'ordo-crew-rpc-test)
;;; One open item per ref

(ert-deftest crew-rpc-create-refuses-a-second-open-item-for-a-ref ()
  "Package 29 was claimed twice on 2026-09-28."
  (crew-rpc-test--with root
    (let* ((first (alist-get 'id (alist-get 'result (crew-rpc-test--call "human" root "create"
                                                                       '((title . "29") (owner . "owner@my-app") (ref . "29"))))))
           (again (crew-rpc-test--call "human" root "create"
                                       '((title . "29 again") (owner . "check@my-app") (ref . "29")))))
      (should (eq (alist-get 'ok again) :false))
      (should (string-match-p (regexp-quote first) (alist-get 'error again)))
      (should (string-match-p "owner@my-app" (alist-get 'error again)))
      (should (= (length (ordo-crew-queue-list root)) 1)))))

(ert-deftest crew-rpc-create-ref-allowed-by-override-parent-or-closed-item ()
  (crew-rpc-test--with root
    (progn
      (crew-rpc-test--call "human" root "create" '((title . "29") (owner . "owner@my-app") (ref . "29")))
      (should (eq (alist-get 'ok (crew-rpc-test--call "human" root "create"
                                                     '((title . "x") (owner . "owner@my-app") (ref . "29")
                                                       (allow_duplicate_ref . t))))
                  t))
      (should (eq (alist-get 'ok (crew-rpc-test--call "human" root "create"
                                                     '((title . "y") (owner . "owner@my-app") (ref . "30"))))
                  t)))
    ;; A closed item does not count.
    (let ((done (alist-get 'id (alist-get 'result (crew-rpc-test--call "human" root "create"
                                                                     '((title . "31") (owner . "owner@my-app") (ref . "31")))))))
      (ordo-crew-queue-done root "human" done "dropped" t)
      (should (eq (alist-get 'ok (crew-rpc-test--call "human" root "create"
                                                     '((title . "31") (owner . "owner@my-app") (ref . "31"))))
                  t)))))

(ert-deftest crew-rpc-child-of-the-ref-holder-is-allowed ()
  (crew-rpc-test--with root
    (let ((first (alist-get 'id (alist-get 'result (crew-rpc-test--call "human" root "create"
                                                                      '((title . "29") (owner . "owner@my-app") (ref . "29")))))))
      (should (eq (alist-get 'ok (crew-rpc-test--call "human" root "create"
                                                     `((title . "part") (owner . "check@my-app") (ref . "29")
                                                       (parent . ,first))))
                  t)))))

(ert-deftest crew-rpc-handoff-still-inherits-its-ref ()
  (crew-rpc-test--with root
    (let ((id (alist-get 'id (alist-get 'result (crew-rpc-test--call "human" root "create"
                                                                   '((title . "29") (owner . "owner@my-app") (ref . "29")))))))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (let ((reply (crew-rpc-test--call "owner@my-app" root "handoff"
                                        `((id . ,id) (to . "check@my-app") (summary . "ITEM t | HANDED | branch crew/x | sha 1 | tests 1p/0f | next: check")))))
        (should (eq (alist-get 'ok reply) t))
        (should (equal (plist-get (ordo-crew-queue-get root (alist-get 'id (alist-get 'result reply))) :ref)
                       "29"))))))

;;; The hand-off line

(defun crew-rpc-test--active (root)
  "An item owner@my-app has claimed in ROOT; its id."
  (let ((id (alist-get 'id (alist-get 'result (crew-rpc-test--call "human" root "create"
                                                                 '((title . "T") (owner . "owner@my-app")))))))
    (crew-rpc-test--call "owner@my-app" root "claim" `((id . ,id)))
    id))

(ert-deftest crew-rpc-a-prose-handoff-to-a-member-is-refused-with-the-shape ()
  (crew-rpc-test--with root
    (let* ((id (crew-rpc-test--active root))
           (reply (crew-rpc-test--call "owner@my-app" root "handoff"
                                       `((id . ,id) (to . "check@my-app")
                                         (summary . "I built the thing and it all works now.")))))
      (should (eq (alist-get 'ok reply) :false))
      (should (string-match-p "ITEM <id> | <DONE|HANDED|PARKED>" (alist-get 'error reply)))
      (should (string-match-p "I built the thing" (alist-get 'error reply)))
      ;; Nothing happened: still the owner's, still ACTIVE, nobody told.
      (should (equal (plist-get (ordo-crew-queue-get root id) :state) "ACTIVE"))
      (should-not (assoc "check@my-app" crew-rpc-test--notified)))))

(ert-deftest crew-rpc-a-two-line-summary-is-refused ()
  (crew-rpc-test--with root
    (let ((id (crew-rpc-test--active root)))
      (should (eq (alist-get 'ok (crew-rpc-test--call "owner@my-app" root "handoff"
                                                     `((id . ,id) (to . "check@my-app")
                                                       (summary . "ITEM t | HANDED | branch b\nand more prose"))))
                  :false)))))

(ert-deftest crew-rpc-a-handoff-to-the-human-is-not-checked ()
  (crew-rpc-test--with root
    (let ((id (crew-rpc-test--active root)))
      (should (eq (alist-get 'ok (crew-rpc-test--call "owner@my-app" root "handoff"
                                                     `((id . ,id) (to . "human")
                                                       (summary . "Please look at this when you can."))))
                  t)))))

(ert-deftest crew-rpc-the-handoff-check-can-be-turned-off ()
  (crew-rpc-test--with root
    (let ((id (crew-rpc-test--active root))
          (ordo-crew-handoff-format nil))
      (should (eq (alist-get 'ok (crew-rpc-test--call "owner@my-app" root "handoff"
                                                     `((id . ,id) (to . "check@my-app") (summary . "built"))))
                  t)))))

(ert-deftest crew-rpc-a-handoff-with-why-and-steered-fields-passes ()
  (crew-rpc-test--with root
    (let ((id (crew-rpc-test--active root)))
      (should (eq (alist-get 'ok (crew-rpc-test--call
                                  "owner@my-app" root "handoff"
                                  `((id . ,id) (to . "check@my-app")
                                    (summary . "ITEM t | HANDED | branch b | sha 1 | tests 3p/0f | next: check | steered: drop X | why: asked"))))
                  t)))))

;;; Heard from, and expected to act

(ert-deftest crew-rpc-every-request-is-heard-with-the-item-it-names ()
  (crew-rpc-test--with root
    (let* ((heard nil)
           (ordo-crew-rpc-heard-function (lambda (a r id) (push (list a r id) heard)))
           (id (alist-get 'id (alist-get 'result (crew-rpc-test--call "human" root "create"
                                                                    '((title . "T") (brief . "b") (owner . "owner@my-app")))))))
      (crew-rpc-test--call "owner@my-app" root "mine")
      (crew-rpc-test--call "owner@my-app" root "show" `((id . ,id)))
      ;; Even a refused request shows the tools work.
      (crew-rpc-test--call "owner@my-app" root "claim" '((id . "c-none")))
      (should (equal (reverse heard)
                     `(("human" ,root nil) ("owner@my-app" ,root nil) ("owner@my-app" ,root ,id)
                       ("owner@my-app" ,root "c-none")))))))

(ert-deftest crew-rpc-new-work-is-expected-before-it-is-sent ()
  "Expected first, so the nudge's own submission starts its count."
  (crew-rpc-test--with root
    (let* ((events nil)
           (ordo-crew-rpc-expect-function (lambda (m _r id) (push (list 'expect m id) events)))
           (ordo-crew-rpc-notify-function (lambda (m _r _tx &optional _u) (push (list 'notify m) events)))
           (id (alist-get 'id (alist-get 'result (crew-rpc-test--call "human" root "create"
                                                                    '((title . "T") (brief . "b") (owner . "owner@my-app"))))))
           (new (progn
                  (crew-rpc-test--call "owner@my-app" root "claim" `((id . ,id)))
                  (alist-get 'id (alist-get 'result
                                            (crew-rpc-test--call "owner@my-app" root "handoff"
                                                                 `((id . ,id) (to . "check@my-app")
                                                                   (summary . "ITEM t | HANDED | branch b | sha 1 | tests 1p/0f | next: check"))))))))
      (should (equal (reverse events)
                     `((expect "owner@my-app" ,id) (notify "owner@my-app")
                       (expect "check@my-app" ,new) (notify "check@my-app")))))))

(ert-deftest crew-rpc-a-cancel-notice-is-not-expected-to-be-acted-on ()
  (crew-rpc-test--with root
    (let* ((expected nil)
           (ordo-crew-rpc-expect-function (lambda (m _r id) (push (list m id) expected)))
           (id (alist-get 'id (alist-get 'result (crew-rpc-test--call "human" root "create"
                                                                    '((title . "T") (brief . "b") (owner . "owner@my-app")))))))
      (setq expected nil)
      (crew-rpc-test--call "human" root "done" `((id . ,id) (reason . "no") (canceled . t)))
      (should (null expected)))))

;;; A loop goes to the human

(defun crew-rpc-test--bounce (root id from to &optional branch)
  "FROM claims ID in ROOT and hands it to TO; return the reply."
  (crew-rpc-test--call from root "claim" `((id . ,id)))
  (crew-rpc-test--call from root "handoff"
                       `((id . ,id) (to . ,to) ,@(and branch `((branch . ,branch)))
                         (summary . "ITEM x | HANDED | branch b | sha 1 | tests 1p/1f | next: fix"))))

(defun crew-rpc-test--loop (root returns &optional branch)
  "Bounce a new item between owner and check until owner has had RETURNS.
Returns (ITEM-ID-HELD-BY-CHECK . LAST-REPLY)."
  (let* ((id (alist-get 'id (alist-get 'result
                                       (crew-rpc-test--call "human" root "create"
                                                            `((title . "T") (brief . "b") (owner . "owner@my-app")
                                                              ,@(and branch `((branch . ,branch))))))))
         reply)
    (dotimes (_ returns)
      (setq id (alist-get 'id (alist-get 'result (crew-rpc-test--bounce root id "owner@my-app" "check@my-app"))))
      (setq reply (crew-rpc-test--bounce root id "check@my-app" "owner@my-app"))
      (when (eq (alist-get 'ok reply) t) (setq id (alist-get 'id (alist-get 'result reply)))))
    (cons id reply)))

(ert-deftest crew-rpc-a-branch-may-come-back-to-its-owner-up-to-the-limit ()
  (crew-rpc-test--with root
    (let ((ordo-crew-max-returns 4))
      (should (eq (alist-get 'ok (cdr (crew-rpc-test--loop root 4 "crew/1-x"))) t)))))

(ert-deftest crew-rpc-a-loop-past-the-limit-is-refused-and-told-to-park ()
  "Pearl's crew/215 went back to its owner 11 times."
  (crew-rpc-test--with root
    (let* ((ordo-crew-max-returns 4)
           (loop (crew-rpc-test--loop root 5 "crew/1-x"))
           (reply (cdr loop)))
      (should (eq (alist-get 'ok reply) :false))
      (should (string-match-p "already had branch crew/1-x 5 times" (alist-get 'error reply)))
      (should (string-match-p (format "Park item %s" (regexp-quote (car loop))) (alist-get 'error reply)))
      ;; Nothing was handed: check still holds it, ACTIVE.
      (should (equal (plist-get (ordo-crew-queue-get root (car loop)) :state) "ACTIVE"))
      (should (equal (plist-get (ordo-crew-queue-get root (car loop)) :owner) "check@my-app")))))

(ert-deftest crew-rpc-a-human-decision-starts-the-count-again ()
  (crew-rpc-test--with root
    (let* ((ordo-crew-max-returns 4)
           (id (car (crew-rpc-test--loop root 5 "crew/1-x"))))
      (should (eq (alist-get 'ok (crew-rpc-test--call "check@my-app" root "park"
                                                      `((id . ,id) (question . "Loop. (1) go on; (2) stop"))))
                  t))
      (ordo-crew-queue-decide root id "(1) go on")
      (should (eq (alist-get 'ok (crew-rpc-test--call
                                  "check@my-app" root "handoff"
                                  `((id . ,id) (to . "owner@my-app")
                                    (summary . "ITEM x | HANDED | branch b | sha 1 | tests 1p/1f | next: fix"))))
                  t)))))

(ert-deftest crew-rpc-returns-are-not-checked-to-the-human-without-a-branch-or-when-off ()
  (crew-rpc-test--with root
    (let ((ordo-crew-max-returns 1))
      (should (eq (alist-get 'ok (cdr (crew-rpc-test--loop root 3))) t))
      (let ((ordo-crew-max-returns nil))
        (should (eq (alist-get 'ok (cdr (crew-rpc-test--loop root 3 "crew/2-y"))) t)))
      (let ((id (car (crew-rpc-test--loop root 2 "crew/3-z"))))
        (should (eq (alist-get 'ok (crew-rpc-test--call
                                    "check@my-app" root "handoff"
                                    `((id . ,id) (to . "human") (summary . "Going round in circles."))))
                    t))))))

(ert-deftest crew-rpc-the-handoffs-own-branch-is-the-one-counted ()
  (crew-rpc-test--with root
    (let* ((ordo-crew-max-returns 1)
           (id (car (crew-rpc-test--loop root 2))))
      ;; No branch on the item, but the hand-off names one owner has held twice.
      (crew-rpc-test--call "owner@my-app" root "create"
                           '((title . "Old") (brief . "b") (owner . "owner@my-app") (branch . "crew/9")))
      (crew-rpc-test--call "check@my-app" root "create"
                           '((title . "Old2") (brief . "b") (owner . "owner@my-app") (branch . "crew/9")))
      (let ((reply (crew-rpc-test--call
                    "check@my-app" root "handoff"
                    `((id . ,id) (to . "owner@my-app") (branch . "crew/9")
                      (summary . "ITEM x | HANDED | branch b | sha 1 | tests 1p/1f | next: fix")))))
        (should (eq (alist-get 'ok reply) :false))))))

;;; Review of 2026-12-07

(ert-deftest crew-rpc-a-decision-on-a-never-claimed-item-says-claim-it ()
  (crew-rpc-test--with root
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (ordo-crew-queue-park root "owner@my-app" id "Which? (1) a; (2) b")
      (ordo-crew-queue-decide root id "1")
      (should (string-match-p "PENDING again: claim it" (ordo-crew--decision-text root id "1")))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-park root "owner@my-app" id "Which? (1) a; (2) b")
      (ordo-crew-queue-decide root id "2")
      (should-not (string-match-p "PENDING" (ordo-crew--decision-text root id "2"))))))

(ert-deftest crew-rpc-create-refuses-a-parent-that-is-not-there ()
  (crew-rpc-test--with root
    (let ((reply (crew-rpc-test--call "owner@my-app" root "create"
                                      '((title . "T") (brief . "b") (owner . "check@my-app")
                                        (parent . "c-typo")))))
      (should (eq (alist-get 'ok reply) :false))
      (should (string-match-p "c-typo" (alist-get 'error reply))))))

;;;; The pool (R4, R4a)

(defmacro crew-rpc-test--with-pool (root &rest body)
  "Run BODY as `crew-rpc-test--with' does, in a crew with a pool of two slots."
  (declare (indent 1))
  `(crew-rpc-test--with ,root
     (let ((ordo-crew-rpc-members-function
            (lambda (_r) '("human" "owner@my-app" "w-1@my-app" "w-2@my-app")))
           (ordo-crew-rpc-kinds-function (lambda (_r) '("build" "review" "fix" "rules"))))
       ,@body)))

(defun crew-rpc-test--pool-item (root kind &optional slot)
  "File a pool item of KIND in ROOT as the lead; return its id.
With SLOT, assign it to SLOT and claim it, as assignment and a worker do."
  (let ((id (alist-get 'id (alist-get 'result
                                      (crew-rpc-test--call
                                       "lead" root "create"
                                       `((title . "Add the report") (brief . "b")
                                         (owner . "pool") (kind . ,kind)
                                         (ref . "PRL-7")))))))
    (when slot
      (ordo-crew-queue-assign root id slot)
      (ordo-crew-queue-claim root slot id))
    id))

(ert-deftest crew-rpc-create-for-the-pool-makes-a-waiting-item ()
  (crew-rpc-test--with-pool root
    (let* ((id (crew-rpc-test--pool-item root "build"))
           (item (ordo-crew-queue-get root id)))
      (should (ordo-crew-waiting-pool-item-p item))
      (should (equal (plist-get item :kind) "build"))
      (should (equal (plist-get item :from) "lead"))
      ;; No session is named pool, so nobody is told.
      (should-not crew-rpc-test--notified)
      (should (equal (alist-get 'kind (alist-get 'result (crew-rpc-test--call
                                                          "w-1@my-app" root "show"
                                                          `((id . ,id)))))
                     "build")))))

(ert-deftest crew-rpc-create-for-the-pool-needs-a-declared-kind ()
  (crew-rpc-test--with-pool root
    (dolist (args '(((title . "T") (brief . "b") (owner . "pool"))
                    ((title . "T") (brief . "b") (owner . "pool") (kind . ""))
                    ((title . "T") (brief . "b") (owner . "pool") (kind . "deploy"))))
      (let ((reply (crew-rpc-test--call "lead" root "create" args)))
        (should (eq (alist-get 'ok reply) :false))
        (should (string-match-p "kinds: build, review, fix, rules" (alist-get 'error reply)))))
    (should-not (ordo-crew-queue-list root))
    (should-not crew-rpc-test--notified)))

(ert-deftest crew-rpc-a-kind-without-the-pool-is-refused ()
  (crew-rpc-test--with-pool root
    (let ((reply (crew-rpc-test--call "lead" root "create"
                                      '((title . "T") (brief . "b") (owner . "owner@my-app")
                                        (kind . "build")))))
      (should (eq (alist-get 'ok reply) :false))
      (should (string-match-p "`kind` is only for an item given to pool"
                              (alist-get 'error reply))))
    (should-not (ordo-crew-queue-list root))
    ;; A named member with no kind is created as before.  The human
    ;; creates it: a lead session files work for the pool only.
    (should (eq (alist-get 'ok (crew-rpc-test--call
                                "human" root "create"
                                '((title . "T") (brief . "b") (owner . "owner@my-app"))))
                t))
    (should (equal (car (car crew-rpc-test--notified)) "owner@my-app"))))

(ert-deftest crew-rpc-create-refuses-a-slot-name ()
  (crew-rpc-test--with-pool root
    (dolist (args '(((title . "T") (brief . "b") (owner . "w-2@my-app"))
                    ((title . "T") (brief . "b") (owner . "w-2"))
                    ((title . "T") (brief . "b") (owner . "w-2@my-app") (kind . "build"))))
      (let ((reply (crew-rpc-test--call "lead" root "create" args)))
        (should (eq (alist-get 'ok reply) :false))
        (should (string-match-p "use pool with a kind" (alist-get 'error reply)))))
    (should-not (ordo-crew-queue-list root))
    (should-not crew-rpc-test--notified)))

(ert-deftest crew-rpc-handoff-refuses-a-slot-name ()
  (crew-rpc-test--with-pool root
    (let* ((id (crew-rpc-test--pool-item root "build" "w-1@my-app"))
           (reply (crew-rpc-test--call
                   "w-1@my-app" root "handoff"
                   `((id . ,id) (to . "w-2@my-app")
                     (summary . ,(format "ITEM %s | HANDED | branch b | sha none" id))))))
      (should (eq (alist-get 'ok reply) :false))
      (should (string-match-p "use pool with a kind" (alist-get 'error reply)))
      (should (equal (plist-get (ordo-crew-queue-get root id) :state) "ACTIVE"))
      (should (= (length (ordo-crew-queue-list root)) 1)))))

(ert-deftest crew-rpc-handoff-to-the-pool-needs-a-declared-kind ()
  (crew-rpc-test--with-pool root
    (let ((id (crew-rpc-test--pool-item root "build" "w-1@my-app")))
      (dolist (extra '(nil ((kind . "deploy"))))
        (let ((reply (crew-rpc-test--call
                      "w-1@my-app" root "handoff"
                      `((id . ,id) (to . "pool") ,@extra
                        (summary . ,(format "ITEM %s | HANDED | branch b | sha none" id))))))
          (should (eq (alist-get 'ok reply) :false))
          (should (string-match-p "kinds: build, review, fix, rules"
                                  (alist-get 'error reply)))))
      ;; A kind for a named member is refused as well.
      (let ((reply (crew-rpc-test--call
                    "w-1@my-app" root "handoff"
                    `((id . ,id) (to . "owner@my-app") (kind . "review")
                      (summary . ,(format "ITEM %s | HANDED | branch b | sha none" id))))))
        (should (eq (alist-get 'ok reply) :false))
        (should (string-match-p "`kind` is only for an item given to pool"
                                (alist-get 'error reply))))
      (should (equal (plist-get (ordo-crew-queue-get root id) :state) "ACTIVE"))
      (should (= (length (ordo-crew-queue-list root)) 1)))))

(ert-deftest crew-rpc-a-build-handed-to-review-waits-in-the-pool ()
  (crew-rpc-test--with-pool root
    (let* ((sha (crew-test--repo root))
           (id (crew-rpc-test--pool-item root "build" "w-1@my-app"))
           (base (plist-get (ordo-crew-queue-get root id) :base))
           ;; The branch is on the source item, and the hand-off passes none.
           (_ (ordo-crew-queue-set-branch root "w-1@my-app" id "crew/prl-7"))
           (closed nil)
           (ordo-crew-rpc-closed-function (lambda (a _r i) (push (list a i) closed)))
           (reply (crew-rpc-test--call
                   "w-1@my-app" root "handoff"
                   `((id . ,id) (to . "pool") (kind . "review")
                     (summary . ,(format "ITEM %s | HANDED | branch crew/prl-7 | sha none" id)))))
           (new (alist-get 'id (alist-get 'result reply)))
           (item (ordo-crew-queue-get root new)))
      (should (eq (alist-get 'ok reply) t))
      (should (ordo-crew-waiting-pool-item-p item))
      (should (equal (plist-get item :kind) "review"))
      (should (equal (plist-get item :from) "w-1@my-app"))
      (should (equal (plist-get item :ref) "PRL-7"))
      (should (equal (plist-get item :branch) "crew/prl-7"))
      (should base)
      (should (equal base sha))
      (should (equal (plist-get item :base) base))
      (should (equal (plist-get item :parent) id))
      (should (equal (plist-get (ordo-crew-queue-get root id) :state) "HANDED"))
      ;; The builder's session is told its item closed, and nobody is nudged.
      (should (equal closed (list (list "w-1@my-app" id))))
      (should-not crew-rpc-test--notified))))

(ert-deftest crew-rpc-a-crew-without-a-pool-has-no-pool-owner ()
  (crew-rpc-test--with root
    (dolist (args '(((title . "T") (brief . "b") (owner . "pool"))
                    ((title . "T") (brief . "b") (owner . "pool") (kind . "build"))
                    ((title . "T") (brief . "b") (owner . "w-1@my-app"))))
      (should (eq (alist-get 'ok (crew-rpc-test--call "owner@my-app" root "create" args))
                  :false)))
    (should-not (ordo-crew-queue-list root))
    ;; Without a pool a slot's name gets the ordinary refusal.
    (should (string-match-p
             "w-1@my-app is not a member of this crew"
             (alist-get 'error (crew-rpc-test--call
                                "owner@my-app" root "create"
                                '((title . "T") (brief . "b") (owner . "w-1@my-app"))))))))

(ert-deftest crew-rpc-the-two-tools-take-a-kind ()
  (dolist (name '("crew_create" "crew_handoff"))
    (let ((schema (plist-get (seq-find (lambda (tool) (equal (plist-get tool :name) name))
                                       ordo-crew--mcp-tools)
                             :inputSchema)))
      (should (plist-get (plist-get schema :properties) :kind))
      (should-not (seq-contains-p (plist-get schema :required) "kind"))
      (should (assq 'kind (ordo-crew--mcp-args name '((kind . "build") (other . "x"))))))))

;;;; The return limit for pool items (R8)

(defun crew-rpc-test--pool-on-branch (root kind slot branch)
  "A claimed pool item of KIND on BRANCH in ROOT that SLOT works; return its id."
  (let ((id (ordo-crew-queue-create root "lead" :title "T" :owner "pool" :kind kind
                                    :branch branch)))
    (ordo-crew-queue-assign root id slot)
    (ordo-crew-queue-claim root slot id)
    id))

(defun crew-rpc-test--to-pool (root actor id kind)
  "ACTOR hands ID in ROOT to the pool with KIND; return the reply."
  (crew-rpc-test--call
   actor root "handoff"
   `((id . ,id) (to . "pool") (kind . ,kind)
     (summary . ,(format "ITEM %s | HANDED | branch b | sha 1 | tests 1p/1f | next: %s"
                         id kind)))))

(ert-deftest crew-rpc-the-pool-return-limit-counts-the-fix-items-of-the-branch ()
  "Two slots each had one fix, so no owner is over the limit of one."
  (crew-rpc-test--with-pool root
    (let* ((ordo-crew-max-returns 1)
           (id (crew-rpc-test--pool-on-branch root "review" "w-1@my-app" "crew/1-x")))
      (crew-rpc-test--pool-on-branch root "fix" "w-1@my-app" "crew/1-x")
      (crew-rpc-test--pool-on-branch root "fix" "w-2@my-app" "crew/1-x")
      ;; A fix on another branch is not counted.
      (crew-rpc-test--pool-on-branch root "fix" "w-2@my-app" "crew/2-y")
      (should (= (ordo-crew--returns root "w-2@my-app" "crew/1-x") 1))
      (should (= (ordo-crew--returns root "pool" "crew/1-x") 0))
      (should (= (ordo-crew--returns root "pool" "crew/1-x" "fix") 2))
      (let ((reply (crew-rpc-test--to-pool root "w-1@my-app" id "fix")))
        (should (eq (alist-get 'ok reply) :false))
        (should (string-match-p "already had branch crew/1-x 2 times" (alist-get 'error reply)))
        (should (string-match-p (format "Park item %s" (regexp-quote id))
                                (alist-get 'error reply)))
        (should (equal (plist-get (ordo-crew-queue-get root id) :state) "ACTIVE")))
      ;; The worker parks, the human decides, and the next fix is created.
      (should (eq (alist-get 'ok (crew-rpc-test--call
                                  "w-1@my-app" root "park"
                                  `((id . ,id) (question . "Loop. (1) go on; (2) stop"))))
                  t))
      (ordo-crew-queue-decide root id "(1) go on")
      (let* ((reply (crew-rpc-test--to-pool root "w-1@my-app" id "fix"))
             (new (ordo-crew-queue-get root (alist-get 'id (alist-get 'result reply)))))
        (should (eq (alist-get 'ok reply) t))
        (should (ordo-crew-waiting-pool-item-p new))
        (should (equal (plist-get new :kind) "fix"))))))

(ert-deftest crew-rpc-the-pool-return-limit-checks-only-a-hand-off-to-fix ()
  (crew-rpc-test--with-pool root
    (let* ((ordo-crew-max-returns 1)
           (id (crew-rpc-test--pool-on-branch root "fix" "w-1@my-app" "crew/1-x")))
      (crew-rpc-test--pool-on-branch root "fix" "w-2@my-app" "crew/1-x")
      (should (eq (alist-get 'ok (crew-rpc-test--to-pool root "w-1@my-app" id "review")) t)))))

;;; The lead session's tools (2026-12-29, R11 and R13)

(defun crew-rpc-test--tool-names (actor root)
  "The names of the tools the crew's MCP server lists to ACTOR of ROOT."
  (let ((reply (json-parse-string
                (ordo-crew-mcp-dispatch
                 (json-encode '((jsonrpc . "2.0") (id . 1) (method . "tools/list")))
                 actor root)
                :object-type 'alist)))
    (mapcar (lambda (tool) (alist-get 'name tool))
            (alist-get 'tools (alist-get 'result reply)))))

(ert-deftest crew-rpc-a-lead-is-listed-its-four-tools ()
  "R11."
  (crew-rpc-test--with-pool root
    (should (equal (crew-rpc-test--tool-names "lead" root)
                   '("crew_list" "crew_show" "crew_create" "crew_note")))
    ;; A member, and a member of a crew whose lead is a named member.
    (dolist (actor '("w-1@my-app" "lead@my-app"))
      (should (equal (crew-rpc-test--tool-names actor root)
                     '("crew_mine" "crew_list" "crew_show" "crew_create" "crew_claim"
                       "crew_note" "crew_handoff" "crew_checkpoint" "crew_stage"
                       "crew_park" "crew_done"))))))

(ert-deftest crew-rpc-a-lead-is-refused-every-other-tool ()
  "R11: the client may send a tool the list left out."
  (crew-rpc-test--with-pool root
    (let ((id (crew-rpc-test--pool-item root "build")))
      (dolist (call `(("claim" (id . ,id))
                      ("mine")
                      ("checkpoint" (id . ,id) (text . "half"))
                      ("stage" (id . ,id) (stage . "deployed") (evidence . "e"))
                      ("park" (id . ,id) (question . "Q (1) a; (2) b"))
                      ("handoff" (id . ,id) (to . "pool") (kind . "review")
                       (summary . "ITEM x | HANDED | branch b | sha 1 | tests 1p/0f"))
                      ("done" (id . ,id) (reason . "no") (canceled . t))))
        (let ((reply (crew-rpc-test--call "lead" root (car call) (cdr call))))
          (should (eq (alist-get 'ok reply) :false))
          (should (string-match-p
                   (format "crew_%s is refused: a lead session has only crew_list, \
crew_show, crew_create, crew_note" (car call))
                   (alist-get 'error reply)))))
      (let ((item (ordo-crew-queue-get root id)))
        (should (ordo-crew-waiting-pool-item-p item))
        (should (= (length (plist-get item :log)) 1)))
      (should (= (length (ordo-crew-queue-list root)) 1))
      ;; The same calls from a member reach the queue.
      (ordo-crew-queue-assign root id "w-1@my-app")
      (should (eq (alist-get 'ok (crew-rpc-test--call "w-1@my-app" root "claim" `((id . ,id))))
                  t)))))

(ert-deftest crew-rpc-a-lead-creates-for-the-pool-only ()
  "R11."
  (crew-rpc-test--with-pool root
    (dolist (owner '("human" "owner@my-app"))
      (let ((reply (crew-rpc-test--call "lead" root "create"
                                        `((title . "T") (brief . "b") (owner . ,owner)))))
        (should (eq (alist-get 'ok reply) :false))
        (should (string-match-p
                 (format "A lead session creates items for `pool` only.*this one is for[ \n]+%s"
                         owner)
                 (alist-get 'error reply)))))
    ;; A slot's name is refused as it is for any actor.
    (let ((reply (crew-rpc-test--call "lead" root "create"
                                      '((title . "T") (brief . "b") (owner . "w-2@my-app")))))
      (should (eq (alist-get 'ok reply) :false))
      (should (string-match-p "use pool with a kind" (alist-get 'error reply))))
    (should-not (ordo-crew-queue-list root))
    (should-not crew-rpc-test--notified)
    (let* ((reply (crew-rpc-test--call "lead" root "create"
                                       '((title . "T") (brief . "Done when x.")
                                         (owner . "pool") (kind . "build") (ref . "PRL-9"))))
           (item (ordo-crew-queue-get root (alist-get 'id (alist-get 'result reply)))))
      (should (eq (alist-get 'ok reply) t))
      (should (ordo-crew-waiting-pool-item-p item))
      (should (equal (plist-get item :from) "lead"))
      (should (equal (plist-get item :kind) "build")))
    ;; Any other actor still creates for the human.
    (should (eq (alist-get 'ok (crew-rpc-test--call
                                "w-1@my-app" root "create"
                                '((title . "T") (brief . "b") (owner . "human"))))
                t))))

(ert-deftest crew-rpc-a-lead-notes-a-pool-item-only ()
  "R11."
  (crew-rpc-test--with-pool root
    (let ((waiting (crew-rpc-test--pool-item root "build"))
          (worked (crew-rpc-test--pool-on-branch root "build" "w-1@my-app" "crew/1-x"))
          (plain (ordo-crew-queue-create root "human" :title "Plain" :owner "owner@my-app")))
      (dolist (id (list waiting worked))
        (should (eq (alist-get 'ok (crew-rpc-test--call
                                    "lead" root "note" `((id . ,id) (text . "use the helper"))))
                    t))
        (should (string-match-p "note by lead: use the helper\\'"
                                (car (last (plist-get (ordo-crew-queue-get root id) :log))))))
      (let ((reply (crew-rpc-test--call "lead" root "note"
                                        `((id . ,plain) (text . "use the helper")))))
        (should (eq (alist-get 'ok reply) :false))
        (should (string-match-p "lead does not own" (alist-get 'error reply))))
      (should-not (seq-find (lambda (line) (string-match-p "use the helper" line))
                            (plist-get (ordo-crew-queue-get root plain) :log)))
      ;; A member that is neither the owner nor a lead is still refused
      ;; on a pool item.
      (should (eq (alist-get 'ok (crew-rpc-test--call
                                  "w-2@my-app" root "note" `((id . ,worked) (text . "x"))))
                  :false)))))

(ert-deftest crew-rpc-list-with-a-ref-returns-closed-items-too ()
  "R13."
  (crew-rpc-test--with-pool root
    (let* ((open (crew-rpc-test--pool-item root "build"))
           (closed (ordo-crew-queue-create root "human" :title "Earlier part"
                                           :owner "owner@my-app" :ref "PRL-7"))
           (other (ordo-crew-queue-create root "human" :title "Other" :owner "owner@my-app"
                                          :ref "PRL-8"))
           (gone (ordo-crew-queue-create root "human" :title "No ref" :owner "owner@my-app"))
           (listed (lambda (args)
                     (mapcar (lambda (item) (cons (alist-get 'id item) (alist-get 'state item)))
                             (alist-get 'result (crew-rpc-test--call "lead" root "list" args))))))
      (ordo-crew-queue-done root "human" closed "not needed" t)
      (ordo-crew-queue-done root "human" gone "not needed" t)
      (should (equal (funcall listed '((ref . "PRL-7")))
                     `((,open . "PENDING") (,closed . "CANCELED"))))
      (should (equal (funcall listed '((ref . "PRL-8"))) `((,other . "PENDING"))))
      (should-not (funcall listed '((ref . "PRL-404"))))
      ;; A summary, as without a ref: no brief and no log.
      (let ((item (aref (alist-get 'result (crew-rpc-test--call "lead" root "list"
                                                                '((ref . "PRL-7"))))
                        1)))
        (should (equal (alist-get 'ref item) "PRL-7"))
        (should-not (assq 'brief item))
        (should-not (assq 'log item)))
      ;; Without a ref, and with a blank one, only the open items.
      (dolist (args '(nil ((ref . ""))))
        (should (equal (funcall listed args)
                       `((,open . "PENDING") (,other . "PENDING"))))))))

;;; ordo-crew-rpc-test.el ends here
