;;; test-ordo-self.el --- self-improvement: gate, apply and show a proposal -*- lexical-binding: t; -*-
;;
;; Every test here runs against a throwaway git repository in a temp
;; directory, never the live checkout, the `ordo' daemon or a model server.
;; The static and test gates run for real, as processes, over that fixture;
;; only the score batch is stubbed.
(require 'ert)
(require 'cl-lib)
(defvar ase-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path ase-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-test-vec0)
(ordo-test-ensure-vec0-or-skip!)
(require 'ordo)
(require 'ordo-test-helpers)
(require 'ordo-loop)
(require 'ordo-self)

;;; The throwaway repository ---------------------------------------------------

(defconst ase--git-environment
  '("GIT_CONFIG_GLOBAL=/dev/null" "GIT_CONFIG_NOSYSTEM=1"
    "GIT_AUTHOR_NAME=ase" "GIT_AUTHOR_EMAIL=ase@example.invalid"
    "GIT_COMMITTER_NAME=ase" "GIT_COMMITTER_EMAIL=ase@example.invalid")
  "Git settings that keep a host's signing or hook config out of the tests.")

(defconst ase--demo
  ";;; ordo-demo.el --- a fixture -*- lexical-binding: t; -*-
(defun ordo-demo-value () 1)
(provide 'ordo-demo)
")

(defconst ase--run-sh
  "#!/bin/sh
if grep -q FAILME ordo-demo.el; then echo \"   FAILED  ademo-fails\"; echo \"ordo test summary: 1 test(s)\"; exit 1; fi
echo \"ordo test summary: 1 test(s)\"
")

(defun ase--git (dir &rest args)
  "Run git ARGS in DIR synchronously; signal on a non-zero exit."
  (with-temp-buffer
    (let ((default-directory (file-name-as-directory dir)))
      (unless (zerop (apply #'call-process "git" nil t nil args))
        (error "git %S failed: %s" args (buffer-string)))
      (buffer-string))))

(defun ase--write (dir file content)
  "Write CONTENT to FILE under DIR, or delete FILE when CONTENT is nil."
  (let ((path (expand-file-name file dir)))
    (if (null content)
        (delete-file path)
      (make-directory (file-name-directory path) t)
      (with-temp-file path (insert content)))))

(defun ase--commit (repo edits)
  "Make EDITS, an alist of (FILE . CONTENT-OR-nil), in REPO and commit them."
  (pcase-dolist (`(,file . ,content) edits) (ase--write repo file content))
  (ase--git repo "add" "-A")
  (ase--git repo "commit" "-q" "-m" "fixture"))

(defun ase--diff (repo edits)
  "Return the `git diff' that makes EDITS to REPO, without touching REPO."
  (let ((clone (make-temp-file "ase-clone" t)))
    (unwind-protect
        (progn
          (ase--git clone "clone" "-q" repo ".")
          (pcase-dolist (`(,file . ,content) edits) (ase--write clone file content))
          (ase--git clone "add" "-A")
          (ase--git clone "diff" "--cached" "--no-renames" "HEAD"))
      (delete-directory clone t))))

(defmacro ase--with-repo (&rest body)
  "Run BODY with a fixture repository as `ordo-self-repository'.
The sandbox is stubbed out, so the gates run unconfined in the scratch copy."
  (declare (indent 0))
  `(let* ((process-environment (append ase--git-environment process-environment))
          (ordo-self-repository (make-temp-file "ase-repo" t))
          (ordo-self-worktree-directory (make-temp-file "ase-wt" t))
          (ordo-loop-scratch-directory (make-temp-file "ase-scratch" t)))
     (unwind-protect
         (cl-letf (((symbol-function 'ordo-loop--sandbox) (lambda (&rest _) nil))
                   ((symbol-function 'ordo-loop--sandbox-available-p) (lambda () t)))
           (ordo-test-with-temp-db
             (ase--git ordo-self-repository "init" "-q")
             (ase--commit ordo-self-repository
                          `(("ordo-demo.el" . ,ase--demo)
                            ("test/run.sh" . ,ase--run-sh)
                            ("test/test-demo.el" . "(ert-deftest ademo-one () (should t))\n")
                            ("bin/.keep" . "")
                            ("docs/.keep" . "")
                            ("crew/.keep" . "")
                            ("README.org" . "* demo\n")))
             ,@body))
       (dolist (d (list ordo-self-repository ordo-self-worktree-directory
                        ordo-loop-scratch-directory))
         (delete-directory d t)))))

(defun ase--gate (diff)
  "Gate DIFF against `ordo-self-repository'.  Return (FINAL . CALLS).
CALLS is every verdict the callback saw, oldest first."
  (let (calls final)
    (should-not (ordo-loop-gate-proposal
                 ordo-self-repository diff
                 (lambda (v)
                   (push v calls)
                   (unless (equal (plist-get v :status) "gating") (setq final v)))))
    (ordo-test-wait-until (lambda () (and final t)) 60)
    (cons final (reverse calls))))

(defun ase--row (id)
  "Return mutations row ID as a plist."
  (ordo-loop--journal-row-to-plist
   (car (sqlite-select (ordo-db)
                       "SELECT id, created_at, class, kind, target, diff,
                               eval_set_hash, corpus_generation, static_gate,
                               test_gate, objective_before, objective_after,
                               dev_before, dev_after, status, note
                        FROM mutations WHERE id = ?;"
                       (list id)))))

(defun ase--no-scratch-left ()
  "Non-nil when no candidate copy remains in `ordo-loop-scratch-directory'."
  (null (directory-files ordo-loop-scratch-directory nil "\\`candidate-")))

(defun ase--demo-returning (n &optional extra)
  "The demo file with `ordo-demo-value' returning N, and EXTRA appended."
  (format ";;; ordo-demo.el --- a fixture -*- lexical-binding: t; -*-
(defun ordo-demo-value () %s)
%s(provide 'ordo-demo)
" n (or extra "")))

;;; The gate -----------------------------------------------------------------

(ert-deftest ase-gate-accepts-a-passing-change ()
  (ase--with-repo
    (let* ((final (car (ase--gate (ase--diff ordo-self-repository
                                             `(("ordo-demo.el" . ,(ase--demo-returning 2)))))))
           (row (ase--row (plist-get final :journal))))
      (should (equal "accepted" (plist-get final :status)))
      (should (equal "pass" (plist-get final :static)))
      (should (equal "pass" (plist-get final :test)))
      (should-not (plist-get final :retrieval))
      (should (equal '("ordo-demo.el") (plist-get final :files)))
      (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM mutations;"))))
      (should (equal "proposal" (plist-get row :kind)))
      (should (equal "-" (plist-get row :class)))
      (should (equal "-" (plist-get row :eval-set-hash)))
      (should (equal "accepted" (plist-get row :status)))
      (should (equal "ordo-demo.el" (plist-get row :target)))
      (should (ase--no-scratch-left)))))

(ert-deftest ase-gate-reports-each-stage ()
  (ase--with-repo
    (let* ((calls (cdr (ase--gate (ase--diff ordo-self-repository
                                             `(("ordo-demo.el" . ,(ase--demo-returning 2)))))))
           (stages (delq nil (mapcar (lambda (v) (plist-get v :stage)) (butlast calls)))))
      (should (equal '("static" "test") stages))
      (should (cl-every (lambda (v) (equal "gating" (plist-get v :status))) (butlast calls)))
      (should (plist-get (car (last calls)) :journal)))))

(ert-deftest ase-gate-outs-a-failing-suite ()
  (ase--with-repo
    (let ((final (car (ase--gate (ase--diff ordo-self-repository
                                            `(("ordo-demo.el" . ,(ase--demo-returning 2 ";; FAILME\n"))))))))
      (should (equal "gated-out" (plist-get final :status)))
      (should (equal "fail" (plist-get final :test)))
      (should (string-match-p "ademo-fails" (plist-get final :note)))
      (should (ase--no-scratch-left)))))

(ert-deftest ase-gate-outs-a-compile-warning ()
  (ase--with-repo
    (let ((final (car (ase--gate (ase--diff ordo-self-repository
                                            `(("ordo-demo.el" . ,(ase--demo-returning
                                                                 2 "(defun ordo-demo-x () free-var)\n"))))))))
      (should (equal "gated-out" (plist-get final :status)))
      (should (equal "fail" (plist-get final :static)))
      (should-not (plist-get final :test)))))

(ert-deftest ase-gate-refuses-a-forbidden-file ()
  (ase--with-repo
    (let ((final (car (ase--gate (ase--diff ordo-self-repository
                                            `(("test/run.sh" . ,(concat ase--run-sh "exit 0\n"))))))))
      (should (equal "refused" (plist-get final :status)))
      (should (string-match-p "test/run\\.sh" (plist-get final :note)))
      (should (equal "refused" (plist-get (ase--row (plist-get final :journal)) :status)))
      (should (ase--no-scratch-left)))))

(ert-deftest ase-gate-refuses-a-file-outside-the-gated-tree ()
  "The scratch copy carries no .gitignore, so a patch to it cannot be gated."
  (ase--with-repo
    (ase--commit ordo-self-repository '((".gitignore" . "*.elc\n")))
    (let ((final (car (ase--gate (ase--diff ordo-self-repository
                                            '((".gitignore" . "*.elc\n*.log\n")))))))
      (should (equal "refused" (plist-get final :status)))
      (should (equal "outside the gated tree: .gitignore" (plist-get final :note)))
      (should (ase--no-scratch-left)))))

(ert-deftest ase-gate-needs-you-for-an-edited-test ()
  (ase--with-repo
    (let ((final (car (ase--gate (ase--diff ordo-self-repository
                                            '(("test/test-demo.el"
                                               . "(ert-deftest ademo-one () (should (= 1 1)))\n")))))))
      (should (equal "needs-you" (plist-get final :status)))
      (should (equal "n/a" (plist-get final :static)))
      (should (equal "pass" (plist-get final :test)))
      (should (equal "changes an existing test: test/test-demo.el" (plist-get final :note))))))

(ert-deftest ase-gate-outs-a-suite-that-runs-fewer-tests-than-the-tree-defines ()
  "Exit 0 is not a pass when tests went missing: the fixture runner always
reports one test, and the proposal's tree defines two."
  (ase--with-repo
    (let ((final (car (ase--gate (ase--diff ordo-self-repository
                                            '(("test/test-more.el"
                                               . "(ert-deftest ademo-two () (should t))\n")))))))
      (should (equal "gated-out" (plist-get final :status)))
      (should (equal "fail" (plist-get final :test)))
      (should (equal "the suite ran 1 of the 2 tests the tree defines" (plist-get final :note))))))

(ert-deftest ase-gate-needs-you-for-what-other-agents-run ()
  (ase--with-repo
    (let ((final (car (ase--gate (ase--diff ordo-self-repository '(("bin/ordo" . "#!/bin/sh\n")))))))
      (should (equal "needs-you" (plist-get final :status)))
      (should (equal "changes what other agents run or read: bin/ordo" (plist-get final :note))))))

(ert-deftest ase-gate-judges-the-commit-and-not-the-working-tree ()
  "An uncommitted edit in the checkout is not part of what an apply commits,
so it is not part of what the gate measures either."
  (ase--with-repo
    (ase--write ordo-self-repository "ordo-demo.el" (ase--demo-returning 1 ";; FAILME\n"))
    (let ((final (car (ase--gate (ase--diff ordo-self-repository
                                            '(("README.org" . "* demo, edited\n")))))))
      (should (equal "accepted" (plist-get final :status))))))

(ert-deftest ase-gate-outs-a-diff-that-does-not-apply ()
  (ase--with-repo
    (let ((diff (ase--diff ordo-self-repository `(("ordo-demo.el" . ,(ase--demo-returning 2))))))
      (ase--commit ordo-self-repository `(("ordo-demo.el" . ,(ase--demo-returning 3))))
      (let ((final (car (ase--gate diff))))
        (should (equal "gated-out" (plist-get final :status)))
        (should (string-match-p "does not apply to the live checkout" (plist-get final :note)))
        (should (ase--no-scratch-left))))))

(defun ase--search (n)
  "A fixture ordo-search.el whose function returns N."
  (format ";;; ordo-search.el --- a fixture -*- lexical-binding: t; -*-
(defun ordo-search-demo () %s)
(provide 'ordo-search)
" n))

(defvar ase--baseline-codes nil
  "The CODE argument of each baseline cache file the score gate asked for, newest first.")

(defmacro ase--with-scores (base cand &rest body)
  "Run BODY with the score batch answering BASE for the baseline and CAND.
BASE and CAND stand for graded scores: the grading itself is stubbed out."
  (declare (indent 2))
  `(let ((orig (symbol-function 'ordo-loop--start))
         (ordo-eval-set-file (expand-file-name "test/fixtures/eval-set-sample.eld" ase-root)))
     (cl-letf (((symbol-function 'ordo-loop--preconditions) #'ignore)
               ((symbol-function 'ordo-loop--cache-file)
                (lambda (class _c &optional basep code)
                  (when basep (push code ase--baseline-codes))
                  (expand-file-name (format "cache-%s-%s.eld" class (if basep "base" "cand"))
                                    ordo-loop-scratch-directory)))
               ((symbol-function 'ordo-eval--better-p)
                (lambda (a b) (> (car a) (car b))))
               ((symbol-function 'ordo-loop--score) #'identity)
               ((symbol-function 'ordo-loop--start)
                (lambda (name command callback &optional env)
                  (let ((driver (and (member "-l" command)
                                     (seq-find (lambda (a) (string-match-p "/driver-" a))
                                               command))))
                    (if (not driver)
                        (funcall orig name command callback env)
                      (with-temp-file (concat driver ".result")
                        (prin1 (list :ok t :rankings
                                     (if (string-match-p "/candidate-[^/]*/driver-" driver)
                                         ,cand ,base))
                               (current-buffer)))
                      (funcall callback 0 "")
                      nil)))))
       ,@body)))

(defun ase--score (base cand)
  "Gate a retrieval proposal with the score batch answering BASE and CAND.
Return the final verdict."
  (ase--with-scores base cand
    (car (ase--gate (ase--diff ordo-self-repository
                               `(("ordo-search.el" . ,(ase--search 2))))))))

(ert-deftest ase-a-retrieval-proposal-runs-the-score-gate ()
  (ase--with-repo
    (ase--commit ordo-self-repository `(("ordo-search.el" . ,(ase--search 1))))
    (let* ((base '(:ok t :objective (0.50) :agrees (45 45) :folds (0.5 0.5 0.5 0.5 0.5)))
           (worse '(:ok t :objective (0.40) :agrees (45 45) :folds (0.4 0.4 0.4 0.4 0.4)))
           (final (ase--score base worse))
           (row (ase--row (plist-get final :journal))))
      (should (plist-get final :retrieval))
      (should (equal "rejected" (plist-get final :status)))
      (should (equal '(0.50) (plist-get final :before)))
      (should (equal '(0.40) (plist-get final :after)))
      (should (equal "b" (plist-get row :class)))
      (should (equal "rejected" (plist-get row :status)))
      (should-not (equal "-" (plist-get row :eval-set-hash)))
      (should (ase--no-scratch-left))
      (should (equal "accepted" (plist-get (ase--score base base) :status))))))

(ert-deftest ase-the-baseline-arms-are-keyed-by-the-live-retrieval-code ()
  "Applying a retrieval change must not leave later proposals scored
against arms cached from the code before it."
  (ase--with-repo
    (ase--commit ordo-self-repository `(("ordo-search.el" . ,(ase--search 1))))
    (let ((base '(:ok t :objective (0.50) :agrees (45 45) :folds (0.5 0.5 0.5 0.5 0.5)))
          (ase--baseline-codes nil))
      (ase--score base base)
      (ase--commit ordo-self-repository '(("README.org" . "* demo, edited\n")))
      (ase--score base base)
      (ase--commit ordo-self-repository `(("ordo-search.el" . ,(ase--search 3))))
      (ase--score base base)
      (pcase-let ((`(,third ,second ,first) ase--baseline-codes))
        (should (stringp first))
        (should (equal first second))
        (should-not (equal second third))))))

(ert-deftest ase-the-baseline-is-the-gated-commit-and-not-the-working-tree ()
  "The proposal is scored from an export of HEAD, so the baseline must be too."
  (ase--with-repo
    (ase--commit ordo-self-repository `(("ordo-search.el" . ,(ase--search 1))))
    (let ((base '(:ok t :objective (0.50) :agrees (45 45) :folds (0.5 0.5 0.5 0.5 0.5)))
          (ase--baseline-codes nil))
      (ase--score base base)
      (ase--write ordo-self-repository "ordo-search.el" (ase--search 7))
      (should (equal "accepted" (plist-get (ase--score base base) :status)))
      (should (equal (car ase--baseline-codes) (cadr ase--baseline-codes)))
      (should (ase--no-scratch-left)))))

(ert-deftest ase-a-retrieval-proposal-the-offline-fusion-disagrees-with-is-gated-out ()
  (ase--with-repo
    (ase--commit ordo-self-repository `(("ordo-search.el" . ,(ase--search 1))))
    (let* ((base '(:ok t :objective (0.50) :agrees (45 45) :folds (0.5 0.5 0.5 0.5 0.5)))
           (final (ase--score base (plist-put (copy-sequence base) :agrees '(40 45)))))
      (should (equal "gated-out" (plist-get final :status)))
      (should (string-match-p "only 40 of 45" (plist-get final :note))))))

(ert-deftest ase-a-crash-inside-a-stage-is-a-crashed-verdict ()
  "A signal in a sentinel must end the gate, not leave the caller waiting."
  (ase--with-repo
    (cl-letf (((symbol-function 'ordo-loop--test-verdict)
               (lambda (&rest _) (error "boom"))))
      (let ((final (car (ase--gate (ase--diff ordo-self-repository
                                              `(("ordo-demo.el" . ,(ase--demo-returning 2))))))))
        (should (equal "crashed" (plist-get final :status)))
        (should (string-match-p "boom" (plist-get final :note)))
        (should (plist-get final :journal))
        (should (ase--no-scratch-left))))))

(ert-deftest ase-the-gate-runs-under-bwrap-when-present ()
  (skip-unless (executable-find "bwrap"))
  (let ((sandbox (symbol-function 'ordo-loop--sandbox))
        (available (symbol-function 'ordo-loop--sandbox-available-p)))
    (ase--with-repo
      (cl-letf (((symbol-function 'ordo-loop--sandbox) sandbox)
                ((symbol-function 'ordo-loop--sandbox-available-p) available))
        (let ((final (car (ase--gate (ase--diff ordo-self-repository
                                                `(("ordo-demo.el" . ,(ase--demo-returning 2))))))))
          (should (equal "accepted" (plist-get final :status)))
          (should (ase--no-scratch-left)))))))

;;; The journal ----------------------------------------------------------------

(ert-deftest ase-journal-set-status-appends-the-note ()
  (ordo-test-with-temp-db
    (let ((id (ordo-loop--journal-insert
               (list :class "-" :kind "proposal" :target "ordo-demo.el" :diff "d"
                     :eval-set-hash "-" :status "accepted" :note "gates passed"))))
      (ordo-loop-journal-set-status id "applied" "sha abc")
      (let ((row (ase--row id)))
        (should (equal "applied" (plist-get row :status)))
        (should (string-suffix-p "\nsha abc" (plist-get row :note))))
      (ordo-loop-journal-set-status id "apply-failed" nil)
      (should (string-suffix-p "\nsha abc" (plist-get (ase--row id) :note))))))

;;; Self-improvement sessions -------------------------------------------------

(defmacro ase--with-self (&rest body)
  "Run BODY in `ase--with-repo' with no sessions, no gates and a temp store."
  (declare (indent 0))
  `(ase--with-repo
     (let ((ordo-session--registry (make-hash-table :test #'equal))
           (ordo-session-directory (make-temp-file "ase-sessions" t))
           (ordo-self--gates (make-hash-table :test #'equal)))
       (unwind-protect (progn ,@body)
         (delete-directory ordo-session-directory t)))))

(defun ase--self-session (&optional project)
  "Return a stub-backed session in a fresh worktree, or in PROJECT."
  (let ((wt (expand-file-name "self-test" ordo-self-worktree-directory)))
    (unless project
      (ase--git ordo-self-repository "worktree" "add" "-q" "--detach" wt "HEAD"))
    (ordo-session-create (make-ordo-test-backend) (or project wt) "self: test")))

(defun ase--turn (session)
  "End a turn of SESSION: `working', then `idle'."
  (ordo-session-set-status session 'working)
  (ordo-session-set-status session 'idle))

(defun ase--proposals (session)
  "SESSION's proposal entries, oldest first."
  (cl-remove-if-not (lambda (e) (eq (plist-get e :type) 'proposal))
                    (ordo-session-entries session)))

(defun ase--final-proposal (session)
  "Wait for SESSION's newest proposal to have a final verdict, and return it."
  (ordo-test-wait-until
   (lambda ()
     (let ((p (car (last (ase--proposals session)))))
       (and p (not (equal "gating" (plist-get (plist-get p :verdict) :status))) p)))
   60))

(defmacro ase--with-held-gates (calls &rest body)
  "Run BODY with the gate stubbed: each call is pushed on CALLS as (DIFF . CALLBACK)."
  (declare (indent 1))
  `(let (,calls)
     (cl-letf (((symbol-function 'ordo-loop-gate-proposal)
                (lambda (_repo diff callback) (push (cons diff callback) ,calls) nil)))
       ,@body)))

(ert-deftest ase-new-refuses-outside-a-git-checkout ()
  (let ((ordo-self-repository (make-temp-file "ase-nogit" t)))
    (unwind-protect
        (should-error (ordo-self-new) :type 'user-error)
      (delete-directory ordo-self-repository t))))

(ert-deftest ase-new-makes-a-worktree-under-the-directory ()
  (ase--with-self
    (let ((backend (make-ordo-test-backend)))
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "demo"))
                ((symbol-function 'ordo-session--choose-backend) (lambda (&rest _) "test"))
                ((symbol-function 'ordo-session-make-backend) (lambda (_) backend))
                ((symbol-function 'pop-to-buffer) #'ignore))
        (ordo-self-new)
        (let* ((session (ordo-test-wait-until
                         (lambda ()
                           (cl-find-if (lambda (s)
                                         (string-prefix-p
                                          (file-name-as-directory ordo-self-worktree-directory)
                                          (ordo-session-project s)))
                                       (ordo-session-all)))
                         10)))
          (unwind-protect
              (progn
                (should (equal (ase--git (ordo-session-project session) "rev-parse" "HEAD")
                               (ase--git ordo-self-repository "rev-parse" "HEAD")))
                (should (equal "self: demo" (ordo-session-title session)))
                (should (ordo-test-backend-methods backend 'start)))
            (kill-buffer (ordo-chat-open session))))))))

(ert-deftest ase-session-p-is-the-worktree-prefix ()
  (ase--with-self
    (should (ordo-self-session-p (ase--self-session)))
    (should-not (ordo-self-session-p (ase--self-session ordo-self-repository)))
    (should-not (ordo-self-session-p
                 (ase--self-session (concat ordo-self-worktree-directory "-sibling"))))))

(ert-deftest ase-an-idle-turn-with-changes-adds-a-proposal ()
  (ase--with-self
    (let ((session (ase--self-session)))
      (ase--write (ordo-session-project session) "ordo-demo.el" (ase--demo-returning 2))
      (ase--turn session)
      (let ((p (ase--final-proposal session)))
        (should (equal "accepted" (plist-get (plist-get p :verdict) :status)))
        (should (equal '("ordo-demo.el") (plist-get p :files)))
        (should (eq 'idle (ordo-session-status session)))
        (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
          (funcall (plist-get p :act) 'diff))
        (with-current-buffer (format "*ordo proposal %s/%s*"
                                    (ordo-session-id session) (plist-get p :id))
          (unwind-protect
              (progn
                (should (derived-mode-p 'diff-mode))
                (should buffer-read-only)
                (should (equal (file-name-as-directory (ordo-session-project session))
                               default-directory))
                (should (equal (plist-get p :diff) (buffer-string))))
            (kill-buffer)))))))

(ert-deftest ase-a-new-file-is-part-of-the-candidate ()
  (ase--with-self
    (let ((session (ase--self-session)))
      (ase--write (ordo-session-project session) "ordo-new.el"
                  ";;; ordo-new.el --- new -*- lexical-binding: t; -*-\n(provide 'ordo-new)\n")
      (ase--turn session)
      (should (member "ordo-new.el" (plist-get (ase--final-proposal session) :files))))))

(ert-deftest ase-an-idle-turn-without-changes-adds-nothing ()
  (ase--with-self
    (let ((session (ase--self-session)))
      (ase--turn session)
      (accept-process-output nil 1)
      (should-not (ase--proposals session)))))

(ert-deftest ase-the-same-diff-is-not-gated-twice ()
  (ase--with-self
    (let ((session (ase--self-session)))
      (ase--write (ordo-session-project session) "ordo-demo.el" (ase--demo-returning 2))
      (ase--turn session)
      (ase--final-proposal session)
      (ase--turn session)
      (accept-process-output nil 1)
      (should (= 1 (length (ase--proposals session)))))))

(ert-deftest ase-a-turn-during-a-gate-queues-only-the-newest-diff ()
  (ase--with-self
    (ase--with-held-gates calls
      (let* ((session (ase--self-session))
             (wt (ordo-session-project session))
             (pending (lambda () (plist-get (gethash (ordo-session-id session) ordo-self--gates)
                                            :pending))))
        (ase--write wt "ordo-demo.el" (ase--demo-returning 2))
        (ase--turn session)
        (ordo-test-wait-until (lambda () calls))
        (ase--write wt "ordo-demo.el" (ase--demo-returning 3))
        (ase--turn session)
        (ordo-test-wait-until (lambda () (string-search "() 3)" (or (funcall pending) ""))))
        (ase--write wt "ordo-demo.el" (ase--demo-returning 4))
        (ase--turn session)
        (ordo-test-wait-until (lambda () (string-search "() 4)" (or (funcall pending) ""))))
        (should (= 1 (length calls)))
        (funcall (cdar calls) '(:status "accepted"))
        (should (= 2 (length calls)))
        (should (string-search "() 4)" (caar calls)))
        (funcall (cdar calls) '(:status "accepted"))
        (accept-process-output nil 0.2)
        (should (= 2 (length calls)))
        (let ((ps (ase--proposals session)))
          (should (= 2 (length ps)))
          (should (plist-get (car ps) :superseded))
          (should-not (plist-get (cadr ps) :superseded))
          (should (equal (caar calls) (plist-get (cadr ps) :diff))))))))

(ert-deftest ase-a-plain-session-is-ignored ()
  (ase--with-self
    (let ((session (ase--self-session ordo-self-repository)))
      (ase--write ordo-self-repository "ordo-demo.el" (ase--demo-returning 2))
      (ase--turn session)
      (accept-process-output nil 1)
      (should-not (ase--proposals session)))))

(ert-deftest ase-approve-needs-confirmation ()
  (ase--with-self
    (ase--with-held-gates calls
      (let ((session (ase--self-session)))
        (ase--write (ordo-session-project session) "ordo-demo.el" (ase--demo-returning 2))
        (ase--turn session)
        (ordo-test-wait-until (lambda () calls))
        (funcall (cdar calls) '(:status "needs-you"))
        (let ((p (car (ase--proposals session))))
          (cl-letf (((symbol-function 'yes-or-no-p) #'ignore))
            (funcall (plist-get p :act) 'approve))
          (should-not (plist-get p :approved))
          (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) t)))
            (funcall (plist-get p :act) 'approve))
          (should (plist-get p :approved))
          (should (eq 'idle (ordo-session-status session))))
        (ase--write (ordo-session-project session) "ordo-demo.el" (ase--demo-returning 3))
        (ase--turn session)
        (ordo-test-wait-until (lambda () (= 2 (length calls))))
        (funcall (cdar calls) '(:status "accepted"))
        (should-error (funcall (plist-get (cadr (ase--proposals session)) :act) 'approve)
                      :type 'user-error)))))

(ert-deftest ase-back-to-back-turns-take-one-candidate-at-a-time ()
  "Two turns ending with no wait between them must not run git at once
in the worktree."
  (ase--with-self
    (let ((orig (symbol-function 'ordo-loop--start)) (live 0) (most 0)
          (wt (expand-file-name "self-test" ordo-self-worktree-directory)))
      (cl-letf (((symbol-function 'ordo-loop--start)
                 (lambda (name command callback &optional env)
                   (if (not (equal (list "git" "-C" wt) (seq-take command 3)))
                       (funcall orig name command callback env)
                     (setq most (max most (cl-incf live)))
                     (funcall orig name command
                              (lambda (exit out) (cl-decf live) (funcall callback exit out))
                              env)))))
        (let ((session (ase--self-session)))
          (ase--write (ordo-session-project session) "ordo-demo.el" (ase--demo-returning 2))
          (ase--turn session)
          (ase--turn session)
          (let ((p (ase--final-proposal session)))
            (accept-process-output nil 1)
            (should (= 1 most))
            (should (= 1 (length (ase--proposals session))))
            (should (string-search "() 2)" (plist-get p :diff)))
            (should-not (ordo-session-last-entry session 'notice))))))))

(ert-deftest ase-a-failed-take-adds-a-notice ()
  (ase--with-self
    (let* ((dir (expand-file-name "self-not-a-repo" ordo-self-worktree-directory))
           (session (progn (make-directory dir) (ase--self-session dir))))
      (should (ordo-self-session-p session))
      (ase--turn session)
      (let ((notice (ordo-test-wait-until
                     (lambda () (ordo-session-last-entry session 'notice)) 10)))
        (should (string-match-p "not gated: git add failed" (plist-get notice :text))))
      (should-not (ase--proposals session)))))

(ert-deftest ase-stderr-is-never-a-proposal ()
  (ase--with-self
    (let ((orig (symbol-function 'ordo-loop--start)))
      (cl-letf (((symbol-function 'ordo-loop--start)
                 (lambda (name command callback &optional env)
                   (if (member "diff" command)
                       (progn (funcall callback 0 "warning: something\n") nil)
                     (funcall orig name command callback env)))))
        (let ((session (ase--self-session)))
          (ase--turn session)
          (let ((notice (ordo-test-wait-until
                         (lambda () (ordo-session-last-entry session 'notice)) 10)))
            (should (string-match-p "printed no diff: warning: something"
                                    (plist-get notice :text))))
          (should-not (ase--proposals session)))))))

(ert-deftest ase-the-candidate-ignores-the-users-diff-config ()
  (ase--with-self
    (ase--with-held-gates calls
      (let ((process-environment
             (append '("GIT_CONFIG_COUNT=3"
                       "GIT_CONFIG_KEY_0=diff.noprefix" "GIT_CONFIG_VALUE_0=true"
                       "GIT_CONFIG_KEY_1=color.diff" "GIT_CONFIG_VALUE_1=always"
                       "GIT_CONFIG_KEY_2=diff.mnemonicPrefix" "GIT_CONFIG_VALUE_2=true")
                     process-environment))
            (session (ase--self-session)))
        (ase--write (ordo-session-project session) "ordo-demo.el" (ase--demo-returning 2))
        (ase--turn session)
        (ordo-test-wait-until (lambda () calls) 10)
        (should (string-prefix-p "diff --git a/ordo-demo.el b/ordo-demo.el\n" (caar calls)))
        (should (equal '("ordo-demo.el") (plist-get (car (ase--proposals session)) :files)))))))

(ert-deftest ase-resuming-or-the-pane-installs-the-gate ()
  "A session resumed after a restart is gated even if ordo-self.el never loaded."
  (ordo-test-with-temp-db
    (let ((ordo-session--registry (make-hash-table :test #'equal))
          (ordo-session-directory (make-temp-file "ase-sessions" t))
          (ordo-sessions--loaded t))
      (unwind-protect
          (dolist (entry-point
                   (list (lambda ()
                           (ordo-session--resume
                            (ordo-session-create (make-ordo-test-backend)
                                                ordo-session-directory "plain")))
                         (lambda ()
                           (cl-letf (((symbol-function 'display-buffer-in-side-window)
                                      #'ignore))
                             (ordo-sessions))
                           (kill-buffer ordo-sessions--buffer-name))))
            ;; The state of an Emacs that never loaded ordo-self.el.
            (unload-feature 'ordo-self t)
            (remove-hook 'ordo-session-events-functions #'ordo-self--on-event)
            (funcall entry-point)
            (should (memq 'ordo-self--on-event ordo-session-events-functions)))
        (require 'ordo-self)
        (delete-directory ordo-session-directory t)))))

;;; Applying a proposal ---------------------------------------------------------

(defvar ase--explode)

(defun ase--accepted-proposal (edits)
  "Start a self session through `ordo-self-new', make EDITS in its worktree, end a turn.
Return the session once its proposal has a final verdict."
  (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "demo"))
            ((symbol-function 'ordo-session--choose-backend) (lambda (&rest _) "test"))
            ((symbol-function 'ordo-session-make-backend) (lambda (_) (make-ordo-test-backend)))
            ((symbol-function 'pop-to-buffer) #'ignore))
    (ordo-self-new))
  (let ((session (ordo-test-wait-until (lambda () (car (ordo-session-all))) 10)))
    (pcase-dolist (`(,file . ,content) edits)
      (ase--write (ordo-session-project session) file content))
    (ase--turn session)
    (should (equal "accepted" (plist-get (plist-get (ase--final-proposal session) :verdict)
                                         :status)))
    session))

(defun ase--apply (session)
  "Press `A' on SESSION's newest proposal and wait for every step to finish."
  (let ((state (ordo-self--state session)))
    (funcall (plist-get (car (last (ase--proposals session))) :act) 'apply)
    (ordo-test-wait-until (lambda () (not (or ordo-self--applying
                                             (plist-get state :taking))))
                         30)))

(defun ase--notices (session)
  "The text of SESSION's notices, joined by newlines."
  (mapconcat (lambda (e) (plist-get e :text))
             (cl-remove-if-not (lambda (e) (eq (plist-get e :type) 'notice))
                               (ordo-session-entries session))
             "\n"))

(defun ase--applied-row (session)
  "The journal row of SESSION's newest proposal."
  (ase--row (plist-get (plist-get (car (last (ase--proposals session))) :verdict) :journal)))

(defmacro ase--with-daemon-log (running &rest body)
  "Run BODY with the daemon command appending its form to `log', a temp file.
RUNNING is what `server-running-p' returns."
  (declare (indent 1))
  `(let* ((log (expand-file-name "daemon.log" ordo-self-worktree-directory))
          (ordo-self-daemon-command
           (list "sh" "-c" (format "printf '%%s\\n' \"$1\" >> %s" log) "sh")))
     (cl-letf (((symbol-function 'server-running-p) (lambda (&rest _) ,running)))
       ,@body)))

(ert-deftest ase-apply-patches-commits-and-reloads ()
  (ase--with-self
    (load (expand-file-name "ordo-demo.el" ordo-self-repository) nil t t)
    (should (= 1 (ordo-demo-value)))
    (let ((session (ase--accepted-proposal `(("ordo-demo.el" . ,(ase--demo-returning 2))))))
      (ase--apply session)
      (let ((head (string-trim (ase--git ordo-self-repository "rev-parse" "HEAD")))
            (p (car (last (ase--proposals session)))))
        (should (= 2 (ordo-demo-value)))
        (should (equal "self: demo\n" (ase--git ordo-self-repository "log" "-1" "--format=%s")))
        (should (string-search "journal row"
                               (ase--git ordo-self-repository "log" "-1" "--format=%b")))
        (should (equal "applied" (plist-get (ase--applied-row session) :status)))
        (should (string-suffix-p (concat "sha " head) (plist-get (ase--applied-row session) :note)))
        (should (equal head (plist-get p :applied)))
        (should (string-search (format "Applied as %s and reloaded: ordo-demo.el" head)
                               (ase--notices session)))
        (should (string-empty-p (ase--git (ordo-session-project session) "diff" "HEAD")))))))

(ert-deftest ase-apply-checks-the-verdict-itself ()
  "The chat buffer decides whether to draw the key; this file decides whether
it works, because this file is one a proposal cannot change."
  (ase--with-self
    (ase--with-held-gates calls
      (let ((session (ase--self-session))
            (head (ase--git ordo-self-repository "rev-parse" "HEAD")))
        (ase--write (ordo-session-project session) "ordo-demo.el" (ase--demo-returning 2))
        (ase--turn session)
        (ordo-test-wait-until (lambda () calls))
        (funcall (cdar calls) '(:status "gated-out"))
        (cl-letf (((symbol-function 'ordo-chat--proposal-applicable-p) (lambda (_) t)))
          (should-error (ordo-self-apply session (plist-get (car (ase--proposals session)) :id))
                        :type 'user-error))
        (should (equal head (ase--git ordo-self-repository "rev-parse" "HEAD")))))))

(ert-deftest ase-a-signal-while-starting-an-apply-leaves-no-lock ()
  (ase--with-self
    (let ((session (ase--accepted-proposal `(("ordo-demo.el" . ,(ase--demo-returning 2))))))
      (cl-letf (((symbol-function 'make-temp-file) (lambda (&rest _) (error "disk full"))))
        (should-error (ordo-self-apply session (plist-get (car (last (ase--proposals session)))
                                                          :id))))
      (should-not ordo-self--applying))))

(ert-deftest ase-one-apply-at-a-time-for-the-whole-checkout ()
  "Two applies interleaved would each read the other's commit as its own."
  (ase--with-self
    (let ((session (ase--accepted-proposal `(("ordo-demo.el" . ,(ase--demo-returning 2)))))
          (head (ase--git ordo-self-repository "rev-parse" "HEAD"))
          (ordo-self--applying t))
      (should-error (funcall (plist-get (car (last (ase--proposals session))) :act) 'apply)
                    :type 'user-error)
      (should (equal head (ase--git ordo-self-repository "rev-parse" "HEAD"))))))

(ert-deftest ase-reload-skips-a-file-this-emacs-never-loaded ()
  "`ordo-serve.el' is for the daemon; loading it here because a proposal
touched it would install the daemon's display rule in the interactive Emacs."
  (ase--with-self
    (ase--write ordo-self-repository "ordo-never.el"
                "(defun ase--never-loaded () t)\n(provide 'ordo-never)\n")
    (should-not (ordo-self--reload '("ordo-never.el")))
    (should-not (fboundp 'ase--never-loaded))
    (should-not (featurep 'ordo-never))))

(ert-deftest ase-reload-does-not-depend-on-the-order-of-the-files ()
  "The diff lists files by name.  A file loaded before the one that defines
its macro would keep the old expansion."
  (ase--with-self
    (let ((write (lambda (n)
                   (ase--write ordo-self-repository "ordo-zz.el"
                               (format "(defmacro ase--zz () %d)\n(provide 'ordo-zz)\n" n)))))
      (unwind-protect
          (progn
            (funcall write 1)
            (ase--write ordo-self-repository "ordo-aa.el"
                        "(require 'ordo-zz)\n(defun ase--aa () (ase--zz))\n(provide 'ordo-aa)\n")
            (let ((load-path (cons ordo-self-repository load-path)))
              (load (expand-file-name "ordo-aa.el" ordo-self-repository) nil t t)
              (should (= 1 (ase--aa)))
              (funcall write 2)
              (should-not (ordo-self--reload '("ordo-aa.el" "ordo-zz.el")))
              (should (= 2 (ase--aa)))))
        (ignore-errors (unload-feature 'ordo-aa t))
        (ignore-errors (unload-feature 'ordo-zz t))))))

(ert-deftest ase-the-commit-message-carries-the-verdict ()
  (ase--with-self
    (let ((session (ase--accepted-proposal `(("ordo-demo.el" . ,(ase--demo-returning 2))))))
      (ase--apply session)
      (let ((body (ase--git ordo-self-repository "log" "-1" "--format=%B")))
        (should (string-search "Gate: static pass, test pass, score n/a." body))
        (should (string-search (format "Proposal from ordo session %s, journal row %s."
                                       (ordo-session-id session)
                                       (plist-get (ase--applied-row session) :id))
                               body))
        (should-not (string-search "Co-Authored-By" body))))))

(ert-deftest ase-apply-refuses-over-uncommitted-edits ()
  (ase--with-self
    (let ((session (ase--accepted-proposal `(("ordo-demo.el" . ,(ase--demo-returning 2)))))
          (head (ase--git ordo-self-repository "rev-parse" "HEAD")))
      (ase--write ordo-self-repository "ordo-demo.el" (ase--demo-returning 5))
      (let ((status (ase--git ordo-self-repository "status" "--porcelain")))
        (ase--apply session)
        (should (equal status (ase--git ordo-self-repository "status" "--porcelain")))
        (should (equal head (ase--git ordo-self-repository "rev-parse" "HEAD")))
        (should (string-search "() 5)" (with-temp-buffer
                                         (insert-file-contents
                                          (expand-file-name "ordo-demo.el" ordo-self-repository))
                                         (buffer-string))))
        (should (string-match-p "uncommitted changes" (ase--notices session)))
        (should (equal "accepted" (plist-get (ase--applied-row session) :status)))
        (should-not (plist-get (car (last (ase--proposals session))) :applied))))))

(ert-deftest ase-the-commit-holds-only-the-proposals-files ()
  (ase--with-self
    (let ((session (ase--accepted-proposal `(("ordo-demo.el" . ,(ase--demo-returning 2))))))
      (ase--write ordo-self-repository "notes.txt" "mine\n")
      (ase--git ordo-self-repository "add" "notes.txt")
      (ase--apply session)
      (should (equal "applied" (plist-get (ase--applied-row session) :status)))
      (should (equal "ordo-demo.el\n"
                     (ase--git ordo-self-repository "show" "--name-only" "--format=" "HEAD")))
      (should (equal "notes.txt\n"
                     (ase--git ordo-self-repository "diff" "--cached" "--name-only"))))))

(ert-deftest ase-a-reload-error-reverts-the-commit ()
  (ase--with-self
    (load (expand-file-name "ordo-demo.el" ordo-self-repository) nil t t)
    (let ((session (ase--accepted-proposal
                    `(("ordo-demo.el"
                       . ,(ase--demo-returning
                           2 "(when (boundp 'ase--explode) (error \"boom\"))\n")))))
          (ase--explode t))
      (ase--apply session)
      (should (string-match-p "\\`Revert \"self: demo\"\nself: demo\n\\'"
                              (ase--git ordo-self-repository "log" "-2" "--format=%s")))
      (should (string-match-p "\\`This reverts commit [0-9a-f]+: ordo-demo.el: boom\\.\n"
                              (ase--git ordo-self-repository "log" "-1" "--format=%b")))
      (should (= 1 (ordo-demo-value)))
      (let ((row (ase--applied-row session)))
        (should (equal "apply-failed" (plist-get row :status)))
        (should (string-search "boom" (plist-get row :note))))
      (should (string-match-p "Not applied: .*boom.*reverted" (ase--notices session)))
      ;; Loading the old file does not take back what the failed load added.
      (should (string-match-p "restart Emacs" (ase--notices session)))
      (should-not (plist-get (car (last (ase--proposals session))) :applied)))))

(ert-deftest ase-a-retrieval-file-is-reloaded-in-the-daemon ()
  (ase--with-self
    (ase--commit ordo-self-repository `(("ordo-search.el" . ,(ase--search 1))))
    (let ((base '(:ok t :objective (0.50) :agrees (45 45) :folds (0.5 0.5 0.5 0.5 0.5))))
      (ase--with-scores base base
        (ase--with-daemon-log t
          (let ((session (ase--accepted-proposal `(("ordo-search.el" . ,(ase--search 2))))))
            (ase--apply session)
            (should (equal "applied" (plist-get (ase--applied-row session) :status)))
            (should (string-search "score 0.5 -> 0.5."
                                   (ase--git ordo-self-repository "log" "-1" "--format=%b")))
            (let ((lines (with-temp-buffer (insert-file-contents log)
                                           (split-string (buffer-string) "\n" t))))
              (should (= 1 (length lines)))
              (should (string-search "(load " (car lines)))
              (should (string-search (prin1-to-string
                                      (expand-file-name "ordo-search.el" ordo-self-repository))
                                     (car lines))))))))))

(ert-deftest ase-a-missing-daemon-is-skipped-with-a-notice ()
  (ase--with-self
    (ase--commit ordo-self-repository `(("ordo-search.el" . ,(ase--search 1))))
    (let ((base '(:ok t :objective (0.50) :agrees (45 45) :folds (0.5 0.5 0.5 0.5 0.5))))
      (ase--with-scores base base
        (ase--with-daemon-log nil
          (let ((session (ase--accepted-proposal `(("ordo-search.el" . ,(ase--search 2))))))
            (ase--apply session)
            (should (equal "applied" (plist-get (ase--applied-row session) :status)))
            (should-not (file-exists-p log))
            (should (string-match-p "daemon" (ase--notices session)))))))))

(ert-deftest ase-a-daemon-reload-failure-reverts ()
  "The daemon fails its first reload; the undo reloads its previous files."
  (ase--with-self
    (ase--commit ordo-self-repository `(("ordo-search.el" . ,(ase--search 1))))
    (let ((base '(:ok t :objective (0.50) :agrees (45 45) :folds (0.5 0.5 0.5 0.5 0.5))))
      (ase--with-scores base base
        (ase--with-daemon-log t
          (let ((ordo-self-daemon-command
                 (list "sh" "-c" (format "printf '%%s\\n' \"$1\" >> %s; [ -e %s.ok ] && exit 0; touch %s.ok; exit 1"
                                         log log log)
                       "sh"))
                (session (ase--accepted-proposal `(("ordo-search.el" . ,(ase--search 2))))))
            (ase--apply session)
            (should (equal "apply-failed" (plist-get (ase--applied-row session) :status)))
            (should (string-prefix-p "Revert \"self: demo\"\n"
                                     (ase--git ordo-self-repository "log" "-2" "--format=%s")))
            (should (string-search "() 1)" (ase--git ordo-self-repository
                                                     "show" "HEAD:ordo-search.el")))
            (let ((lines (with-temp-buffer (insert-file-contents log)
                                           (split-string (buffer-string) "\n" t))))
              (should (= 2 (length lines)))
              (should (string-search "(load " (cadr lines))))
            (should (string-match-p "Not applied: the ordo daemon's reload exited 1.*reverted"
                                    (ase--notices session)))))))))

(ert-deftest ase-the-undo-keeps-staged-files-and-removes-added-ones ()
  (ase--with-self
    (load (expand-file-name "ordo-demo.el" ordo-self-repository) nil t t)
    (let ((session (ase--accepted-proposal
                    `(("ordo-demo.el"
                       . ,(ase--demo-returning
                           2 "(when (boundp 'ase--explode) (error \"boom\"))\n"))
                      ("ordo-extra.el"
                       . ";;; ordo-extra.el --- added -*- lexical-binding: t; -*-\n(provide 'ordo-extra)\n"))))
          (ase--explode t))
      (ase--write ordo-self-repository "notes.txt" "mine\n")
      (ase--git ordo-self-repository "add" "notes.txt")
      (ase--apply session)
      (should (equal "apply-failed" (plist-get (ase--applied-row session) :status)))
      (should (string-prefix-p "Revert \"self: demo\"\n"
                               (ase--git ordo-self-repository "log" "-2" "--format=%s")))
      (should (equal "A  notes.txt\n" (ase--git ordo-self-repository "status" "--porcelain")))
      (should-not (file-exists-p (expand-file-name "ordo-extra.el" ordo-self-repository)))
      (should (string-search "() 1)" (ase--git ordo-self-repository "show" "HEAD:ordo-demo.el")))
      (should-not (featurep 'ordo-extra))
      (should (= 1 (ordo-demo-value))))))

(ert-deftest ase-no-undo-over-a-newer-commit ()
  (ase--with-self
    (let ((session (ase--accepted-proposal `(("ordo-demo.el" . ,(ase--demo-returning 2))))))
      (cl-letf (((symbol-function 'ordo-self--reload)
                 (lambda (_files)
                   (ase--commit ordo-self-repository '(("other.txt" . "x\n")))
                   "boom")))
        (ase--apply session))
      (let ((self-sha (string-trim (ase--git ordo-self-repository "rev-parse" "HEAD^"))))
        (should (equal "fixture\nself: demo\n"
                       (ase--git ordo-self-repository "log" "-2" "--format=%s")))
        (should (equal "apply-failed" (plist-get (ase--applied-row session) :status)))
        (should (string-search (format "HEAD moved since the commit; revert %s by hand" self-sha)
                               (ase--notices session)))))))

(ert-deftest ase-no-undo-over-an-edit-made-during-the-apply ()
  (ase--with-self
    (let ((session (ase--accepted-proposal `(("ordo-demo.el" . ,(ase--demo-returning 2))))))
      (cl-letf (((symbol-function 'ordo-self--reload)
                 (lambda (_files)
                   (ase--write ordo-self-repository "ordo-demo.el" (ase--demo-returning 7))
                   "boom")))
        (ase--apply session))
      (let ((sha (string-trim (ase--git ordo-self-repository "rev-parse" "HEAD"))))
        (should (equal "self: demo\n" (ase--git ordo-self-repository "log" "-1" "--format=%s")))
        (should (string-search "() 7)" (with-temp-buffer
                                         (insert-file-contents
                                          (expand-file-name "ordo-demo.el" ordo-self-repository))
                                         (buffer-string))))
        (should (equal "apply-failed" (plist-get (ase--applied-row session) :status)))
        (should (string-search (format "uncommitted edits; revert %s by hand" sha)
                               (ase--notices session)))))))

(ert-deftest ase-a-signal-after-success-keeps-the-proposal-applied ()
  (ase--with-self
    (let ((session (ase--accepted-proposal `(("ordo-demo.el" . ,(ase--demo-returning 2))))))
      (cl-letf (((symbol-function 'ordo-self--reset-worktree)
                 (lambda (&rest _) (error "late"))))
        (ase--apply session))
      (should (equal "applied" (plist-get (ase--applied-row session) :status)))
      (should (plist-get (car (last (ase--proposals session))) :applied))
      (should-not (string-search "Not applied" (ase--notices session))))))

(ert-deftest ase-a-failed-commit-unapplies-the-patch ()
  (ase--with-self
    (let* ((session (ase--accepted-proposal `(("ordo-demo.el" . ,(ase--demo-returning 2)))))
           (hooks (expand-file-name "hooks" ordo-self-worktree-directory))
           (head (ase--git ordo-self-repository "rev-parse" "HEAD")))
      (ase--write hooks "pre-commit" "#!/bin/sh\nexit 1\n")
      (set-file-modes (expand-file-name "pre-commit" hooks) #o755)
      (ase--git ordo-self-repository "config" "core.hooksPath" hooks)
      (let ((status (ase--git ordo-self-repository "status" "--porcelain")))
        (ase--apply session)
        (should (equal status (ase--git ordo-self-repository "status" "--porcelain")))
        (should (equal head (ase--git ordo-self-repository "rev-parse" "HEAD")))
        (should (equal "apply-failed" (plist-get (ase--applied-row session) :status)))
        (should (string-match-p "Not applied: git commit failed" (ase--notices session)))))))

(ert-deftest ase-apply-refuses-while-working ()
  (ase--with-self
    (let ((session (ase--accepted-proposal `(("ordo-demo.el" . ,(ase--demo-returning 2)))))
          (head (ase--git ordo-self-repository "rev-parse" "HEAD")))
      (ordo-session-set-status session 'working)
      (should-error (funcall (plist-get (car (last (ase--proposals session))) :act) 'apply)
                    :type 'user-error)
      (accept-process-output nil 0.5)
      (should (equal head (ase--git ordo-self-repository "rev-parse" "HEAD")))
      (should (equal "" (ase--git ordo-self-repository "status" "--porcelain"))))))

(ert-deftest ase-apply-moves-the-worktree-and-keeps-newer-edits ()
  "An edit made after the proposal survives as a change against the new commit."
  (ase--with-self
    (let* ((session (ase--accepted-proposal `(("ordo-demo.el" . ,(ase--demo-returning 2)))))
           (wt (ordo-session-project session)))
      (ase--write wt "ordo-demo.el" (ase--demo-returning 3))
      (ase--apply session)
      (should (equal "applied" (plist-get (ase--applied-row session) :status)))
      (should (equal (ase--git ordo-self-repository "rev-parse" "HEAD")
                     (ase--git wt "rev-parse" "HEAD")))
      (should (string-search "() 3)" (with-temp-buffer
                                       (insert-file-contents (expand-file-name "ordo-demo.el" wt))
                                       (buffer-string))))
      (should (string-search "-(defun ordo-demo-value () 2)" (ase--git wt "diff" "HEAD"))))))

(ert-deftest ase-apply-leaves-a-worktree-with-newer-staged-changes ()
  (ase--with-self
    (let* ((session (ase--accepted-proposal `(("ordo-demo.el" . ,(ase--demo-returning 2)))))
           (wt (ordo-session-project session))
           (head (ase--git wt "rev-parse" "HEAD")))
      (ase--write wt "ordo-demo.el" (ase--demo-returning 3))
      (ase--git wt "add" "-A")
      (ase--apply session)
      (should (equal "applied" (plist-get (ase--applied-row session) :status)))
      (should (equal head (ase--git wt "rev-parse" "HEAD")))
      (should (string-search "() 3)" (with-temp-buffer
                                       (insert-file-contents (expand-file-name "ordo-demo.el" wt))
                                       (buffer-string))))
      (should (string-match-p "worktree has newer changes" (ase--notices session))))))

(ert-deftest ase-apply-refuses-after-the-checkout-moved-and-the-next-turn-regates ()
  "Two sessions with disjoint changes: applying the first moves HEAD, so
the second's verdict no longer covers the checkout."
  (ase--with-self
    (let* ((wt1 (expand-file-name "self-one" ordo-self-worktree-directory))
           (wt2 (expand-file-name "self-two" ordo-self-worktree-directory))
           (_ (progn (ase--git ordo-self-repository "worktree" "add" "-q" "--detach" wt1 "HEAD")
                     (ase--git ordo-self-repository "worktree" "add" "-q" "--detach" wt2 "HEAD")))
           (s1 (ordo-session-create (make-ordo-test-backend) wt1 "self: one"))
           (s2 (ordo-session-create (make-ordo-test-backend) wt2 "self: two")))
      (ase--write wt1 "ordo-demo.el" (ase--demo-returning 2))
      (ase--write wt2 "ordo-new.el"
                  ";;; ordo-new.el --- new -*- lexical-binding: t; -*-\n(provide 'ordo-new)\n")
      (ase--turn s1)
      (ase--turn s2)
      (let ((gated (string-trim (ase--git ordo-self-repository "rev-parse" "HEAD"))))
        (should (equal gated (plist-get (plist-get (ase--final-proposal s1) :verdict) :head)))
        (should (equal gated (plist-get (plist-get (ase--final-proposal s2) :verdict) :head))))
      (ase--apply s1)
      (let ((head (ase--git ordo-self-repository "rev-parse" "HEAD")))
        (ase--apply s2)
        (should (equal head (ase--git ordo-self-repository "rev-parse" "HEAD")))
        (should-not (file-exists-p (expand-file-name "ordo-new.el" ordo-self-repository)))
        (should-not (plist-get (car (last (ase--proposals s2))) :applied))
        (should (string-search "The checkout moved since this proposal was gated; \
end another turn to gate it again" (ase--notices s2)))
        (ase--turn s2)
        (ordo-test-wait-until (lambda () (= 2 (length (ase--proposals s2)))) 10)
        (let ((fresh (ase--final-proposal s2)))
          (should (equal (string-trim head) (plist-get (plist-get fresh :verdict) :head)))
          (should (plist-get (car (ase--proposals s2)) :superseded))
          (ase--apply s2)
          (should (plist-get (car (last (ase--proposals s2))) :applied))
          (should (file-exists-p (expand-file-name "ordo-new.el" ordo-self-repository))))))))

(ert-deftest ase-the-daemon-reload-times-out ()
  "A hung daemon must fail the reload, which reverts, rather than hold `A'."
  (should (member "--timeout=120"
                  (eval (car (get 'ordo-self-daemon-command 'standard-value)) t))))

(ert-deftest ase-a-failed-take-clears-taking-even-if-the-notice-signals ()
  (ase--with-self
    (let* ((session (ase--self-session))
           (state (ordo-self--state session)))
      (plist-put state :taking t)
      (cl-letf (((symbol-function 'ordo-session-add-entry) (lambda (&rest _) (error "no"))))
        (should-error (ordo-self--failed session "x")))
      (should-not (plist-get state :taking)))))

(provide 'test-ordo-self)
;;; test-ordo-self.el ends here
