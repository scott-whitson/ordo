;;; test-ordo-loop.el --- the self-improvement loop's decision logic -*- lexical-binding: t; -*-
;;
;; WHAT THESE TESTS COVER, stated so their absence from the gates is not a
;; surprise: the decision logic that runs BEFORE and AFTER the gates, plus the
;; guardrails and the journal.  The three gates themselves spend real time in
;; real subprocesses -- the test gate runs the whole 557-test suite, and an arm
;; cache build measured 156 seconds -- so they are exercised by hand, by running
;; `ordo-loop-null-trial', not from here.  A unit test that stubbed them would
;; assert that this file's idea of the gate matches this file's idea of the gate.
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

;;; The guardrails -----------------------------------------------------------

(ert-deftest alo-refuses-a-candidate-that-touches-the-loop-itself ()
  "A loop that can rewrite its own gate is a loop nothing can be concluded
from, so `ordo-loop.el' is refused before any gate runs."
  (should (ordo-loop--forbidden-hit (ordo-loop-code "ordo-loop.el" "--- a/x\n+++ b/x\n"))))

(ert-deftest alo-context-that-quotes-a-guarded-name-is-not-a-change ()
  "The guardrails refused a patch to `ordo-eval--rr' because its three lines of
context quoted `ordo-eval-metrics' below it, which is a refusal for something
the candidate does not do.  An alteration is on a `+' or `-' line, and that is
what is checked -- including a call added on one, which is what the cheap
first refusal exists for."
  ;; Context quotes the guarded definition; nothing is changed by it.
  (should-not
   (ordo-loop--forbidden-hit
    (ordo-loop-code "ordo-eval.el"
                   (concat "--- a/ordo-eval.el\n+++ b/ordo-eval.el\n"
                           "@@ -1,3 +1,3 @@\n"
                           " (defun ordo-eval--rr (ranks)\n"
                           "-    (/ 1.0 r)\n"
                           "+    (/ 1.0 (+ r 1))\n"
                           " (defun ordo-eval-metrics (x)\n"
                           "   (setq ordo-eval-split 'dev)\n"))))
  ;; A change that really moves the grader is still refused.
  (should (ordo-loop--forbidden-hit
           (ordo-loop-code "ordo-eval.el"
                          (concat "--- a/ordo-eval.el\n+++ b/ordo-eval.el\n"
                                  "@@ -1,2 +1,3 @@\n"
                                  " (defun x)\n"
                                  "+(setq ordo-eval-metrics nil)\n"))))
  (should (ordo-loop--forbidden-hit
           (ordo-loop-code "ordo-eval.el"
                          (concat "--- a/ordo-eval.el\n+++ b/ordo-eval.el\n"
                                  "@@ -1,2 +1,2 @@\n"
                                  "-(setq ordo-eval-k '(1))\n"
                                  "+(setq ordo-eval-k '(5))\n"))))
  ;; A header line starting with +++ is not a change either.
  (should (equal '("ordo-eval.el")
                 (ordo-loop--diff-targets
                  "--- a/ordo-eval.el\n+++ b/ordo-eval.el\n@@ -1 +1 @@\n-x\n+y\n"))))

(ert-deftest alo-forbidden-symbol-must-match-a-whole-symbol ()
  "The check is a symbol match, not a substring: a candidate that merely
mentions a longer identifier must not be refused, or the guardrail starts
rejecting honest work and gets deleted."
  (should (ordo-loop--forbidden-hit
           (ordo-loop-code "ordo-eval.el" "-(setq ordo-eval-k '(1))\n+(setq ordo-eval-k '(5))\n")))
  (should-not (ordo-loop--forbidden-hit
               (ordo-loop-code "ordo-eval.el" "+;; ordo-eval-knobs are elsewhere\n")))
  (should (ordo-loop--forbidden-hit
           (ordo-loop-code "ordo-eval.el" "+-;; ordo-eval-question-split is the hash\n"))))

(ert-deftest alo-refuses-a-setting-that-changes-the-grader ()
  (should (ordo-loop--forbidden-hit
           (ordo-loop-setting (cons 'ordo-eval-k '(5 10))))))

(ert-deftest alo-refuses-a-diff-that-patches-a-file-it-did-not-declare ()
  "The guardrails name files and symbols in `:target', while `patch -p1'
applies whatever the diff names.  Without this check a candidate could
declare ordo-eval.el, patch ordo-search.el, and pass both the class A
restriction and the forbidden list on the way to being measured as
something it is not.  This is the hole the byte-compile gate found."
  (should (ordo-loop--forbidden-hit
           (ordo-loop-code "ordo-eval.el"
                          "--- a/ordo-search.el\n+++ b/ordo-search.el\n@@ -1 +1 @@\n-a\n+b\n")))
  (should-not (ordo-loop--forbidden-hit
               (ordo-loop-code "ordo-eval.el"
                              "--- a/ordo-eval.el\n+++ b/ordo-eval.el\n@@ -1 +1 @@\n-a\n+b\n"))))

(ert-deftest alo-class-a-only-touches-the-fusion-file ()
  "Class A is scored by the OFFLINE fusion against cached arms, so a file
outside ordo-eval.el would be measured without ever being run."
  (should (ordo-loop--class-a-compatible-p "a" (ordo-loop-code "ordo-eval.el" "")))
  (should-not (ordo-loop--class-a-compatible-p "a" (ordo-loop-code "ordo-search.el" "")))
  (should (ordo-loop--class-a-compatible-p "b" (ordo-loop-code "ordo-search.el" ""))))

(ert-deftest alo-class-a-settings-are-the-two-fusion-knobs ()
  "A setting that changes the arms is class B: reusing a cache built under
the old value would score the candidate against arms it never produced."
  (should (ordo-loop--class-a-compatible-p "a" (ordo-loop-setting (cons 'ordo-rrf-k 60))))
  (should-not (ordo-loop--class-a-compatible-p
               "a" (ordo-loop-setting (cons 'ordo-knn-candidates 80))))
  (should (ordo-loop--class-a-compatible-p
           "b" (ordo-loop-setting (cons 'ordo-knn-candidates 80) "b"))))

;;; Candidates and the apply form --------------------------------------------

(ert-deftest alo-apply-form-binds-the-settings ()
  (let ((ordo-rrf-k 1) (ordo-rrf-semantic-weight 1))
    (eval (ordo-loop--apply-form
           (ordo-loop-settings (list (cons 'ordo-rrf-k 60)
                                    (cons 'ordo-rrf-semantic-weight 2))))
          t)
    (should (= ordo-rrf-k 60))
    (should (= ordo-rrf-semantic-weight 2))))

(defvar alo--setting-under-test nil
  "A special variable for the apply-form test to set.")

(ert-deftest alo-a-list-value-reaches-the-gate-as-data ()
  "`(setq SYM VALUE)' evaluated the value: a JSON object arrives as an alist,
and an unquoted alist in a gate process is a function call.  Printed and
read back, as the driver does, it must arrive as the list it was."
  (let ((ordo-loop-baseline-file (make-temp-file "alo-baseline" nil ".eld")))
    (setq alo--setting-under-test nil)
    (unwind-protect
        (let ((alist '((a . 1) (b . 2))))
          (eval (car (read-from-string
                      (format "%S" (ordo-loop--apply-form
                                    (ordo-loop-setting (cons 'alo--setting-under-test alist))))))
                t)
          (should (equal alo--setting-under-test alist))
          (setq alo--setting-under-test nil)
          (with-temp-file ordo-loop-baseline-file
            (prin1 `((alo--setting-under-test . ,alist)) (current-buffer)))
          (eval (car (read-from-string (format "%S" (ordo-loop--baseline-apply-form)))) t)
          (should (equal alo--setting-under-test alist)))
      (delete-file ordo-loop-baseline-file))))

(ert-deftest alo-a-code-candidate-has-no-apply-form ()
  "A code candidate is already in place -- the gate process loaded ordo from
its patched copy -- so there must be nothing extra to apply."
  (should-not (ordo-loop--apply-form (ordo-loop-code "ordo-eval.el" "--- a/x\n+++ b/x\n"))))

(ert-deftest alo-null-candidate-binds-the-current-values ()
  "If this test fails, the defaults moved and the null trial would no longer
be a null trial: it would be an ordinary candidate whose rejection proves
nothing."
  (let ((cell (plist-get (ordo-loop--null-candidate) :settings)))
    (should (= (cdr (assq 'ordo-rrf-k cell)) ordo-rrf-k))
    (should (= (cdr (assq 'ordo-rrf-semantic-weight cell)) ordo-rrf-semantic-weight))))

;;; The scratch copy and the patch -------------------------------------------

(ert-deftest alo-applies-a-real-diff-into-its-own-copy ()
  "The plumbing the unit tests would otherwise never reach: a real copy of
the package, a real diff, a real file.  Both bugs this test would have
caught -- a temp-file prefix ending in a slash, and a directory that only
existed as a side effect of a function named for computing a path -- were
found by running the loop by hand instead."
  (let ((ordo-loop-scratch-directory (make-temp-file "ordo-loop-scratch" t)))
    (unwind-protect
        (let* ((scratch (ordo-loop--scratch-copy))
               (diff (concat "--- a/ordo-eval.el\n+++ b/ordo-eval.el\n"
                             "@@ -1,1 +1,2 @@\n"
                             " ;;; ordo-eval.el --- measure what retrieval actually returns -*- lexical-binding: t; -*-\n"
                             "+;; applied by test-ordo-loop\n")))
          (should (file-exists-p (expand-file-name "ordo-eval.el" scratch)))
          (should (file-exists-p (expand-file-name "test/run.sh" scratch)))
          (should (ordo-loop--apply-diff scratch "ordo-eval.el" diff))
          (should (string-match-p
                   "applied by test-ordo-loop"
                   (with-temp-buffer
                     (insert-file-contents (expand-file-name "ordo-eval.el" scratch))
                     (buffer-string))))
          ;; The declared target has to exist in the copy, or `patch' would be
          ;; run against a path the candidate invented.
          (should-not (ordo-loop--apply-diff scratch "no-such-file.el" diff)))
      (delete-directory ordo-loop-scratch-directory t))))

;;; The cache key ------------------------------------------------------------

(ert-deftest alo-offline-agreement-compares-the-live-top-k-with-the-offline-fusion ()
  "Pins the slice, because `take N SEQ' and `seq-take SEQ N' are both real
functions with opposite argument orders.  Getting it wrong the first time
returned a wrong count rather than failing, which is the class of bug a
number hides and a comparison does not."
  (let* ((entry (list :q '(:question "synthetic") :split 'dev
                      :semantic '((1 1 0.1) (2 2 0.2) (3 3 0.3))
                      :keyword '((4 1 -1.0) (2 2 -2.0) (5 3 -3.0))))
         (live (mapcar #'car (ordo-eval-fuse entry (ordo-eval-shipped-config)
                                            ordo-knn-candidates))))
    (should (= 5 (length live)))
    (should (equal (ordo-loop--offline-agrees-p
                    (list :config nil :entries (list (plist-put entry :live-ids live))))
                   '(1 1)))
    (should (equal (ordo-loop--offline-agrees-p
                    (list :config nil :entries (list (plist-put entry :live-ids (reverse live)))))
                   '(0 1)))))

(ert-deftest alo-class-a-candidates-share-a-cache-and-class-b-does-not ()
  "The load-bearing rule: one cache build per generation, not per candidate.
156 seconds against 0.09 is the difference between a loop that runs and one
that gets switched off."
  (let ((ordo-embedding-size 3)
        (ordo-eval-set-file alo-sample)
        (ordo-loop-scratch-directory (make-temp-file "ordo-loop-cache" t)))
    (unwind-protect
        (ordo-test-with-temp-db
         (let ((a (ordo-loop-setting (cons 'ordo-rrf-k 60)))
               (b (ordo-loop-setting (cons 'ordo-rrf-k 80)))
               (c (ordo-loop-code "ordo-search.el" "..." "b"))
               (d (ordo-loop-code "ordo-search.el" "...!" "b")))
           (should (equal (ordo-loop--cache-file "a" a) (ordo-loop--cache-file "a" b)))
           (should-not (equal (ordo-loop--cache-file "b" c) (ordo-loop--cache-file "b" d)))))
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

(ert-deftest alo-a-code-candidate-without-a-sandbox-is-gated-out ()
  "Model-written code never runs bare: no bwrap, no gate."
  (let ((ordo-embedding-size 3)
        (ordo-eval-set-file alo-sample)
        (ordo-loop-bwrap-program "alo-no-such-bwrap"))
    (ordo-test-with-temp-db
     (cl-letf (((symbol-function 'ordo-loop--preconditions) #'ignore)
               ((symbol-function 'ordo-loop--scratch-copy)
                (lambda () (error "copied before checking for the sandbox"))))
       (let ((row (ordo-loop-run (ordo-loop-code "ordo-eval.el" "--- a/ordo-eval.el\n+++ b/ordo-eval.el\n"))))
         (should (equal (plist-get row :status) "gated-out"))
         (should (equal (plist-get row :note) "no sandbox: install bubblewrap")))
       (should-error (ordo-loop--sandbox "/tmp"))))))

(ert-deftest alo-a-patch-that-writes-outside-scratch-never-reaches-the-host ()
  "The static gate byte-compiles the patch, which runs its macros and its
`eval-when-compile' forms -- so a code candidate's own code runs before any
test or measurement does, and the sandbox is what keeps that off the host.
This is asserted rather than assumed: a deliberate error signalled from an
`eval-when-compile' form makes the gate report a failed compile, with the
error's own text in its output.

Two shapes of escape, because they behave differently in there.  A path
whose parent no mount point created -- anything under the repository --
makes the write signal, and the compile with it.  A path under a directory
bwrap *did* create as a mount point, which includes the home directory (for
`package-user-dir'), accepts the write into the sandbox's own filesystem and
reports nothing.  Neither may reach the host, and that is what is asserted:
testing only the first shape would pass for the wrong reason and would stop
testing anything the day bwrap's mount set changed."
  (if (not (ordo-loop--sandbox-available-p))
      (ert-skip "SKIP: bubblewrap not found; the sandbox is untested here")
    (let* ((ordo-loop-scratch-directory (make-temp-file "ordo-loop-scratch" t))
           (pid (emacs-pid))
           (unparented (expand-file-name (format ".alo-sandbox-repo-%d" pid) alo-root))
           (in-mount-point (expand-file-name (format ".alo-sandbox-home-%d" pid) "~")))
      (unwind-protect
          (progn
            (dolist (victim (list unparented in-mount-point))
              (let* ((diff (concat "--- a/ordo-eval.el\n+++ b/ordo-eval.el\n"
                                   "@@ -1,1 +1,2 @@\n"
                                   " ;;; ordo-eval.el --- measure what retrieval actually returns -*- lexical-binding: t; -*-\n"
                                   (format "+(eval-when-compile (with-temp-file %S (insert \"escaped\")))\n"
                                           victim)))
                     ;; A fresh copy each time: the patch has already been
                     ;; applied to the previous one.
                     (scratch (ordo-loop--scratch-copy)))
                ;; The host itself would allow the write, so an absent file
                ;; below is the sandbox's doing and not a permission of the
                ;; host being tested by accident.
                (should (file-writable-p (file-name-directory victim)))
                (should (ordo-loop--apply-diff scratch "ordo-eval.el" diff))
                (let ((g (ordo-loop--static-gate scratch "ordo-eval.el")))
                  ;; Only the unparented shape can fail, and it must: that is
                  ;; the compile reporting the write's error.
                  (when (equal victim unparented)
                    (should (equal "fail" (plist-get g :status)))))
                (should-not (file-exists-p victim)))))
        (dolist (victim (list unparented in-mount-point))
          (ignore-errors (delete-file victim)))
        (delete-directory ordo-loop-scratch-directory t)))))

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

(ert-deftest alo-a-failed-baseline-does-not-run-the-candidate ()
  "Class A shares one cache key between baseline and candidate; a candidate
run after a failed baseline would build the shared cache itself."
  (let ((ordo-embedding-size 3)
        (ordo-eval-set-file alo-sample)
        (runs 0))
    (ordo-test-with-temp-db
     (cl-letf (((symbol-function 'ordo-loop--preconditions) #'ignore)
               ((symbol-function 'ordo-loop--run-batch)
                (lambda (&rest _) (cl-incf runs) (list :ok nil :error "boom"))))
       (let ((row (ordo-loop-run (ordo-loop-setting (cons 'ordo-rrf-k 61)))))
         (should (equal "crashed" (plist-get row :status)))
         (should (= 1 runs)))))))

(ert-deftest alo-fold-metrics-ignore-the-held-out-split ()
  "The acceptance test must read only the split the gate measures."
  (let* ((ordo-loop-eval-split 'dev)
         (mk (lambda (text split hit)
               (list :q (list :question text :expect '((:path "/a"))) :split split
                     :semantic (if hit '((1 1 0.1)) '((2 1 0.1))) :keyword nil
                     :sources (list (cons 1 "/a") (cons 2 "/b")))))
         (dev (list (funcall mk "q1" 'dev t)))
         (with-test (append dev (list (funcall mk "q2" 'test nil)))))
    ;; q2, held out, is a hit and q1 a miss, so q2 moves some fold if it is
    ;; counted, whichever fold the hash puts it in.
    (cl-letf (((symbol-function 'ordo-eval--entry-ranks)
               (lambda (e _c _l) (if (equal "q2" (plist-get (plist-get e :q) :question)) '(1) '(nil)))))
      (should (equal (ordo-loop--fold-metrics (list :entries dev) nil)
                     (ordo-loop--fold-metrics (list :entries with-test) nil))))))

(ert-deftest alo-the-rank-distribution-reads-a-v2-cache ()
  "The diagnostics treated the cache as a bare list; a v2 cache is a plist."
  (let ((entry (list :q '(:question "q") :split 'dev :semantic nil :keyword nil)))
    (cl-letf (((symbol-function 'ordo-loop--arm-cache)
               (lambda (_f) (list :config nil :entries (list entry))))
              ((symbol-function 'ordo-loop--cache-file) (lambda (&rest _) "/nonexistent"))
              ((symbol-function 'ordo-eval--diagnose-scope) #'ignore)
              ((symbol-function 'ordo-eval--entry-ranks) (lambda (&rest _) '(3))))
      (should (string-match-p "1 positive dev questions"
                              (with-output-to-string (ordo-loop-rank-distribution)))))))

(ert-deftest alo-a-gated-out-candidate-still-gets-a-journal-row ()
  "A refusal is evidence.  A guardrail that fires silently looks, from the
journal, exactly like a candidate that was never proposed."
  (let ((ordo-embedding-size 3)
        (ordo-eval-set-file alo-sample))
    (ordo-test-with-temp-db
     (cl-letf (((symbol-function 'ordo-loop--preconditions) #'ignore))
       (let ((row (ordo-loop-run (ordo-loop-code "ordo-loop.el" ""))))
         (should (equal (plist-get row :status) "gated-out"))
         (should (string-match-p "forbidden" (plist-get row :note)))
         (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM mutations;")))))))))

;;; The grader cannot be tuned away ------------------------------------------

(ert-deftest alo-the-split-hash-is-forbidden ()
  "The entry that would otherwise look harmless: changing this hash reshuffles
which questions are held out while leaving the eval set, the metrics and every
stored number byte-identical."
  (should (memq 'ordo-eval-question-split ordo-loop-forbidden-symbols))
  (should (memq 'ordo-eval--objective ordo-loop-forbidden-symbols))
  (should (memq 'ordo-eval--better-p ordo-loop-forbidden-symbols)))

;;; The baseline, the proposer, a generation ---------------------------------

(ert-deftest alo-settings-target-carries-the-value-not-just-the-name ()
  "The journal's target is what decides whether a candidate was already
accepted, and `ordo-search-pool=300' and `ordo-search-pool=600' are different
candidates.  A bare symbol name cannot tell them apart."
  (should (equal "ordo-search-pool=300"
                 (plist-get (ordo-loop-settings '((ordo-search-pool . 300))) :target)))
  (should (string-match-p "ordo-rrf-k=60"
                          (plist-get (ordo-loop-settings '((ordo-rrf-k . 60)
                                                          (ordo-rrf-semantic-weight . 2)))
                                     :target))))

(ert-deftest alo-baseline-replaces-a-repeat-setting-and-keeps-the-rest ()
  "One setting per name, not a history: the journal is the history."
  (let ((ordo-loop-baseline-file (make-temp-file "alo-baseline" nil ".eld")))
    (unwind-protect
        (progn
          (should-not (ordo-loop-baseline))
          (ordo-loop--baseline-append (ordo-loop-settings '((a . 1) (b . 2))))
          (should (equal '((a . 1) (b . 2)) (ordo-loop-baseline)))
          (ordo-loop--baseline-append (ordo-loop-settings '((a . 9))))
          (should (equal '((b . 2) (a . 9)) (ordo-loop-baseline))))
      (delete-file ordo-loop-baseline-file))))

(ert-deftest alo-current-value-prefers-the-baseline-over-the-variable ()
  (let ((ordo-loop-baseline-file (make-temp-file "alo-baseline" nil ".eld"))
        (ordo-rrf-k 60))
    (unwind-protect
        (progn
          (should (= 60 (ordo-loop--current-value 'ordo-rrf-k)))
          (ordo-loop--baseline-append (ordo-loop-settings '((ordo-rrf-k . 120))))
          (should (= 120 (ordo-loop--current-value 'ordo-rrf-k))))
      (delete-file ordo-loop-baseline-file))))

(ert-deftest alo-the-candidate-beats-the-baseline-when-both-set-one-name ()
  "Applied base first, candidate second, so a candidate can propose moving a
knob the baseline already set -- which is the only way a generation after an
acceptance can do anything."
  (let ((ordo-loop-baseline-file (make-temp-file "alo-baseline" nil ".eld"))
        (ordo-rrf-k 1) (ordo-rrf-semantic-weight 1))
    (unwind-protect
        (progn
          (ordo-loop--baseline-append (ordo-loop-settings '((ordo-rrf-k . 60)
                                                          (ordo-rrf-semantic-weight . 2))))
          (eval (ordo-loop--combined-apply-form (ordo-loop-settings '((ordo-rrf-k . 120)))) t)
          (should (= 120 ordo-rrf-k))
          (should (= 2 ordo-rrf-semantic-weight)))
      (delete-file ordo-loop-baseline-file))))

(ert-deftest alo-class-b-and-the-baseline-never-share-a-cache ()
  "A class B candidate's arms are not the baseline's arms.  One key for both
would score the candidate against the arms it just produced and call that a
comparison; class A shares one key because class A is defined as not moving
the arms."
  (let ((ordo-embedding-size 3)
        (ordo-eval-set-file alo-sample)
        (ordo-loop-scratch-directory (make-temp-file "alo-cache" t)))
    (unwind-protect
        (ordo-test-with-temp-db
         (let ((candidate (ordo-loop-settings '((ordo-search-pool . 300)) "b")))
           (should-not (equal (ordo-loop--cache-file "b" candidate :baseline)
                              (ordo-loop--cache-file "b" candidate)))
           (should-not (equal (ordo-loop--cache-file "b" candidate)
                              (ordo-loop--cache-file "b" (ordo-loop-settings '((ordo-search-pool . 600)) "b"))))
           (should (equal (ordo-loop--cache-file "a" candidate :baseline)
                          (ordo-loop--cache-file "a" candidate)))))
      (delete-directory ordo-loop-scratch-directory t))))

(ert-deftest alo-already-accepted-asks-the-journal-for-this-generation ()
  "An accepted code candidate never reaches the baseline, so without this the
next generation would re-measure it against an unmoved baseline and accept it
again, for ever."
  (let ((ordo-embedding-size 3))
    (ordo-test-with-temp-db
     (let* ((generation (ordo-loop--corpus-generation))
            (candidate (ordo-loop-settings '((ordo-search-pool . 300)) "b"))
            (code (ordo-loop-code "ordo-search.el" "--- a/ordo-search.el\n+++ b/ordo-search.el\n" "b"))
            (insert (lambda (row)
                      (ordo-loop--journal-insert
                       (append (list :class "b" :eval-set-hash "x"
                                     :corpus-generation generation
                                     :static-gate "n/a" :test-gate "n/a")
                               row)))))
       (funcall insert (list :kind "setting" :target "ordo-search-pool=300" :diff ""
                             :status "accepted" :note "accepted"))
       (funcall insert (list :kind "code" :target "ordo-search.el"
                             :diff "--- a/ordo-search.el\n+++ b/ordo-search.el\n"
                             :status "accepted" :note "accepted"))
       ;; A different value on the same symbol is a different candidate.
       (should-not (ordo-loop--already-accepted-p (ordo-loop-settings '((ordo-search-pool . 600)) "b")))
       ;; A rejected candidate is not an accepted one.
       (funcall insert (list :kind "setting" :target "ordo-search-pool=900" :diff ""
                             :status "rejected" :note "no strict gain"))
       (should-not (ordo-loop--already-accepted-p (ordo-loop-settings '((ordo-search-pool . 900)) "b")))
       (should (ordo-loop--already-accepted-p candidate))
       (should (ordo-loop--already-accepted-p code))))))

(ert-deftest alo-pool-sweep-drops-a-candidate-that-cannot-change-the-arms ()
  "Two kinds of no-op.  A value equal to the effective one, and a structural
one: `ordo-search--effective-pool' is `(max ordo-search-pool
ordo-knn-candidates)', so an `ordo-knn-candidates' at or below the pool cannot
move it.  Measured: both spent 156 seconds reproducing the baseline exactly."
  (let ((ordo-loop-baseline-file (make-temp-file "alo-baseline" nil ".eld"))
        (ordo-search-pool 300)
        (ordo-knn-candidates 40))
    (unwind-protect
        (let ((targets (mapcar (lambda (c) (plist-get c :target))
                               (ordo-loop-propose-pool-sweep))))
          (should (member "ordo-search-pool=100" targets))
          (should-not (member "ordo-search-pool=300" targets))
          (should-not (member "ordo-knn-candidates=60" targets))
          (should-not (member "ordo-knn-candidates=100" targets))
          (let ((ordo-loop-propose-knn-values '(60 400)))
            (should (member "ordo-knn-candidates=400"
                            (mapcar (lambda (c) (plist-get c :target))
                                    (ordo-loop-propose-pool-sweep)))))
          (ordo-loop--baseline-append (ordo-loop-settings '((ordo-search-pool . 400))))
          (should-not (member "ordo-search-pool=400"
                              (mapcar (lambda (c) (plist-get c :target))
                                      (ordo-loop-propose-pool-sweep)))))
      (delete-file ordo-loop-baseline-file))))

(ert-deftest alo-a-generation-stops-at-the-first-acceptance ()
  "Every trial measures the baseline it started with, so a second acceptance
would be a verdict about a baseline that no longer exists."
  (let ((ran nil))
    (cl-letf (((symbol-function 'ordo-loop--preconditions) #'ignore)
              ((symbol-function 'ordo-loop--already-accepted-p) (lambda (_candidate) nil))
              ((symbol-function 'ordo-loop-run)
               (lambda (candidate)
                 (push (plist-get candidate :target) ran)
                 (list :status (if (equal (plist-get candidate :target) "b=2")
                                   "accepted" "rejected")))))
      (let ((result (ordo-loop-generation (list (ordo-loop-settings '((a . 1)))
                                               (ordo-loop-settings '((b . 2)))
                                               (ordo-loop-settings '((c . 3)))))))
        (should (equal "accepted" (plist-get result :status)))
        (should (equal '("a=1" "b=2") (reverse ran)))))))

(ert-deftest alo-a-generation-skips-an-already-accepted-candidate ()
  (let ((ran nil))
    (cl-letf (((symbol-function 'ordo-loop--preconditions) #'ignore)
              ((symbol-function 'ordo-loop--already-accepted-p)
               (lambda (candidate) (equal "a=1" (plist-get candidate :target))))
              ((symbol-function 'ordo-loop-run)
               (lambda (candidate)
                 (push (plist-get candidate :target) ran)
                 (list :status "rejected"))))
      (ordo-loop-generation (list (ordo-loop-settings '((a . 1)))
                                 (ordo-loop-settings '((b . 2)))))
      (should (equal '("b=2") ran)))))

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
      (should (= ordo-loop-failures-limit (length (ordo-loop--test-failures many)))))))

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

(ert-deftest alo-static-verdict-fails-on-a-warning ()
  (should (equal "fail" (plist-get (ordo-loop--static-verdict 0 "x.el:1:1: Warning: foo") :status)))
  (should (equal "pass" (plist-get (ordo-loop--static-verdict 0 "") :status)))
  (should (equal "fail" (plist-get (ordo-loop--static-verdict 1 "") :status))))

(ert-deftest alo-test-verdict-names-the-failures ()
  (let ((v (ordo-loop--test-verdict 1 "   FAILED  a\nordo test summary: 2 test(s)\n")))
    (should (equal "fail" (plist-get v :status)))
    (should (equal '("   FAILED  a") (plist-get v :failures)))
    (should (equal "ordo test summary: 2 test(s)" (plist-get v :summary)))))

(ert-deftest alo-scratch-copy-takes-a-root ()
  (let* ((root (make-temp-file "alo-root" t))
         (ordo-loop-scratch-directory (make-temp-file "alo-scratch" t))
         scratch)
    (unwind-protect
        (progn
          (write-region "" nil (expand-file-name "ordo-x.el" root))
          (write-region "" nil (expand-file-name "README.org" root))
          (dolist (d ordo-loop--gated-directories) (make-directory (expand-file-name d root)))
          (setq scratch (ordo-loop--scratch-copy root))
          (should (file-exists-p (expand-file-name "ordo-x.el" scratch))))
      (delete-directory root t)
      (delete-directory ordo-loop-scratch-directory t))))

(ert-deftest alo-apply-diff-without-a-target-adds-and-deletes ()
  (let ((scratch (make-temp-file "alo-apply" t)))
    (unwind-protect
        (progn
          (write-region "one\n" nil (expand-file-name "ordo-a.el" scratch))
          (should (ordo-loop--apply-diff
                   scratch nil
                   (concat "diff --git a/ordo-a.el b/ordo-a.el\n"
                           "deleted file mode 100644\n"
                           "--- a/ordo-a.el\n+++ /dev/null\n@@ -1 +0,0 @@\n-one\n"
                           "diff --git a/ordo-b.el b/ordo-b.el\n"
                           "new file mode 100644\n"
                           "--- /dev/null\n+++ b/ordo-b.el\n@@ -0,0 +1 @@\n+two\n")))
          (should-not (file-exists-p (expand-file-name "ordo-a.el" scratch)))
          (should (file-exists-p (expand-file-name "ordo-b.el" scratch))))
      (delete-directory scratch t))))

(ert-deftest alo-batch-prepare-and-finish-round-trip ()
  (let* ((ordo-loop-scratch-directory (make-temp-file "alo-scratch" t))
         (cache (expand-file-name "cache.eld" ordo-loop-scratch-directory))
         (prep (ordo-loop--batch-prepare ordo-loop-scratch-directory cache '(ignore))))
    (unwind-protect
        (progn
          (should (file-exists-p (plist-get prep :driver)))
          (with-temp-file (plist-get prep :result)
            (prin1 '(:ok t :objective (0.5)) (current-buffer)))
          (should (equal '(:ok t :objective (0.5)) (ordo-loop--batch-finish prep 0 "")))
          (should-not (file-exists-p (plist-get prep :driver))))
      (delete-directory ordo-loop-scratch-directory t))))

(ert-deftest alo-run-batch-cleans-up-when-interrupted ()
  (let* ((ordo-loop-scratch-directory (make-temp-file "alo-scratch" t))
         (cache (expand-file-name "cache.eld" ordo-loop-scratch-directory)))
    (unwind-protect
        (cl-letf (((symbol-function 'ordo-loop--run-sync)
                   (lambda (&rest _) (signal 'quit nil))))
          (should-error (ordo-loop--run-batch ordo-loop-scratch-directory cache '(ignore))
                        :type 'quit)
          (should-not (directory-files ordo-loop-scratch-directory nil "\\`driver-")))
      (delete-directory ordo-loop-scratch-directory t))))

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

(ert-deftest alo-a-plus-plus-plus-line-in-a-hunk-is-a-change ()
  (should (equal "symbol ordo-eval--objective"
                 (ordo-loop-proposal-refusal
                  (alo-hdr "ordo-search.el" "-a\n+++ (ordo-eval--objective)\n"))))
  (should (equal "symbol ordo-eval--objective"
                 (ordo-loop-proposal-refusal
                  (alo-hdr "ordo-search.el" "--- (ordo-eval--objective)\n+b\n")))))

(provide 'test-ordo-loop)
;;; test-ordo-loop.el ends here

;;; The crew --------------------------------------------------------------------

(ert-deftest loop-crew-in-gated-directories ()
  "The briefs are read by the crew suites, so the scratch copy must carry them."
  (let ((ordo-loop-scratch-directory (make-temp-file "ordo-loop-scratch" t)))
    (unwind-protect
        (should (file-exists-p
                 (expand-file-name "crew/briefs/protocol.md" (ordo-loop--scratch-copy))))
      (delete-directory ordo-loop-scratch-directory t))))

(ert-deftest loop-agent-cannot-target-crew ()
  "No eval measures the crew, so a class A candidate may not patch it."
  (should-not (seq-some (lambda (f) (string-match-p "\\`ordo-crew" f)) ordo-loop-class-a-targets))
  (should-not (ordo-loop--class-a-compatible-p "a" (ordo-loop-code "ordo-crew.el" ""))))
