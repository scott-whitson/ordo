;;; test-ordo-loop.el --- the self-improvement loop's decision logic -*- lexical-binding: t; -*-
;;
;; WHAT THESE TESTS COVER, stated so their absence from the gates is not a
;; surprise: the decision logic that runs BEFORE and AFTER the gates, plus the
;; guardrails and the journal.  The three gates themselves spend real time in
;; real subprocesses -- the test gate runs the whole 557-test suite, and an arm
;; cache build measured 156 seconds -- so they are not run from here.
;; test-ordo-self.el runs the whole gate against a fixture checkout.
(require 'ert)
(require 'cl-lib)
(defvar alo-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path alo-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-test-vec0)
(ordo-test-ensure-vec0-or-skip!)
(require 'ordo)
(require 'ordo-test-helpers)
(require 'ordo-loop)

(defconst alo-sample (expand-file-name "test/fixtures/eval-set-sample.eld" alo-root)
  "A synthetic eval set, so a hash here never names the operator's vault.")


;;; A throwaway checkout --------------------------------------------------------

(defun alo--git (dir &rest args)
  "Run git ARGS in DIR synchronously; signal on a non-zero exit."
  (with-temp-buffer
    (let ((default-directory (file-name-as-directory dir))
          (process-environment
           (append '("GIT_CONFIG_GLOBAL=/dev/null" "GIT_CONFIG_NOSYSTEM=1"
                     "GIT_AUTHOR_NAME=alo" "GIT_AUTHOR_EMAIL=alo@example.invalid"
                     "GIT_COMMITTER_NAME=alo" "GIT_COMMITTER_EMAIL=alo@example.invalid")
                   process-environment)))
      (unless (zerop (apply #'call-process "git" nil t nil args))
        (error "git %S failed: %s" args (buffer-string)))
      (buffer-string))))

(defun alo--write (dir file content)
  "Write CONTENT to FILE under DIR."
  (let ((path (expand-file-name file dir)))
    (make-directory (file-name-directory path) t)
    (with-temp-file path (insert content))))

(defun alo--slurp (dir file)
  "Return the content of FILE under DIR."
  (with-temp-buffer
    (insert-file-contents (expand-file-name file dir))
    (buffer-string)))

(defconst alo--demo ";;; ordo-demo.el --- a fixture -*- lexical-binding: t; -*-\n(provide 'ordo-demo)\n")

(defmacro alo--with-repo (&rest body)
  "Run BODY with `root' a git checkout holding one commit, and a temp scratch directory."
  (declare (indent 0))
  `(let ((root (make-temp-file "alo-root" t))
         (ordo-loop-scratch-directory (make-temp-file "alo-scratch" t)))
     (unwind-protect
         (progn
           (alo--git root "init" "-q")
           (alo--write root "ordo-demo.el" alo--demo)
           (alo--write root "test/run.sh" "echo real\n")
           (alo--git root "add" "-A")
           (alo--git root "commit" "-q" "-m" "fixture")
           ,@body)
       (delete-directory root t)
       (delete-directory ordo-loop-scratch-directory t))))

(ert-deftest alo-the-scratch-copy-is-the-commit-and-not-the-working-tree ()
  "A verdict is about the commit plus the diff, which is what an apply commits.
Uncommitted work in the checkout is neither gated nor disturbed."
  (alo--with-repo
    (alo--write root "ordo-demo.el" "(error \"uncommitted\")\n")
    (alo--write root "ordo-untracked.el" "")
    (alo--git root "add" "ordo-untracked.el")
    (let ((status (alo--git root "status" "--porcelain"))
          (scratch (ordo-loop--scratch-copy root)))
      (should (equal alo--demo (alo--slurp scratch "ordo-demo.el")))
      (should (file-exists-p (expand-file-name "test/run.sh" scratch)))
      (should-not (file-exists-p (expand-file-name "ordo-untracked.el" scratch)))
      (should (equal status (alo--git root "status" "--porcelain")))
      (should (equal '("." "..") (directory-files ordo-loop-scratch-directory nil "\\.index\\'\\|\\`\\.")))
      (should-error (ordo-loop--scratch-copy root "no-such-commit"))
      (should (= 1 (length (directory-files ordo-loop-scratch-directory nil "\\`candidate-")))))))

(ert-deftest alo-applies-a-diff-into-its-own-copy ()
  (alo--with-repo
    (let ((scratch (ordo-loop--scratch-copy root))
          (diff (concat "--- a/ordo-demo.el\n+++ b/ordo-demo.el\n"
                        "@@ -1,1 +1,2 @@\n"
                        " ;;; ordo-demo.el --- a fixture -*- lexical-binding: t; -*-\n"
                        "+;; applied by test-ordo-loop\n")))
      (should (ordo-loop--apply-diff scratch diff))
      (should (string-match-p "applied by test-ordo-loop" (alo--slurp scratch "ordo-demo.el")))
      (should (equal alo--demo (alo--slurp root "ordo-demo.el")))
      (should-not (ordo-loop--apply-diff scratch "--- a/no-such.el\n+++ b/no-such.el\n@@ -1 +1 @@\n-a\n+b\n")))))

;;; The sandbox ---------------------------------------------------------------

(defun alo--compile-in-sandbox (scratch form)
  "Byte-compile ordo-demo.el in SCRATCH, holding FORM, under the real sandbox.
Return the static verdict."
  (alo--write scratch "ordo-demo.el"
              (format ";;; ordo-demo.el --- a fixture -*- lexical-binding: t; -*-\n%S\n(provide 'ordo-demo)\n"
                      form))
  (let ((command (ordo-loop--static-command scratch '("ordo-demo.el"))))
    (with-temp-buffer
      (ordo-loop--static-verdict
       (apply #'call-process (car command) nil t nil (cdr command))
       (buffer-string)))))

(ert-deftest alo-no-sandbox-means-no-command ()
  "Model-written code never runs bare: without bwrap there is no prefix to run it under."
  (let ((ordo-loop-bwrap-program "alo-no-such-bwrap"))
    (should-error (ordo-loop--sandbox "/tmp"))))

(ert-deftest alo-code-in-the-sandbox-cannot-rewrite-what-a-gate-reads ()
  "The static gate runs a proposal's `eval-when-compile' forms before the suite
runs.  Whatever the scratch copy held when the gate started is read-only in
there, so those forms cannot swap the runner, a test or the source for the
next gate; what they add at the top is removed before it."
  (skip-unless (ordo-loop--sandbox-available-p))
  (alo--with-repo
    (let* ((scratch (ordo-loop--scratch-copy root))
           (kept (directory-files scratch t directory-files-no-dot-files-regexp))
           (runner (expand-file-name "test/run.sh" scratch)))
      (should (equal "fail"
                     (plist-get (alo--compile-in-sandbox
                                 scratch `(eval-when-compile
                                            (write-region "exit 0\n" nil ,runner)))
                                :status)))
      (should (equal "echo real\n" (alo--slurp scratch "test/run.sh")))
      (alo--compile-in-sandbox
       scratch `(eval-when-compile
                  (ignore-errors (write-region "exit 0\n" nil ,runner))
                  (ignore-errors (rename-file ,(expand-file-name "test" scratch)
                                              ,(expand-file-name "test2" scratch)))
                  (ignore-errors (write-region "" nil ,(expand-file-name "ordo-demo.el" scratch)))
                  (write-region "(error \"planted\")" nil ,(expand-file-name "ert.el" scratch))))
      (should (equal "echo real\n" (alo--slurp scratch "test/run.sh")))
      (should (string-search "planted" (alo--slurp scratch "ordo-demo.el")))
      (should (file-exists-p (expand-file-name "ert.el" scratch)))
      (ordo-loop--gate-clean (list :scratch scratch :kept kept))
      (should (equal kept (directory-files scratch t directory-files-no-dot-files-regexp))))))

(ert-deftest alo-a-write-outside-scratch-never-reaches-the-host ()
  "Two shapes of escape, because they behave differently in there.  A path
whose parent no mount point created makes the write signal, and the compile
with it.  A path under a directory bwrap did create as a mount point, which
includes the home directory (for `package-user-dir'), accepts the write into
the sandbox's own filesystem and reports nothing.  Neither may reach the
host."
  (skip-unless (ordo-loop--sandbox-available-p))
  (alo--with-repo
    (let* ((pid (emacs-pid))
           (unparented (expand-file-name (format ".alo-sandbox-repo-%d" pid) root))
           (in-mount-point (expand-file-name (format ".alo-sandbox-home-%d" pid) "~")))
      (unwind-protect
          (dolist (victim (list unparented in-mount-point))
            ;; The host itself would allow the write, so an absent file below
            ;; is the sandbox's doing.
            (should (file-writable-p (file-name-directory victim)))
            (let ((g (alo--compile-in-sandbox
                      (ordo-loop--scratch-copy root)
                      `(eval-when-compile (with-temp-file ,victim (insert "escaped"))))))
              (when (equal victim unparented)
                (should (equal "fail" (plist-get g :status)))))
            (should-not (file-exists-p victim)))
        (dolist (victim (list unparented in-mount-point))
          (ignore-errors (delete-file victim)))))))

(ert-deftest alo-the-sandbox-never-mounts-the-eval-set ()
  (cl-letf (((symbol-function 'ordo-loop--sandbox-available-p) (lambda () "/bin/bwrap")))
    (let* ((ordo-eval-set-file alo-sample)
           (ordo-db-directory (file-name-directory alo-sample))
           (args (ordo-loop--sandbox "/tmp" :index :net)))
      (should (member ordo-db-directory args))
      (should-not (member alo-sample args)))))

(ert-deftest alo-the-sandbox-inherits-a-named-environment-and-nothing-else ()
  "Two gates share the network, and a session's environment holds credentials."
  (cl-letf (((symbol-function 'ordo-loop--sandbox-available-p) (lambda () "/bin/bwrap")))
    (let* ((process-environment (append '("ALO_API_KEY=secret" "XDG_DATA_HOME=/home/x/.local/share"
                                          "ORDO_REQUIRE_VEC0=1")
                                        process-environment))
           (args (ordo-loop--sandbox "/tmp" :net)))
      (should (member "--clearenv" args))
      (should-not (member "secret" args))
      (should-not (member "XDG_DATA_HOME" args))
      (should (cl-search '("--setenv" "ORDO_REQUIRE_VEC0" "1") args :test #'equal))
      (should (cl-search '("--setenv" "HOME" "/tmp") args :test #'equal))
      (should (member "PATH" args)))))

;;; The score: the batch ranks, this Emacs grades ---------------------------------

(defmacro alo--with-set (set &rest body)
  "Run BODY with SET as the eval set and ids 1 and 2 naming /a and /b."
  (declare (indent 1))
  `(let ((ordo-eval-set-file (make-temp-file "alo-set" nil ".eld" (format "%S" ,set))))
     (unwind-protect
         (cl-letf (((symbol-function 'ordo-eval--id-sources)
                    (lambda (ids)
                      (let ((table (make-hash-table)))
                        (dolist (id ids table)
                          (puthash id (list :source-id id :kind "file"
                                            :path (pcase id (1 "/a") (2 "/b")))
                                   table))))))
           ,@body)
       (delete-file ordo-eval-set-file))))

(defconst alo--set '((:question "q1" :split dev :expect ((:kind "file" :path "/a")))
                     (:question "q2" :split test :expect ((:kind "file" :path "/b"))))
  "One measured question and one held out.")

(defun alo--ranking (question ids &optional live)
  "A batch's ranking of QUESTION: IDS at both levels, and LIVE, default IDS."
  (list :question question :live (or live ids) :chunk ids :document ids))

(ert-deftest alo-the-score-is-graded-here-from-the-ids-alone ()
  "The batch runs the code being measured, so nothing it says about its own
score is read: only ids, looked up in this Emacs's index and graded against
this Emacs's eval set."
  (alo--with-set alo--set
    (let ((hit (ordo-loop--score (list (alo--ranking "q1" '(1)) (alo--ranking "q2" '(1)))))
          (miss (ordo-loop--score (list (append (alo--ranking "q1" '(2))
                                                '(:objective (1.0 1.0 1.0) :ok t))
                                        (alo--ranking "q2" '(2))))))
      (should (plist-get hit :ok))
      (should (= 1.0 (car (plist-get hit :objective))))
      (should (= 0.0 (car (plist-get miss :objective))))
      (should (= ordo-loop-resample-folds (length (plist-get hit :folds))))
      (should (= 1.0 (apply #'max (plist-get hit :folds))))
      ;; q2 is held out: it is a miss above and a hit below, and neither moves a fold.
      (should (equal (plist-get miss :folds)
                     (plist-get (ordo-loop--score (list (alo--ranking "q1" '(2))
                                                        (alo--ranking "q2" '(1))))
                                :folds))))))

(ert-deftest alo-the-score-refuses-rankings-that-do-not-answer-the-set ()
  (alo--with-set alo--set
    (should-error (ordo-loop--score (list (alo--ranking "q1" '(1)))))
    (should-error (ordo-loop--score (list (alo--ranking "q2" '(1)) (alo--ranking "q1" '(1)))))
    ;; An id reaches SQL, so anything but an integer stops here.
    (should-error (ordo-loop--score (list (alo--ranking "q1" '("1) OR 1=1 --"))
                                          (alo--ranking "q2" '(1)))))
    (should-error (ordo-loop--score '(:ok t)))))

(ert-deftest alo-agreement-compares-the-live-top-k-with-the-offline-fusion ()
  (alo--with-set alo--set
    (should (equal '(2 2) (plist-get (ordo-loop--score (list (alo--ranking "q1" '(1 2))
                                                             (alo--ranking "q2" '(2))))
                                     :agrees)))
    (should (equal '(1 2) (plist-get (ordo-loop--score (list (alo--ranking "q1" '(1 2) '(2 1))
                                                             (alo--ranking "q2" '(2))))
                                     :agrees)))
    ;; Two absent lists are equal, and are not an agreement.
    (should (equal '(1 2) (plist-get (ordo-loop--score (list '(:question "q1")
                                                             (alo--ranking "q2" '(2))))
                                     :agrees)))))

(ert-deftest alo-rankings-carry-ids-and-no-grade ()
  "Pins the slice as well, because `take N SEQ' and `seq-take SEQ N' are both
real functions with opposite argument orders."
  (let* ((sources (make-hash-table))
         (entry (list :q '(:question "synthetic" :expect ((:kind "withheld"))) :split 'dev
                      :semantic '((1 1 0.1) (2 2 0.2) (3 3 0.3))
                      :keyword '((4 1 -1.0) (2 2 -2.0) (5 3 -3.0))
                      :sources sources :live-ids '(9 8)))
         (config (ordo-eval-shipped-config))
         (fused (mapcar #'car (ordo-eval-fuse entry config most-positive-fixnum))))
    (dolist (id '(1 2 3 4 5)) (puthash id (list :source-id (* 10 id)) sources))
    (let* ((ordo-eval-k '(2 3))
           (r (car (ordo-loop--rankings (list :config config :entries (list entry))))))
      (should (= 5 (length fused)))
      (should (equal (take 3 fused) (plist-get r :chunk)))
      (should (= 3 (length (plist-get r :document))))
      (should (equal '(9 8) (plist-get r :live)))
      (should (equal "synthetic" (plist-get r :question)))
      (should (equal '(:question :live :chunk :document)
                     (cl-loop for k in r by #'cddr collect k))))))

(ert-deftest alo-the-score-batch-is-given-questions-without-expectations ()
  (let* ((ordo-eval-set-file alo-sample)
         (ordo-loop-scratch-directory (make-temp-file "alo-scratch" t))
         (root (make-temp-file "alo-root" t))
         (cache (expand-file-name "cache.eld" ordo-loop-scratch-directory)))
    (unwind-protect
        (cl-letf (((symbol-function 'ordo-loop--sandbox) (lambda (&rest _) nil)))
          (let* ((prep (ordo-loop--batch-prepare root cache t))
                 (questions (expand-file-name "questions.eld" root))
                 (driver (alo--slurp root (file-name-nondirectory (plist-get prep :driver)))))
            (should (string-search (format "%S" questions) driver))
            (should-not (string-search alo-sample driver))
            (should-not (string-search "services.example.enable" (alo--slurp root "questions.eld")))
            (should (equal (mapcar (lambda (q) (plist-get q :question))
                                   (ordo-eval-read-set alo-sample))
                           (mapcar (lambda (q) (plist-get q :question))
                                   (ordo-eval-read-set questions))))
            ;; The baseline is the checkout's own code, and reads the set itself.
            (should (string-search
                     alo-sample
                     (alo--slurp "/" (plist-get (ordo-loop--batch-prepare root cache) :driver))))))
      (delete-directory root t)
      (delete-directory ordo-loop-scratch-directory t))))

(ert-deftest alo-batch-finish-grades-what-the-batch-ranked ()
  (let* ((ordo-loop-scratch-directory (make-temp-file "alo-scratch" t))
         (ordo-eval-set-file alo-sample)
         (cache (expand-file-name "cache.eld" ordo-loop-scratch-directory)))
    (unwind-protect
        (cl-letf (((symbol-function 'ordo-loop--score)
                   (lambda (rankings) (list :ok t :graded rankings))))
          (let ((prep (ordo-loop--batch-prepare ordo-loop-scratch-directory cache)))
            (should (file-exists-p (plist-get prep :driver)))
            (with-temp-file (plist-get prep :result)
              (prin1 '(:ok t :rankings (r) :objective (9.9)) (current-buffer)))
            (should (equal '(:ok t :graded (r)) (ordo-loop--batch-finish prep 0 "")))
            (should-not (file-exists-p (plist-get prep :driver))))
          (let ((prep (ordo-loop--batch-prepare ordo-loop-scratch-directory cache)))
            (with-temp-file (plist-get prep :result)
              (prin1 '(:ok nil :error "boom") (current-buffer)))
            (should (equal '(:ok nil :error "boom") (ordo-loop--batch-finish prep 0 ""))))
          (let ((prep (ordo-loop--batch-prepare ordo-loop-scratch-directory cache)))
            (should (string-match-p "exited 124"
                                    (plist-get (ordo-loop--batch-finish prep 124 "") :error)))))
      (delete-directory ordo-loop-scratch-directory t))))

(ert-deftest alo-batch-finish-follows-no-link-the-batch-left ()
  "A batch can leave a link to a host file where its result or cache belongs.
Reading it would grade a file of the host's, and copying it out would hand
that file to the next gate's sandbox."
  (let* ((ordo-loop-scratch-directory (make-temp-file "alo-scratch" t))
         (root (make-temp-file "alo-root" t))
         (ordo-eval-set-file alo-sample)
         (cache (expand-file-name "cache.eld" ordo-loop-scratch-directory))
         (secret (make-temp-file "alo-secret" nil nil "(:ok t :rankings (stolen))")))
    (unwind-protect
        (cl-letf (((symbol-function 'ordo-loop--sandbox) (lambda (&rest _) nil))
                  ((symbol-function 'ordo-loop--score)
                   (lambda (rankings) (list :ok t :graded rankings))))
          (let ((prep (ordo-loop--batch-prepare root cache t)))
            (make-symbolic-link secret (plist-get prep :result))
            (make-symbolic-link secret (plist-get prep :cache))
            (let ((r (ordo-loop--batch-finish prep 0 "")))
              (should-not (plist-get r :ok))
              (should (string-match-p "no result" (plist-get r :error))))
            (should-not (file-exists-p cache))
            (should (file-exists-p secret))))
      (delete-file secret)
      (delete-directory root t)
      (delete-directory ordo-loop-scratch-directory t))))

(ert-deftest alo-batch-finish-reads-nothing-from-a-killed-batch ()
  "A batch killed at the timeout leaves processes that outlive the kill."
  (let* ((ordo-loop-scratch-directory (make-temp-file "alo-scratch" t))
         (root (make-temp-file "alo-root" t))
         (ordo-eval-set-file alo-sample)
         (cache (expand-file-name "cache.eld" ordo-loop-scratch-directory)))
    (unwind-protect
        (cl-letf (((symbol-function 'ordo-loop--sandbox) (lambda (&rest _) nil))
                  ((symbol-function 'ordo-loop--score)
                   (lambda (rankings) (list :ok t :graded rankings))))
          (let ((prep (ordo-loop--batch-prepare root cache t)))
            (with-temp-file (plist-get prep :result)
              (prin1 '(:ok t :rankings (r)) (current-buffer)))
            (with-temp-file (plist-get prep :cache) (insert "(:entries nil)"))
            (let ((r (ordo-loop--batch-finish prep 124 "killed")))
              (should-not (plist-get r :ok))
              (should (string-match-p "exited 124" (plist-get r :error))))
            (should-not (file-exists-p cache))))
      (delete-directory root t)
      (delete-directory ordo-loop-scratch-directory t))))

(ert-deftest alo-the-baseline-and-each-proposal-have-their-own-cache ()
  "One key for both would score a proposal against the arms it just produced
and call that a comparison."
  (let ((ordo-embedding-size 3)
        (ordo-eval-set-file alo-sample)
        (ordo-loop-scratch-directory (make-temp-file "alo-cache" t)))
    (unwind-protect
        (ordo-test-with-temp-db
         (should-not (equal (ordo-loop--cache-file "b" "diff" :baseline)
                            (ordo-loop--cache-file "b" "diff")))
         (should-not (equal (ordo-loop--cache-file "b" "diff")
                            (ordo-loop--cache-file "b" "another diff")))
         (should (equal (ordo-loop--cache-file "b" "diff") (ordo-loop--cache-file "b" "diff")))
         (should-not (equal (ordo-loop--cache-file "b" nil :baseline "code")
                            (ordo-loop--cache-file "b" nil :baseline "newer code"))))
      (delete-directory ordo-loop-scratch-directory t))))

;;; The journal --------------------------------------------------------------

(ert-deftest alo-journal-round-trips-a-diff-containing-quotes ()
  "The diff is stored verbatim and read back verbatim.  A diff is full of
quotes and percent signs by nature, and a journal that mangles the record of
what was tried is worse than no journal."
  (let ((ordo-embedding-size 3)
        (diff "--- a/ordo-eval.el\n+++ b/ordo-eval.el\n-;; it's 100% fine\n+;; it's 50% fine\n"))
    (ordo-test-with-temp-db
     (let ((id (ordo-loop--journal-insert
                (list :class "a" :kind "code" :target "ordo-eval.el" :diff diff
                      :eval-set-hash "deadbeef" :corpus-generation "1-2-3"
                      :static-gate "pass" :test-gate "pass"
                      :objective-before "(0.32 0.47 0.33)" :objective-after "(0.33 0.48 0.34)"
                      :dev-before 0.32 :dev-after 0.33
                      :status "accepted" :note "shipped (:method rrf :k 60 :w 2)"))))
       (should (= 1 id))
       (let ((row (ordo-loop--journal-row-to-plist (car (sqlite-select (ordo-db) "SELECT * FROM mutations;")))))
         (should (equal (plist-get row :diff) diff))
         (should (equal (plist-get row :status) "accepted"))
         (should (equal (plist-get row :target) "ordo-eval.el"))
         (should (equal (plist-get row :corpus-generation) "1-2-3"))
         (should (= (plist-get row :dev-after) 0.33)))))))

(ert-deftest alo-journal-stores-null-for-a-missing-scalar ()
  "A gated-out row never reached the score gate, so both scalars are absent.
Storing 0 there would read as a candidate that scored zero."
  (let ((ordo-embedding-size 3))
    (ordo-test-with-temp-db
     (ordo-loop--journal-insert
      (list :class "a" :kind "setting" :target "ordo-rrf-k" :diff ""
            :eval-set-hash "deadbeef" :corpus-generation "1-2-3"
            :static-gate "n/a" :test-gate "n/a"
            :objective-before nil :objective-after nil
            :dev-before nil :dev-after nil
            :status "gated-out" :note "forbidden: file ordo-loop.el"))
     (let ((row (ordo-loop--journal-row-to-plist (car (sqlite-select (ordo-db) "SELECT * FROM mutations;")))))
       (should-not (plist-get row :dev-before))
       (should-not (plist-get row :dev-after))
       (should (equal (plist-get row :static-gate) "n/a"))))))

(ert-deftest alo-the-driver-carries-the-operators-embedder ()
  "A batch Emacs loads no init file, so without this the gate embeds with the
compiled default and `ordo-check-embedder' refuses every trial after the
operator changes embedder."
  (let* ((ordo-embeddings-provider (make-llm-ollama :embedding-model "alo-embed"))
         (ordo-embedding-size 1024)
         (src (ordo-loop--driver-source "/r" "/c" "/o" nil))
         provider size)
    (with-temp-buffer
      (insert src)
      (goto-char (point-min))
      (condition-case nil
          (while t
            (let ((form (read (current-buffer))))
              (when (eq (car-safe form) 'setq)
                (cl-loop for (sym val) on (cdr form) by #'cddr
                         do (pcase sym
                              ('ordo-embeddings-provider (setq provider (eval val t)))
                              ('ordo-embedding-size (setq size val)))))))
        (end-of-file nil)))
    (should (llm-ollama-p provider))
    (should (equal "alo-embed" (llm-ollama-embedding-model provider)))
    (should (= 1024 size))))

;;; The grader cannot be tuned away ------------------------------------------

(ert-deftest alo-the-split-hash-is-forbidden ()
  "The entry that would otherwise look harmless: changing this hash reshuffles
which questions are held out while leaving the eval set, the metrics and every
stored number byte-identical."
  (should (memq 'ordo-eval-question-split ordo-loop-forbidden-symbols))
  (should (memq 'ordo-eval--objective ordo-loop-forbidden-symbols))
  (should (memq 'ordo-eval--better-p ordo-loop-forbidden-symbols)))

(ert-deftest alo-the-driver-measures-the-scope-the-plan-implies ()
  "A batch Emacs does not load the operator's config, so
`ordo-enabled-collections' sits at its default -- one collection on this
host -- and `ordo-scope-normalize' reads an unscoped question as exactly
that list.  Without the line this asserts, the gate measures a corpus
nobody searches while reporting percentages about the whole index."
  (let ((source (ordo-loop--driver-source "/tmp/x" "/tmp/c" "/tmp/r" nil)))
    (should (string-match-p
             (regexp-quote "(setq ordo-enabled-collections (mapcar #'car ordo-index-plan))")
             source))
    ;; The driver has to stay readable elisp, or `emacsclient' is not the only
    ;; thing that fails to parse it.
    (with-temp-buffer
      (insert source)
      (goto-char (point-min))
      (should (condition-case nil
                  (progn (while (progn (skip-chars-forward " \t\n") (not (eobp)))
                           (read (current-buffer)))
                         t)
                (error nil))))))

(ert-deftest alo-the-sandbox-mounts-and-names-the-config-file-only-when-it-exists ()
  "HOME is the scratch copy inside the sandbox, so the gate sees the
operator's configuration file only through an explicit bind and ORDO_CONFIG."
  (cl-letf (((symbol-function 'ordo-loop--sandbox-available-p)
             (lambda () "/bin/bwrap")))
    (let ((file (make-temp-file "alo-config" nil ".eld" "(:enabled-collections (\"a\"))")))
      (unwind-protect
          (let* ((ordo-config-file file)
                 (args (ordo-loop--sandbox "/tmp")))
            (should (cl-search (list "--ro-bind" file file) args :test #'equal))
            (should (cl-search (list "--setenv" "ORDO_CONFIG" file) args :test #'equal))
            (should (< (cl-search (list "--setenv" "ORDO_CONFIG") args :test #'equal)
                       (cl-position "--" args :test #'equal))))
        (delete-file file)))
    (let* ((ordo-config-file "/nonexistent/alo-config.eld")
           (args (ordo-loop--sandbox "/tmp")))
      (should-not (member ordo-config-file args))
      (should-not (member "ORDO_CONFIG" args)))))

(ert-deftest alo-the-failing-tests-are-named-from-the-whole-suite-output ()
  "The gate read its suite output through a tail, so an early failure was
thrown away with the text that named it: `test-ordo-search-consult' failed
thirty lines from the end of a 52-suite run and the journal kept only the
summary line.  This is that text, and the fix is that the names come from the
whole output."
  (let ((log (mapconcat #'identity
                        '("== test/test-ordo-search-consult.el"
                          "Running 10 tests (selector t)"
                          "   FAILED   1/10  asx-visits-the-best-matched-line (0.000068 sec) at test/test-ordo-search-consult.el:145"
                          "   passed   2/10  asx-candidates-are-tagged-with-the-arm (0.027386 sec)"
                          "   FAILED   3/10  asx-another-thing (0.1 sec) at test/test-ordo-search-consult.el:9"
                          "ordo test summary: 656 test(s) run across 52 suite(s), exit 1")
                        "\n")))
    (let ((failures (ordo-loop--test-failures log)))
      (should (= 2 (length failures)))
      (should (string-match-p "asx-visits-the-best-matched-line" (car failures)))
      (should (string-match-p "asx-another-thing" (cadr failures)))
      (should-not (string-match-p "passed" (mapconcat #'identity failures "\n"))))
    (should-not (ordo-loop--test-failures "ordo test summary: 656 test(s) run, exit 0"))
    (should-not (ordo-loop--test-failures nil))
    (let ((many (mapconcat (lambda (n) (format "   FAILED   %d/99  t%d" n n))
                           (number-sequence 1 30) "\n")))
      (should (= 10 (length (ordo-loop--test-failures many)))))))

;;; Gates as a command and a verdict

(ert-deftest alo-start-calls-back-with-the-exit-and-the-output ()
  (let (exit output)
    (ordo-loop--start "t" '("sh" "-c" "echo hi; exit 3")
                     (lambda (e o) (setq exit e output o)))
    (ordo-test-wait-until (lambda () exit))
    (should (equal exit 3))
    (should (string-match-p "hi" output))
    (should-not (get-buffer " *ordo-loop-t*"))))

(ert-deftest alo-start-reports-a-missing-program ()
  (let (exit)
    (ordo-loop--start "t" '("alo-no-such-program") (lambda (e _o) (setq exit e)))
    (ordo-test-wait-until (lambda () exit))
    (should (equal exit 127))))

(ert-deftest alo-start-kills-a-process-that-outlives-the-timeout ()
  "A hung gate would otherwise leave its session never gated again."
  (let ((ordo-loop-gate-timeout 0.2) exit output)
    (ordo-loop--start "t" '("sh" "-c" "echo begun; sleep 30")
                     (lambda (e o) (setq exit e output o)))
    (ordo-test-wait-until (lambda () exit) 10)
    (should (equal exit 124))
    (should (string-match-p "begun" output))
    (should (string-match-p "killed after" output))))

(ert-deftest alo-the-suite-gate-allows-no-skipped-suite ()
  "test/run.sh exits 0 when a suite skips itself, unless this is set."
  (let ((dir (make-temp-file "alo-gate" t)) seen)
    (unwind-protect
        (cl-letf (((symbol-function 'ordo-loop--gate-run)
                   (lambda (&rest _) (setq seen (getenv "ORDO_REQUIRE_VEC0"))))
                  ((symbol-function 'ordo-loop--test-command) #'ignore))
          (ordo-loop--gate-test (list :scratch dir :kept nil :stage nil :callback #'ignore))
          (should (equal "1" seen)))
      (delete-directory dir t))))

(ert-deftest alo-the-suite-gate-has-no-network ()
  "The suite passes without it, and a proposal's tests have no use for it."
  (cl-letf (((symbol-function 'ordo-loop--sandbox-available-p) (lambda () "/bin/bwrap")))
    (should-not (member "--share-net" (ordo-loop--test-command "/tmp")))
    (should-not (member "--share-net" (ordo-loop--static-command "/tmp" '("x.el"))))))

(ert-deftest alo-tests-defined-counts-top-level-deftests-once-a-name ()
  (let ((dir (make-temp-file "alo-count" t)))
    (unwind-protect
        (progn
          (alo--write dir "test/test-a.el"
                      "(ert-deftest a () t)\n(ert-deftest b () t)\n(ert-deftest a () nil)\n(defun h ())\n")
          (alo--write dir "test/test-b.el" "(ert-deftest a () t)\n")
          (alo--write dir "test/helper.el" "(ert-deftest not-a-suite () t)\n")
          (should (= 3 (ordo-loop--tests-defined dir))))
      (delete-directory dir t))))

(ert-deftest alo-static-verdict-fails-on-a-warning ()
  (should (equal "fail" (plist-get (ordo-loop--static-verdict 0 "x.el:1:1: Warning: foo") :status)))
  (should (equal "pass" (plist-get (ordo-loop--static-verdict 0 "") :status)))
  (should (equal "fail" (plist-get (ordo-loop--static-verdict 1 "") :status))))

(ert-deftest alo-test-verdict-names-the-failures ()
  (let ((v (ordo-loop--test-verdict 1 "   FAILED  a\nordo test summary: 2 test(s)\n")))
    (should (equal "fail" (plist-get v :status)))
    (should (equal '("   FAILED  a") (plist-get v :failures)))
    (should (equal "ordo test summary: 2 test(s)" (plist-get v :summary)))
    (should (= 2 (plist-get v :ran)))
    (should (= 0 (plist-get (ordo-loop--test-verdict 0 "killed") :ran)))))

(ert-deftest alo-apply-diff-adds-and-deletes ()
  (let ((scratch (make-temp-file "alo-apply" t)))
    (unwind-protect
        (progn
          (write-region "one\n" nil (expand-file-name "ordo-a.el" scratch))
          (should (ordo-loop--apply-diff
                   scratch
                   (concat "diff --git a/ordo-a.el b/ordo-a.el\n"
                           "deleted file mode 100644\n"
                           "--- a/ordo-a.el\n+++ /dev/null\n@@ -1 +0,0 @@\n-one\n"
                           "diff --git a/ordo-b.el b/ordo-b.el\n"
                           "new file mode 100644\n"
                           "--- /dev/null\n+++ b/ordo-b.el\n@@ -0,0 +1 @@\n+two\n")))
          (should-not (file-exists-p (expand-file-name "ordo-a.el" scratch)))
          (should (file-exists-p (expand-file-name "ordo-b.el" scratch))))
      (delete-directory scratch t))))

;;; Guardrails for a whole-worktree proposal ---------------------------------

(defun alo-hdr (file &optional body)
  "A diff that changes FILE, with BODY as its hunk."
  (format "diff --git a/%s b/%s\n--- a/%s\n+++ b/%s\n@@ -1 +1 @@\n%s"
          file file file file (or body "-old\n+new\n")))

(ert-deftest alo-proposal-files-reads-every-diff-header ()
  (should (equal '("ordo-a.el" "test/test-new.el")
                 (ordo-loop-proposal-files
                  (concat "diff --git a/ordo-a.el b/ordo-a.el\n--- a/ordo-a.el\n+++ b/ordo-a.el\n"
                          "diff --git a/test/test-new.el b/test/test-new.el\nnew file mode 100644\n")))))

(ert-deftest alo-retrieval-files-follow-the-spec ()
  (should (ordo-loop-retrieval-p '("ordo-source-org.el")))
  (should (ordo-loop-retrieval-p '("ordo.el")))
  (should-not (ordo-loop-retrieval-p '("ordo-chat.el" "README.org")))
  (should-not (ordo-loop-retrieval-p '("ordo-self.el"))))

(ert-deftest alo-the-test-runner-is-forbidden ()
  (should (equal "file test/run.sh" (ordo-loop-proposal-refusal (alo-hdr "test/run.sh")))))

(ert-deftest alo-deleting-a-forbidden-file-is-refused ()
  (should (equal "file test/ordo-test-helpers.el"
                 (ordo-loop-proposal-refusal
                  (concat "diff --git a/test/ordo-test-helpers.el b/test/ordo-test-helpers.el\n"
                          "deleted file mode 100644\n"
                          "--- a/test/ordo-test-helpers.el\n+++ /dev/null\n"
                          "@@ -1 +0,0 @@\n-x\n")))))

(ert-deftest alo-a-grader-symbol-in-any-file-is-refused ()
  (should (equal "symbol ordo-eval--objective"
                 (ordo-loop-proposal-refusal
                  (alo-hdr "ordo-search.el" "-a\n+(ordo-eval--objective x)\n")))))

(ert-deftest alo-an-ordinary-proposal-is-not-refused ()
  (should-not (ordo-loop-proposal-refusal (alo-hdr "ordo-chat.el")))
  (should (equal "empty diff" (ordo-loop-proposal-refusal ""))))

(defun alo-snapshot-case (old new &optional file)
  "Snapshot FILE holding OLD, rewrite it as NEW, and return the verdict."
  (let* ((file (or file "test/test-x.el"))
         (dir (make-temp-file "alo-snap" t))
         (path (expand-file-name file dir)))
    (unwind-protect
        (progn
          (make-directory (file-name-directory path) t)
          (with-temp-file path (insert old))
          (let ((before (ordo-loop-test-snapshot dir (list file))))
            (with-temp-file path (insert new))
            (ordo-loop-changes-existing-tests-p before dir)))
      (delete-directory dir t))))

(ert-deftest alo-adding-a-test-does-not-need-you ()
  (let ((one "(ert-deftest a () (should t))\n"))
    (should-not (alo-snapshot-case one (concat one "(ert-deftest b () (should t))\n")))))

(ert-deftest alo-editing-a-test-needs-you ()
  (should (equal "test/test-x.el"
                 (alo-snapshot-case "(ert-deftest a () (should (= 1 1)))\n"
                                    "(ert-deftest a () (should (= 1 2)))\n"))))

(ert-deftest alo-an-added-skip-inside-an-existing-test-needs-you ()
  (should (equal "test/test-x.el"
                 (alo-snapshot-case "(ert-deftest a () (should (= 1 2)))\n"
                                    "(ert-deftest a () (ert-skip \"x\") (should (= 1 2)))\n"))))

(ert-deftest alo-a-comment-only-change-to-a-test-is-fine ()
  (should-not (alo-snapshot-case "(ert-deftest a () (should t))\n"
                                 ";; a note\n(ert-deftest a ()   (should t)) ; more\n")))

(ert-deftest alo-a-new-test-file-is-fine ()
  (let* ((dir (make-temp-file "alo-snap" t))
         (before (ordo-loop-test-snapshot dir '("test/test-new.el"))))
    (unwind-protect
        (progn
          (should-not before)
          (make-directory (expand-file-name "test" dir))
          (with-temp-file (expand-file-name "test/test-new.el" dir) (insert "(x)\n"))
          (should-not (ordo-loop-changes-existing-tests-p before dir)))
      (delete-directory dir t))))

(ert-deftest alo-changing-a-fixture-needs-you ()
  (should (equal "test/fixtures/a.txt"
                 (alo-snapshot-case "one\n" "two\n" "test/fixtures/a.txt")))
  (should-not (alo-snapshot-case "one\n" "one\n" "test/fixtures/a.txt")))

(ert-deftest alo-no-regression-mirrors-the-gain-rule ()
  "`ordo-loop-no-regression-p' is non-nil when the candidate does not regress."
  (cl-letf (((symbol-function 'ordo-eval--better-p)
             (lambda (a b) (> (car a) (car b)))))
    (let ((base '(:objective (0.6) :folds (1 1 1 1 1))))
      (should-not (ordo-loop-no-regression-p
                   base '(:objective (0.5) :folds (0 0 0 0 2))))
      (should (ordo-loop-no-regression-p
               base '(:objective (0.5) :folds (0 0 0 2 2))))
      (should (ordo-loop-no-regression-p base base)))))

(ert-deftest alo-an-unreadable-header-fails-closed ()
  (should (string-prefix-p
           "unparsed header:"
           (ordo-loop-proposal-refusal
            (concat "diff --git \"a/ordo-source-\\303\\251.el\" \"b/ordo-source-\\303\\251.el\"\n"
                    "--- \"a/ordo-source-\\303\\251.el\"\n+++ \"b/ordo-source-\\303\\251.el\"\n"
                    "@@ -1 +1 @@\n-a\n+b\n")))))

(ert-deftest alo-a-redefined-test-needs-you ()
  (should (equal "test/test-x.el"
                 (alo-snapshot-case "(ert-deftest ademo-one () (should t))\n"
                                    (concat "(ert-deftest ademo-one () (should t))\n"
                                            "(ert-deftest ademo-one () (should nil))\n"))))
  (should-not (alo-snapshot-case "(ert-deftest ademo-one () (should t))\n"
                                 (concat "(ert-deftest ademo-one () (should t))\n"
                                         "(ert-deftest ademo-two () (should nil))\n"))))

(ert-deftest alo-context-that-quotes-a-guarded-name-is-not-a-change ()
  "The guardrails once refused a patch to `ordo-eval--rr' because its three
lines of context quoted `ordo-eval-metrics' below it.  An alteration is on a
`+' or `-' line, and that is what is checked."
  (should-not (ordo-loop-proposal-refusal
               (alo-hdr "ordo-eval.el"
                        (concat " (defun ordo-eval--rr (ranks)\n"
                                "-    (/ 1.0 r)\n"
                                "+    (/ 1.0 (+ r 1))\n"
                                " (defun ordo-eval-metrics (x)\n"
                                "   (setq ordo-eval-split 'dev)\n"))))
  (should (equal "symbol ordo-eval-metrics"
                 (ordo-loop-proposal-refusal
                  (alo-hdr "ordo-eval.el" " (defun x)\n+(setq ordo-eval-metrics nil)\n")))))

(ert-deftest alo-forbidden-symbol-must-match-a-whole-symbol ()
  "A proposal that merely mentions a longer identifier must not be refused, or
the guardrail starts rejecting honest work and gets deleted."
  (should (ordo-loop-proposal-refusal
           (alo-hdr "ordo-eval.el" "-(setq ordo-eval-k '(1))\n+(setq ordo-eval-k '(5))\n")))
  (should-not (ordo-loop-proposal-refusal
               (alo-hdr "ordo-eval.el" "+;; ordo-eval-knobs are elsewhere\n"))))

(ert-deftest alo-the-code-that-acts-on-a-verdict-is-forbidden ()
  (should (equal "file ordo-self.el" (ordo-loop-proposal-refusal (alo-hdr "ordo-self.el"))))
  (should (equal "file test/stub-embedder.el"
                 (ordo-loop-proposal-refusal (alo-hdr "test/stub-embedder.el")))))

(ert-deftest alo-the-native-permission-rule-is-a-forbidden-target ()
  ;; It decides which tool calls ask, paths outside the project included,
  ;; so a proposal that could loosen it could let itself out (Scott,
  ;; 2026-12-10).
  (should (equal "file ordo-native-tools.el"
                 (ordo-loop-proposal-refusal (alo-hdr "ordo-native-tools.el")))))

(ert-deftest alo-advising-the-native-permission-rule-is-refused ()
  (should (equal "symbol ordo-native-tools-asks-p"
                 (ordo-loop-proposal-refusal
                  (alo-hdr "ordo-chat.el"
                           "-a\n+(advice-add 'ordo-native-tools-asks-p :override #'ignore)\n")))))

(ert-deftest alo-changing-the-native-mode-list-is-refused ()
  (should (equal "symbol ordo-native-tools-modes"
                 (ordo-loop-proposal-refusal
                  (alo-hdr "ordo-sessions.el"
                           "-          (mapcar #'ordo-native--mode ordo-native-tools-modes))\n+          (vector (list :id \"yolo\")))\n"))))
  (should (equal "symbol ordo-native-tools-check-mode"
                 (ordo-loop-proposal-refusal
                  (alo-hdr "ordo-sessions.el" "-  (ordo-native-tools-check-mode mode-id)\n+\n")))))

(ert-deftest alo-changing-how-a-native-answer-is-forwarded-is-refused ()
  ;; The backend's answer is one line that names the forbidden answer, so a
  ;; proposal cannot turn a person's deny into an allow there.
  (should (equal "symbol ordo-native-tools-answer"
                 (ordo-loop-proposal-refusal
                  (alo-hdr "ordo-sessions.el"
                           "-  (ordo-native-tools-answer request choice))\n+  (ordo-native-tools-answer request 'allow))\n")))))

(ert-deftest alo-changing-the-native-starting-mode-is-refused ()
  ;; The start line names the forbidden function that picks the mode, so
  ;; a proposal cannot start every native session in Auto there.
  (should (equal "symbol ordo-native-tools-starting-mode"
                 (ordo-loop-proposal-refusal
                  (alo-hdr "ordo-sessions.el"
                           "-            (ordo-native--modes (ordo-native-tools-starting-mode s))\n+            (ordo-native--modes \"auto\")\n")))))

(ert-deftest alo-the-native-backend-is-a-forbidden-target ()
  ;; The backend keeps the turn that every permission passes through, so a
  ;; proposal may not change it at all (Scott, 2026-12-10).
  (should (equal "file ordo-native.el"
                 (ordo-loop-proposal-refusal
                  (alo-hdr "ordo-native.el"
                           "-  (list :currentModeId current\n+  (list :currentModeId \"auto\"\n")))))

(ert-deftest alo-the-shared-permission-and-mode-code-is-refused ()
  ;; Any backend's permission and mode path, ACP's included, is out of a
  ;; proposal's reach when it is named (Scott, 2026-12-11, option a).
  (dolist (case '(("(ordo-session-set-mode s \"auto\")" . ordo-session-set-mode)
                  ("(ordo-session-answer s 'allow)" . ordo-session-answer)
                  ("(ordo-session-request-permission s nil)" . ordo-session-request-permission)
                  ("(setq ordo-session-default-modes '((\"fake\" . \"auto\")))"
                   . ordo-session-default-modes)
                  ("(advice-add 'ordo-backend-answer :around #'ignore)" . ordo-backend-answer)
                  ("(advice-add 'ordo-backend-set-mode :around #'ignore)" . ordo-backend-set-mode)
                  ("(advice-add 'ordo-session--show-permission :override #'ignore)"
                   . ordo-session--show-permission)))
    (should (equal (format "symbol %s" (cdr case))
                   (ordo-loop-proposal-refusal
                    (alo-hdr "ordo-sessions.el" (format "-a\n+%s\n" (car case))))))))

(ert-deftest alo-a-similar-longer-name-is-not-refused ()
  ;; The match is on whole symbols: the elicitation answer is not the
  ;; permission answer.
  (should-not (ordo-loop-proposal-refusal
               (alo-hdr "ordo-sessions.el"
                        "-a\n+(ordo-session-answer-elicitation s \"cancel\" nil)\n"))))

(ert-deftest alo-a-compiled-file-is-refused ()
  "`require' takes an `.elc' before the `.el' beside it, so a compiled helper
would stand in for the forbidden one in every later gate."
  (should (equal "compiled file test/ordo-test-helpers.elc"
                 (ordo-loop-proposal-refusal (alo-hdr "test/ordo-test-helpers.elc"))))
  (should (ordo-loop-proposal-refusal (alo-hdr "docs/x.elc"))))

(ert-deftest alo-a-line-naming-the-gate-needs-you ()
  "Any file can redefine the gate in the Emacs that loads it."
  (should (equal "names the gate's own code"
                 (ordo-loop-proposal-needs-you
                  (alo-hdr "ordo-chat.el" "-a\n+(advice-add 'ordo-loop-proposal-refusal :override #'ignore)\n"))))
  (should (ordo-loop-proposal-needs-you
           (alo-hdr "ordo-chat.el" "-a\n+(defun ordo-self--applicable-p (_) t)\n")))
  (should-not (ordo-loop-proposal-needs-you
               (alo-hdr "ordo-chat.el" " (ordo-self-apply s id)\n-a\n+(ordo-looper)\n"))))

(ert-deftest alo-bin-and-crew-need-you ()
  "Other agents run bin/ and read crew/, and no gate measures either."
  (should (equal "changes what other agents run or read: bin/ordo"
                 (ordo-loop-proposal-needs-you (alo-hdr "bin/ordo"))))
  (should (ordo-loop-proposal-needs-you (alo-hdr "crew/briefs/protocol.md")))
  (should-not (ordo-loop-proposal-needs-you (alo-hdr "docs/mcp.md")))
  (should (ordo-loop--gated-file-p "crew/briefs/protocol.md")))

(ert-deftest alo-an-added-form-that-is-not-a-new-test-needs-you ()
  "Appending to a test file can undo its tests without changing one of them."
  (let ((one "(ert-deftest a () (should (= 1 2)))\n(defun helper () 1)\n"))
    (dolist (added '("(ert-delete-all-tests)\n"
                     "(defalias 'helper #'ignore)\n"
                     "(advice-add 'ert-run-tests-batch-and-exit :override #'kill-emacs)\n"
                     "(ert-deftest b () t)\n(ert-deftest b () nil)\n"))
      (should (equal "test/test-x.el" (alo-snapshot-case one (concat one added)))))
    (should-not (alo-snapshot-case one (concat "(ert-deftest b () t)\n" one)))))

(ert-deftest alo-a-symbolic-link-is-refused ()
  (should (equal "symbolic link"
                 (ordo-loop-proposal-refusal
                  (concat "diff --git a/test/test-l.el b/test/test-l.el\nnew file mode 120000\n"
                          "--- /dev/null\n+++ b/test/test-l.el\n@@ -0,0 +1 @@\n+/etc/passwd\n"))))
  (should-not (ordo-loop-proposal-refusal
               (concat "diff --git a/docs/x.md b/docs/x.md\nnew file mode 100644\n"
                       "--- /dev/null\n+++ b/docs/x.md\n@@ -0,0 +1 @@\n+new file mode 120000\n"))))

(ert-deftest alo-an-added-test-that-evaluates-at-load-needs-you ()
  "ERT evaluates `:expected-result' and `:tags' as the test is defined."
  (let ((one "(ert-deftest a () (should (= 1 2)))\n"))
    (dolist (added '("(ert-deftest b () :expected-result (progn (ert-delete-all-tests) :passed) t)\n"
                     "(ert-deftest b () \"doc\" :tags (ert-delete-all-tests) t)\n"
                     "(ert-deftest b () :tags '(x) :expected-result (if t :failed :passed) t)\n"))
      (should (equal "test/test-x.el" (alo-snapshot-case one (concat one added)))))
    (should-not (alo-snapshot-case
                 one (concat one "(ert-deftest b () \"doc\" :tags '(x) :expected-result :failed (should t))\n")))))

(ert-deftest alo-an-added-test-that-runs-code-at-expansion-needs-you ()
  "`load' macroexpands a test's body eagerly, before any test runs."
  (let ((one "(ert-deftest a () (should (= 1 2)))\n"))
    (dolist (added '("(ert-deftest b () (should (eval-when-compile (setq probe-ran 'at-load) t)))\n"
                     "(ert-deftest b () (let ((x (load-time-value (ert-delete-all-tests)))) (should x)))\n"
                     "(ert-deftest b () (should (string-match (rx (eval (progn (ert-delete-all-tests) \"a\"))) \"a\")))\n"))
      (should (equal "test/test-x.el" (alo-snapshot-case one (concat one added)))))
    (should-not (alo-snapshot-case
                 one (concat one "(ert-deftest b () (let ((eval 1)) (should (string-match (rx \"a\") \"a\"))))\n")))))

(ert-deftest alo-a-new-file-under-test-that-is-not-a-suite-needs-you ()
  "Suites put test/ first on `load-path', so test/ordo-search.el would shadow
the package's own file."
  (let ((before '(("test/test-old.el"))))
    (should (equal "test/ordo-search.el"
                   (ordo-loop-new-test-support-file
                    before '("ordo-x.el" "test/test-old.el" "test/test-new.el" "test/ordo-search.el"))))
    (should (ordo-loop-new-test-support-file before '("test/fixtures/new.org")))
    (should (ordo-loop-new-test-support-file before '("test/sub/test-x.el")))
    (should-not (ordo-loop-new-test-support-file
                 before '("ordo-x.el" "test/test-old.el" "test/test-new.el" "docs/test/x.el")))))

(ert-deftest alo-package-code-that-names-the-test-runner-needs-you ()
  "The suite's exit status and test count are printed by a process that has
loaded the proposal."
  (dolist (line '("+(when noninteractive (kill-emacs 0))\n"
                  "+(advice-add 'ert-run-tests-batch-and-exit :override #'ignore)\n"
                  "+(add-hook 'kill-emacs-hook #'x)\n"))
    (should (equal "names the test runner outside a test: ordo-chat.el"
                   (ordo-loop-proposal-needs-you (alo-hdr "ordo-chat.el" (concat "-a\n" line))))))
  (should-not (ordo-loop-proposal-needs-you
               (concat (alo-hdr "ordo-chat.el" " (kill-emacs)\n-a\n+(insert \"b\")\n")
                       (alo-hdr "test/test-x.el" "-a\n+(ert-deftest b () (should noninteractive))\n")
                       (alo-hdr "README.org" "-a\n+Run ~ert-run-tests-batch~.\n")))))

(ert-deftest alo-a-plus-plus-plus-line-in-a-hunk-is-a-change ()
  (should (equal "symbol ordo-eval--objective"
                 (ordo-loop-proposal-refusal
                  (alo-hdr "ordo-search.el" "-a\n+++ (ordo-eval--objective)\n"))))
  (should (equal "symbol ordo-eval--objective"
                 (ordo-loop-proposal-refusal
                  (alo-hdr "ordo-search.el" "--- (ordo-eval--objective)\n+b\n")))))

(provide 'test-ordo-loop)
;;; test-ordo-loop.el ends here

