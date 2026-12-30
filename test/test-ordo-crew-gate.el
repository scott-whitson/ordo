;;; test-ordo-crew-gate.el --- Crew gate tests -*- lexical-binding: t; -*-
;;; Commentary:
;; Hermetic: every test gets its own queue directory and a throwaway
;; repository.  The checks run through `gate-test--sync-run', never a unit.
;;; Code:
(require 'ert)
(require 'cl-lib)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-crew-test-git)
(require 'ordo-crew)
(require 'ordo-crew-gate)

(defvar ordo-crew-gate-runner)

(defvar gate-test--count nil "Absolute path the check script appends a line to per run.")

(defmacro gate-test--with-crew (root &rest body)
  "Run BODY with ROOT a repository on main that has a gated crew profile.
The gate directory is a scratch one, and every systemd unit reads as
running unless the test says otherwise: no test asks the real systemctl."
  (declare (indent 1))
  `(crew-test--with-project ,root
     (let* ((gate-test--count (make-temp-file "gate-count"))
            (ordo-crew-gate-directory (file-name-as-directory (make-temp-file "gate-dir" t)))
            (ordo-crew-profiles
             `(("app" :root ,,root :check ("sh" "check.sh")
                :members ((:role "owner") (:role "check")))))
            (ordo-crew-changed-hook (list #'ordo-crew-gate--on-change))
            (ordo-crew-gate-runner #'gate-test--sync-run)
            ;; A ready item is cut at once unless a test asks for the wait.
            (ordo-crew-gate-max-wait-minutes 0))
       (crew-test--repo ,root)
       (crew-test--git ,root "config" "user.name" "t")
       (crew-test--git ,root "config" "user.email" "t@t")
       (with-temp-file (expand-file-name "check.sh" ,root)
         (insert "echo run >> " gate-test--count "\n"
                 "[ -f SKIP ] && exit 125\n"
                 "[ -f FAIL ] && exit 1\n"
                 "[ -f a ] && [ -f b ] && exit 1\n"
                 "exit 0\n"))
       (crew-test--git ,root "add" "check.sh")
       (crew-test--git ,root "commit" "-q" "-m" "check")
       (cl-letf (((symbol-function 'ordo-crew-gate--unit-state) (lambda (_) "active")))
         ,@body))))

(defun gate-test--branch (root branch file &optional content)
  "Branch BRANCH from main with FILE committed, back on main; return its sha."
  (crew-test--git root "checkout" "-q" "-b" branch "main")
  (make-directory (file-name-directory (expand-file-name file root)) t)
  (with-temp-file (expand-file-name file root) (insert (or content "x") "\n"))
  (crew-test--git root "add" file)
  (crew-test--git root "commit" "-q" "-m" (concat "add " file))
  (prog1 (crew-test--git-out root "rev-parse" "HEAD")
    (crew-test--git root "checkout" "-q" "main")))

(defun gate-test--item (root owner branch &optional ref)
  "A claimed item of OWNER on BRANCH in ROOT, with REF if given; return its id."
  (let ((id (ordo-crew-queue-create root "owner@my-app" :title "Work"
                                    :owner owner :branch branch :ref ref)))
    (ordo-crew-queue-claim root owner id)
    id))

(defun gate-test--ready (root branch file &optional content ref)
  "Branch BRANCH adds FILE; the checker closes the item for it.  Return its id.
The item has REF when it is given."
  (let* ((sha (gate-test--branch root branch file content))
         (id (gate-test--item root "check@my-app" branch ref)))
    (ordo-crew-queue-done
     root "check@my-app" id
     (format "ITEM %s | DONE | branch %s | sha %s | tests 1p/0f" id branch sha))
    id))

(defun gate-test--runs ()
  "How many times the check script has run."
  (with-temp-buffer
    (insert-file-contents gate-test--count)
    (count-lines (point-min) (point-max))))

(defun gate-test--bundle (root)
  "The newest item FROM `gate' in ROOT whose :gate has a STATE."
  (car (last (seq-filter (lambda (i) (and (equal (plist-get i :from) "gate")
                                          (ordo-crew-gate--prop i "STATE")))
                         (ordo-crew-queue-list root)))))

;;; Config

(ert-deftest gate-config-reads-the-profile-keys ()
  (gate-test--with-crew root
    (setq ordo-crew-profiles
          `(("app" :root ,root :check ("sh" "check.sh") :check-ignore ("docs/")
             :after-merge ("sh" "after.sh") :members ((:role "owner")))))
    (let ((cfg (ordo-crew-gate-config root)))
      (should (equal (plist-get cfg :check) '("sh" "check.sh")))
      (should (equal (plist-get cfg :check-ignore) '("docs/")))
      (should (equal (plist-get cfg :after-merge) '("sh" "after.sh")))
      (should (equal (plist-get cfg :remote) "origin"))
      (should (equal (plist-get cfg :trunk) "main")))))

(ert-deftest gate-config-is-nil-without-check ()
  (gate-test--with-crew root
    (setq ordo-crew-profiles `(("app" :root ,root :members ((:role "owner")))))
    (should-not (ordo-crew-gate-config root))
    (should-not (ordo-crew--gated-p root))))

(ert-deftest gate-config-a-profile-without-check-shares-the-gate ()
  (gate-test--with-crew root
    (push `("app-small" :root ,root :members ((:role "owner"))) ordo-crew-profiles)
    (should (equal (plist-get (ordo-crew-gate-config root) :check) '("sh" "check.sh")))))

(ert-deftest gate-two-profiles-with-different-checks-are-refused ()
  (gate-test--with-crew root
    (let (started)
      (setq ordo-crew-profiles
            `(("app" :root ,root :check ("a") :members ((:role "owner" :brief "Work.")))
              ("app-small" :root ,root :check ("b") :members ((:role "owner" :brief "Work.")))))
      (should-error (ordo-crew-gate-config root) :type 'user-error)
      (cl-letf (((symbol-function 'ordo-crew--start-member)
                 (lambda (&rest args) (push args started) nil))
                ((symbol-function 'ordo-crew--server-socket) (lambda () "/tmp/test-socket")))
        (should-error (ordo-crew-start-profile "app-small") :type 'user-error))
      (should-not started))))

;;; Readiness

(ert-deftest gate-ready-when-the-checker-closes-with-a-sha ()
  (gate-test--with-crew root
    (let* ((id (gate-test--ready root "b1" "x"))
           (item (ordo-crew-queue-get root id)))
      (should (equal (ordo-crew-gate--prop item "READY") (crew-test--git-out root "rev-parse" "b1")))
      (should (string-match-p "\\`[0-9]+\\'" (ordo-crew-gate--prop item "READY_AT"))))))

(ert-deftest gate-not-ready-without-a-real-sha-on-a-branch ()
  (gate-test--with-crew root
    (let* ((sha-a (gate-test--branch root "b1" "x"))
           (sha-b (gate-test--branch root "b2" "y"))
           (none (gate-test--item root "check@my-app" "b1"))
           (canceled (gate-test--item root "check@my-app" "b1"))
           (by-owner (gate-test--item root "owner@my-app" "b1"))
           (elsewhere (gate-test--item root "check@my-app" "b1"))
           (ids (list none canceled by-owner elsewhere)))
      (ordo-crew-queue-done root "check@my-app" none "sha none")
      (ordo-crew-queue-done root "check@my-app" canceled "sha none" t)
      (ordo-crew-queue-done root "owner@my-app" by-owner (format "sha %s" sha-a))
      ;; sha-b is on b2, not on the item's branch b1.
      (ordo-crew-queue-done root "check@my-app" elsewhere (format "sha %s" sha-b))
      (dolist (id ids)
        (should-not (ordo-crew-gate--prop (ordo-crew-queue-get root id) "READY"))))))

(ert-deftest gate-not-ready-when-already-on-trunk ()
  (gate-test--with-crew root
    (let* ((sha (gate-test--branch root "b1" "x"))
           (id (gate-test--item root "check@my-app" "b1")))
      (crew-test--git root "merge" "-q" "--ff-only" "b1")
      (ordo-crew-queue-done root "check@my-app" id (format "sha %s" sha))
      (should-not (ordo-crew-gate--prop (ordo-crew-queue-get root id) "READY")))))

(ert-deftest gate-no-readiness-without-a-gate ()
  (gate-test--with-crew root
    (setq ordo-crew-profiles
          `(("app" :root ,root :members ((:role "owner") (:role "check")))))
    (let ((id (gate-test--ready root "b1" "x")))
      (should-not (ordo-crew-gate--prop (ordo-crew-queue-get root id) "READY")))))

;;; Archive and record

(ert-deftest gate-archive-keeps-ready-work-until-it-lands ()
  (gate-test--with-crew root
    (let ((id (gate-test--ready root "b1" "x")))
      (crew-test--age root id 30)
      (should (= (ordo-crew-queue-archive root 7) 0))
      (ordo-crew-queue-record-gate root id '(("GATE_LANDED" . "abc1234")))
      (crew-test--age root id 30)
      (should (= (ordo-crew-queue-archive root 7) 1)))))

(ert-deftest gate-record-gate-sets-and-deletes ()
  (gate-test--with-crew root
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (ordo-crew-queue-record-gate root id '(("GATE_STATE" . "cut")) "cut from abc")
      (should (equal (ordo-crew-gate--prop (ordo-crew-queue-get root id) "STATE") "cut"))
      (ordo-crew-queue-record-gate root id '(("GATE_STATE" . nil)))
      (should-not (plist-get (ordo-crew-queue-get root id) :gate))
      (should (string-match-p "gate: cut from abc"
                              (string-join (plist-get (ordo-crew-queue-get root id) :log) "\n"))))))

;;; Cut and merge

(defun gate-test--cut-merge (root)
  "Cut a bundle now and advance it to its first run, which never finishes."
  (let ((id (ordo-crew-gate--cut root nil t))
        (ordo-crew-gate-runner (lambda (&rest _) 'process)))
    (ordo-crew-gate--advance root id)
    (ordo-crew-queue-get root id)))

(defun gate-test--busy (root)
  "Give ROOT's crew a PENDING item, so the crew is not stalled."
  (ordo-crew-queue-create root "human" :owner "owner@my-app" :title "other work"))

(ert-deftest gate-cut-waits-while-work-is-open ()
  ;; Three ready, the oldest for 12 minutes, and other work open: no cut.
  (gate-test--with-crew root
    (let ((ordo-crew-gate-max-wait-minutes 30) (now (current-time)))
      (gate-test--busy root)
      (dolist (b '("b1" "b2" "b3")) (gate-test--ready root b (concat b ".txt")))
      (should-not (ordo-crew-gate--cut root (time-add now (* 12 60)))))))

(ert-deftest gate-cut-at-the-bundle-size ()
  (gate-test--with-crew root
    (let ((ordo-crew-gate-max-wait-minutes 30))
      (gate-test--busy root)
      (dolist (b '("b1" "b2" "b3")) (gate-test--ready root b (concat b ".txt")))
      (should-not (ordo-crew-gate--cut root))
      (gate-test--ready root "b4" "b4.txt")
      (let ((id (ordo-crew-gate--cut root)))
        (should id)
        (should (= 4 (length (split-string
                              (ordo-crew-gate--prop (ordo-crew-queue-get root id) "ITEMS")))))))))

(ert-deftest gate-cut-at-the-maximum-wait ()
  ;; The age is the oldest item's, so a newer item does not restart the wait.
  (gate-test--with-crew root
    (let ((ordo-crew-gate-max-wait-minutes 30) (now (current-time)))
      (gate-test--busy root)
      (gate-test--ready root "b1" "x")
      (should-not (ordo-crew-gate--cut root (time-add now (* 29 60))))
      (should (ordo-crew-gate--cut root (time-add now (* 31 60)))))))

(ert-deftest gate-cut-when-the-crew-is-stalled ()
  ;; Two ready for a moment and nothing PENDING or ACTIVE: a bundle of two.
  (gate-test--with-crew root
    (let ((ordo-crew-gate-max-wait-minutes 30))
      (gate-test--ready root "b1" "b1.txt")
      (gate-test--ready root "b2" "b2.txt")
      (let ((id (ordo-crew-gate--cut root)))
        (should id)
        (should (= 2 (length (split-string
                              (ordo-crew-gate--prop (ordo-crew-queue-get root id) "ITEMS")))))))))

(ert-deftest gate-cut-now-ignores-the-rule ()
  (gate-test--with-crew root
    (let ((ordo-crew-gate-max-wait-minutes 30))
      (gate-test--busy root)
      (gate-test--ready root "b1" "x")
      (should-not (ordo-crew-gate--cut root))
      (should (ordo-crew-gate--cut root nil t)))))

(ert-deftest gate-one-open-bundle-per-crew ()
  (gate-test--with-crew root
    (gate-test--ready root "b1" "x")
    (should (ordo-crew-gate--cut root nil t))
    (gate-test--ready root "b2" "y")
    (should-not (ordo-crew-gate--cut root nil t))))

(ert-deftest gate-merges-in-closing-order-with-no-ff ()
  (gate-test--with-crew root
    (let* ((id1 (gate-test--ready root "b1" "x"))
           (id2 (gate-test--ready root "b2" "y"))
           (b (gate-test--cut-merge root))
           (tree (ordo-crew-gate--tree root)))
      (should (equal (split-string (ordo-crew-gate--prop b "ITEMS")) (list id1 id2)))
      (should (equal (crew-test--git-out tree "log" "--format=%s" "--first-parent" "-2")
                     "Merge branch 'b2'\nMerge branch 'b1'"))
      (should (equal (ordo-crew-gate--prop b "HEAD") (crew-test--git-out tree "rev-parse" "HEAD")))
      (should (equal (ordo-crew-gate--prop b "TRUNK") (crew-test--git-out root "rev-parse" "main")))
      (should (equal (ordo-crew-gate--prop b "STATE") "check"))
      (should (equal (plist-get b :owner) "human")))))

(ert-deftest gate-a-conflict-goes-back-and-leaves-the-bundle ()
  (gate-test--with-crew root
    (let* ((id1 (gate-test--ready root "b1" "x" "one"))
           (id2 (gate-test--ready root "b2" "x" "two"))
           (b (gate-test--cut-merge root))
           (back (car (ordo-crew-queue-list root "owner@my-app"))))
      (should (equal (split-string (ordo-crew-gate--prop b "ITEMS")) (list id1)))
      (should-not (ordo-crew-gate--prop (ordo-crew-queue-get root id2) "READY"))
      (should (equal (plist-get back :from) "gate"))
      (should (equal (plist-get back :branch) "b2"))
      (should (equal (plist-get back :ref) id2))
      (should (string-match-p "Rebase it onto main" (plist-get back :brief))))))

(ert-deftest gate-a-bundle-left-empty-closes ()
  (gate-test--with-crew root
    (gate-test--ready root "b1" "x" "one")
    (with-temp-file (expand-file-name "x" root) (insert "two\n"))
    (crew-test--git root "add" "x")
    (crew-test--git root "commit" "-q" "-m" "x on main")
    (should (equal (plist-get (gate-test--cut-merge root) :state) "CANCELED"))))

(ert-deftest gate-merges-the-checked-sha-not-the-branch-tip ()
  (gate-test--with-crew root
    (let ((sha (let ((id (gate-test--ready root "b1" "x")))
                 (ordo-crew-gate--prop (ordo-crew-queue-get root id) "READY"))))
      (crew-test--git root "checkout" "-q" "b1")
      (with-temp-file (expand-file-name "FAIL" root) (insert "x\n"))
      (crew-test--git root "add" "FAIL")
      (crew-test--git root "commit" "-q" "-m" "after the check")
      (crew-test--git root "checkout" "-q" "main")
      (crew-test--git root "branch" "-q" "-D" "b1")
      (gate-test--cut-merge root)
      (should (equal (crew-test--git-out (ordo-crew-gate--tree root) "rev-parse" "HEAD^2") sha)))))

(ert-deftest gate-never-writes-in-the-root-checkout ()
  (gate-test--with-crew root
    (gate-test--ready root "b1" "x")
    (let ((head (crew-test--git-out root "rev-parse" "HEAD")))
      (gate-test--cut-merge root)
      (should (equal (crew-test--git-out root "rev-parse" "HEAD") head))
      (should (equal (crew-test--git-out root "status" "--porcelain") "")))))

(ert-deftest gate-a-hand-back-over-the-return-limit-parks-on-the-human ()
  (gate-test--with-crew root
    (let* ((ordo-crew-max-returns 1)
           (id (gate-test--ready root "b1" "x")))
      (gate-test--item root "owner@my-app" "b1")
      (gate-test--item root "owner@my-app" "b1")
      (let* ((held (length (ordo-crew-queue-list root "owner@my-app")))
             (back (ordo-crew-queue-get root (ordo-crew-gate--hand-back root id "rejected" "Fix the tests."))))
        (should (equal (plist-get back :state) "PARKED"))
        (should (equal (plist-get back :owner) "human"))
        (should (string-match-p "Fix the tests" (or (plist-get back :question) "")))
        (should (= (length (ordo-crew-queue-list root "owner@my-app")) held))
        (should-not (ordo-crew-gate--prop (ordo-crew-queue-get root id) "READY"))))))

;;; Running the check

(defun gate-test--tick-bundle (root)
  "Tick ROOT's gate and return its newest bundle item."
  (ordo-crew-gate-tick root)
  (gate-test--bundle root))

(ert-deftest gate-wrapper-writes-output-and-exit ()
  (let ((dir (make-temp-file "run" t)))
    (gate-test--sync-run "u" dir (ordo-crew-gate--wrap '("sh" "-c" "echo hi; exit 3") dir) dir)
    (should (= (ordo-crew-gate--exit dir) 3))
    (should (string-match-p "hi" (ordo-crew-gate--tail dir)))))

(ert-deftest gate-unit-name-is-safe ()
  (should (equal (ordo-crew-gate--unit-name "/x/my.app/" "c-1209-101010-ab12" 2)
                 "ordo-gate-my_app-c-1209-101010-ab12-2")))

(ert-deftest gate-falls-back-to-a-process-without-systemd-run ()
  (cl-letf (((symbol-function 'executable-find)
             (lambda (p) (unless (equal p "systemd-run") "/bin/x"))))
    (should (eq (ordo-crew-gate--default-runner) #'ordo-crew-gate--process-run))))

(ert-deftest gate-green-bundle-awaits ()
  (gate-test--with-crew root
    (gate-test--ready root "b1" "x")
    (let ((b (gate-test--tick-bundle root)))
      (should (equal (ordo-crew-gate--prop b "STATE") "await"))
      (should (equal (plist-get b :state) "PARKED"))
      (should (= (gate-test--runs) 1)))))

(ert-deftest gate-exit-125-parks-without-bisect ()
  (gate-test--with-crew root
    (gate-test--ready root "b1" "SKIP")
    (gate-test--ready root "b2" "y")
    (let ((b (gate-test--tick-bundle root)))
      (should (equal (plist-get b :state) "PARKED"))
      (should (equal (ordo-crew-gate--prop b "STATE") "check"))
      (should (string-match-p "could not run (exit 125)" (plist-get b :question)))
      (should (= (gate-test--runs) 1)))))

(ert-deftest gate-a-missing-check-command-parks-and-blames-nobody ()
  (gate-test--with-crew root
    (setq ordo-crew-profiles
          `(("app" :root ,root :check ("./no-such-check")
             :members ((:role "owner") (:role "check")))))
    (gate-test--ready root "b1" "x")
    (should (equal (plist-get (gate-test--tick-bundle root) :state) "PARKED"))
    (should-not (seq-find (lambda (i) (equal (plist-get i :from) "gate"))
                          (ordo-crew-queue-list root "owner@my-app")))))

(ert-deftest gate-one-failing-branch-goes-back ()
  (gate-test--with-crew root
    (gate-test--ready root "b1" "FAIL")
    (let* ((b (gate-test--tick-bundle root))
           (back (car (ordo-crew-queue-list root "owner@my-app"))))
      (should (equal (plist-get b :state) "CANCELED"))
      (should (equal (plist-get back :branch) "b1"))
      (should (string-match-p "Last 40 lines" (plist-get back :brief)))
      (should (= (gate-test--runs) 1)))))

(ert-deftest gate-check-ignore-passes-without-a-run ()
  (gate-test--with-crew root
    (setq ordo-crew-profiles
          `(("app" :root ,root :check ("sh" "check.sh") :check-ignore ("docs/")
             :members ((:role "owner") (:role "check")))))
    (gate-test--ready root "b1" "docs/n.md")
    (should (equal (ordo-crew-gate--prop (gate-test--tick-bundle root) "STATE") "await"))
    (should (= (gate-test--runs) 0))))

(ert-deftest gate-a-run-result-is-cached ()
  (gate-test--with-crew root
    (let* ((id (gate-test--ready root "b1" "FAIL"))
           (key (ordo-crew-gate--cache-key
                 '("sh" "check.sh") (ordo-crew--git-out root "rev-parse" "main")
                 (list (ordo-crew-gate--prop (ordo-crew-queue-get root id) "READY")))))
      (gate-test--tick-bundle root)
      (should (= (ordo-crew-gate--cache-get root key) 1)))))

(ert-deftest gate-a-cached-failure-hands-back-the-runs-own-tail ()
  (gate-test--with-crew root
    (let* ((sha (let ((id (gate-test--ready root "b1" "FAIL")))
                  (ordo-crew-gate--prop (ordo-crew-queue-get root id) "READY")))
           (first (gate-test--tick-bundle root))
           (run-dir (ordo-crew-gate--run-dir root (plist-get first :id) 2)))
      (should (= (gate-test--runs) 1))
      (with-temp-file (expand-file-name "output" run-dir) (insert "ORIGINAL-TAIL\n"))
      (let ((id (gate-test--item root "check@my-app" "b1")))
        (ordo-crew-queue-done root "check@my-app" id (format "sha %s" sha)))
      (let* ((second (gate-test--tick-bundle root))
             (back (seq-find (lambda (i) (string-match-p "ORIGINAL-TAIL" (or (plist-get i :brief) "")))
                             (ordo-crew-queue-list root "owner@my-app"))))
        (should-not (equal (plist-get second :id) (plist-get first :id)))
        (should (= (gate-test--runs) 1))
        (should back)
        (string-match "Full log: \\(.*\\)\\'" (plist-get back :brief))
        (should (file-exists-p (match-string 1 (plist-get back :brief))))))))

(ert-deftest gate-an-unreadable-exit-file-is-not-a-pass ()
  (dolist (junk '("" "oops\n" "-3\n"))
    (gate-test--with-crew root
      (gate-test--ready root "b1" "x")
      (let ((ordo-crew-gate-runner
             (lambda (_u _d _a run-dir)
               (with-temp-file (expand-file-name "exit" run-dir) (insert junk))
               'process)))
        (let ((b (gate-test--tick-bundle root)))
          (should (equal (plist-get b :state) "PARKED"))
          (should (string-match-p "could not run" (plist-get b :question)))
          (should (equal (ordo-crew-gate--prop b "STATE") "check")))))))

(ert-deftest gate-cache-hit-skips-the-run ()
  (gate-test--with-crew root
    (let* ((id (gate-test--ready root "b1" "x"))
           (key (ordo-crew-gate--cache-key
                 '("sh" "check.sh") (ordo-crew--git-out root "rev-parse" "main")
                 (list (ordo-crew-gate--prop (ordo-crew-queue-get root id) "READY")))))
      (ordo-crew-gate--cache-put root key 0)
      (should (equal (ordo-crew-gate--prop (gate-test--tick-bundle root) "STATE") "await"))
      (should (= (gate-test--runs) 0)))))

(ert-deftest gate-125-is-never-cached ()
  (gate-test--with-crew root
    (ordo-crew-gate--cache-put root "k" 125)
    (should-not (ordo-crew-gate--cache-get root "k"))
    (ordo-crew-gate--cache-put root "k" 1)
    (should (= (ordo-crew-gate--cache-get root "k") 1))))

(ert-deftest gate-cache-key-sorts-shas ()
  (should (equal (ordo-crew-gate--cache-key '("make" "test") "t" '("b" "a"))
                 "(\"make\" \"test\") t a b")))

;;; Bisect

(ert-deftest gate-bisect-reads-the-first-bad-commit ()
  (let ((dir (make-temp-file "run" t)))
    (with-temp-file (expand-file-name "output" dir)
      (insert "Bisecting: 0 revisions left to test after this (roughly 0 steps)\n"
              "0a1b2c3d4e5f60718293a4b5c6d7e8f901234567 is the first bad commit\n"
              "commit 0a1b2c3d4e5f60718293a4b5c6d7e8f901234567\n"))
    (should (equal (ordo-crew-gate--first-bad dir) "0a1b2c3d4e5f60718293a4b5c6d7e8f901234567"))
    (with-temp-file (expand-file-name "output" dir)
      (insert "There are only 'skip'ped commits left to test.\n"))
    (should-not (ordo-crew-gate--first-bad dir))))

(ert-deftest gate-bisect-finds-the-failing-branch ()
  (gate-test--with-crew root
    (let* ((id1 (gate-test--ready root "b1" "x"))
           (id2 (gate-test--ready root "b2" "FAIL"))
           (id3 (gate-test--ready root "b3" "z"))
           (b (gate-test--tick-bundle root))
           (back (car (ordo-crew-queue-list root "owner@my-app"))))
      (should (equal (plist-get back :branch) "b2"))
      (should (string-match-p "Last 40 lines" (plist-get back :brief)))
      (should (equal (split-string (ordo-crew-gate--prop b "ITEMS")) (list id1 id3)))
      (should (equal (ordo-crew-gate--prop b "STATE") "await"))
      (should-not (ordo-crew-gate--prop b "CULPRIT"))
      (should-not (ordo-crew-gate--prop (ordo-crew-queue-get root id2) "READY"))
      (should-not (file-exists-p (expand-file-name "BISECT_LOG"
                                                   (crew-test--git-out (ordo-crew-gate--tree root)
                                                                       "rev-parse" "--absolute-git-dir")))))))

(ert-deftest gate-bisect-a-first-merged-culprit-goes-back-without-an-alone-run ()
  (gate-test--with-crew root
    (let* ((id1 (gate-test--ready root "b1" "FAIL"))
           (id2 (gate-test--ready root "b2" "y"))
           (b (gate-test--tick-bundle root)))
      (should (equal (plist-get (car (ordo-crew-queue-list root "owner@my-app")) :branch) "b1"))
      (should (equal (split-string (ordo-crew-gate--prop b "ITEMS")) (list id2)))
      (should (equal (ordo-crew-gate--prop b "STATE") "await"))
      (should-not (ordo-crew-gate--prop (ordo-crew-queue-get root id1) "READY"))
      ;; bundle, trunk, bisect (one merge tested), re-cut bundle: no alone run
      (should (= (gate-test--runs) 4)))))

(ert-deftest gate-trunk-green-is-checked-once-per-trunk ()
  (gate-test--with-crew root
    (let* ((trunk (crew-test--git-out root "rev-parse" "main"))
           (id1 (gate-test--ready root "b1" "x"))
           (_ (gate-test--ready root "b2" "FAIL"))
           (first (gate-test--tick-bundle root))
           (first-runs (gate-test--runs)))
      (should (eql (ordo-crew-gate--cache-get root (ordo-crew-gate--cache-key '("sh" "check.sh") trunk nil)) 0))
      ;; bundle, trunk, bisect, alone, re-cut bundle
      (should (= first-runs 5))
      (ordo-crew-queue-record-gate root id1 '(("GATE_LANDED" . "abc1234")))
      (ordo-crew-queue-done root "human" (plist-get first :id) "rejected" t)
      (gate-test--ready root "b3" "y")
      (gate-test--ready root "b4" "FAIL" "again")
      (let ((second (gate-test--tick-bundle root)))
        (should-not (equal (plist-get second :id) (plist-get first :id)))
        (should (equal (ordo-crew-gate--prop second "STATE") "await"))
        ;; bundle, bisect, alone, re-cut bundle: no trunk run
        (should (= (- (gate-test--runs) first-runs) 4))))))

(ert-deftest gate-broken-trunk-parks-and-blames-nobody ()
  (gate-test--with-crew root
    (gate-test--ready root "b1" "x")
    (gate-test--ready root "b2" "y")
    (with-temp-file (expand-file-name "FAIL" root) (insert "x\n"))
    (crew-test--git root "add" "FAIL")
    (crew-test--git root "commit" "-q" "-m" "break main")
    (let ((b (gate-test--tick-bundle root)))
      (should (equal (plist-get b :state) "PARKED"))
      (should (string-match-p "\\`Trunk [0-9a-f]\\{7\\} fails the check on its own, so no branch is to blame\\. (1) run it again; (2) reject the bundle\\'"
                              (plist-get b :question)))
      (should (= (gate-test--runs) 2))
      (should-not (seq-find (lambda (i) (equal (plist-get i :from) "gate"))
                            (ordo-crew-queue-list root "owner@my-app"))))))

(ert-deftest gate-a-combined-failure-parks-with-both-branches ()
  (gate-test--with-crew root
    (gate-test--ready root "b1" "a")
    (gate-test--ready root "b2" "b")
    (let* ((b (gate-test--tick-bundle root))
           (q (plist-get b :question)))
      (should (equal (plist-get b :state) "PARKED"))
      (should (equal q "The check fails only with b2 merged after b1: they fail together. (1) run it again; (2) reject the bundle"))
      (should-not (seq-find (lambda (i) (equal (plist-get i :from) "gate"))
                            (ordo-crew-queue-list root "owner@my-app"))))))

(ert-deftest gate-bisect-maps-could-not-run-to-skip ()
  (gate-test--with-crew root
    (gate-test--ready root "b1" "x")
    (gate-test--ready root "b2" "y")
    (gate-test--ready root "b3" "z")
    (let* ((b (gate-test--cut-merge root))
           (tree (ordo-crew-gate--tree root))
           (head (ordo-crew-gate--prop b "HEAD"))
           (dir (make-temp-file "run" t)))
      (gate-test--sync-run "u" tree
                           (ordo-crew-gate--bisect-argv head (ordo-crew-gate--prop b "TRUNK")
                                                        '("sh" "-c" "exit 127"))
                           dir)
      (should-not (ordo-crew-gate--first-bad dir))
      (should (equal (crew-test--git-out tree "rev-parse" "HEAD") head))
      (should (equal (crew-test--git-out tree "status" "--porcelain") "")))))

(ert-deftest gate-an-inconclusive-bisect-parks-with-the-tail ()
  (gate-test--with-crew root
    (gate-test--ready root "b1" "x")
    (gate-test--ready root "b2" "FAIL")
    (let* ((ordo-crew-gate-runner
            (lambda (u d argv run-dir)
              (if (member "ordo-gate-bisect" argv)
                  (gate-test--sync-run
                   u d (ordo-crew-gate--wrap '("sh" "-c" "echo BISECT-TAIL; exit 2") run-dir)
                   run-dir)
                (gate-test--sync-run u d argv run-dir))))
           (b (gate-test--tick-bundle root)))
      (should (equal (plist-get b :state) "PARKED"))
      (should (equal (ordo-crew-gate--prop b "STATE") "bisect"))
      (should (string-match-p "BISECT-TAIL" (plist-get b :question)))
      (should (string-match-p "(1) run it again; (2) reject the bundle" (plist-get b :question)))
      (should-not (seq-find (lambda (i) (equal (plist-get i :from) "gate"))
                            (ordo-crew-queue-list root "owner@my-app"))))))

;;; Await, decide, land

(defun gate-test--bare (root)
  "Clone ROOT bare, add the clone as ROOT's `origin', fetch it; return its directory."
  (let ((bare (make-temp-file "gate-bare" t)))
    (crew-test--git root "clone" "-q" "--bare" root bare)
    (crew-test--git root "remote" "add" "origin" bare)
    (crew-test--git root "fetch" "-q" "origin")
    bare))

(defun gate-test--await (root)
  "Ready branch b1 and tick ROOT's gate to a green bundle; return the bundle."
  (gate-test--ready root "b1" "x")
  (let ((b (gate-test--tick-bundle root)))
    (should (equal (ordo-crew-gate--prop b "STATE") "await"))
    b))

(ert-deftest gate-await-summary-lists-the-work ()
  (gate-test--with-crew root
    (let* ((b (gate-test--await root))
           (title1 (plist-get (ordo-crew-queue-get
                               root (car (split-string (ordo-crew-gate--prop b "ITEMS"))))
                              :title))
           (text (with-temp-buffer (insert-file-contents (plist-get b :evidence)) (buffer-string))))
      (should (file-name-absolute-p (plist-get b :evidence)))
      (should (string-match-p (regexp-quote title1) text))
      (should (string-match-p "| DONE | branch b1 | sha " text))
      (should (string-match-p "1 file changed" text))
      (should (string-match-p "Check: exit 0" text))
      (should (string-match-p (regexp-quote (format "Bundle %s: 1 items onto main, check passed. Land it? (1) approve; (2) reject"
                                                    (plist-get b :id)))
                              (plist-get b :question))))))

(ert-deftest gate-approve-pushes-and-closes ()
  (gate-test--with-crew root
    (let* ((bare (gate-test--bare root))
           (b (gate-test--await root))
           (bid (plist-get b :id))
           (id1 (ordo-crew-gate--prop b "ITEMS"))
           (head (ordo-crew-gate--prop b "HEAD")))
      (ordo-crew-queue-decide root bid "1 — approve")
      (should (equal (crew-test--git-out bare "rev-parse" "main") head))
      (should (equal (plist-get (ordo-crew-queue-get root bid) :state) "DONE"))
      (should (equal (ordo-crew-gate--prop (ordo-crew-queue-get root id1) "LANDED") head))
      (should (= (gate-test--runs) 1)))))

;; A builder's next item is often stacked on the one that lands; untold, it
;; stays idle.
(ert-deftest gate-landing-tells-each-builder-once ()
  (gate-test--with-crew root
    (gate-test--bare root)
    (let* ((b (gate-test--await root))
           (told nil))
      (cl-letf (((symbol-function 'ordo-crew--notify)
                 (lambda (member _root text &optional _urgent) (push (cons member text) told))))
        (ordo-crew-queue-decide root (plist-get b :id) "1 — approve"))
      (setq told (seq-filter (lambda (n) (string-prefix-p "Landed on main" (cdr n))) told))
      (should (equal (mapcar #'car told) '("owner@my-app")))
      (should (string-match-p
               (format "at %s: b1\\." (substring (ordo-crew-gate--prop b "HEAD") 0 7))
               (cdar told))))))

(ert-deftest gate-reject-hands-the-items-back ()
  (gate-test--with-crew root
    (let* ((b (gate-test--await root))
           (bid (plist-get b :id))
           (id1 (ordo-crew-gate--prop b "ITEMS")))
      (ordo-crew-queue-decide root bid "2 — reject, the names are wrong")
      (let ((back (car (ordo-crew-queue-list root "owner@my-app"))))
        (should (equal (plist-get (ordo-crew-queue-get root bid) :state) "CANCELED"))
        (should-not (ordo-crew-gate--prop (ordo-crew-queue-get root id1) "READY"))
        (should-not (ordo-crew-gate--waiting root))
        (should (equal (plist-get back :ref) id1))
        (should (string-match-p "the names are wrong" (plist-get back :brief)))))))

(ert-deftest gate-a-moved-trunk-re-cuts-and-asks-again ()
  (gate-test--with-crew root
    (let* ((bare (gate-test--bare root))
           (b (gate-test--await root))
           (bid (plist-get b :id))
           (other (expand-file-name "other" (make-temp-file "gate-other" t))))
      (crew-test--git root "clone" "-q" bare other)
      (with-temp-file (expand-file-name "m" other) (insert "m\n"))
      (crew-test--git other "add" "m")
      (crew-test--git other "commit" "-q" "-m" "m")
      (crew-test--git other "push" "-q" "origin" "main")
      (let ((moved (crew-test--git-out other "rev-parse" "HEAD")))
        (ordo-crew-queue-decide root bid "1")
        (let ((b (ordo-crew-queue-get root bid)))
          (should (equal (crew-test--git-out bare "rev-parse" "main") moved))
          (should (equal (ordo-crew-gate--prop b "TRUNK") moved))
          (should (equal (ordo-crew-gate--prop b "STATE") "await"))
          (should (equal (plist-get b :state) "PARKED")))))))

(ert-deftest gate-a-refused-push-leaves-a-branch-and-one-command ()
  (gate-test--with-crew root
    (let* ((bare (gate-test--bare root))
           (trunk (crew-test--git-out bare "rev-parse" "main"))
           (hook (expand-file-name "hooks/pre-receive" bare))
           (b (gate-test--await root))
           (bid (plist-get b :id))
           (head (ordo-crew-gate--prop b "HEAD")))
      (with-temp-file hook (insert "#!/bin/sh\nexit 1\n"))
      (set-file-modes hook #o755)
      (ordo-crew-queue-decide root bid "1")
      (let ((b (ordo-crew-queue-get root bid)))
        (should (equal (crew-test--git-out root "rev-parse" (format "gate/%s" bid)) head))
        (should (string-match-p (regexp-quote (format "git push origin gate/%s:main" bid))
                                (plist-get b :question)))
        (should (string-match-p "(1) I landed it; (2) reject the bundle\\'" (plist-get b :question)))
        (should (equal (crew-test--git-out bare "rev-parse" "main") trunk))))))

(ert-deftest gate-no-remote-lands-locally-only ()
  (gate-test--with-crew root
    (let* ((b (gate-test--await root))
           (bid (plist-get b :id)))
      (ordo-crew-queue-decide root bid "1")
      (should (string-match-p (regexp-quote (format "git merge --ff-only gate/%s" bid))
                              (plist-get (ordo-crew-queue-get root bid) :question)))
      (ordo-crew-queue-decide root bid "1 — I landed it")
      (should (string-match-p "\\`Not landed yet\\." (plist-get (ordo-crew-queue-get root bid) :question)))
      (crew-test--git root "merge" "-q" "--ff-only" (format "gate/%s" bid))
      (ordo-crew-queue-decide root bid "1 — I landed it")
      (should (equal (plist-get (ordo-crew-queue-get root bid) :state) "DONE")))))

(defun gate-test--after-script (root)
  "Commit after.sh in ROOT: it writes its arguments to landed.txt and commits that."
  (with-temp-file (expand-file-name "after.sh" root)
    (insert "echo \"$@\" > landed.txt\n"
            "git add landed.txt && git commit -q -m landed\n"
            "[ -f AFTER-FAIL ] && exit 3\nexit 0\n"))
  (crew-test--git root "add" "after.sh")
  (crew-test--git root "commit" "-q" "-m" "after"))

(ert-deftest gate-after-merge-commits-become-the-next-bundle ()
  (gate-test--with-crew root
    (setq ordo-crew-profiles
          `(("app" :root ,root :check ("sh" "check.sh") :after-merge ("sh" "after.sh")
             :members ((:role "owner") (:role "check")))))
    (gate-test--after-script root)
    (let* ((bare (gate-test--bare root))
           (b (gate-test--await root))
           (bid (plist-get b :id))
           (id1 (ordo-crew-gate--prop b "ITEMS"))
           (head (ordo-crew-gate--prop b "HEAD")))
      (ordo-crew-queue-decide root bid "1")
      (let ((next (seq-find (lambda (i) (equal (plist-get i :title) (format "After-merge commits of %s" bid)))
                            (ordo-crew-queue-list root))))
        (should (equal (plist-get (ordo-crew-queue-get root bid) :state) "DONE"))
        (should (equal (crew-test--git-out root "show" (format "gate/after-%s:landed.txt" bid)) id1))
        (should (equal (ordo-crew-gate--prop next "READY")
                       (crew-test--git-out root "rev-parse" (format "gate/after-%s" bid))))
        (should (equal (plist-get next :state) "DONE"))
        (should (equal (mapcar (lambda (i) (plist-get i :id)) (ordo-crew-gate--waiting root))
                       (list (plist-get next :id))))
        (should (equal (crew-test--git-out bare "rev-parse" "main") head))))))

(ert-deftest gate-a-failing-after-merge-parks-and-closes-on-request ()
  (gate-test--with-crew root
    (setq ordo-crew-profiles
          `(("app" :root ,root :check ("sh" "check.sh") :after-merge ("sh" "after.sh")
             :members ((:role "owner") (:role "check")))))
    (gate-test--after-script root)
    (with-temp-file (expand-file-name "AFTER-FAIL" root) (insert "x\n"))
    (crew-test--git root "add" "AFTER-FAIL")
    (crew-test--git root "commit" "-q" "-m" "after fails")
    (gate-test--bare root)
    (let* ((b (gate-test--await root))
           (bid (plist-get b :id)))
      (ordo-crew-queue-decide root bid "1")
      (let ((b (ordo-crew-queue-get root bid)))
        (should (equal (plist-get b :state) "PARKED"))
        (should (string-match-p "\\`The after-merge command failed (exit 3)\\." (plist-get b :question)))
        (should (string-match-p "(1) run it again; (2) close the bundle\\'" (plist-get b :question)))
        (should (crew-test--git-out root "rev-parse" (format "gate/after-%s" bid))))
      (ordo-crew-queue-decide root bid "1")
      (should (equal (plist-get (ordo-crew-queue-get root bid) :state) "PARKED"))
      (should (= (length (seq-filter (lambda (i) (equal (plist-get i :title)
                                                        (format "After-merge commits of %s" bid)))
                                     (ordo-crew-queue-list root)))
                 1))
      (ordo-crew-queue-decide root bid "close")
      (should (equal (plist-get (ordo-crew-queue-get root bid) :state) "DONE")))))

(ert-deftest gate-a-hand-back-to-the-gate-parks-on-the-human ()
  (gate-test--with-crew root
    (setq ordo-crew-profiles
          `(("app" :root ,root :check ("sh" "check.sh") :after-merge ("sh" "after.sh")
             :members ((:role "owner") (:role "check")))))
    (gate-test--after-script root)
    (gate-test--bare root)
    (let ((bid (plist-get (gate-test--await root) :id)))
      (ordo-crew-queue-decide root bid "1")
      (let* ((after (plist-get (car (ordo-crew-gate--waiting root)) :id))
             (second (gate-test--tick-bundle root)))
        (should after)
        (should (equal (ordo-crew-gate--prop second "ITEMS") after))
        (ordo-crew-queue-decide root (plist-get second :id) "2 — reject")
        (let ((back (seq-find (lambda (i) (equal (plist-get i :ref) after))
                              (ordo-crew-queue-list root))))
          (should (equal (plist-get back :state) "PARKED"))
          (should (equal (plist-get back :owner) "human"))
          (should-not (string-empty-p (or (plist-get back :question) "")))
          (should-not (seq-find (lambda (i) (and (equal (plist-get i :owner) "gate")
                                                 (member (plist-get i :state) ordo-crew--open-states)))
                                (ordo-crew-queue-list root))))))))

(ert-deftest gate-land-leaves-the-human-checkout-alone ()
  (gate-test--with-crew root
    (let* ((bare (gate-test--bare root))
           (b (gate-test--await root))
           (bid (plist-get b :id))
           (trunk (crew-test--git-out root "rev-parse" "main")))
      (with-temp-file (expand-file-name "check.sh" root) (insert "exit 0\n"))
      (ordo-crew-queue-decide root bid "1")
      (should (equal (crew-test--git-out bare "rev-parse" "main") (ordo-crew-gate--prop b "HEAD")))
      (should (equal (crew-test--git-out root "rev-parse" "main") trunk))
      (should (equal (crew-test--git-out root "status" "--porcelain") "M check.sh")))))

(ert-deftest gate-git-never-prompts ()
  (gate-test--with-crew root
    (should (equal (cdr (ordo-crew-gate--git root "-c" "alias.p=!echo $GIT_TERMINAL_PROMPT" "p")) "0"))))

(ert-deftest gate-an-unclear-decision-asks-again ()
  (gate-test--with-crew root
    (let ((bid (plist-get (gate-test--await root) :id)))
      (ordo-crew-queue-decide root bid "maybe later")
      (let ((b (ordo-crew-queue-get root bid)))
        (should (equal (plist-get b :state) "PARKED"))
        (should (equal (ordo-crew-gate--prop b "STATE") "await"))
        (should (string-match-p "\\`Not understood: maybe later\\. Bundle " (plist-get b :question)))))))

(ert-deftest gate-choice-reads-numbers-and-words ()
  (should (eql (ordo-crew-gate--choice "1 — approve") 1))
  (should (eql (ordo-crew-gate--choice "2") 2))
  (should (eql (ordo-crew-gate--choice "Approve it") 1))
  (should (eql (ordo-crew-gate--choice "landed") 1))
  (should (eql (ordo-crew-gate--choice "RETRY") 1))
  (should (eql (ordo-crew-gate--choice "close it") 2))
  (should (eql (ordo-crew-gate--choice "reject") 2))
  (should-not (ordo-crew-gate--choice "12"))
  (should-not (ordo-crew-gate--choice "maybe")))

(ert-deftest gate-run-it-again-does-not-reuse-the-cached-result ()
  (gate-test--with-crew root
    (gate-test--ready root "b1" "x")
    (gate-test--ready root "b2" "y")
    (with-temp-file (expand-file-name "FAIL" root) (insert "x\n"))
    (crew-test--git root "add" "FAIL")
    (crew-test--git root "commit" "-q" "-m" "break main")
    (let ((b (gate-test--tick-bundle root)))
      (should (= (gate-test--runs) 2))
      (ordo-crew-queue-decide root (plist-get b :id) "1 — run it again")
      (let ((b (ordo-crew-queue-get root (plist-get b :id))))
        (should (= (gate-test--runs) 3))
        (should (equal (plist-get b :state) "PARKED"))
        (should (string-match-p "\\`Trunk [0-9a-f]\\{7\\} fails the check on its own" (plist-get b :question)))))))

(ert-deftest gate-an-unchanged-bundle-is-not-checked-twice ()
  (gate-test--with-crew root
    (let* ((b (gate-test--await root))
           (id1 (ordo-crew-gate--prop b "ITEMS"))
           (sha (ordo-crew-gate--prop (ordo-crew-queue-get root id1) "READY")))
      (should (= (gate-test--runs) 1))
      (ordo-crew-queue-decide root (plist-get b :id) "2")
      (let* ((back (plist-get (car (ordo-crew-queue-list root "owner@my-app")) :id))
             (_ (ordo-crew-queue-claim root "owner@my-app" back))
             (checking (ordo-crew-queue-handoff root "owner@my-app" back "check@my-app" "same work")))
        (ordo-crew-queue-claim root "check@my-app" checking)
        (ordo-crew-queue-done root "check@my-app" checking
                              (format "ITEM %s | DONE | branch b1 | sha %s | tests 1p/0f" checking sha))
        (let ((second (gate-test--tick-bundle root)))
          (should-not (equal (plist-get second :id) (plist-get b :id)))
          (should (equal (ordo-crew-gate--prop second "STATE") "await"))
          (should (= (gate-test--runs) 1))
          (should (string-match-p "Check: cached"
                                  (with-temp-buffer (insert-file-contents (plist-get second :evidence))
                                                    (buffer-string)))))))))

;;; The watch and restarts

(defun gate-test--noop-run (_unit _dir _argv _run-dir)
  "A runner that starts nothing and reports a systemd unit."
  'systemd)

(ert-deftest gate-the-watch-ticks-gated-crews-only ()
  (gate-test--with-crew root
    (let ((other (make-temp-file "gate-other" t))
          (ordo-crew-archive-days nil)
          ticked)
      (cl-letf (((symbol-function 'ordo-crew--running-roots) (lambda () (list root other)))
                ((symbol-function 'ordo-crew--ensure-rule-review) #'ignore)
                ((symbol-function 'ordo-crew-gate-tick) (lambda (r &rest _) (push r ticked))))
        (ordo-crew--watch))
      (should (equal ticked (list root))))))

(ert-deftest gate-a-tick-over-a-hand-edited-queue-changes-nothing ()
  (gate-test--with-crew root
    (let ((ordo-crew-archive-days nil)
          (file (ordo-crew-queue-file root)))
      ;; Ready work and a quiet crew: this tick would cut a bundle.
      (gate-test--ready root "b1" "x")
      (with-current-buffer (find-file-noselect file)
        (goto-char (point-max))
        (insert "\nhand edit\n"))
      (cl-letf (((symbol-function 'ordo-crew--running-roots) (lambda () (list root)))
                ((symbol-function 'ordo-crew--ensure-rule-review) #'ignore))
        (ordo-crew--watch)
        (with-current-buffer (find-buffer-visiting file)
          (should (buffer-modified-p))
          (should (string-match-p "hand edit" (buffer-string)))
          (save-buffer))
        (should-not (gate-test--bundle root))
        ;; Saved, the same tick writes: the edit survives it.
        (ordo-crew--watch))
      (should (gate-test--bundle root))
      (should (string-match-p "hand edit" (with-temp-buffer (insert-file-contents file)
                                                            (buffer-string)))))))

(ert-deftest gate-resumes-a-systemd-run-after-a-restart ()
  (gate-test--with-crew root
    (let ((ordo-crew-gate-runner #'gate-test--noop-run))
      (gate-test--ready root "b1" "x")
      (gate-test--tick-bundle root)
      (should (equal (ordo-crew-gate--prop (gate-test--bundle root) "STATE") "check"))
      (let ((run (ordo-crew-gate--prop (gate-test--bundle root) "RUN")))
        (ordo-crew-gate-tick root)
        (should (equal (ordo-crew-gate--prop (gate-test--bundle root) "RUN") run)))
      (should (equal (ordo-crew-gate--prop (gate-test--bundle root) "STATE") "check"))
      (let ((run-dir (ordo-crew-gate--run-dir
                  root (plist-get (gate-test--bundle root) :id)
                  (ordo-crew-gate--prop (gate-test--bundle root) "RUN"))))
        (write-region "0\n" nil (expand-file-name "exit" run-dir)))
      (ordo-crew-gate-tick root)
      (should (equal (ordo-crew-gate--prop (gate-test--bundle root) "STATE") "await")))))

(ert-deftest gate-a-process-run-lost-to-a-restart-parks ()
  (gate-test--with-crew root
    (let ((ordo-crew-gate-runner (lambda (&rest _) 'process)))
      (gate-test--ready root "b1" "x")
      (gate-test--tick-bundle root)
      (clrhash ordo-crew-gate--processes)
      (ordo-crew-gate-tick root)
      (let ((b (gate-test--bundle root)))
        (should (equal (plist-get b :state) "PARKED"))
        (should-not (equal (ordo-crew-gate--prop b "STATE") "await"))
        (should (string-match-p "did not survive a restart" (plist-get b :question)))
        (should (string-match-p "(1) run it again; (2) reject the bundle" (plist-get b :question))))
      ;; A live process is left alone.
      (should (= (gate-test--runs) 0)))))

(ert-deftest gate-run-it-again-after-a-lost-process-run ()
  (gate-test--with-crew root
    (let ((ordo-crew-gate-runner (lambda (&rest _) 'process)))
      (gate-test--ready root "b1" "x")
      (gate-test--tick-bundle root)
      (clrhash ordo-crew-gate--processes)
      (ordo-crew-gate-tick root)
      (let ((run (string-to-number (ordo-crew-gate--prop (gate-test--bundle root) "RUN")))
            (ordo-crew-gate-runner #'gate-test--sync-run))
        (ordo-crew-queue-decide root (plist-get (gate-test--bundle root) :id) "1 — run it again")
        (should (equal (ordo-crew-gate--prop (gate-test--bundle root) "RUN")
                       (number-to-string (1+ run)))))
      (should (equal (ordo-crew-gate--prop (gate-test--bundle root) "STATE") "await")))))

(ert-deftest gate-resumes-a-landing-cut-short ()
  (gate-test--with-crew root
    (let* ((bare (gate-test--bare root))
           (b (gate-test--await root))
           (bid (plist-get b :id))
           (head (ordo-crew-gate--prop b "HEAD")))
      ;; The crash: approval recorded, landing never ran.
      (cl-letf (((symbol-function 'ordo-crew-gate--advance) #'ignore))
        (ordo-crew-queue-decide root bid "1 — approve"))
      (should (equal (ordo-crew-gate--prop (ordo-crew-queue-get root bid) "STATE") "land"))
      (ordo-crew-gate-tick root)
      (should (equal (plist-get (ordo-crew-queue-get root bid) :state) "DONE"))
      (should (equal (crew-test--git-out bare "rev-parse" "main") head))
      ;; Ticking again after the push does not push twice.
      (ordo-crew-gate-tick root))))

;;; Fix wave

(ert-deftest gate-a-decision-taken-before-the-gate-loaded-acts-on-the-next-tick ()
  (dolist (case '(("1 — approve" "DONE") ("2 — reject" "CANCELED")))
    (gate-test--with-crew root
      (let* ((bare (gate-test--bare root))
             (b (gate-test--await root))
             (bid (plist-get b :id)))
        ;; The gate was not loaded when the human decided.
        (let ((ordo-crew-changed-hook nil))
          (ordo-crew-queue-decide root bid (car case)))
        (should (equal (ordo-crew-gate--prop (ordo-crew-queue-get root bid) "STATE") "await"))
        (ordo-crew-gate-tick root)
        (should (equal (plist-get (ordo-crew-queue-get root bid) :state) (cadr case)))
        (when (equal (cadr case) "DONE")
          (should (equal (crew-test--git-out bare "rev-parse" "main")
                         (ordo-crew-gate--prop b "HEAD"))))))))

(ert-deftest gate-a-stale-decision-is-never-acted-on-again ()
  (gate-test--with-crew root
    (let ((bid (plist-get (gate-test--await root) :id)))
      (let ((ordo-crew-changed-hook nil))
        (ordo-crew-queue-decide root bid "1 — approve"))
      ;; The gate moved on after that answer, then stopped short of parking.
      (ordo-crew-queue-record-gate root bid nil "the check passed")
      (ordo-crew-gate-tick root)
      (let ((b (ordo-crew-queue-get root bid)))
        (should (equal (ordo-crew-gate--prop b "STATE") "await"))
        (should (equal (plist-get b :state) "PARKED"))))))

(ert-deftest gate-the-crew-hands-queue-changes-to-the-gate-when-it-is-not-loaded ()
  (gate-test--with-crew root
    (let ((ordo-crew-changed-hook (default-toplevel-value 'ordo-crew-changed-hook)))
      (should-not (memq #'ordo-crew-gate--on-change ordo-crew-changed-hook))
      (let* ((orig (symbol-function 'require))
             (required nil)
             (id (cl-letf (((symbol-function 'require)
                            (lambda (feature &rest args)
                              (push feature required)
                              (apply orig feature args))))
                   (gate-test--ready root "b1" "x")))
             (item (ordo-crew-queue-get root id)))
        (should (memq 'ordo-crew-gate required))
        (should (ordo-crew-gate--prop item "READY"))
        (should (= 1 (seq-count (lambda (l) (string-match-p "ready for the gate" l))
                                (plist-get item :log))))))))

(ert-deftest gate-check-ignore-sees-both-sides-of-a-rename ()
  (gate-test--with-crew root
    (setq ordo-crew-profiles
          `(("app" :root ,root :check ("sh" "check.sh") :check-ignore ("docs/")
             :members ((:role "owner") (:role "check")))))
    (with-temp-file (expand-file-name "src.el" root) (insert "(x)\n"))
    (crew-test--git root "add" "src.el")
    (crew-test--git root "commit" "-q" "-m" "src")
    (crew-test--git root "checkout" "-q" "-b" "b1" "main")
    (make-directory (expand-file-name "docs" root))
    (crew-test--git root "mv" "src.el" "docs/src.el")
    (crew-test--git root "commit" "-q" "-m" "move")
    (let ((sha (crew-test--git-out root "rev-parse" "HEAD"))
          (id (progn (crew-test--git root "checkout" "-q" "main")
                     (gate-test--item root "check@my-app" "b1"))))
      (ordo-crew-queue-done root "check@my-app" id (format "sha %s" sha))
      (gate-test--tick-bundle root)
      (should (= (gate-test--runs) 1)))))

(ert-deftest gate-a-systemd-run-from-an-earlier-boot-is-lost ()
  (gate-test--with-crew root
    (let ((ordo-crew-gate-runner #'gate-test--noop-run))
      (cl-letf (((symbol-function 'ordo-crew-gate--boot-id) (lambda () "boot-a"))
                ((symbol-function 'ordo-crew-gate--unit-state) (lambda (_) "active")))
        (gate-test--ready root "b1" "x")
        (gate-test--tick-bundle root)
        (ordo-crew-gate-tick root)
        (should-not (equal (plist-get (gate-test--bundle root) :state) "PARKED")))
      (cl-letf (((symbol-function 'ordo-crew-gate--boot-id) (lambda () "boot-b"))
                ((symbol-function 'ordo-crew-gate--unit-state)
                 (lambda (_) (error "No probe after a reboot"))))
        (ordo-crew-gate-tick root))
      (let ((b (gate-test--bundle root)))
        (should (equal (plist-get b :state) "PARKED"))
        (should (equal (ordo-crew-gate--prop b "STATE") "check"))
        (should (string-match-p "(1) run it again; (2) reject the bundle" (plist-get b :question)))))))

(defun gate-test--started-run (root)
  "Start a check for ROOT as a systemd unit that runs; return its run directory."
  (gate-test--ready root "b1" "x")
  (let ((b (gate-test--tick-bundle root)))
    (should (equal (ordo-crew-gate--prop b "RUNNER") "systemd"))
    (ordo-crew-gate--run-dir root (plist-get b :id) (ordo-crew-gate--prop b "RUN"))))

(ert-deftest gate-a-started-systemd-run-is-probed-on-every-tick ()
  "The Emacs that started a unit still learns that it died."
  (dolist (state '("active" "inactive" "failed"))
    (gate-test--with-crew root
      (let ((ordo-crew-gate-runner #'gate-test--noop-run)
            (probes nil))
        (gate-test--started-run root)
        (cl-letf (((symbol-function 'ordo-crew-gate--unit-state)
                   (lambda (unit) (push unit probes) state)))
          (ordo-crew-gate-tick root)
          (ordo-crew-gate-tick root))
        (let ((b (gate-test--bundle root)))
          (should (member (ordo-crew-gate--unit-name root (plist-get b :id) 2) probes))
          (if (equal state "active")
              (progn (should (= (length probes) 2))
                     (should-not (equal (plist-get b :state) "PARKED")))
            (should (= (length probes) 1))
            (should (equal (plist-get b :state) "PARKED"))
            (should (equal (ordo-crew-gate--prop b "STATE") "check"))
            (should (string-match-p
                     "\\`The check left no result: its systemd unit no longer runs\\. It was started 0 minutes ago\\. Possible causes: out of memory, a kill or a stop\\. (1) run it again; (2) reject the bundle"
                     (plist-get b :question)))
            (should-not (string-match-p "time limit" (plist-get b :question)))))))))

(ert-deftest gate-a-stopped-unit-that-left-its-exit-file-is-read ()
  (gate-test--with-crew root
    (let* ((ordo-crew-gate-runner #'gate-test--noop-run)
           (run-dir (gate-test--started-run root)))
      ;; The run ends between the look for `exit' and the ask.
      (cl-letf (((symbol-function 'ordo-crew-gate--unit-state)
                 (lambda (_)
                   (write-region "0\n" nil (expand-file-name "exit" run-dir) nil 'silent)
                   "inactive")))
        (ordo-crew-gate-tick root)
        (should-not (equal (plist-get (gate-test--bundle root) :state) "PARKED"))
        (ordo-crew-gate-tick root))
      (let ((b (gate-test--bundle root)))
        (should (equal (ordo-crew-gate--prop b "STATE") "await"))
        (should-not (string-match-p "left no result" (plist-get b :question)))))))

(ert-deftest gate-a-lost-run-past-the-time-limit-names-it-as-possible ()
  "The time is read at the ask, not at the stop, so no cause is claimed."
  (gate-test--with-crew root
    (let* ((ordo-crew-gate-runner #'gate-test--noop-run)
           (ordo-crew-gate-max-seconds 900)
           (run-dir (gate-test--started-run root)))
      (set-file-times (expand-file-name "boot_id" run-dir) (time-subtract nil 1290))
      (cl-letf (((symbol-function 'ordo-crew-gate--unit-state) (lambda (_) "inactive")))
        (ordo-crew-gate-tick root))
      (let ((q (plist-get (gate-test--bundle root) :question)))
        (should (string-match-p
                 "\\`The check left no result: its systemd unit no longer runs\\. It was started 21 minutes ago\\. The time limit is 15 minutes (`ordo-crew-gate-max-seconds'), so the limit is one possible cause, alongside out of memory, a kill or a stop\\. (1) run it again"
                 q))
        (should-not (string-match-p "hit the time limit" q))))))

(ert-deftest gate-a-lost-after-merge-run-offers-to-close-the-bundle ()
  (gate-test--with-crew root
    (setq ordo-crew-profiles
          `(("app" :root ,root :check ("sh" "check.sh") :after-merge ("sh" "after.sh")
             :members ((:role "owner") (:role "check")))))
    (gate-test--after-script root)
    (gate-test--bare root)
    (let ((bid (plist-get (gate-test--await root) :id))
          (ordo-crew-gate-runner #'gate-test--noop-run))
      (ordo-crew-queue-decide root bid "1")
      (should (equal (ordo-crew-gate--prop (ordo-crew-queue-get root bid) "STATE") "after"))
      (cl-letf (((symbol-function 'ordo-crew-gate--unit-state) (lambda (_) "inactive")))
        (ordo-crew-gate-tick root))
      (let ((b (ordo-crew-queue-get root bid)))
        (should (equal (plist-get b :state) "PARKED"))
        (should (string-match-p "\\`The after-merge command left no result: .*(1) run it again; (2) close the bundle\\'"
                                (plist-get b :question)))))))

(ert-deftest gate-unit-state-asks-systemctl ()
  (let (argv)
    (cl-letf (((symbol-function 'call-process)
               (lambda (&rest args) (setq argv args) (insert "inactive\n") 3)))
      (should (equal (ordo-crew-gate--unit-state "u") "inactive")))
    (should (equal (car argv) "systemctl"))
    (should (equal (last argv 3) '("--user" "is-active" "u")))))

(ert-deftest gate-git-never-asks-ssh-or-a-credential-manager ()
  (gate-test--with-crew root
    (let ((process-environment (gate-test--no-user-ssh)))
      (should (equal (cdr (ordo-crew-gate--git
                           root "-c"
                           "alias.p=!echo \"$GIT_SSH_COMMAND|$SSH_ASKPASS_REQUIRE|$GCM_INTERACTIVE\"" "p"))
                     "ssh -o BatchMode=yes -o ConnectTimeout=15|never|never"))
      (let ((process-environment (cons "GIT_SSH_COMMAND=my-ssh" process-environment)))
        (should (equal (cdr (ordo-crew-gate--git root "-c" "alias.p=!echo $GIT_SSH_COMMAND" "p"))
                       "my-ssh"))))))

(ert-deftest gate-a-changed-check-is-not-answered-from-the-cache ()
  (gate-test--with-crew root
    (with-temp-file (expand-file-name "check2.sh" root)
      (insert "echo run >> " gate-test--count "\nexit 1\n"))
    (crew-test--git root "add" "check2.sh")
    (crew-test--git root "commit" "-q" "-m" "check2")
    (let* ((b (gate-test--await root))
           (sha (ordo-crew-gate--prop (ordo-crew-queue-get root (ordo-crew-gate--prop b "ITEMS"))
                                      "READY")))
      (ordo-crew-queue-decide root (plist-get b :id) "2")
      (setq ordo-crew-profiles
            `(("app" :root ,root :check ("sh" "check2.sh")
               :members ((:role "owner") (:role "check")))))
      (let ((id (gate-test--item root "check@my-app" "b1")))
        (ordo-crew-queue-done root "check@my-app" id (format "sha %s" sha)))
      (let ((second (gate-test--tick-bundle root)))
        (should-not (equal (plist-get second :id) (plist-get b :id)))
        (should (= (gate-test--runs) 2))
        (should-not (equal (ordo-crew-gate--prop second "STATE") "await"))))))

(ert-deftest gate-a-failed-reject-asked-again-still-rejects ()
  (gate-test--with-crew root
    (gate-test--ready root "b1" "x")
    (gate-test--ready root "b2" "y")
    (let* ((bid (plist-get (gate-test--tick-bundle root) :id))
           (orig (symbol-function 'ordo-crew-gate--hand-back))
           (n 0))
      (cl-letf (((symbol-function 'ordo-crew-gate--hand-back)
                 (lambda (&rest args)
                   (when (= (cl-incf n) 2) (error "Disk full"))
                   (apply orig args))))
        (ordo-crew-queue-decide root bid "2 — reject"))
      (let ((b (ordo-crew-queue-get root bid)))
        (should (equal (plist-get b :state) "PARKED"))
        (should (string-match-p "Disk full" (plist-get b :question))))
      (ordo-crew-queue-decide root bid "1")
      (should (equal (plist-get (ordo-crew-queue-get root bid) :state) "CANCELED"))
      (should (= 2 (length (ordo-crew-queue-list root "owner@my-app")))))))

(ert-deftest gate-never-resets-a-tree-that-is-not-its-worktree ()
  (gate-test--with-crew root
    (crew-test--git ordo-crew-gate-directory "init" "-q")
    (let ((keep (expand-file-name "keep" ordo-crew-gate-directory)))
      (write-region "keep\n" nil keep)
      (gate-test--ready root "b1" "x")
      (gate-test--tick-bundle root)
      (let ((tree (ordo-crew-gate--tree root)))
        (delete-file (expand-file-name ".git" tree))
        (ordo-crew-gate--reset-tree root (crew-test--git-out root "rev-parse" "main"))
        (should (file-exists-p keep))
        (should (file-exists-p (ordo-crew-queue-file root)))
        (should (equal (file-truename (file-name-as-directory
                                       (crew-test--git-out tree "rev-parse" "--show-toplevel")))
                       (file-truename tree)))))))

(ert-deftest gate-an-idle-tick-reads-the-queue-once ()
  (gate-test--with-crew root
    (let ((ordo-crew-gate-max-wait-minutes 30)
          (orig (symbol-function 'ordo-crew-queue-list))
          (n 0))
      (gate-test--busy root)
      (gate-test--ready root "b1" "x")
      (cl-letf (((symbol-function 'ordo-crew-queue-list)
                 (lambda (&rest args) (cl-incf n) (apply orig args))))
        (ordo-crew-gate-tick root))
      (should (= n 1))
      (should-not (gate-test--bundle root)))))

(ert-deftest gate-systemd-run-gets-the-emacs-path ()
  (let ((process-environment (cons "PATH=/a:/b" process-environment))
        (ordo-crew-gate-max-seconds nil))
    (should (equal (ordo-crew-gate--systemd-argv "u" "/t/" '("sh" "-c" "s"))
                   '("systemd-run" "--user" "--quiet" "--collect" "--unit" "u"
                     "--working-directory" "/t/" "--setenv=PATH=/a:/b"
                     "--" "sh" "-c" "s")))))

(ert-deftest gate-systemd-run-gets-the-time-limit ()
  (should (= (default-value 'ordo-crew-gate-max-seconds) 3600))
  (let ((ordo-crew-gate-max-seconds 900))
    (should (member "--property=RuntimeMaxSec=900"
                    (ordo-crew-gate--systemd-argv "u" "/t/" '("sh" "-c" "s")))))
  (let ((ordo-crew-gate-max-seconds nil))
    (should-not (seq-some (lambda (arg) (string-match-p "RuntimeMaxSec" arg))
                          (ordo-crew-gate--systemd-argv "u" "/t/" '("sh" "-c" "s"))))))

;;; Where the gate directory is

(ert-deftest gate-directory-is-outside-the-crew-directory ()
  (gate-test--with-crew root
    (should (string-prefix-p ordo-crew-gate-directory (ordo-crew-gate--dir root)))
    (gate-test--ready root "b1" "x")
    (gate-test--tick-bundle root)
    (should (file-directory-p (expand-file-name "tree/" (ordo-crew-gate--new-dir root))))
    (should-not (file-exists-p (expand-file-name "gate" ordo-crew-directory)))))

(ert-deftest gate-directory-default-follows-xdg-state-home ()
  (let ((process-environment (cons "XDG_STATE_HOME=/x/state" process-environment)))
    (should (equal (eval (car (get 'ordo-crew-gate-directory 'standard-value)) t)
                   "/x/state/ordo/gate/")))
  (let ((process-environment (cons "XDG_STATE_HOME" process-environment)))
    (should (equal (eval (car (get 'ordo-crew-gate-directory 'standard-value)) t)
                   (expand-file-name "~/.local/state/ordo/gate/")))))

(defun gate-test--old-gate (root)
  "Give ROOT a gate directory in the old place, with a tree, a run and a cache."
  (let ((old (ordo-crew-gate--old-dir root)))
    (make-directory (expand-file-name "runs/c-1/" old) t)
    (write-region "out\n" nil (expand-file-name "runs/c-1/output" old) nil 'silent)
    (write-region "()" nil (expand-file-name "cache.eld" old) nil 'silent)
    (ordo-crew-gate--reset-tree root (crew-test--git-out root "rev-parse" "main"))
    (write-region "secret\n" nil (expand-file-name "tree/untracked" old) nil 'silent)
    old))

(ert-deftest gate-an-old-gate-directory-stays-in-use ()
  (gate-test--with-crew root
    (let ((old (gate-test--old-gate root)))
      (should (equal (ordo-crew-gate--dir root) old))
      (gate-test--ready root "b1" "x")
      (gate-test--tick-bundle root)
      (should (= (gate-test--runs) 1))
      (should-not (file-exists-p (ordo-crew-gate--new-dir root))))))

(ert-deftest gate-migrate-moves-the-old-gate-directory ()
  (gate-test--with-crew root
    (let ((old (gate-test--old-gate root))
          (new (ordo-crew-gate--new-dir root)))
      (ordo-crew-gate-migrate root)
      (should-not (file-exists-p old))
      (should (equal (ordo-crew-gate--dir root) new))
      (should (ordo-crew-gate--tree-p (ordo-crew-gate--tree root)))
      (should (file-exists-p (expand-file-name "tree/untracked" new)))
      (should (file-exists-p (expand-file-name "runs/c-1/output" new)))
      (should-not (file-exists-p (expand-file-name "cache.eld" new)))
      (should (string-match-p (regexp-quote (directory-file-name (file-truename (expand-file-name "tree" new))))
                              (crew-test--git-out root "worktree" "list" "--porcelain")))
      ;; The gate works from the new place.
      (gate-test--ready root "b1" "x")
      (should (equal (ordo-crew-gate--prop (gate-test--tick-bundle root) "STATE") "await"))
      (should-error (ordo-crew-gate-migrate root) :type 'user-error))))

(ert-deftest gate-migrate-finishes-a-move-that-stopped-part-way ()
  (gate-test--with-crew root
    (let ((old (gate-test--old-gate root))
          (new (ordo-crew-gate--new-dir root)))
      (cl-letf (((symbol-function 'rename-file)
                 (lambda (&rest _) (signal 'file-error '("Renaming" "Disk full")))))
        (should-error (ordo-crew-gate-migrate root) :type 'user-error))
      (should (file-exists-p (expand-file-name "tree/untracked" new)))
      (should (file-exists-p (expand-file-name "runs/c-1/output" old)))
      (ordo-crew-gate-migrate root)
      (should-not (file-exists-p old))
      (should (file-exists-p (expand-file-name "runs/c-1/output" new)))
      (should (ordo-crew-gate--tree-p (ordo-crew-gate--tree root))))))

(ert-deftest gate-migrate-refuses-while-a-bundle-is-open ()
  (gate-test--with-crew root
    (let ((old (gate-test--old-gate root)))
      (gate-test--ready root "b1" "x")
      (gate-test--tick-bundle root)
      (should-error (ordo-crew-gate-migrate root) :type 'user-error)
      (should (ordo-crew-gate--tree-p (expand-file-name "tree/" old)))
      (should (file-exists-p (expand-file-name "runs/c-1/output" old)))
      (should-not (file-exists-p (ordo-crew-gate--new-dir root))))))

(ert-deftest gate-check-runs-first-in-line-for-the-oom-killer ()
  (skip-unless (file-readable-p "/proc/self/oom_score_adj"))
  (let ((dir (make-temp-file "ordo-gate-oom" t)))
    (unwind-protect
        (let ((argv (ordo-crew-gate--wrap '("cat" "/proc/self/oom_score_adj") dir)))
          (apply #'call-process (car argv) nil nil nil (cdr argv))
          (should (equal (with-temp-buffer
                           (insert-file-contents (expand-file-name "output" dir))
                           (string-trim (buffer-string)))
                         "1000")))
      (delete-directory dir t))))

(ert-deftest gate-a-remote-trunk-past-the-head-counts-as-landed ()
  (gate-test--with-crew root
    (let* ((bare (gate-test--bare root))
           (b (gate-test--await root))
           (bid (plist-get b :id))
           (head (ordo-crew-gate--prop b "HEAD"))
           (other (expand-file-name "other" (make-temp-file "gate-other" t))))
      (cl-letf (((symbol-function 'ordo-crew-gate--advance) #'ignore))
        (ordo-crew-queue-decide root bid "1 — approve"))
      ;; The push landed, then Emacs stopped, then someone pushed on top.
      (crew-test--git root "push" "-q" "origin" (concat head ":refs/heads/main"))
      (crew-test--git root "clone" "-q" bare other)
      (with-temp-file (expand-file-name "m" other) (insert "m\n"))
      (crew-test--git other "add" "m")
      (crew-test--git other "commit" "-q" "-m" "m")
      (crew-test--git other "push" "-q" "origin" "main")
      (ordo-crew-gate-tick root)
      (let ((b (ordo-crew-queue-get root bid)))
        (should (equal (plist-get b :state) "DONE"))
        (should (equal (ordo-crew-gate--prop (ordo-crew-queue-get root (ordo-crew-gate--prop b "ITEMS"))
                                             "LANDED")
                       head))))))

(ert-deftest gate-a-merge-repeated-after-a-crash-hands-nothing-back-twice ()
  (gate-test--with-crew root
    (gate-test--ready root "b1" "x")
    (gate-test--ready root "b2" "y")
    (let* ((bid (ordo-crew-gate--cut root nil t))
           (ids (split-string (ordo-crew-gate--prop (ordo-crew-queue-get root bid) "ITEMS"))))
      ;; The crash: b1 went back, the bundle never learned.
      (ordo-crew-gate--hand-back root (car ids) "conflict" "")
      (ordo-crew-gate-tick root)
      (should (= 1 (length (ordo-crew-queue-list root "owner@my-app"))))
      (should (equal (ordo-crew-gate--prop (ordo-crew-queue-get root bid) "ITEMS") (cadr ids))))))

;;; Residual fixes

(defun gate-test--no-user-ssh ()
  "`process-environment' with no ssh settings and no global or system git config."
  (append '("GIT_CONFIG_GLOBAL=/dev/null" "GIT_CONFIG_NOSYSTEM=1")
          (seq-remove (lambda (e) (string-match-p "\\`\\(GIT_SSH\\|GIT_SSH_COMMAND\\)=" e))
                      process-environment)))

(ert-deftest gate-a-repository-ssh-command-is-not-overridden ()
  (gate-test--with-crew root
    (let ((process-environment (gate-test--no-user-ssh))
          (own (make-temp-file "gate-own-ssh" t))
          (orig (symbol-function 'ordo-crew--git))
          (reads 0)
          (show "alias.p=!echo \"[$GIT_SSH_COMMAND]\""))
      (should (equal (cdr (ordo-crew-gate--git root "-c" show "p"))
                     "[ssh -o BatchMode=yes -o ConnectTimeout=15]"))
      (crew-test--git own "init" "-q")
      (crew-test--git own "config" "core.sshCommand" "ssh -i /k")
      (cl-letf (((symbol-function 'ordo-crew--git)
                 (lambda (dir &rest args)
                   (when (member "core.sshCommand" args) (cl-incf reads))
                   (apply orig dir args))))
        (should (equal (cdr (ordo-crew-gate--git own "-c" show "p")) "[]"))
        (should (equal (cdr (ordo-crew-gate--git own "-c" show "p")) "[]")))
      (should (= reads 1))
      (let ((process-environment (cons "GIT_SSH=/bin/true" process-environment)))
        (should (equal (cdr (ordo-crew-gate--git (make-temp-file "gate-plain" t) "-c" show "p"))
                       "[]"))))))

(ert-deftest gate-a-bundle-cut-off-before-its-park-is-parked-again ()
  (gate-test--with-crew root
    (gate-test--ready root "b1" "x")
    ;; The crash: GATE_STATE became await, the park never happened.
    (cl-letf (((symbol-function 'ordo-crew-gate--park) #'ignore))
      (ordo-crew-gate-tick root))
    (let ((b (gate-test--bundle root)))
      (should (equal (ordo-crew-gate--prop b "STATE") "await"))
      (should-not (equal (plist-get b :state) "PARKED")))
    (ordo-crew-gate-tick root)
    (let ((b (gate-test--bundle root)))
      (should (equal (plist-get b :state) "PARKED"))
      (should (string-match-p (regexp-quote "check passed. Land it? (1) approve; (2) reject")
                              (plist-get b :question)))
      (should (file-exists-p (plist-get b :evidence)))
      (should (= (gate-test--runs) 1)))))

(ert-deftest gate-a-stranded-bundle-cut-off-before-its-park-is-parked-again ()
  (gate-test--with-crew root
    (let ((bid (plist-get (gate-test--await root) :id)))
      (cl-letf (((symbol-function 'ordo-crew-gate--park) #'ignore))
        (ordo-crew-queue-decide root bid "1 — approve"))
      (let ((b (ordo-crew-queue-get root bid)))
        (should (equal (ordo-crew-gate--prop b "STATE") "stranded"))
        (should-not (equal (plist-get b :state) "PARKED")))
      (ordo-crew-gate-tick root)
      (let ((b (ordo-crew-queue-get root bid)))
        (should (equal (plist-get b :state) "PARKED"))
        (should (string-match-p (regexp-quote (format "Land it with: git merge --ff-only gate/%s. (1) I landed it; (2) reject the bundle" bid))
                                (plist-get b :question)))))))

(ert-deftest gate-tree-p-ignores-git-chatter-on-stderr ()
  (gate-test--with-crew root
    (gate-test--ready root "b1" "x")
    (gate-test--tick-bundle root)
    (let ((process-environment (cons "GIT_TRACE=1" process-environment)))
      (should (ordo-crew-gate--tree-p (ordo-crew-gate--tree root))))))

(ert-deftest gate-the-bisect-answer-is-read-whatever-git-quotes-it-with ()
  ;; git 2.54 writes "is the first bad commit" and the git on CI's runner
  ;; writes "is the first 'bad' commit".  Reading one of them and not the
  ;; other made the gate blame no branch at all, on CI only.
  (let ((dir (make-temp-file "gate-bisect" t))
        (sha (make-string 40 ?a)))
    (unwind-protect
        (dolist (phrase '("is the first bad commit"
                          "is the first 'bad' commit"
                          "is the first `bad` commit"))
          (with-temp-file (expand-file-name "output" dir)
            (insert "Bisecting: 0 revisions left\n" sha " " phrase "\n"
                    "bisect found first bad commit\n"))
          (should (equal (ordo-crew-gate--first-bad dir) sha)))
      (delete-directory dir t))))

(ert-deftest gate-a-finished-run-leaves-the-tables ()
  "A run that has its result is not kept: the next gets its own directory."
  (gate-test--with-crew root
    (let* ((ordo-crew-gate--processes (make-hash-table :test #'equal))
           (ordo-crew-gate-runner
            (lambda (unit dir argv run-dir)
              (puthash run-dir 'gone ordo-crew-gate--processes)
              (gate-test--sync-run unit dir argv run-dir))))
      (gate-test--ready root "b1" "x")
      (gate-test--tick-bundle root)
      (should (= (gate-test--runs) 1))
      (should (zerop (hash-table-count ordo-crew-gate--processes))))))

;;; Reporting a verdict

(defun gate-test--reporting (root &optional exit after-merge)
  "Give ROOT's profile an :after-check script; return the file it records in.
The script is `gate-test--report-script', which exits EXIT, or 0.
AFTER-MERGE, when non-nil, is the profile's :after-merge."
  (pcase-let ((`(,script . ,log) (gate-test--report-script exit)))
    (setq ordo-crew-profiles
          `(("app" :root ,root :check ("sh" "check.sh") :after-check ("sh" ,script)
             ,@(when after-merge (list :after-merge after-merge))
             :members ((:role "owner") (:role "check")))))
    log))

(ert-deftest gate-after-check-reports-the-culprit-then-the-pass ()
  (gate-test--with-crew root
    (let* ((log (gate-test--reporting root))
           (id1 (gate-test--ready root "b1" "x"))
           (id2 (gate-test--ready root "b2" "FAIL" nil "PRL-2"))
           (id3 (gate-test--ready root "b3" "z"))
           (id4 (gate-test--ready root "b4" "w"))
           (b (gate-test--tick-bundle root))
           (bid (plist-get b :id)))
      (should (equal (ordo-crew-gate--prop b "STATE") "await"))
      (should (equal (gate-test--reports log)
                     (list (format "fail|run|%s|%s=PRL-2" bid id2)
                           (format "pass|run|%s|%s=,%s=,%s=" bid id1 id3 id4)))))))

(ert-deftest gate-after-check-reports-a-rejected-bundle-once ()
  (gate-test--with-crew root
    (let* ((log (gate-test--reporting root))
           (id1 (gate-test--ready root "b1" "x" nil "PRL-1"))
           (id2 (gate-test--ready root "b2" "y"))
           (bid (plist-get (gate-test--tick-bundle root) :id)))
      (should (equal (gate-test--reports log)
                     (list (format "pass|run|%s|%s=PRL-1,%s=" bid id1 id2))))
      (ordo-crew-queue-decide root bid "2 — reject")
      (should (equal (gate-test--reports log)
                     (list (format "pass|run|%s|%s=PRL-1,%s=" bid id1 id2)
                           (format "rejected|[]|%s|%s=PRL-1,%s=" bid id1 id2)))))))

(ert-deftest gate-after-check-is-not-started-for-a-check-that-could-not-run ()
  (gate-test--with-crew root
    (let* ((log (gate-test--reporting root))
           (id1 (gate-test--ready root "b1" "SKIP"))
           (b (gate-test--tick-bundle root))
           (bid (plist-get b :id)))
      (should (string-match-p "could not run (exit 125)" (plist-get b :question)))
      (should-not (gate-test--reports log))
      (ordo-crew-queue-decide root bid "2")
      (should (equal (gate-test--reports log)
                     (list (format "rejected|[]|%s|%s=" bid id1)))))))

(ert-deftest gate-after-check-is-not-started-for-an-unattributed-failure ()
  (gate-test--with-crew root
    (let ((log (gate-test--reporting root)))
      (with-temp-file (expand-file-name "FAIL" root) (insert "x\n"))
      (crew-test--git root "add" "FAIL")
      (crew-test--git root "commit" "-q" "-m" "trunk fails")
      (gate-test--ready root "b1" "x")
      (gate-test--ready root "b2" "y")
      (should (string-match-p "no branch is to blame"
                              (plist-get (gate-test--tick-bundle root) :question)))
      (should-not (gate-test--reports log)))))

(ert-deftest gate-after-check-reports-a-conflict-per-item ()
  (gate-test--with-crew root
    (let* ((log (gate-test--reporting root))
           (id1 (gate-test--ready root "b1" "same" "one"))
           (id2 (gate-test--ready root "b2" "same" "two"))
           (bid (plist-get (gate-test--tick-bundle root) :id)))
      (should (equal (gate-test--reports log)
                     (list (format "conflict|[]|%s|%s=" bid id2)
                           (format "pass|run|%s|%s=" bid id1)))))))

(ert-deftest gate-after-check-gets-no-run-directory-for-a-cached-pass ()
  (gate-test--with-crew root
    (let* ((log (gate-test--reporting root))
           (id (gate-test--ready root "b1" "x"))
           (key (ordo-crew-gate--cache-key
                 '("sh" "check.sh") (ordo-crew--git-out root "rev-parse" "main")
                 (list (ordo-crew-gate--prop (ordo-crew-queue-get root id) "READY")))))
      (ordo-crew-gate--cache-put root key 0)
      (let ((bid (plist-get (gate-test--tick-bundle root) :id)))
        (should (= (gate-test--runs) 0))
        (should (equal (gate-test--reports log) (list (format "pass|[]|%s|%s=" bid id))))))))

(ert-deftest gate-a-failing-after-check-leaves-a-note-and-the-state ()
  (gate-test--with-crew root
    (let* ((log (gate-test--reporting root 3))
           (id (gate-test--ready root "b1" "x"))
           (bid (plist-get (gate-test--tick-bundle root) :id))
           (noted (lambda (item verdict)
                    (seq-count (lambda (line)
                                 (string-suffix-p
                                  (format "gate: the after-check command for %s exited 3" verdict)
                                  line))
                               (plist-get (ordo-crew-queue-get root item) :log)))))
      (should (= (length (gate-test--reports log)) 1))
      (let ((b (ordo-crew-queue-get root bid)))
        (should (equal (plist-get b :state) "PARKED"))
        (should (equal (ordo-crew-gate--prop b "STATE") "await")))
      ;; The bundle is open, so the note is on it and the item has none.
      (should (= (funcall noted bid "pass") 1))
      (should (= (funcall noted id "pass") 0))
      (ordo-crew-queue-decide root bid "2")
      (should (= (length (gate-test--reports log)) 2))
      ;; The bundle has closed, so the note is on the item.
      (should (equal (plist-get (ordo-crew-queue-get root bid) :state) "CANCELED"))
      (should (= (funcall noted bid "rejected") 0))
      (should (= (funcall noted id "rejected") 1)))))

(ert-deftest gate-an-after-check-that-cannot-start-leaves-a-note ()
  (gate-test--with-crew root
    (setq ordo-crew-profiles
          `(("app" :root ,root :check ("sh" "check.sh") :after-check ("/no/such/ordo-report")
             :members ((:role "owner") (:role "check")))))
    (gate-test--ready root "b1" "x")
    (let ((b (gate-test--tick-bundle root)))
      (should (equal (ordo-crew-gate--prop b "STATE") "await"))
      (should (equal (plist-get b :state) "PARKED"))
      (should (seq-some (lambda (line)
                          (string-match-p "gate: the after-check command for pass did not start" line))
                        (plist-get b :log))))))

(ert-deftest gate-after-merge-sees-the-bundle-and-its-items ()
  (gate-test--with-crew root
    (let ((out (make-temp-file "gate-after-out")))
      (gate-test--reporting root nil '("sh" "after.sh"))
      (with-temp-file (expand-file-name "after.sh" root)
        (insert "printf '%s|%s|%s' \"$*\" \"$ORDO_GATE_BUNDLE\" \"$ORDO_GATE_ITEMS\" > " out "\n"))
      (crew-test--git root "add" "after.sh")
      (crew-test--git root "commit" "-q" "-m" "after")
      (gate-test--bare root)
      (let* ((id1 (gate-test--ready root "b1" "x" nil "PRL 1"))
             (id2 (gate-test--ready root "b2" "y"))
             (bid (plist-get (gate-test--tick-bundle root) :id)))
        (ordo-crew-queue-decide root bid "1")
        (should (equal (plist-get (ordo-crew-queue-get root bid) :state) "DONE"))
        (should (equal (with-temp-buffer (insert-file-contents out) (buffer-string))
                       (format "%s %s|%s|%s\tPRL 1\n%s\t" id1 id2 bid id1 id2)))))))

(ert-deftest gate-after-check-reports-a-one-item-failure-once ()
  (gate-test--with-crew root
    (let* ((log (gate-test--reporting root))
           (id (gate-test--ready root "b1" "FAIL"))
           (bid (plist-get (gate-test--tick-bundle root) :id)))
      (should (equal (plist-get (ordo-crew-queue-get root bid) :state) "CANCELED"))
      (should (equal (gate-test--reports log) (list (format "fail|run|%s|%s=" bid id)))))))

(ert-deftest gate-after-check-gets-no-run-directory-for-a-check-ignore-pass ()
  (gate-test--with-crew root
    (let ((log (gate-test--reporting root)))
      (setcdr (car ordo-crew-profiles)
              (append '(:check-ignore ("docs/")) (cdar ordo-crew-profiles)))
      (let* ((id (gate-test--ready root "b1" "docs/n.md"))
             (bid (plist-get (gate-test--tick-bundle root) :id)))
        (should (= (gate-test--runs) 0))
        (should (equal (gate-test--reports log) (list (format "pass|[]|%s|%s=" bid id))))))))

(ert-deftest gate-after-check-gets-no-run-directory-for-a-cached-failure ()
  (gate-test--with-crew root
    (let* ((log (gate-test--reporting root))
           (id (gate-test--ready root "b1" "x"))
           (key (ordo-crew-gate--cache-key
                 '("sh" "check.sh") (ordo-crew--git-out root "rev-parse" "main")
                 (list (ordo-crew-gate--prop (ordo-crew-queue-get root id) "READY")))))
      (ordo-crew-gate--cache-put root key 1)
      (let ((bid (plist-get (gate-test--tick-bundle root) :id)))
        (should (= (gate-test--runs) 0))
        (should (equal (gate-test--reports log) (list (format "fail|[]|%s|%s=" bid id))))))))

(ert-deftest gate-a-reject-that-fails-partway-reports-each-item-once ()
  (gate-test--with-crew root
    (let* ((log (gate-test--reporting root))
           (id1 (gate-test--ready root "b1" "x"))
           (id2 (gate-test--ready root "b2" "y"))
           (bid (plist-get (gate-test--tick-bundle root) :id))
           (pass (format "pass|run|%s|%s=,%s=" bid id1 id2))
           (orig (symbol-function 'ordo-crew-gate--hand-back))
           (n 0))
      (cl-letf (((symbol-function 'ordo-crew-gate--hand-back)
                 (lambda (&rest args)
                   (when (= (cl-incf n) 2) (error "Disk full"))
                   (apply orig args))))
        (ordo-crew-queue-decide root bid "2 — reject"))
      (should (equal (plist-get (ordo-crew-queue-get root bid) :state) "PARKED"))
      (should (equal (gate-test--reports log)
                     (list pass (format "rejected|[]|%s|%s=" bid id1))))
      (ordo-crew-queue-decide root bid "1")
      (should (equal (plist-get (ordo-crew-queue-get root bid) :state) "CANCELED"))
      (should (equal (gate-test--reports log)
                     (sort (list pass
                                 (format "rejected|[]|%s|%s=" bid id1)
                                 (format "rejected|[]|%s|%s=" bid id2))
                           #'string<))))))

(ert-deftest gate-a-killed-after-check-is-logged-with-its-signal ()
  (gate-test--with-crew root
    (let ((log (gate-test--reporting root)))
      (setcdr (car ordo-crew-profiles)
              (plist-put (cdar ordo-crew-profiles) :after-check '("sh" "-c" "kill -KILL $$")))
      (gate-test--ready root "b1" "x")
      (let ((bid (plist-get (gate-test--tick-bundle root) :id)))
        (gate-test--reports log)
        (should (seq-some (lambda (line)
                            (string-match-p "gate: the after-check command for pass killed" line))
                          (plist-get (ordo-crew-queue-get root bid) :log)))))))

(ert-deftest gate-start-gives-the-run-its-environment ()
  (gate-test--with-crew root
    (gate-test--ready root "b1" "x")
    (let* ((bid (plist-get (gate-test--cut-merge root) :id))
           seen
           (ordo-crew-gate-runner
            (lambda (&rest _)
              (setq seen (list (getenv "ORDO_GATE_BUNDLE") (getenv "ORDO_GATE_ITEMS")
                               ordo-crew-gate--env))
              'process)))
      (ordo-crew-gate--start root bid "after" '("true")
                             '("ORDO_GATE_BUNDLE=b9" "ORDO_GATE_ITEMS=i1\tr 1\ni2\t"))
      (should (equal seen '("b9" "i1\tr 1\ni2\t"
                            ("ORDO_GATE_BUNDLE=b9" "ORDO_GATE_ITEMS=i1\tr 1\ni2\t"))))
      (should-not (getenv "ORDO_GATE_BUNDLE")))))

(ert-deftest gate-systemd-run-gets-the-bundle-and-its-items ()
  (let ((process-environment (cons "PATH=/a" process-environment))
        (ordo-crew-gate-max-seconds nil))
    (should (equal (ordo-crew-gate--systemd-argv
                    "u" "/t/" '("sh") '("ORDO_GATE_BUNDLE=b1" "ORDO_GATE_ITEMS=i1\tr 1\ni2\t"))
                   '("systemd-run" "--user" "--quiet" "--collect" "--unit" "u"
                     "--working-directory" "/t/" "--setenv=PATH=/a"
                     "--setenv=ORDO_GATE_BUNDLE=b1" "--setenv=ORDO_GATE_ITEMS=i1\tr 1\ni2\t"
                     "--" "sh")))))

;;; The gate in a crew with a pool (R4b, R6, R7, R8)

(defmacro gate-test--with-pool (root &rest body)
  "Run BODY as `gate-test--with-crew' does, in a gated crew with a pool of two.
Slot N has its own worktree wt-N beside ROOT.  No session starts."
  (declare (indent 1))
  `(gate-test--with-crew ,root
     (let ((parent (file-name-directory (directory-file-name ,root))))
       (setq ordo-crew-profiles
             `(("app" :root ,,root :check ("sh" "check.sh")
                :pool (:size 2 :directory ,(concat parent "wt-%d/")))))
       (dotimes (n 2)
         (crew-test--git ,root "worktree" "add" "-q" "--detach"
                         (format "%swt-%d" parent (1+ n))))
       ,@body)))

(defun gate-test--pool-item (root kind slot branch)
  "A claimed pool item of KIND on BRANCH in ROOT that SLOT works; return its id."
  (let ((id (ordo-crew-queue-create root "lead" :title "Work" :owner "pool" :kind kind
                                    :branch branch :ref "PRL-7")))
    (ordo-crew-queue-assign root id slot)
    (ordo-crew-queue-claim root slot id)
    id))

(defun gate-test--pool-done (root kind slot branch file)
  "Branch BRANCH adds FILE; SLOT closes a pool item of KIND for it.  Return its id."
  (let* ((sha (gate-test--branch root branch file))
         (id (gate-test--pool-item root kind slot branch)))
    (ordo-crew-queue-done
     root slot id (format "ITEM %s | DONE | branch %s | sha %s | tests 1p/0f" id branch sha))
    id))

(defmacro gate-test--telling (told &rest body)
  "Run BODY with every `ordo-crew--notify' call pushed onto TOLD as (MEMBER . TEXT)."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'ordo-crew--notify)
              (lambda (member _root text &optional _urgent) (push (cons member text) ,told))))
     ,@body))

(defun gate-test--waiting-fix (root)
  "The waiting pool items of kind `fix' in ROOT."
  (seq-filter (lambda (i) (and (ordo-crew-waiting-pool-item-p i)
                               (equal (plist-get i :kind) "fix")))
              (ordo-crew-queue-list root)))

(ert-deftest gate-pool-only-a-review-item-is-ready ()
  "R6."
  (gate-test--with-pool root
    (let ((build (gate-test--pool-done root "build" "w-1@my-app" "b1" "x"))
          (fix (gate-test--pool-done root "fix" "w-2@my-app" "b2" "y"))
          (review (gate-test--pool-done root "review" "w-1@my-app" "b3" "z")))
      (should-not (ordo-crew-gate--prop (ordo-crew-queue-get root build) "READY"))
      (should-not (ordo-crew-gate--prop (ordo-crew-queue-get root fix) "READY"))
      (should (equal (ordo-crew-gate--prop (ordo-crew-queue-get root review) "READY")
                     (crew-test--git-out root "rev-parse" "b3"))))))

(ert-deftest gate-pool-a-failed-check-makes-a-waiting-fix-item ()
  "R7."
  (gate-test--with-pool root
    (let* ((id (gate-test--pool-done root "review" "w-1@my-app" "b1" "FAIL"))
           (item (ordo-crew-queue-get root id))
           (told nil))
      (gate-test--telling told
        (should (equal (plist-get (gate-test--tick-bundle root) :state) "CANCELED")))
      (let ((back (gate-test--waiting-fix root)))
        (should (= (length back) 1))
        (setq back (car back))
        (should (equal (plist-get back :owner) "pool"))
        (should (equal (plist-get back :state) "PENDING"))
        (should (equal (plist-get back :from) "gate"))
        (dolist (key '(:ref :branch :base))
          (should (plist-get item key))
          (should (equal (plist-get back key) (plist-get item key))))
        (should (string-match-p "Last 40 lines" (plist-get back :brief)))
        (should-not told)
        (should-not (ordo-crew-gate--prop (ordo-crew-queue-get root id) "READY"))))))

(ert-deftest gate-pool-a-conflict-makes-a-waiting-fix-item ()
  "R7."
  (gate-test--with-pool root
    (let* ((id (gate-test--pool-done root "review" "w-1@my-app" "b1" "x"))
           (item (ordo-crew-queue-get root id))
           (told nil)
           (back (gate-test--telling told
                   (ordo-crew-queue-get root (ordo-crew-gate--hand-back root id "conflict" "")))))
      (should (ordo-crew-waiting-pool-item-p back))
      (should (equal (plist-get back :kind) "fix"))
      (dolist (key '(:ref :branch :base))
        (should (equal (plist-get back key) (plist-get item key))))
      (should (string-match-p "could not merge branch b1 onto main" (plist-get back :brief)))
      (should-not told))))

(ert-deftest gate-pool-a-conflict-brief-hands-back-to-the-pool ()
  "A fixer has no checker to hand to: the brief names the pool and the kind."
  (gate-test--with-pool root
    (let* ((id (gate-test--pool-done root "review" "w-1@my-app" "b1" "x"))
           (brief (plist-get (ordo-crew-queue-get
                              root (ordo-crew-gate--hand-back root id "conflict" ""))
                             :brief)))
      (should (string-match-p
               "Rebase it onto main, then hand it to the pool with kind `review`\\.\\'" brief))
      (should-not (string-match-p "checker" brief)))))

(ert-deftest gate-pool-the-return-limit-counts-the-fix-items-of-the-branch ()
  "R8: two slots each had one fix, so no owner is over the limit of one."
  (gate-test--with-pool root
    (let* ((ordo-crew-max-returns 1)
           (id (gate-test--pool-done root "review" "w-1@my-app" "b1" "x"))
           (told nil))
      (gate-test--pool-item root "fix" "w-1@my-app" "b1")
      (gate-test--pool-item root "fix" "w-2@my-app" "b1")
      (should (= (ordo-crew--returns root "w-1@my-app" "b1") 2))
      (should (= (ordo-crew--returns root "w-2@my-app" "b1") 1))
      (should (= (ordo-crew--returns root "pool" "b1") 0))
      (gate-test--telling told
        (let ((back (ordo-crew-queue-get
                     root (ordo-crew-gate--hand-back root id "rejected" "Fix the tests."))))
          (should (equal (plist-get back :state) "PARKED"))
          (should (equal (plist-get back :owner) "human"))
          (should (string-match-p "Fix the tests" (or (plist-get back :question) "")))
          (should-not (gate-test--waiting-fix root))
          ;; The human's decision starts the count again.
          (ordo-crew-queue-decide root (plist-get back :id) "go on")
          (let ((next (ordo-crew-queue-get
                       root (ordo-crew-gate--hand-back root id "rejected" "Fix the tests."))))
            (should (ordo-crew-waiting-pool-item-p next))
            (should (equal (plist-get next :kind) "fix"))
            (should (equal (plist-get next :brief) "Fix the tests.")))))
      (should-not told))))

(ert-deftest gate-pool-a-landing-is-written-on-the-item ()
  "R4b."
  (gate-test--with-pool root
    (gate-test--bare root)
    (let* ((id (gate-test--pool-done root "review" "w-1@my-app" "b1" "x"))
           (b (gate-test--tick-bundle root))
           (told nil))
      (should (equal (ordo-crew-gate--prop b "STATE") "await"))
      (gate-test--telling told
        (ordo-crew-queue-decide root (plist-get b :id) "1 — approve"))
      (should-not (seq-filter (lambda (n) (string-prefix-p "Landed on" (cdr n))) told))
      (should (seq-some (lambda (line)
                          (string-match-p
                           (format "pool: Landed on main at %s: b1\\."
                                   (substring (ordo-crew-gate--prop b "HEAD") 0 7))
                           line))
                        (plist-get (ordo-crew-queue-get root id) :log))))))

(provide 'test-ordo-crew-gate)
;;; test-ordo-crew-gate.el ends here
