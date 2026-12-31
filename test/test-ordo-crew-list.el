;;; test-ordo-crew-list.el --- Crew list view tests -*- lexical-binding: t; -*-
;;; Commentary:
;; Members run on `ordo-test-backend', never a real agent.  A test drives a
;; member's status through the public session functions.
;;; Code:
(require 'ert)
(defvar crew-list-test-root (expand-file-name ".." (file-name-directory
                                                     (or load-file-name buffer-file-name))))
(add-to-list 'load-path crew-list-test-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'ordo-test-helpers)
(require 'ordo-crew-list)

(defmacro crew-list-test--with (root &rest body)
  "Fresh queue dir, project ROOT, session store and crew table for BODY.
Every member gets an `ordo-test-backend'."
  (declare (indent 1))
  `(ordo-test-with-temp-db
     (let* ((ordo-crew-directory (file-name-as-directory (make-temp-file "crew-l" t)))
            (,root (let ((d (expand-file-name "my-app/" (make-temp-file "crew-root" t))))
                     (make-directory d t) d))
            (ordo-session-directory (make-temp-file "crew-sessions" t))
            (ordo-crew--members (make-hash-table :test #'equal))
            (ordo-crew--sleepers nil)
            (ordo-crew--wake-queue nil)
            (ordo-crew--wake-expected nil)
            (ordo-crew--failed-starts nil))
       (cl-letf (((symbol-function 'ordo-crew--server-socket) (lambda () "/tmp/test-socket"))
                 ((symbol-function 'ordo-session-make-backend)
                  (lambda (_name) (make-ordo-test-backend))))
         (unwind-protect (progn ,@body)
           (dolist (b (buffer-list))
             (when (or (provided-mode-derived-p (buffer-local-value 'major-mode b) 'ordo-chat-mode)
                       (string-prefix-p "*crew: " (buffer-name b))
                       (and (buffer-file-name b)
                            (string-prefix-p ordo-crew-directory (buffer-file-name b))))
               (kill-buffer b)))
           (delete-directory ordo-session-directory t))))))

(defun crew-list-test--status (root member status)
  "Drive MEMBER of ROOT's crew to STATUS: `busy', `blocked' or `ready'."
  (let ((s (ordo-crew-member-session member root)))
    (pcase status
      ('busy (ordo-session-set-status s 'working))
      ('blocked (ordo-session-request-permission s '(:request r :title "t" :options nil)))
      ;; The first turn's end is startup's, which sends the intro; the
      ;; second is the intro's.
      ('ready (dotimes (_ 2)
                (ordo-session-set-status s 'working)
                (ordo-session-turn-ended s "end_turn"))))))

(defun crew-list-test--rows (root)
  "Return ROOT's list rows as (MEMBER STATUS STATE TITLE) lists."
  (mapcar (lambda (row)
            (list (plist-get row :member) (plist-get row :status)
                  (plist-get (plist-get row :item) :state) (plist-get (plist-get row :item) :title)))
          (ordo-crew-list--rows root)))

(ert-deftest crew-list-rows-members-with-status-and-items ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner" "check"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (let ((id (ordo-crew-queue-create root "human" :title "Build it" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" id))
    (let ((rows (crew-list-test--rows root)))
      (should (member '("owner@my-app" working "ACTIVE" "Build it") rows))
      (should (member '("check@my-app" ready nil nil) rows))
      (should (member '("lead@my-app" not-running nil nil) rows)))))

(ert-deftest crew-list-rows-one-per-open-item-closed-counted ()
  (crew-list-test--with root
    (let ((a (ordo-crew-queue-create root "human" :title "A" :owner "owner@my-app"))
          (b (ordo-crew-queue-create root "human" :title "B" :owner "owner@my-app")))
      (ignore b)
      (ordo-crew-queue-done root "owner@my-app" a "x"))
    (let ((rows (seq-filter (lambda (r) (equal (car r) "owner@my-app")) (crew-list-test--rows root))))
      (should (equal rows '(("owner@my-app" not-running "PENDING" "B")))))
    (should (= (ordo-crew-list--closed-count root) 1))))

(ert-deftest crew-list-rows-blocked-and-human-items ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'blocked)
    (ordo-crew-queue-create root "owner@my-app" :title "Your call" :owner "human")
    (let ((rows (crew-list-test--rows root)))
      (should (member '("owner@my-app" blocked nil nil) rows))
      (should (member '("human" nil "PENDING" "Your call") rows)))))

(ert-deftest crew-list-buffer-renders-and-marks-decisions ()
  (crew-list-test--with root
    (let ((id (ordo-crew-queue-create root "human" :title "Pick one" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-park root "owner@my-app" id "Which? (1) a; (2) b"))
    (with-current-buffer (ordo-crew-list root)
      (should (derived-mode-p 'ordo-crew-list-mode))
      (should (string-match-p "Pick one" (buffer-string)))
      (should (string-match-p "decide" (buffer-string)))
      (should (string-match-p "my-app" (buffer-name))))))

(ert-deftest crew-list-ret-opens-chat ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (let ((owner (ordo-crew-member-session "owner@my-app" root)) shown)
      (with-current-buffer (ordo-crew-list root)
        (goto-char (point-min))
        (re-search-forward "owner@my-app")
        (cl-letf (((symbol-function 'pop-to-buffer) (lambda (b &rest _) (setq shown b))))
          (ordo-crew-list-goto))
        (should shown)
        (should (eq shown (ordo-chat-buffer owner)))))))

(ert-deftest crew-list-ret-without-a-session-says-so ()
  (crew-list-test--with root
    (with-current-buffer (ordo-crew-list root)
      (goto-char (point-min))
      (re-search-forward "owner@my-app")
      (should-error (ordo-crew-list-goto) :type 'user-error))))

(ert-deftest crew-list-d-decides-the-item-at-point ()
  (crew-list-test--with root
    (let ((id (ordo-crew-queue-create root "human" :title "Pick one" :owner "owner@my-app")) got)
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-park root "owner@my-app" id "Which? (1) a; (2) b")
      (with-current-buffer (ordo-crew-list root)
        (goto-char (point-min))
        (re-search-forward "Pick one")
        (cl-letf (((symbol-function 'ordo-crew-decide-item)
                   (lambda (r i) (setq got (list r i)))))
          (ordo-crew-list-decide))
        (should (equal got (list root id)))))))

(ert-deftest crew-list-refreshes-on-queue-change ()
  (crew-list-test--with root
    (let ((buffer (ordo-crew-list root)))
      (ordo-crew-queue-create root "human" :title "Arrived later" :owner "owner@my-app")
      (with-current-buffer buffer
        (should (string-match-p "Arrived later" (buffer-string)))))))

(ert-deftest crew-decide-item-records-and-nudges ()
  (crew-list-test--with root
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app")) told)
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-park root "owner@my-app" id "OK? (1) yes; (2) no")
      (cl-letf (((symbol-function 'ordo-crew--notify) (lambda (m _r tx) (push (list m tx) told)))
                ((symbol-function 'completing-read) (lambda (&rest _) "1 — yes")))
        (ordo-crew-decide-item root id))
      (should (equal (plist-get (ordo-crew-queue-get root id) :decision) "1 — yes"))
      (should (equal (car (car told)) "owner@my-app")))))

(ert-deftest crew-list-shows-profile-members ()
  (crew-list-test--with root
    (let ((ordo-crew-profiles
           `(("app" :root ,root :members ((:role "owner" :name "owner-1") (:role "check" :name "check-1"))))))
      (let ((members (mapcar #'car (crew-list-test--rows root))))
        (should (member "owner-1@my-app" members))
        (should (member "check-1@my-app" members))
        (should-not (member "lead@my-app" members))))))

;;; Health

(ert-deftest crew-health-working-when-a-member-is-busy-and-nothing-is-stuck ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner" "check"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (let ((id (ordo-crew-queue-create root "human" :title "Build it" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" id))
    (should (eq (car (ordo-crew-health root)) 'working))
    (should (string-match-p "owner@my-app working" (cdr (ordo-crew-health root))))))

(ert-deftest crew-health-idle-when-running-with-nothing-open ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (should (eq (car (ordo-crew-health root)) 'idle))))

(ert-deftest crew-health-a-bundle-mid-check-does-not-wait-on-the-human ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (let ((id (ordo-crew-queue-create root "gate" :title "Gate bundle" :owner "human")))
      (ordo-crew-queue-record-gate root id '(("GATE_STATE" . "check")) "started the check")
      (should (eq (car (ordo-crew-health root)) 'working))
      (ordo-crew-queue-record-gate root id '(("GATE_STATE" . "await")) "the check passed")
      (should (equal (ordo-crew-health root) '(attention . "1 waiting on you"))))))

;; Decides what the dot shows while only the gate or a lead works: it read
;; idle through a whole check on 2026-12-30.
(ert-deftest crew-health-working-while-the-gate-runs-and-no-member-works ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (let ((id (ordo-crew-queue-create root "gate" :title "Gate bundle" :owner "human")))
      (ordo-crew-queue-record-gate root id '(("GATE_STATE" . "check")) "started the check")
      (should (equal (ordo-crew-health root) '(working . "the gate is running a bundle"))))))

(ert-deftest crew-health-working-while-a-lead-session-is-in-a-turn ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (let* ((ordo-crew--leads (make-hash-table :test #'equal))
           (lead (ordo-session--make :id "lead-1" :title "lead: p" :status 'working))
           (get (symbol-function 'ordo-session-get)))
      (puthash "lead-1" root ordo-crew--leads)
      (cl-letf (((symbol-function 'ordo-session-get)
                 (lambda (id) (if (equal id "lead-1") lead (funcall get id)))))
        (should (equal (ordo-crew-health root) '(working . "1 lead session working")))
        (setf (ordo-session-status lead) 'idle)
        (should (eq (car (ordo-crew-health root)) 'idle))))))

(ert-deftest crew-health-attention-for-a-parked-item-even-while-working ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (let ((id (ordo-crew-queue-create root "human" :title "Pick" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-park root "owner@my-app" id "Which? (1) a; (2) b"))
    (should (equal (ordo-crew-health root) '(attention . "1 waiting on you")))))

(ert-deftest crew-health-attention-for-a-blocked-member ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'blocked)
    (should (equal (ordo-crew-health root) '(attention . "owner@my-app blocked")))))

(ert-deftest crew-health-stalled-when-an-owner-is-not-running ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (ordo-crew-queue-create root "human" :title "Check it" :owner "check@my-app")
    (let ((health (ordo-crew-health root)))
      (should (eq (car health) 'stalled))
      (should (string-match-p "Check it is owned by check@my-app" (cdr health))))))

(ert-deftest crew-health-stalled-when-work-is-open-and-nobody-works ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (ordo-crew-queue-create root "human" :title "Build it" :owner "owner@my-app")
    (should (equal (ordo-crew-health root)
                   '(stalled . "1 open item and no member is working")))))

(ert-deftest crew-status-segment-nil-without-a-running-crew ()
  (crew-list-test--with root
    (ignore root)
    (should-not (ordo-crew-status-segment))))

(ert-deftest crew-status-segment-is-a-dot-in-the-health-face ()
  (crew-list-test--with root
    (setq ordo-crew--health-cache nil)
    (ordo-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (let ((dot (ordo-crew-status-segment)))
      (should (equal (substring-no-properties dot) "●"))
      (should (eq (get-text-property 0 'face dot) 'ordo-crew-health-working))
      (should (string-match-p "crew my-app: owner@my-app working"
                              (get-text-property 0 'help-echo dot))))))

(ert-deftest crew-status-segment-rereads-the-queue-only-when-it-changes ()
  (crew-list-test--with root
    (setq ordo-crew--health-cache nil)
    (ordo-crew-start root '("owner"))
    (ordo-crew-queue-create root "human" :title "Build it" :owner "owner@my-app")
    (let ((reads 0)
          (real (symbol-function 'ordo-crew-queue-list)))
      (cl-letf (((symbol-function 'ordo-crew-queue-list)
                 (lambda (&rest args) (cl-incf reads) (apply real args))))
        (ordo-crew--cached-items root)
        (ordo-crew--cached-items root)
        (should (= reads 1))))))

;;; Runs a member waits on

(ert-deftest crew-health-a-live-run-is-working-not-stalled ()
  "A gate that starts a run and waits idle for it is working, not stuck."
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (let ((id (ordo-crew-queue-create root "human" :title "Bundle it" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-checkpoint root "owner@my-app" id "gate running | next: read the GATE line"))
    (let ((ordo-crew-runs-function (lambda (_) '(("owner@my-app" . "run in progress, 4 min")))))
      (should (equal (ordo-crew-health root)
                     '(working . "owner@my-app run in progress, 4 min"))))))

(ert-deftest crew-health-a-claimed-run-that-died-is-stalled-and-named ()
  "The checkpoint says a run is in progress and none is alive: red, and why."
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (let ((id (ordo-crew-queue-create root "human" :title "Bundle it" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-checkpoint root "owner@my-app" id "gate running | next: read the GATE line"))
    (let ((ordo-crew-runs-function (lambda (_) nil))
          (ordo-crew-run-claim-regexp "\\bgate running\\b"))
      (should (equal (ordo-crew-health root)
                     '(stalled . "Bundle it: owner@my-app says a run is in progress, but none is alive"))))
    ;; No project has said what a claimed run looks like: nothing is read into it.
    (let ((ordo-crew-runs-function (lambda (_) nil)))
      (should-not (string-match-p "a run is in progress" (cdr (ordo-crew-health root)))))))

(ert-deftest crew-health-a-busy-owner-with-an-old-claim-is-still-working ()
  "A checkpoint left over while the owner works on is not a dead run."
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (let ((id (ordo-crew-queue-create root "human" :title "Bundle it" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-checkpoint root "owner@my-app" id "gate running"))
    (let ((ordo-crew-runs-function (lambda (_) nil)))
      (should (eq (car (ordo-crew-health root)) 'working)))))

;;; Stages waiting on the human

(ert-deftest crew-health-idle-with-merged-work-at-your-stage-is-attention ()
  "Grey would say nothing is pending; five merged packages awaiting a deploy is."
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (let ((ordo-crew-waiting-function (lambda (_) '(("37" . "deployed") ("40" . "deployed")))))
      (should (equal (ordo-crew-health root)
                     '(attention . "2 waiting on you at a stage: 37 deployed, 40 deployed"))))))

(ert-deftest crew-health-a-working-crew-stays-green-despite-stages ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (let ((ordo-crew-waiting-function (lambda (_) '(("37" . "deployed")))))
      (should (eq (car (ordo-crew-health root)) 'working)))))

;;; Stuck members

(defun crew-list-test--quiet (root member minutes &optional held)
  "Make MEMBER of ROOT's crew quiet for MINUTES with HELD messages held.
Call it after the status is set: a status change counts as activity."
  (let ((s (ordo-crew-member-session member root)))
    (ordo-crew--put s :last-activity (time-subtract nil (* 60 minutes)))
    (ordo-crew--put s :pending held)))

(ert-deftest crew-stuck-when-busy-and-quiet-past-the-limit ()
  "The gate on 2026-09-30: busy for an hour, two decisions held behind it."
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (crew-list-test--quiet root "owner@my-app" 56 '("decision 1" "decision 2"))
    (should (member '("owner@my-app" stuck nil nil) (crew-list-test--rows root)))
    (let ((health (ordo-crew-health root)))
      (should (eq (car health) 'stalled))
      (should (string-match-p "no activity for 56 min (2 messages waiting)" (cdr health))))))

(ert-deftest crew-not-stuck-when-busy-and-recently-active ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (crew-list-test--quiet root "owner@my-app" 2)
    (should (eq (car (ordo-crew-health root)) 'working))))

;;; Waiting inside a usage limit

(ert-deftest crew-limited-member-is-limited-not-stalled-with-open-work ()
  "Open work owned by a member inside a limit window is not stalled."
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (let ((id (ordo-crew-queue-create root "human" :title "Build it" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" id))
    (ordo-session-add-entry
     (ordo-crew-member-session "owner@my-app" root)
     '(:type notice :text "The prompt failed: You've hit your session limit · resets 1am"))
    (cl-letf (((symbol-function 'ordo-crew--limit-reset)
               (lambda (tail &optional _now)
                 (and (string-match-p "hit your session limit" tail) (time-add nil 3600)))))
      (should (member '("owner@my-app" limited "ACTIVE" "Build it")
                      (crew-list-test--rows root)))
      (let ((health (ordo-crew-health root)))
        (should (eq (car health) 'limited))
        (should (string-match-p "owner@my-app limited until " (cdr health)))))))

(ert-deftest crew-watch-warns-once-per-stuck-episode ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (crew-list-test--quiet root "owner@my-app" 30)
    (let ((ordo-crew--warned nil) (warnings 0))
      (cl-letf (((symbol-function 'ordo-crew--say) (lambda (&rest _) (cl-incf warnings))))
        (ordo-crew--watch)
        (ordo-crew--watch)
        (should (= warnings 1))
        (crew-list-test--quiet root "owner@my-app" 0)
        (ordo-crew--watch)
        (crew-list-test--quiet root "owner@my-app" 30)
        (ordo-crew--watch)
        (should (= warnings 2))))))

;;; Recovering a stuck member

(defun crew-list-test--cancelled (root)
  "Non-nil when the owner's backend was asked to cancel."
  (ordo-test-backend-methods
   (ordo-session-backend (ordo-crew-member-session "owner@my-app" root)) 'cancel))

(ert-deftest crew-recover-cancels-a-busy-silent-member-with-messages ()
  "The gate, 2026-09-30 22:10 to 07:49: busy, silent, a decision waiting."
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (crew-list-test--quiet root "owner@my-app" 30 '("Decision: merge"))
    (let ((ordo-crew-auto-recover t) (ordo-crew--warned nil) (said nil))
      (cl-letf (((symbol-function 'ordo-crew--say) (lambda (tx) (push tx said))))
        (ordo-crew--watch))
      (should (crew-list-test--cancelled root))
      (should (string-match-p "owner@my-app was stuck .*; cancelled its turn" (car said)))
      ;; It is told its last action may not have finished.
      (should (member ordo-crew--interrupted-text
                      (ordo-crew--get (ordo-crew-member-session "owner@my-app" root) :pending))))))

(ert-deftest crew-recover-leaves-a-member-at-a-permission-prompt-alone ()
  "A cancel denies the prompt, which is a decision that belongs to the human."
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'blocked)
    (crew-list-test--quiet root "owner@my-app" 30 '("a"))
    (let ((ordo-crew-auto-recover t) (ordo-crew--warned nil))
      (cl-letf (((symbol-function 'ordo-crew--say) #'ignore))
        (ordo-crew--watch))
      (should-not (crew-list-test--cancelled root)))))

(ert-deftest crew-recover-needs-messages-waiting ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (crew-list-test--quiet root "owner@my-app" 30)
    (let ((ordo-crew-auto-recover t) (ordo-crew--warned nil))
      (cl-letf (((symbol-function 'ordo-crew--say) #'ignore))
        (ordo-crew--watch))
      (should-not (crew-list-test--cancelled root)))))

(ert-deftest crew-recover-is-off-by-default ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (crew-list-test--quiet root "owner@my-app" 30 '("a"))
    (let ((ordo-crew--warned nil))
      (cl-letf (((symbol-function 'ordo-crew--say) #'ignore))
        (ordo-crew--watch))
      (should-not (crew-list-test--cancelled root)))))

(ert-deftest crew-recover-counts-held-nudges-as-messages-waiting ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'busy)
    (crew-list-test--quiet root "owner@my-app" 30 '("Decision: merge"))
    (let ((ordo-crew-auto-recover t) (ordo-crew--warned nil))
      (cl-letf (((symbol-function 'ordo-crew--say) #'ignore))
        (ordo-crew--watch))
      (should (crew-list-test--cancelled root)))))

;;; Held nudges

(ert-deftest crew-watch-delivers-nudges-stranded-by-a-missed-turn-end ()
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (let* ((s (ordo-crew-member-session "owner@my-app" root))
           before)
      (crew-list-test--status root "owner@my-app" 'ready)
      (setq before (length (ordo-test-backend-methods (ordo-session-backend s) 'prompt)))
      (ordo-crew--put s :pending '("a" "b"))
      (cl-letf (((symbol-function 'ordo-crew--say) #'ignore))
        (ordo-crew--watch))
      (should (null (ordo-crew--get s :pending)))
      (should (= (- (length (ordo-test-backend-methods (ordo-session-backend s) 'prompt)) before) 1)))))

;;; Review of 2026-12-07

(ert-deftest crew-a-member-long-at-a-permission-prompt-is-blocked-not-stuck ()
  "It waits on the human; \"cancel its turn\" would deny the prompt."
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (crew-list-test--status root "owner@my-app" 'blocked)
    (crew-list-test--quiet root "owner@my-app" 56)
    (should-not (ordo-crew--member-stuck (ordo-crew-member-session "owner@my-app" root)))
    (should (eq (ordo-crew-member-status "owner@my-app" root) 'needs-you))))

(ert-deftest crew-status-segment-is-red-when-the-queue-cannot-be-read ()
  "Unsaved edits in the queue buffer stop every member; the dot vanished."
  (crew-list-test--with root
    (setq ordo-crew--health-cache nil)
    (ordo-crew-start root '("owner"))
    (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app")
    (setq ordo-crew--health-cache nil)
    (with-current-buffer (find-buffer-visiting (ordo-crew-queue-file root))
      (goto-char (point-max))
      (insert "typed by hand\n")
      (let ((dot (ordo-crew-status-segment)))
        (set-buffer-modified-p nil)
        (should (eq (get-text-property 0 'face dot) 'ordo-crew-health-stalled))
        (should (string-match-p "unsaved edits" (get-text-property 0 'help-echo dot)))))))

(ert-deftest crew-live-runs-scan-rarely-and-only-when-asked-for ()
  "The scan reads every process, and the health dot asks on each redraw."
  (crew-list-test--with root
    (let ((scans 0) (ordo-crew--runs-cache nil))
      (cl-letf (((symbol-function 'ordo-crew--scan-runs)
                 (lambda (_) (setq scans (1+ scans)) '(("owner@my-app" . "run")))))
        (let ((ordo-crew-run-regexp nil))
          (should-not (ordo-crew--live-runs root)))
        (should (= scans 0))
        (let ((ordo-crew-run-regexp "check\\.sh"))
          (should (ordo-crew--live-runs root))
          (should (ordo-crew--live-runs root)))
        (should (= scans 1))))))

;;; Send-back of 2026-12-08

(ert-deftest crew-health-a-run-started-since-the-last-scan-is-not-dead ()
  "The cached scan fed the dead-run check, so a new run read stalled for 30 s."
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (let ((id (ordo-crew-queue-create root "human" :title "Bundle it" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-checkpoint root "owner@my-app" id "gate running"))
    (let ((ordo-crew-run-regexp "check\\.sh")
          (ordo-crew-run-claim-regexp "\\bgate running\\b")
          (ordo-crew--runs-cache (list (cons root (cons (time-subtract nil 10) nil)))))
      (cl-letf (((symbol-function 'ordo-crew--scan-runs)
                 (lambda (_) '(("owner@my-app" . "run in progress, 0 min")))))
        (should (equal (ordo-crew-health root)
                       '(working . "owner@my-app run in progress, 0 min")))))))

(ert-deftest crew-health-a-run-dead-since-before-the-scan-is-not-rescanned ()
  "Each redraw rescanned every process while a dead run persisted."
  (crew-list-test--with root
    (ordo-crew-start root '("owner"))
    (let ((id (ordo-crew-queue-create root "human" :title "Bundle it" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-checkpoint root "owner@my-app" id "gate running")
      ;; The checkpoint was written ten minutes ago.
      (ordo-crew--with-queue root
        (ordo-crew--goto id)
        (when (re-search-forward "^- \\(\\[[^]]+\\]\\) checkpoint by " nil t)
          (replace-match (format-time-string "[%Y-%m-%d %a %H:%M]" (time-subtract nil 600))
                         t t nil 1))))
    (let ((ordo-crew-run-regexp "check\\.sh")
          (ordo-crew-run-claim-regexp "\\bgate running\\b")
          (scans 0))
      (cl-letf (((symbol-function 'ordo-crew--scan-runs)
                 (lambda (_) (setq scans (1+ scans)) nil)))
        (dotimes (_ 3)
          (setq ordo-crew--runs-cache (list (cons root (cons (time-subtract nil 5) nil))))
          (should (eq (car (ordo-crew-health root)) 'stalled)))
        (should (= scans 0))))))

;;; Sleeping members (2026-12-09)

(defmacro crew-list-test--asleep (root &rest body)
  "A profile at ROOT whose owner-1 and owner-2 start asleep, :max-awake 1, for BODY."
  (declare (indent 1))
  `(let ((ordo-crew-profiles
          `(("app" :root ,,root :fresh-per-item t :max-awake 1
             :members ((:role "owner" :name "owner-1") (:role "owner" :name "owner-2"))))))
     (ordo-crew-start-profile "app")
     ,@body))

(ert-deftest crew-list-shows-asleep-and-ret-wakes-the-member ()
  "RET is the human asking for it: it starts at once, past :max-awake."
  (crew-list-test--with root
    (crew-list-test--asleep root
      (ordo-crew--notify "owner-1@my-app" root "one")
      (should (ordo-crew-member-session "owner-1@my-app" root))
      (should (equal (assoc "owner-2@my-app" (crew-list-test--rows root))
                     '("owner-2@my-app" asleep nil nil)))
      (with-current-buffer (ordo-crew-list root)
        (goto-char (point-min))
        (should (search-forward "asleep" nil t))
        (goto-char (point-min))
        (search-forward "owner-2@my-app")
        (ordo-crew-list-goto)
        (let ((s (ordo-crew-member-session "owner-2@my-app" root)))
          (should s)
          (should (eq (window-buffer (selected-window)) (ordo-chat-buffer s))))
        (should (= (length (ordo-crew--member-sessions root)) 2))))))

(ert-deftest crew-health-a-sleeper-with-a-parked-item-is-not-stalled ()
  (crew-list-test--with root
    (crew-list-test--asleep root
      (let ((id (ordo-crew-queue-create root "human" :title "Ask" :owner "owner-1@my-app")))
        (ordo-crew-queue-claim root "owner-1@my-app" id)
        (ordo-crew-queue-park root "owner-1@my-app" id "Which? (1) a; (2) b"))
      (should (eq (ordo-crew-member-status "owner-1@my-app" root) 'asleep))
      (should (equal (ordo-crew-health root) '(attention . "1 waiting on you"))))))

(ert-deftest crew-an-all-asleep-crew-keeps-its-dot ()
  (crew-list-test--with root
    (setq ordo-crew--health-cache nil)
    (crew-list-test--asleep root
      (should-not (ordo-crew--member-sessions root))
      (should (equal (ordo-crew--running-roots) (list root)))
      (let ((dot (ordo-crew-status-segment)))
        (should dot)
        (should (eq (get-text-property 0 'face dot) 'ordo-crew-health-idle))))))

(ert-deftest crew-review-health-names-a-wake-waiting-past-the-stall-time ()
  "Finding 4: the human is told to press RET."
  (crew-list-test--with root
    (crew-list-test--asleep root
      (ordo-crew--notify "owner-1@my-app" root "one")
      (ordo-crew--notify "owner-2@my-app" root "two")
      (should (equal (ordo-crew-health root) '(idle . "running, nothing open")))
      (setf (nth 2 (car ordo-crew--wake-queue)) (time-subtract nil 1200))
      (should (equal (ordo-crew-health root)
                     '(attention . "owner-2@my-app has waited 20 min to wake; RET on it in the crew list starts it"))))))

(defun crew-list-test--fail-start (root member)
  "Fail MEMBER of ROOT's running session before it finishes a turn."
  (ordo-session-set-status (ordo-crew-member-session member root) 'failed))

(defmacro crew-list-test--failing (root &rest body)
  "A fresh owner-1 at ROOT that owns work and failed to start twice, for BODY."
  (declare (indent 1))
  `(let ((ordo-crew-profiles
          `(("app" :root ,,root :fresh-per-item t
             :members ((:role "owner" :name "owner-1"))))))
     (ordo-crew-queue-create ,root "human" :title "Job" :owner "owner-1@my-app")
     (cl-letf (((symbol-function 'ordo-crew--archive-daily) #'ignore))
       (ordo-crew-start-profile "app")
       (crew-list-test--fail-start ,root "owner-1@my-app")
       (ordo-crew--watch)
       (crew-list-test--fail-start ,root "owner-1@my-app")
       ,@body)))

(ert-deftest crew-a-member-that-fails-to-start-twice-is-not-retried ()
  (crew-list-test--with root
    (crew-list-test--failing root
      (ordo-crew--watch)
      (ordo-crew--notify "owner-1@my-app" root "hello")
      (should-not (ordo-crew-member-session "owner-1@my-app" root))
      (should (equal (cdddr (car ordo-crew--wake-queue)) '("hello")))
      (should (equal (ordo-crew-health root)
                     '(stalled . "owner-1@my-app failed to start 2 times; RET on it in the crew list retries"))))))

(ert-deftest crew-ret-retries-a-member-that-failed-to-start ()
  (crew-list-test--with root
    (crew-list-test--failing root
      (should (equal (alist-get (cons root "owner-1@my-app") ordo-crew--failed-starts
                                nil nil #'equal)
                     2))
      (ordo-crew--watch)
      (should-not (ordo-crew-member-session "owner-1@my-app" root))
      (with-current-buffer (ordo-crew-list root)
        (goto-char (point-min))
        (search-forward "owner-1@my-app")
        (ordo-crew-list-goto))
      (should (ordo-crew-member-session "owner-1@my-app" root))
      (should-not ordo-crew--failed-starts))))


;;; Grouping by work item

(ert-deftest crew-list-groups-by-work-item ()
  "The list's second grouping is one row per piece of work."
  (crew-list-test--with root
    (ordo-crew-queue-create root "human" :title "Order lines" :owner "owner@my-app" :ref "37")
    (ordo-crew-queue-create root "human" :title "Review 37" :owner "check@my-app" :ref "37")
    (ordo-crew-queue-create root "human" :title "Loose end" :owner "owner@my-app" :ref "38")
    (with-current-buffer (ordo-crew-list root)
      (should (string-match-p "owner@my-app" (buffer-string)))
      (ordo-crew-list-toggle-work)
      (should (equal (sort (mapcar (lambda (e) (plist-get (car e) :ref)) tabulated-list-entries)
                           #'string<)
                     '("37" "38")))
      (should (string-match-p "Order lines" (buffer-string)))
      (should-not (string-match-p "Review 37" (buffer-string)))
      ;; And back to who is doing what.
      (ordo-crew-list-toggle-work)
      (should (plist-get (car (car tabulated-list-entries)) :member)))))

(ert-deftest crew-list-a-queue-change-redraws-the-work-grouping-off-the-callers-path ()
  "A work redraw runs git; a member's tool call must not wait on it."
  (crew-list-test--with root
    (with-current-buffer (ordo-crew-list root)
      (ordo-crew-list-toggle-work))
    ;; The queue itself reads HEAD when it creates an item, so git is
    ;; counted where the redraw asks it: the branch's merge check.
    (let* ((ordo-crew-work--due nil) (drawn 0) (git 0)
           (refresh (symbol-function 'ordo-crew-work--refresh))
           (merged (symbol-function 'ordo-crew-work--merged-commit)))
      (cl-letf (((symbol-function 'run-with-idle-timer) #'ignore)
                ((symbol-function 'ordo-crew-work--refresh)
                 (lambda () (cl-incf drawn) (funcall refresh)))
                ((symbol-function 'ordo-crew-work--merged-commit)
                 (lambda (&rest args) (cl-incf git) (apply merged args))))
        (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app"
                                :branch "crew/t"))
      (should (= drawn 0))
      (should (= git 0))
      (should (equal ordo-crew-work--due (list (ordo-crew--normal-root root)))))))

(ert-deftest crew-list-the-board-is-not-a-feature ()
  "One crew view: the board's file is gone, its view a grouping of the list."
  (should-not (locate-library "ordo-crew-board")))


;;; The work grouping
;;
;; Hermetic: a fresh queue directory and project root per test; the merge
;; tests build a real git repository there.

(defmacro crew-work-test--with (root &rest body)
  "Fresh queue dir and project ROOT for BODY."
  (declare (indent 1))
  `(let* ((ordo-crew-directory (file-name-as-directory (make-temp-file "crew-b" t)))
          (,root (let ((d (expand-file-name "my-app/" (make-temp-file "crew-root" t))))
                   (make-directory d t) d))
          (ordo-crew-profiles nil))
     (unwind-protect (progn ,@body)
       (dolist (b (buffer-list))
         (when (or (string-prefix-p "*crew: " (buffer-name b))
                   (and (buffer-file-name b)
                        (string-prefix-p ordo-crew-directory (buffer-file-name b))))
           (with-current-buffer b (set-buffer-modified-p nil))
           (kill-buffer b))))))

(defun crew-work-test--open (root)
  "Return ROOT's crew list, grouped by work."
  (with-current-buffer (ordo-crew-list root)
    (unless ordo-crew-list--by-work (ordo-crew-list-toggle-work))
    (current-buffer)))

(defun crew-work-test--git (root &rest args)
  "Run git ARGS in ROOT, failing the test on error."
  (let ((default-directory root))
    (should (eql 0 (apply #'call-process "git" nil nil nil
                          "-c" "user.name=t" "-c" "user.email=t@t" args)))))

(defun crew-work-test--repo (root)
  "Make ROOT a repository on main with one commit."
  (crew-work-test--git root "init" "-q" "-b" "main")
  (crew-work-test--git root "commit" "-q" "--allow-empty" "-m" "start"))

;;; Status and branch on items

(ert-deftest crew-work-status-and-branch-are-recorded-and-carried ()
  (crew-work-test--with root
    (let* ((id (ordo-crew-queue-create root "human" :title "Build" :owner "owner@my-app"
                                              :ref "37" :branch "crew/37"))
           (new (progn (ordo-crew-queue-claim root "owner@my-app" id)
                       (ordo-crew-queue-handoff root "owner@my-app" id "check@my-app" "built"
                                                       nil "Built; tests pass; needs a check."))))
      (should (equal (plist-get (ordo-crew-queue-get root id) :status)
                     "Built; tests pass; needs a check."))
      (let ((item (ordo-crew-queue-get root new)))
        (should (equal (plist-get item :ref) "37"))
        (should (equal (plist-get item :branch) "crew/37"))
        (should (equal (plist-get item :status) "Built; tests pass; needs a check.")))
      (ordo-crew-queue-claim root "check@my-app" new)
      (ordo-crew-queue-done root "check@my-app" new "checked" nil
                                   "Checked and merged; not deployed.")
      (should (equal (plist-get (ordo-crew-queue-get root new) :status)
                     "Checked and merged; not deployed.")))))

(ert-deftest crew-work-only-the-owner-or-human-rewrites-a-status ()
  (crew-work-test--with root
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (should-error (ordo-crew-queue-set-status root "check@my-app" id "x")
                    :type 'ordo-crew-error)
      (ordo-crew-queue-set-status root "human" id "Abandoned: superseded by 41.")
      (should (equal (plist-get (ordo-crew-queue-get root id) :status)
                     "Abandoned: superseded by 41.")))))

(ert-deftest crew-work-rpc-passes-status-and-branch ()
  (crew-work-test--with root
    (let* ((ordo-crew-rpc-members-function (lambda (_) '("human" "owner@my-app")))
           (ordo-crew-rpc-notify-function #'ignore)
           (id (alist-get 'id (ordo-crew--rpc-dispatch
                               "human" root "create"
                               '((title . "T") (owner . "owner@my-app")
                                 (status . "Not started.") (branch . "crew/t"))))))
      (should (equal (alist-get 'status (ordo-crew--item-json
                                         (ordo-crew-queue-get root id)))
                     "Not started."))
      (should (equal (alist-get 'branch (ordo-crew--item-json
                                         (ordo-crew-queue-get root id)))
                     "crew/t")))))

;;; Rows

(ert-deftest crew-work-one-row-per-ref-showing-the-latest-item ()
  (crew-work-test--with root
    (let* ((a (ordo-crew-queue-create root "human" :title "Order lines" :owner "owner@my-app"
                                             :ref "37"))
           (_b (ordo-crew-queue-create root "human" :title "Loose end" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" a)
      (ordo-crew-queue-handoff root "owner@my-app" a "check@my-app" "built" nil
                                      "Built; waiting on its check.")
      (let ((rows (ordo-crew-work--rows root)))
        (should (= (length rows) 2))
        (let ((row (seq-find (lambda (r) (equal (plist-get r :ref) "37")) rows)))
          (should (equal (plist-get row :state) "PENDING"))
          (should (equal (plist-get row :title) "Order lines"))
          (should (equal (plist-get row :owner) "check@my-app"))
          (should (equal (plist-get row :status) "Built; waiting on its check.")))))))

(ert-deftest crew-work-without-a-status-shows-the-latest-event ()
  "The package writes no sentence of its own; it shows what last happened."
  (crew-work-test--with root
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-done root "owner@my-app" id "gated in bundle 2200")
      (let ((row (car (ordo-crew-work--rows root))))
        (should-not (plist-get row :status))
        (should (equal (plist-get row :fallback) "gated in bundle 2200"))))))

(ert-deftest crew-work-a-fallback-is-one-sentence ()
  "Members write paragraphs; a row has room for one sentence."
  (crew-work-test--with root
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-done root "owner@my-app" id
                                   "Merged and pushed, gate PASS 12492p. Branch deleted. Live check not reached.")
      (should (equal (plist-get (car (ordo-crew-work--rows root)) :fallback)
                     "Merged and pushed, gate PASS 12492p.")))))

(ert-deftest crew-work-bookkeeping-is-not-the-latest-event ()
  (crew-work-test--with root
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-done root "owner@my-app" id "gated in bundle 2200")
      (ordo-crew-queue-set-branch root "human" id "crew/t")
      (should (equal (plist-get (car (ordo-crew-work--rows root)) :fallback)
                     "gated in bundle 2200")))))

(ert-deftest crew-work-a-piece-without-a-branch-shows-no-stage-marks ()
  (crew-work-test--with root
    (crew-work-test--repo root)
    (let ((stages '((:name "deployed" :check "echo x") (:name "accepted"))))
      (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app" :ref "29")
      (should (equal (ordo-crew-work--progress
                      root (car (ordo-crew-work--rows root)) "main" stages)
                     '(none none none))))))

;;; Merged

(ert-deftest crew-work-merged-yes-no-and-unknown ()
  (crew-work-test--with root
    (crew-work-test--repo root)
    (crew-work-test--git root "switch" "-q" "-c" "crew/done")
    (crew-work-test--git root "commit" "-q" "--allow-empty" "-m" "work")
    (crew-work-test--git root "switch" "-q" "-c" "crew/open")
    (crew-work-test--git root "commit" "-q" "--allow-empty" "-m" "more")
    (crew-work-test--git root "switch" "-q" "main")
    (crew-work-test--git root "merge" "-q" "--no-ff" "-m" "Merge branch 'crew/done'" "crew/done")
    (should (eq (car (ordo-crew-work--merged-commit root "crew/done" "main")) 'yes))
    (should (eq (car (ordo-crew-work--merged-commit root "crew/open" "main")) 'no))
    (should (eq (car (ordo-crew-work--merged-commit root "crew/never" "main")) 'unknown))))

(ert-deftest crew-work-a-merged-branch-deleted-afterwards-still-reads-merged ()
  "Cleaning up merged branches is the first thing anyone does."
  (crew-work-test--with root
    (crew-work-test--repo root)
    (crew-work-test--git root "switch" "-q" "-c" "crew/37")
    (crew-work-test--git root "commit" "-q" "--allow-empty" "-m" "work")
    (crew-work-test--git root "switch" "-q" "main")
    (crew-work-test--git root "merge" "-q" "--no-ff" "-m" "Merge branch 'crew/37' into main" "crew/37")
    (crew-work-test--git root "branch" "-q" "-D" "crew/37")
    (should (eq (car (ordo-crew-work--merged-commit root "crew/37" "main")) 'yes))))

(ert-deftest crew-work-trunk-comes-from-the-profile ()
  (crew-work-test--with root
    (let ((ordo-crew-profiles `(("p" :root ,root :trunk "trunk" :members nil))))
      (should (equal (ordo-crew-work--trunk root) "trunk")))
    (should (equal (ordo-crew-work--trunk root) "main"))))

;;; Stages

(ert-deftest crew-work-progress-runs-the-same-git-calls-however-many-rows ()
  "One git process per branch froze Emacs for 13 seconds on a crew of 460 items."
  (crew-work-test--with root
    (crew-work-test--repo root)
    (dolist (ref '("a" "b" "c" "d")) (crew-work-test--merged-piece root ref))
    (let ((calls 0) (ordo-crew-stages nil)
          (rows (mapcar (lambda (ref) (list :ref ref :branch (concat "crew/" ref)))
                        '("a" "b" "c" "d" "gone"))))
      (cl-flet ((count-calls (rows)
                  (setq calls 0)
                  (let ((count (lambda (&rest _) (cl-incf calls)))
                        result)
                    (unwind-protect
                        (progn (advice-add 'call-process :before count)
                               (advice-add 'call-process-region :before count)
                               (advice-add 'process-file :before count)
                               (setq result (ordo-crew-work--rows-progress root rows)))
                      (advice-remove 'call-process count)
                      (advice-remove 'call-process-region count)
                      (advice-remove 'process-file count))
                    (cons calls (mapcar #'cadr result)))))
        (let ((one (count-calls (list (car rows)))) (all (count-calls rows)))
          (should (equal (cdr all) '(yes yes yes yes unknown)))
          (should (= (car one) (car all))))))))

(ert-deftest crew-work-merged-when-a-file-is-named-like-the-trunk ()
  "Git refuses an argument that is both a branch and a path, unless told which."
  (crew-work-test--with root
    (crew-work-test--repo root)
    (crew-work-test--merged-piece root "a")
    (crew-work-test--merged-piece root "b")
    (crew-work-test--git root "branch" "-q" "-D" "crew/b")
    (write-region "" nil (expand-file-name "main" root) nil 'silent)
    (should (eq (car (ordo-crew-work--merged-commit root "crew/a" "main")) 'yes))
    (should (eq (car (ordo-crew-work--merged-commit root "crew/b" "main")) 'yes))))

(defun crew-work-test--merged-piece (root ref)
  "Create piece REF on branch crew/REF, merged --no-ff into main; return its item id."
  (crew-work-test--git root "switch" "-q" "-c" (concat "crew/" ref))
  (crew-work-test--git root "commit" "-q" "--allow-empty" "-m" ref)
  (crew-work-test--git root "switch" "-q" "main")
  (crew-work-test--git root "merge" "-q" "--no-ff" "-m" (format "Merge branch 'crew/%s'" ref)
                        (concat "crew/" ref))
  (ordo-crew-queue-create root "human" :title ref :owner "owner@my-app" :ref ref
                                 :branch (concat "crew/" ref)))

(ert-deftest crew-work-a-recorded-stage-shows-reached ()
  (crew-work-test--with root
    (crew-work-test--repo root)
    (let* ((ordo-crew-stages '((:name "live-checked")))
           (id (crew-work-test--merged-piece root "40")))
      (should (equal (cdr (ordo-crew-work--progress
                           root (car (ordo-crew-work--rows root)) "main"
                           ordo-crew-stages))
                     '(no)))
      (ordo-crew-queue-stage root "human" id "live-checked" "card used the lesson on the test tenant")
      (should (equal (ordo-crew-work--progress
                      root (car (ordo-crew-work--rows root)) "main" ordo-crew-stages)
                     '(yes yes))))))

(ert-deftest crew-work-a-stage-records-on-a-closed-item-by-owner-or-human ()
  (crew-work-test--with root
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-done root "owner@my-app" id "built")
      (ordo-crew-queue-stage root "owner@my-app" id "deployed" "playground 1a2b")
      (should-error (ordo-crew-queue-stage root "check@my-app" id "deployed" "x")
                    :type 'ordo-crew-error)
      (should-error (ordo-crew-queue-stage root "human" id "deployed" "  ")
                    :type 'ordo-crew-error))))

(ert-deftest crew-work-a-check-stage-compares-commits-in-the-background ()
  "The check names a commit; a piece is there when its merge is an ancestor."
  (crew-work-test--with root
    (crew-work-test--repo root)
    (crew-work-test--merged-piece root "38")
    (let ((deployed (ordo-crew--git-out root "rev-parse" "HEAD")))
      (crew-work-test--merged-piece root "40")
      (let* ((ordo-crew-work--checks nil)
             (ordo-crew-work--running nil)
             (stages `((:name "deployed" :check ,(format "echo %s" deployed))))
             (ordo-crew-stages stages)
             (progress (lambda (ref)
                         (cdr (ordo-crew-work--progress
                               root (seq-find (lambda (r) (equal (plist-get r :ref) ref))
                                              (ordo-crew-work--rows root))
                               "main" stages)))))
        (should (equal (funcall progress "38") '(pending)))
        (with-timeout (10 (ert-fail "the check never answered"))
          (while ordo-crew-work--running (accept-process-output nil 0.05)))
        (should (equal (funcall progress "38") '(yes)))
        (should (equal (funcall progress "40") '(no)))))))

(ert-deftest crew-work-merged-work-at-a-human-stage-waits-on-the-human ()
  (crew-work-test--with root
    (crew-work-test--repo root)
    (let ((ordo-crew-stages '((:name "deployed") (:name "accepted"))))
      (crew-work-test--merged-piece root "37")
      (let ((id (crew-work-test--merged-piece root "39")))
        (ordo-crew-queue-stage root "human" id "deployed" "prod d3457"))
      (should (equal (sort (mapcar (lambda (w) (format "%s %s" (car w) (cdr w)))
                                   (cdr (cdr (progn (ordo-crew-work--recompute root)
                                                    (assoc root ordo-crew-work--waiting)))))
                           #'string<)
                     '("37 deployed" "39 accepted"))))))

(ert-deftest crew-work-a-stage-a-member-owns-does-not-wait-on-the-human ()
  (crew-work-test--with root
    (crew-work-test--repo root)
    (let ((ordo-crew-stages '((:name "deployed" :owner "gate@my-app"))))
      (crew-work-test--merged-piece root "37")
      (ordo-crew-work--recompute root)
      (should-not (cddr (assoc root ordo-crew-work--waiting))))))

(ert-deftest crew-work-hides-closed-rows-without-a-ref-until-asked ()
  (crew-work-test--with root
    (crew-work-test--repo root)
    (let ((slate (ordo-crew-queue-create root "human" :title "Slate" :owner "lead@my-app")))
      (ordo-crew-queue-claim root "lead@my-app" slate)
      (ordo-crew-queue-done root "lead@my-app" slate "approved"))
    (ordo-crew-queue-create root "human" :title "Real work" :owner "owner@my-app" :ref "41")
    (with-current-buffer (crew-work-test--open root)
      (should (string-match-p "Real work" (buffer-string)))
      (should-not (string-match-p "Slate" (buffer-string)))
      (ordo-crew-work-toggle-all)
      (should (string-match-p "Slate" (buffer-string))))))

(ert-deftest crew-work-columns-include-each-stage ()
  (should (equal (mapcar #'car (ordo-crew-work--format '((:name "deployed") (:name "accepted"))))
                 '("Ref" "State" "Cost" "deployed" "accepted" "Title" "Status"))))

(ert-deftest crew-work-columns-without-stages-are-five ()
  (should (equal (mapcar #'car (ordo-crew-work--format nil))
                 '("Ref" "State" "Cost" "Title" "Status"))))

(ert-deftest crew-work-columns-fit-what-they-hold ()
  (let* ((rows (list (list :ref "48" :title "The agent sees the whole conversation")
                     (list :ref "flaky-via-ctx" :title "A flaky test")))
         (fmt (ordo-crew-work--format nil rows 95)))
    (should (= (nth 1 (aref fmt 0)) 8))           ; Ref: capped at 8
    (should (<= (nth 1 (aref fmt 3)) (floor (* 0.45 (- 95 8 1 9 7)))))
    (should (= (nth 1 (aref fmt 4)) 0))))         ; Status takes the rest

(ert-deftest crew-work-row-cost-sums-its-items ()
  (let ((rows (ordo-crew-work--rows
               nil (list (list :id "a" :ref "48" :title "T" :cost 1.25 :log nil)
                         (list :id "b" :ref "48" :title "Review" :cost 0.5 :log nil)
                         (list :id "c" :ref "49" :title "U" :log nil)))))
    (should (= (plist-get (car (seq-filter (lambda (r) (equal (plist-get r :ref) "48")) rows)) :cost)
               1.75))
    (should-not (plist-get (car (seq-filter (lambda (r) (equal (plist-get r :ref) "49")) rows)) :cost))))

(ert-deftest crew-work-finished-merged-work-reads-merged ()
  (should (equal (ordo-crew-work--state-label '(:state "DONE") '(yes)) "MERGED"))
  (should (equal (ordo-crew-work--state-label '(:state "HANDED") '(yes)) "MERGED"))
  (should (equal (ordo-crew-work--state-label '(:state "DONE") '(no)) "DONE"))
  (should (equal (ordo-crew-work--state-label '(:state "ACTIVE") '(yes)) "ACTIVE"))
  (should (eq (ordo-crew-work--state-face "MERGED") 'ordo-crew-work-merged))
  (should (eq (ordo-crew-work--state-face "PENDING") 'ordo-crew-work-pending)))

;;; Archive

(ert-deftest crew-work-shows-archived-work ()
  (crew-work-test--with root
    (let ((id (ordo-crew-queue-create root "human" :title "Old work" :owner "owner@my-app"
                                             :ref "12" :status "Merged; accepted.")))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-done root "owner@my-app" id "done")
      (ordo-crew--with-queue root
        (ordo-crew--goto id)
        (while (re-search-forward "^- \\[[^]]+\\]" nil t)
          (replace-match "- [2026-01-01 Thu 09:00]" t t)))
      (should (= (ordo-crew-queue-archive root 7) 1))
      (should-not (ordo-crew-queue-list root))
      (let ((row (car (ordo-crew-work--rows root))))
        (should (equal (plist-get row :ref) "12"))
        (should (equal (plist-get row :status) "Merged; accepted."))))))

(ert-deftest crew-work-an-item-in-both-files-is-shown-once ()
  "An archive interrupted between its two writes leaves a duplicate."
  (crew-work-test--with root
    (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app" :ref "7")
    (copy-file (ordo-crew-queue-file root) (ordo-crew-archive-file root))
    (should (= (length (ordo-crew-work--all-items root)) 1))))

;;; Buffer

(ert-deftest crew-work-buffer-renders-a-row-with-its-sentence ()
  (crew-work-test--with root
    (crew-work-test--repo root)
    (ordo-crew-queue-create root "human" :title "Office documents" :owner "owner@my-app"
                                   :ref "38" :status "Merged; not deployed.")
    (with-current-buffer (crew-work-test--open root)
      (should ordo-crew-list--by-work)
      (should (string-match-p "38" (buffer-string)))
      (should (string-match-p "Merged; not deployed\\." (buffer-string))))))

;;; Review of 2026-12-07

(ert-deftest crew-work-a-queue-change-redraws-off-the-callers-path ()
  "A redraw rereads queue and archive and runs git; a member's call waited on it."
  (crew-work-test--with root
    (let ((ordo-crew-work--due nil) (drawn 0))
      (cl-letf (((symbol-function 'ordo-crew-work--refresh-root)
                 (lambda (&rest _) (setq drawn (1+ drawn))))
                ((symbol-function 'run-with-idle-timer) #'ignore))
        (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
          (ordo-crew-queue-note root "human" id "one")
          (ordo-crew-queue-note root "human" id "two"))
        (should (= drawn 0))
        (should (equal ordo-crew-work--due (list (ordo-crew--normal-root root))))
        (ordo-crew-work--refresh-due)
        (should (= drawn 1))
        (should (null ordo-crew-work--due))))))

;;; test-ordo-crew-list.el ends here
