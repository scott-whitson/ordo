;;; ordo-loop.el --- gate a change to ordo against a held-out measurement -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; A self-improvement session's proposal is a diff over the whole tree.
;; `ordo-loop-gate-proposal' gates it: it refuses a diff that touches the gate,
;; exports the commit the diff was made against into a scratch copy, applies
;; the diff there, and runs the static gate, the suite and, for a retrieval
;; file, a score against the baseline.  A verdict makes a proposal eligible.
;; It applies nothing: `ordo-self-apply' does that, when a person asks.
;;
;; Three decisions here are load-bearing:
;;
;;   - Every gate runs in a batch process, never in this Emacs or the daemon,
;;     because a gate needs a disposable image.  The processes are
;;     asynchronous, because the interactive Emacs must stay usable for the
;;     minutes a suite and a cold score take.
;;
;;   - The proposal's code runs under bubblewrap and cannot write to anything
;;     a gate reads.  Every file the scratch copy holds when a gate starts is
;;     mounted read-only, so the runner, the helpers, the tests and this file
;;     are the ones the diff was checked against.
;;
;;   - The proposal's code ranks and this Emacs grades.  The score batch gets
;;     the questions without their expectations and emits lists of ids;
;;     `ordo-loop--score' turns them into numbers here.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ordo)
(require 'ordo-eval)

(defgroup ordo-loop nil
  "Gate a change to ordo against a held-out measurement."
  :group 'ordo)

(defcustom ordo-loop-emacs (expand-file-name invocation-name invocation-directory)
  "Emacs used for the gate processes.
The binary running this session, so the gate and the session agree on a
version, and a Nix-provided Emacs is found without naming a store path."
  :type 'file :group 'ordo-loop)

(defconst ordo-loop-eval-split 'dev
  "Split the score gate measures on.
`dev' and never `test': a tuning loop that reads `test' once has spent
it, and there is no path back to an honest number.")

(defconst ordo-loop-resample-folds 5
  "Folds the dev set is split into for the regression test.
The gate measures on dev and dev is 45 questions, which is few enough that a
change can move it by accident.  A proposal regresses only if the baseline
also wins most folds -- see `ordo-loop-resample-min-folds'.")

(defconst ordo-loop-resample-min-folds 4
  "Folds the baseline must win to call a regression.
Of `ordo-loop-resample-folds'.  Measured, this is the difference between
a gate and a machine for fitting 45 questions:
`ordo-rrf-semantic-weight=0.5' lifts dev from 0.5406 to 0.5783 and drops
the held-out split from 0.6574 to 0.6292.")

(defcustom ordo-loop-scratch-directory
  (expand-file-name "ordo-loop" temporary-file-directory)
  "Directory holding candidate copies, arm caches and batch drivers.
A STABLE path, not a per-process one, and the reason is the cache: an arm
cache costs 155-158 seconds to build and 0.09 seconds to reuse, so a
directory that moved with the process id would make every session rebuild
it.  Reusing a stale cache is not a risk the path has to prevent -- the
file name is a hash of the eval set and the corpus generation, so a cache
from a different corpus is not found, not mistaken for current.  The
values in `temporary-file-directory' are cleared on reboot."
  :type 'directory :group 'ordo-loop)

(defconst ordo-loop-forbidden-targets
  '("ordo-loop.el" "ordo-self.el" "test/run.sh" "test/ordo-test-helpers.el"
    "test/ordo-test-vec0.el" "test/stub-embedder.el" "ordo-native-tools.el"
    "ordo-native.el")
  "Files a proposal may never change.
`ordo-loop.el' is here because a loop that can rewrite its own gate is a
loop whose verdicts cannot be trusted, and `ordo-self.el' because it is the
code that acts on a verdict.  The test runner, the test helpers and the
embedder every suite loads are here for the same reason: changing them
changes what \"the suite passes\" means.  `ordo-native-tools.el' holds
the rule for which of a native session's tool calls ask the person, paths
outside the project among them: a session that could loosen it could let
its own tools out (Scott, 2026-12-10).  `ordo-native.el' is the backend
whose turn every native permission passes through, so a proposal may not
change the native backend at all (controller ruling, 2026-12-10).")

(defconst ordo-loop-forbidden-symbols
  '(ordo-eval-set-file ordo-eval-question-split ordo-eval-split
    ordo-eval-metrics ordo-eval--objective ordo-eval--better-p
    ordo-eval--group-rank ordo-eval--expect-sql ordo-eval-k
    ordo-eval-read-set ordo-eval--groups ordo-eval--source-matches-p
    ordo-eval--id-sources
    ordo-native-tools-asks-p ordo-native-tools-call-asks-p
    ordo-native-tools-outside-p ordo-native-tools-guarded-p
    ordo-native-tools-resolve ordo-native-tools-run ordo-native-tools--run
    ordo-native-tools-paths
    ordo-native-tools-guarded ordo-native-tools-crew-tools
    ordo-native-tools-modes ordo-native-tools-check-mode
    ordo-native-tools--true ordo-native-tools-error ordo-native-tools--timeout
    ordo-native-tools--process ordo-native-tools--check-args
    ordo-native-tools--exposure ordo-native-tools-always-covers-p
    ordo-native-tools--names ordo-native-tools-parse ordo-native-tools-options
    ordo-native-tools--always ordo-native-tools--allow-always
    ordo-native-tools--call ordo-native-tools-dispatch ordo-native-tools-answer
    ordo-native-tools--echo ordo-native-tools-secret-environment
    ordo-native-tools--environment ordo-native-tools-starting-mode
    ordo-native-tools--store ordo-native-tools--mode ordo-native-tools--set-mode
    ordo-native-tools-begin ordo-native-tools-crew-identity
    ordo-native-tools--crew-definitions ordo-native-tools-crew-heard
    ordo-native-tools--crew ordo-native-tools-mcp-p
    ordo-native-tools-mcp-prefix ordo-native-tools--nine
    ordo-native-tools--offered
    ordo-native-tools--delegated ordo-native-tools-delegated-p
    ordo-native-tools-mark-delegated
    ordo-native-delegate-cancel
    ordo-native-mcp-trusted-p ordo-native-mcp-call ordo-native-mcp-definitions
    ordo-native-web-fetch ordo-native-web-search
    ordo-native-web--refused-address-p ordo-native-web--refused-ipv4-p
    ordo-native-web--refused-ipv6-p ordo-native-web--resolve
    ordo-native-mcp-wait ordo-native-mcp-start ordo-native-mcp-stop
    ordo-native-mcp-servers ordo-native-mcp-unidex ordo-native-mcp-recall
    ordo-session-request-permission ordo-session--show-permission
    ordo-session-answer ordo-session-set-mode ordo-session-default-modes
    ordo-backend-answer ordo-backend-set-mode)
  "Symbols a proposal may never change.
These are the grader.  `ordo-eval-question-split' is the entry that would
otherwise look harmless: changing its hash reshuffles which questions are
held out while leaving the eval set and every metric byte-identical.

The `ordo-native-tools-' symbols are the native permission rule and the
dispatch that applies it to every tool call.  Their
file is a forbidden target, but a proposal could still advise one, define
it again in a file loaded later, or drop the call that applies it; a
change that names one is refused for that reason.  The `ordo-native-mcp-'
symbols are the MCP client's: `ordo-native-mcp-trusted-p' is the only
thing that can let an MCP tool skip the question, and
`ordo-native-mcp-call' is where such a call runs, so neither may be
edited from outside its own file.  The `ordo-native-web-' symbols are the
web tools': the two range predicates and the address predicate are the
whole of what keeps a fetch away from this machine and the local network,
and `ordo-native-web-fetch' is where they are applied.  The `ordo-session-'
and `ordo-backend-' symbols are the permission and mode path every
backend shares, ACP's included (Scott, 2026-12-11).  The delegate marker
symbols decide whether a session may delegate at all, and
`ordo-native-delegate-cancel' is the seam that ends a parent's children
when its turn is aborted, so neither may be changed either.

Checked as a regular expression over the diff text, so this is a cheap
first refusal and not the protection: a name built at run time walks past
it.  The protection is the sandbox -- see `ordo-loop-bwrap-program'.")

;;; Preconditions ------------------------------------------------------------

(defun ordo-loop--repo-root ()
  "Return the directory the running ordo was loaded from."
  (file-name-directory (locate-library "ordo")))

(defun ordo-loop--eval-set-hash ()
  "Return the sha256 of the eval set file's bytes."
  (with-temp-buffer
    (insert-file-contents-literally ordo-eval-set-file)
    (secure-hash 'sha256 (current-buffer))))

(defun ordo-loop--corpus-generation ()
  "Return a fingerprint of the indexed corpus.
Sources, their newest `indexed_at', the chunk count, and the stored
embedder -- cheap facts that together move when anything a trial depends
on moves.

The embedder is there because `ordo-recalculate-embeddings' replaces every
stored vector without touching `sources': without it a trial spanning a
re-embed would be scored against arms built from the old vectors.  A
re-embed with the SAME model and width still does not move it, and does
not need to: the vectors it writes are the ones it replaced."
  (let ((row (car (sqlite-select
                   (ordo-db)
                   "SELECT count(*), max(indexed_at),
                           (SELECT count(*) FROM data) FROM sources;")))
        (embedder (ordo-stored-embedder)))
    (format "%s-%s-%s-%s:%s" (nth 0 row) (nth 1 row) (nth 2 row)
            (nth 0 embedder) (nth 1 embedder))))

(defun ordo-loop--preconditions ()
  "Signal unless the loop can produce a comparable measurement.
Check the eval set against the corpus before anything is scored: an
expectation naming a source the corpus does not contain is
indistinguishable from a retrieval failure, and a round of analysis went
into exactly that once."
  ;; State the scope, before anything is measured.  An unscoped question means
  ;; `ordo-enabled-collections' -- see `ordo-scope-normalize' -- and a batch Emacs
  ;; loads no operator config, so the default (one collection, `builtin manuals')
  ;; can be in force in a process while the gates themselves use the plan.  That
  ;; mismatch is how this loop once reported a 0.3257 baseline over a corpus
  ;; narrower than the one it named.
  ;;
  ;; It now REPORTS rather than refuses, which is a reversal worth its reason: the
  ;; gate is immune by construction -- the driver settles the scope and the cache
  ;; key is the plan's -- so refusing would block honest batch runs to guard nothing.
  ;; Saying it out loud is what stops the output being read as a figure about a
  ;; corpus this process cannot see.
  (unless (ordo-eval-scope-consistent-p)
    (message "ordo-loop: `ordo-enabled-collections' here is %S but the plan is %S -- \
the gate uses the plan, so the measurement is unaffected, but this process's own \
ordo calls are not seeing the plan's corpus"
             ordo-enabled-collections (mapcar #'car ordo-index-plan)))
  (unless (file-exists-p ordo-eval-set-file)
    (error "ordo-loop: no eval set at %s" ordo-eval-set-file))
  (let ((bad (length (ordo-eval-validate))))
    (when (> bad 0)
      (error "ordo-loop: %d eval expectation(s) name a source the corpus lacks; \
run M-x ordo-eval-check and fix the SET, not ordo" bad))))

;;; The guardrails -----------------------------------------------------------

(defun ordo-loop--diff-changes (diff)
  "Return the lines of DIFF that change something: its `+' and `-' lines.
Context is not a change, and three lines of it can quote a definition the
guardrails name: `ordo-eval--rr' sits immediately above `ordo-eval-metrics', so
a patch to the first was refused as though it touched the second.  What the
guardrail is for is a candidate that ALTERS the grader, and an alteration is
on one of these lines -- as is a call added to one, which is the case the
cheap first refusal is really for."
  (let ((in-header t) changes)
    ;; `---' and `+++' are headers only between a `diff --git' line (or the
    ;; start) and that file's first `@@'.  In a hunk they are content, so an
    ;; added line "+++ (ordo-eval--objective)" is a change like any other.
    (dolist (line (split-string diff "\n"))
      (cond
       ((string-prefix-p "diff --git " line) (setq in-header t))
       ((string-prefix-p "@@" line) (setq in-header nil))
       ((and in-header (or (string-prefix-p "+++ " line)
                           (string-prefix-p "--- " line))))
       ((or (string-prefix-p "+" line) (string-prefix-p "-" line))
        (push line changes))))
    (mapconcat #'identity (nreverse changes) "\n")))

;;; Guardrails for a proposal that is a whole-worktree diff -----------------

(defconst ordo-loop-retrieval-files
  '("ordo.el" "ordo-search.el" "ordo-index.el" "ordo-db.el" "ordo-chunk.el"
    "ordo-source*.el" "ordo-scope.el" "ordo-rollup.el" "ordo-eval.el")
  "Glob patterns for the files that decide what retrieval returns.
A proposal that changes one of these is scored against the baseline.")

(defconst ordo-loop--header-regexp "\\`diff --git a/\\(.+?\\) b/\\(.+\\)\\'"
  "Matches a plain `diff --git' preamble.")

(defun ordo-loop-proposal-files (diff)
  "Return the distinct files DIFF names, in order, from its `diff --git' lines."
  (let (files)
    (dolist (line (split-string diff "\n"))
      (when (string-match ordo-loop--header-regexp line)
        (dolist (f (list (match-string 1 line) (match-string 2 line)))
          (cl-pushnew f files :test #'equal))))
    (nreverse files)))

(defun ordo-loop-retrieval-p (files)
  "Non-nil when any of FILES matches `ordo-loop-retrieval-files'."
  (cl-some (lambda (f)
             (cl-some (lambda (glob) (string-match-p (wildcard-to-regexp glob) f))
                      ordo-loop-retrieval-files))
           files))

(defun ordo-loop-proposal-refusal (diff)
  "Return a string naming the first rule DIFF breaks, or nil.
Checks, in order: an empty diff, a forbidden or compiled file (added,
changed or deleted), and a grader symbol on a changed line."
  (let ((files (ordo-loop-proposal-files diff)))
    (cond
     ;; Fail closed: a header this file cannot parse could name a forbidden
     ;; file, and git quotes paths holding unusual bytes.
     ((cl-loop for line in (split-string diff "\n")
               when (and (string-prefix-p "diff --git " line)
                         (or (string-search "\"" line)
                             (not (string-match ordo-loop--header-regexp line))))
               return (format "unparsed header: %s" line)))
     ((or (null files) (string-blank-p diff)) "empty diff")
     ;; A link in the copy would have this Emacs read or copy whatever it
     ;; names on the host.
     ((string-match-p "^\\(?:new file \\|new \\|old \\|deleted file \\)mode 120000$" diff)
      "symbolic link")
     ((cl-loop for f in files
               when (member f ordo-loop-forbidden-targets) return (format "file %s" f)
               ;; `require' takes an `.elc' before the `.el' beside it, so a
               ;; compiled file can stand in for a forbidden one.
               when (string-suffix-p ".elc" f) return (format "compiled file %s" f)))
     ((cl-loop for sym in ordo-loop-forbidden-symbols
               when (string-match-p (format "\\_<%s\\_>" (regexp-quote (symbol-name sym)))
                                    (ordo-loop--diff-changes diff))
               return (format "symbol %s" sym))))))

(defun ordo-loop--test-forms (file)
  "Return FILE's top-level forms, or `unreadable' when reading fails.
End of file is the normal end; any other error means the file does not read."
  (condition-case nil
      (with-temp-buffer
        (insert-file-contents file)
        (let (forms)
          (condition-case nil
              (while t (push (read (current-buffer)) forms))
            (end-of-file nil))
          (nreverse forms)))
    (error 'unreadable)))

(defun ordo-loop-test-snapshot (dir files)
  "Record, for each of FILES under test/ that exists in DIR, its content.
An `.el' file is recorded as its forms, any other file as its raw text.
Return an alist of (FILE . SNAPSHOT)."
  (cl-loop for f in files
           for path = (expand-file-name f dir)
           when (and (string-prefix-p "test/" f) (file-regular-p path))
           collect (cons f (if (string-suffix-p ".el" f)
                               (ordo-loop--test-forms path)
                             (with-temp-buffer
                               (insert-file-contents-literally path)
                               (buffer-string))))))

(defun ordo-loop--deftest-name (form)
  "Return the name FORM defines when it is an `ert-deftest', else nil."
  (and (eq (car-safe form) 'ert-deftest) (symbolp (car-safe (cdr form))) (cadr form)))

(defconst ordo-loop--expansion-time-forms
  '(eval-when-compile eval-and-compile cl-eval-when cl-load-time-value
    load-time-value static-if)
  "Forms whose code runs when the form around them is macroexpanded.")

(defun ordo-loop--runs-at-expansion-p (tree)
  "Non-nil when TREE names a form that runs code as it is macroexpanded.
`load' expands a test's body eagerly, so such a form runs at load, before
any test does.  So do `eval' and `regexp' inside `rx'."
  (let ((stack (list (cons tree nil))) found)
    (while (and stack (not found))
      (pcase-let ((`(,x . ,in-rx) (pop stack)))
        (when (consp x)
          (when (or (memq (car x) ordo-loop--expansion-time-forms)
                    (and in-rx (memq (car x) '(eval regexp))))
            (setq found t))
          (let ((in-rx (or in-rx (eq (car x) 'rx))))
            (while (consp x)
              (push (cons (car x) in-rx) stack)
              (setq x (cdr x)))))))
    found))

(defun ordo-loop--deftest-inert-p (form)
  "Non-nil when defining the `ert-deftest' FORM evaluates nothing.
ERT evaluates the value after `:expected-result' and `:tags' as the test is
defined, so a form there runs at load, beside the tests it could replace.
A keyword, a quoted form or a literal is inert, and the body must name no
form in `ordo-loop--runs-at-expansion-p'."
  ;; ponytail: a list of known forms, so any other macro still runs code at
  ;; expansion -- one the proposal defines in a non-test file included.  The
  ;; upgrade path is to make every added test needs-you.
  (let ((body (cdddr form)))
    (when (stringp (car body)) (setq body (cdr body)))
    (cl-loop while (keywordp (car body))
             always (let ((value (cadr body)))
                      (or (keywordp value) (memq value '(t nil))
                          (and (atom value) (not (symbolp value)))
                          (eq (car-safe value) 'quote)))
             do (setq body (cddr body))
             finally return (not (ordo-loop--runs-at-expansion-p form)))))

(defun ordo-loop--only-adds-tests-p (old new)
  "Non-nil when the forms NEW are OLD plus newly named, inert `ert-deftest' forms.
Any other added form can undo the tests beside it without changing one of
them: `(ert-delete-all-tests)', a `defalias' over a helper, an advice on
the runner.  A second `ert-deftest' of an existing name replaces the first."
  (let ((names (delq nil (mapcar #'ordo-loop--deftest-name old)))
        (rest (copy-sequence new)))
    (and (cl-every (lambda (form)
                     (when (member form rest)
                       (setq rest (cl-remove form rest :test #'equal :count 1))
                       t))
                   old)
         (cl-every (lambda (form)
                     (let ((name (ordo-loop--deftest-name form)))
                       (and name (not (memq name names))
                            (ordo-loop--deftest-inert-p form)
                            (push name names))))
                   rest))))

(defun ordo-loop--tests-defined (dir)
  "Count the `ert-deftest' forms at the top level of DIR's test/test-*.el files.
A name a file defines twice counts once, as it does when the file loads."
  (cl-loop for file in (file-expand-wildcards (expand-file-name "test/test-*.el" dir))
           for forms = (ordo-loop--test-forms file)
           sum (length (delete-dups
                        (delq nil (mapcar #'ordo-loop--deftest-name
                                          (and (listp forms) forms)))))))

(defconst ordo-loop--judge-regexp "\\_<ordo-\\(?:loop\\|self\\)-"
  "Matches a name from the gate or from the code that applies its verdicts.")

(defconst ordo-loop--runner-regexp
  "\\_<\\(?:ert-\\|kill-emacs\\|noninteractive\\_>\\)"
  "Matches what code under test would name to change how its own suite ends.
The suite's exit status and its count of tests are printed by a process
that has loaded the proposal.")

(defun ordo-loop-proposal-needs-you (diff)
  "Return why DIFF needs a person's approval whatever the gates say, or nil.
A file under bin/ or crew/ is run or read by other agents, and no gate
measures that.  A changed line that names the gate's own code can redefine
it in the Emacs that loads the change.  A changed line of package code that
names the test runner can decide what its own suite reports."
  (cond
   ((cl-loop for f in (ordo-loop-proposal-files diff)
             when (member (car (split-string f "/")) '("bin" "crew"))
             return (format "changes what other agents run or read: %s" f)))
   ((string-match-p ordo-loop--judge-regexp (ordo-loop--diff-changes diff))
    "names the gate's own code")
   ((cl-loop for part in (split-string diff "^diff --git " t)
             for section = (concat "diff --git " part)
             for f = (car (ordo-loop-proposal-files section))
             when (and f (string-suffix-p ".el" f) (not (string-prefix-p "test/" f))
                       (string-match-p ordo-loop--runner-regexp
                                       (ordo-loop--diff-changes section)))
             return (format "names the test runner outside a test: %s" f)))))

(defun ordo-loop-new-test-support-file (before files)
  "Return the first of FILES that is new under test/ and is not a suite.
BEFORE comes from `ordo-loop-test-snapshot', so a file it lacks is new.
The suites put test/ first on `load-path': a new test/ordo-search.el would
be the `ordo-search' every suite loads."
  (cl-find-if (lambda (f)
                (and (string-prefix-p "test/" f)
                     (not (assoc f before))
                     (not (string-match-p "\\`test/test-[^/]*\\.el\\'" f))))
              files))

(defun ordo-loop-changes-existing-tests-p (before dir)
  "Return the first file in BEFORE whose old content DIR does not preserve.
BEFORE comes from `ordo-loop-test-snapshot'.  An `.el' file keeps its old
content when `ordo-loop--only-adds-tests-p' holds; comments and whitespace
are not forms.  Any other file must be byte-identical.  A file that is gone
or does not read counts as changed."
  (cl-loop for (f . old) in before
           for path = (expand-file-name f dir)
           unless (and (file-regular-p path)
                       (if (string-suffix-p ".el" f)
                           (let ((new (ordo-loop--test-forms path)))
                             (and (listp old) (listp new)
                                  (ordo-loop--only-adds-tests-p old new)))
                         (equal old (with-temp-buffer
                                      (insert-file-contents-literally path)
                                      (buffer-string)))))
           return f))

(defun ordo-loop-no-regression-p (base cand)
  "Non-nil when the proposal CAND does not regress against BASE.
The mirror of the gain rule: it regresses only when BASE beats CAND on the
objective and wins at least `ordo-loop-resample-min-folds' folds."
  (not (and (ordo-eval--better-p (plist-get base :objective)
                                (plist-get cand :objective))
            (>= (ordo-loop--folds-won cand base) ordo-loop-resample-min-folds))))

;;; The scratch copy ---------------------------------------------------------

(defun ordo-loop--ensure-scratch-directory ()
  "Create `ordo-loop-scratch-directory' if it does not exist.
Top-level rather than a side effect inside `ordo-loop--cache-file', which
is named for computing a path and is called from tests that should not be
creating directories."
  (make-directory ordo-loop-scratch-directory t))

(defconst ordo-loop--gated-directories '("test" "bin" "docs" "crew")
  "Directories the scratch copy carries whole, besides the root `ordo*.el' files.
Several suites read bin/ordo, README.org, docs/ and the crew briefs;
without them the test gate failed every candidate, the null one too.")

(defun ordo-loop--gated-file-p (file)
  "Non-nil when FILE, relative to the repository, is in the scratch copy.
A root-level `ordo*.el' file, README.org, or a file under one of
`ordo-loop--gated-directories'.  The suites read these and nothing else,
so a proposal touching anything else cannot be gated."
  (or (and (not (string-search "/" file))
           (or (equal file "README.org")
               (string-match-p (wildcard-to-regexp "ordo*.el") file)))
      (member (car (split-string file "/")) ordo-loop--gated-directories)))

(defun ordo-loop--scratch-copy (&optional root commit)
  "Return a fresh export of COMMIT in the checkout ROOT, to patch and gate in.
ROOT defaults to the repo root and COMMIT to HEAD.  The commit and not the
working tree: a verdict is about that commit plus the diff, which is what an
apply commits, whatever else the checkout has uncommitted.  An export beats
a git worktree here, because a worktree would make an accepted proposal
indistinguishable from an unrelated branch.  Signal when git fails."
  (ordo-loop--ensure-scratch-directory)
  (let* ((dst (make-temp-file (file-name-concat ordo-loop-scratch-directory "candidate-") t))
         (root (expand-file-name (or root (ordo-loop--repo-root))))
         (index (concat dst ".index"))
         ;; A private index, so the checkout's own is neither read nor written.
         (process-environment (cons (concat "GIT_INDEX_FILE=" index) process-environment))
         (git (lambda (&rest args)
                (with-temp-buffer
                  (unless (zerop (apply #'call-process "git" nil t nil "-C" root args))
                    (error "ordo-loop: git %s failed: %s"
                           (car args) (string-trim (buffer-string))))))))
    (unwind-protect
        (condition-case err
            (progn
              (funcall git "read-tree" (or commit "HEAD"))
              (funcall git "checkout-index" "-a"
                       (concat "--prefix=" (file-name-as-directory dst)))
              dst)
          (error (delete-directory dst t)
                 (signal (car err) (cdr err))))
      (ignore-errors (delete-file index)))))

(defun ordo-loop--apply-diff (scratch diff)
  "Apply DIFF inside SCRATCH with `patch -p1'.  Return non-nil on success."
  (let ((patchfile (make-temp-file "ordo-loop-patch" nil ".diff")))
    (unwind-protect
        (progn
          (with-temp-file patchfile
            (insert diff)
            (unless (string-suffix-p "\n" diff) (insert "\n")))
          (zerop (call-process "patch" nil nil nil "-N" "-f" "-p1" "-d" scratch "-i" patchfile)))
      (ignore-errors (delete-file patchfile)))))

;;; The sandbox --------------------------------------------------------------

(defcustom ordo-loop-bwrap-program "bwrap"
  "Bubblewrap, which every gate that runs a proposal's code runs under.
Model-written code is compiled -- which runs its macros and
`eval-when-compile' forms -- tested, and loaded by the score gate.  As the
user, with the home directory writable, that is arbitrary code against the
operator's files and the live index.  The forbidden-symbol guard is a
regular expression over the diff text, a cheap first refusal and nothing
more: `(intern (concat ...))' walks past it.  The sandbox is the protection.

When this is not found a proposal is gated out, never run bare."
  :type 'string :group 'ordo-loop)

(defun ordo-loop--sandbox-available-p ()
  "Non-nil when `ordo-loop-bwrap-program' can be run."
  (executable-find ordo-loop-bwrap-program))

(defconst ordo-loop--sandbox-environment
  '("LANG" "LC_ALL" "LOCALE_ARCHIVE" "TZ" "TERM" "USER"
    "EMACSLOADPATH" "EMACSNATIVELOADPATH" "NIX_PROFILES" "INFOPATH"
    "ORDO_REQUIRE_VEC0" "ORDO_VEC0_PATH")
  "The variables a gate's sandbox inherits, besides the PATH and HOME it sets.
What Emacs needs to find its packages and manuals, a locale, and the two
variables test/run.sh reads.")

(defun ordo-loop--sandbox (scratch &rest needs)
  "The bwrap command prefix confining a proposal's code to SCRATCH.
Read-only: /nix and the system paths Emacs and test/run.sh need, and
`package-user-dir' and the vec0 extension wherever they live.  Read-write:
SCRATCH and a private /tmp.  The home directory is not mounted, so none of
it is readable from in here, and the environment is cleared down to
`ordo-loop--sandbox-environment'.

Every entry SCRATCH holds when this is called is mounted over itself
read-only, so code running in here can add files at the top of SCRATCH and
change nothing a gate reads: not the runner, the helpers, a test, this
file, or the source the diff produced.  `ordo-loop--gate-clean' removes
what it adds before the next gate.

What bwrap does create is the mount-point directories it is handed a
destination for, `package-user-dir' among them, and those are writable
directories on the sandbox's own root rather than the operator's.  A
candidate that writes to a path under one therefore does not fail: the
write is accepted, lands in there, and goes away with the sandbox.  A path
whose parent no mount point created -- anything under the repository, for
instance -- does fail, and the static gate reports that as a failed
compile.  What the sandbox guarantees either way is the part that matters:
nothing outside SCRATCH reaches the host.

NEEDS may hold `:index', which mounts the database directory read-only
for the score gate, and `:net'.  The eval set is never mounted: the score
batch is handed its questions without their expectations.  The network is the
tradeoff: bwrap shares all of it or none, and the score gate re-embeds
every question through the embedding endpoint when it builds an arm cache.
A proposal's code can therefore reach the network in that gate; it can
write nothing but SCRATCH.  The static gate and the suite get no network.

The operator's configuration file (`ordo-config-file'), when it exists,
is mounted read-only at its own path and named in ORDO_CONFIG: HOME is
SCRATCH in here, so the default path would resolve to a file that is not
there, and a gate that loads ordo without the operator's plan, collections
and embedder measures a different corpus from the one the operator
searches.

Reading the database read-only needs its -wal and -shm files to exist,
which they do while another connection holds it open -- and the score gate
always does, since its preconditions query the index.

Signal when bwrap is missing: an unsandboxed fallback is the one thing
this function must never return."
  (let ((bwrap (or (ordo-loop--sandbox-available-p)
                   (error "ordo-loop: no sandbox: install bubblewrap")))
        (ro (lambda (path) (when (and path (file-exists-p path))
                             (list "--ro-bind" path path)))))
    (append
     (list bwrap "--unshare-all" "--clearenv")
     (when (memq :net needs) (list "--share-net"))
     (list "--die-with-parent" "--new-session"
           "--ro-bind" "/nix" "/nix" "--ro-bind" "/etc" "/etc")
     (mapcan (lambda (p) (list "--ro-bind-try" p p))
             '("/run/current-system" "/usr" "/bin" "/lib" "/lib64"))
     (list "--dev" "/dev" "--proc" "/proc" "--tmpfs" "/tmp"
           "--bind" scratch scratch)
     (mapcan (lambda (p) (list "--ro-bind" p p))
             (directory-files scratch t directory-files-no-dot-files-regexp))
     ;; Nothing else of this session's environment goes in: it holds
     ;; credentials, and two of the gates share the network.
     (mapcan (lambda (name)
               (when-let* ((value (getenv name))) (list "--setenv" name value)))
             ordo-loop--sandbox-environment)
     (list "--chdir" scratch
           "--setenv" "HOME" scratch
           ;; The Emacs running this session first, so test/run.sh's bare
           ;; `emacs' resolves even when the user's profile is under the
           ;; (unmounted) home directory.
           "--setenv" "PATH" (concat (file-name-directory ordo-loop-emacs) ":"
                                     (or (getenv "PATH") "")))
     (funcall ro (expand-file-name package-user-dir))
     (funcall ro ordo-sqlite-vec-path)
     (when-let* ((config (and ordo-config-file (expand-file-name ordo-config-file)))
                 ((file-exists-p config)))
       (list "--ro-bind" config config "--setenv" "ORDO_CONFIG" config))
     (when (memq :index needs) (funcall ro ordo-db-directory))
     (list "--"))))

;;; The static and test gates ------------------------------------------------

(defun ordo-loop--tail (string &optional n)
  "Return the last N characters of STRING, the whole of it when shorter."
  (if (and n (> (length string) n)) (substring string (- (length string) n)) string))

(defconst ordo-loop-gate-timeout 1800
  "Seconds a process started by `ordo-loop--start' may run before it is killed.
A suite takes about four minutes and a cold score under three.  A process
still running after thirty is hung, and without a limit its session would
never be gated again.")

(defun ordo-loop--start (name command callback &optional environment)
  "Run COMMAND, a list, without blocking; return the process.
Output and errors go to one buffer, \" *ordo-loop-NAME*\".  When the process
exits, CALLBACK is called with the exit code and the output, and the buffer
is killed.  ENVIRONMENT is prepended to `process-environment'.  A program
that cannot start calls CALLBACK with 127 and the error message, so a
caller has one path to handle rather than a signal and a callback.  A
process killed at `ordo-loop-gate-timeout' calls CALLBACK with 124."
  (let ((buf (generate-new-buffer (format " *ordo-loop-%s*" name)))
        (process-environment (append environment process-environment))
        timer timed-out)
    (condition-case err
        (let ((proc
               (make-process
                :name (format "ordo-loop-%s" name) :buffer buf :command command
                :connection-type 'pipe :noquery t
                :sentinel
                (lambda (proc _event)
                  (unless (process-live-p proc)
                    (when timer (cancel-timer timer))
                    (let ((out (with-current-buffer buf (buffer-string))))
                      (kill-buffer buf)
                      (funcall callback
                               (if timed-out 124 (process-exit-status proc))
                               (if timed-out
                                   (format "%s\nkilled after %d seconds"
                                           out ordo-loop-gate-timeout)
                                 out))))))))
          (setq timer (run-at-time ordo-loop-gate-timeout nil
                                   (lambda ()
                                     (when (process-live-p proc)
                                       (setq timed-out t)
                                       (kill-process proc)))))
          proc)
      (error
       (kill-buffer buf)
       (funcall callback 127 (error-message-string err))
       nil))))

(defun ordo-loop--static-command (scratch files)
  "The sandboxed command that byte-compiles FILES, relative to SCRATCH."
  (append (ordo-loop--sandbox scratch)
          (list ordo-loop-emacs "-Q" "-batch" "-L" scratch
                "--eval" "(progn (require 'package) (package-initialize))"
                "-f" "batch-byte-compile")
          (mapcar (lambda (f) (expand-file-name f scratch)) files)))

(defun ordo-loop--static-verdict (exit output)
  "Return (:status :output) for a static gate that exited EXIT with OUTPUT.
The standard is the package's own: `test/run.sh' already fails a build on any
`Warning:' line, and a loop that negotiated a weaker one for itself would be
measuring a different package than CI builds."
  (list :status (if (and (zerop exit) (not (string-match-p "Warning:" output)))
                    "pass" "fail")
        :output (ordo-loop--tail output 2000)))

(defun ordo-loop--test-failures (output)
  "Return the FAILED lines of a `test/run.sh' OUTPUT, at most the limit.
Its own function so it can be tested without running a suite.  The gate used
to read its suite output only through `ordo-loop--tail', which keeps the last
few thousand characters, so a suite that failed early was exactly the case
that went unrecorded: `test-ordo-search-consult' failed thirty lines from the
end of a 52-suite run, the journal kept only the summary line, and the reason
had to be reproduced by hand."
  (seq-take (seq-filter (lambda (line) (string-match-p "\\`[ \t]*FAILED" line))
                        (split-string (or output "") "\n"))
            ;; Ten names say whether this is one mistake or a broken tree.
            10))

(defun ordo-loop--test-command (scratch)
  "The sandboxed command that runs the package's suite inside SCRATCH.
Without the network: the whole suite passes with none, measured on
2026-12-07.  `test/run.sh' rather than a reimplementation: it already
byte-compiles everything, runs every suite, and fails when a suite opens
the operator's real database.  Reusing it means the gate and CI cannot
drift apart."
  (append (ordo-loop--sandbox scratch)
          (list (executable-find "bash") (expand-file-name "test/run.sh" scratch))))

(defun ordo-loop--test-verdict (exit output)
  "Return :status, :summary, :ran, :failures and :output for a suite run.
The failing names are taken from the WHOLE OUTPUT while :output stays a tail:
a suite that fails early is otherwise discarded along with the text that
names it.  :ran is the number of tests the summary line counts, 0 without one."
  (let* ((out (ordo-loop--tail output 4000))
         (summary (car (last (seq-filter (lambda (line)
                                           (string-match-p "ordo test summary" line))
                                         (split-string out "\n"))))))
    (list :status (if (zerop exit) "pass" "fail")
          :summary (or summary (format "no summary line; exit %s" exit))
          :ran (if (and summary (string-match "ordo test summary: \\([0-9]+\\) test" summary))
                   (string-to-number (match-string 1 summary))
                 0)
          :failures (ordo-loop--test-failures output)
          :output out)))

;;; The score gate -----------------------------------------------------------

(defun ordo-loop--cache-file (class candidate &optional baseline-p code)
  "Return the arm cache file for CLASS and CANDIDATE.
Keyed by the eval set hash and the corpus generation, which are the same
two facts the journal records per trial: the cache key and the
comparability check are one mechanism, not two.  The scope is in the key
too, and it is THE PLAN's list rather than `ordo-enabled-collections': an
unscoped question means the latter (see `ordo-scope-normalize'), and the
gate driver settles the latter from the former, so keying on the plan is
keying on what the arms were actually built under.  Keying on this
process's ambient value would make the key depend on who launched it.

A proposal can change the arms, so each CANDIDATE gets its own cache, and
the BASELINE-P run another: building both under one key would score the
proposal against its own arms and call the result a comparison.

CODE, when non-nil, is a hash of the baseline's retrieval code; see
`ordo-loop--retrieval-hash'.  The proposal gate passes it so that an
applied retrieval change invalidates the baseline arms."
  (ordo-loop--ensure-scratch-directory)
  (let ((key (mapconcat #'identity
                        (delq nil (list (ordo-loop--eval-set-hash)
                                        (ordo-loop--corpus-generation)
                                        "v3"
                                        (mapconcat #'identity
                                                   (mapcar #'car ordo-index-plan) ",")
                                        class
                                        (if baseline-p
                                            "baseline"
                                          (secure-hash 'sha1 (format "%S" candidate)))
                                        code))
                        "-")))
    (expand-file-name (concat (secure-hash 'sha1 key) ".eld") ordo-loop-scratch-directory)))

(defun ordo-loop--retrieval-hash (root)
  "Hash the root-level files of ROOT that match `ordo-loop-retrieval-files'."
  (with-temp-buffer
    (dolist (f (directory-files root nil "\\.el\\'"))
      (when (ordo-loop-retrieval-p (list f))
        (insert f "\0")
        (insert-file-contents-literally (expand-file-name f root))
        (goto-char (point-max))))
    (secure-hash 'sha1 (current-buffer))))

(defun ordo-loop--cache-entries (cache)
  "The arm entries in CACHE, which is the stored plist.
Behind an accessor because the file also carries the fusion config the arms were
fetched under, and every reader wants only the entries."
  (plist-get cache :entries))

(defun ordo-loop--folds-won (base cand)
  "Folds of the dev set where CAND's document nDCG@10 beats BASE's.
Dev is 45 questions, which is few enough that a change can improve it by
accident -- `ordo-rrf-semantic-weight=0.5' lifts dev from 0.5406 to 0.5783 and
drops the held-out split from 0.6574 to 0.6292. This is what stops the gate
being a machine for fitting 45 questions."
  (let ((b (plist-get base :folds))
        (c (plist-get cand :folds)))
    (if (and b c (= (length b) (length c)))
        (cl-count-if (lambda (pair) (> (nth 1 pair) (nth 0 pair)))
                     (cl-mapcar #'list b c))
      0)))

(defun ordo-loop--arm-cache (file)
  "Return the arm cache in FILE as (:config CONFIG :entries ENTRIES).
Building it re-embeds every question and sweeps both arms over the whole pool,
which measured 155-158 seconds; rescoring a candidate against it measured 0.09.
That is why it is a file: one build per generation, shared by every candidate.

The config is stored because the arms carry a `:live-ids' reference produced by
the live query under the config in force when they were fetched, and the
offline fusion has to be run under the same one to be compared with it."
  (if (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (read (current-buffer)))
    (let* ((config (ordo-eval-shipped-config))
           (entries (ordo-eval-cache-arms (ordo-eval-read-set ordo-eval-set-file))))
      (with-temp-file file
        (let ((print-length nil) (print-level nil))
          (prin1 (list :config config :entries entries) (current-buffer))))
      (list :config config :entries entries))))

(defun ordo-loop--rankings (cache)
  "Rank every question in CACHE, an arm cache, without grading anything.
One plist per entry: :question, :live (the live query's top ids), :chunk
\(the offline fusion's) and :document (one passage id per document of the
rolled-up fusion), each cut to max(`ordo-eval-k').  The two fused lists are
what `ordo-eval--entry-ranks' grades, taken before its grading step.  This
runs in the score batch, on the code being measured, so the grading is not
here: it is `ordo-loop--score', in the Emacs that started the batch."
  (let ((kmax (apply #'max ordo-eval-k))
        (config (plist-get cache :config)))
    (mapcar
     (lambda (entry)
       (let* ((src (plist-get entry :sources))
              (ids (mapcar #'car (ordo-eval-fuse entry config most-positive-fixnum)))
              (n (length ids)))
         (list :question (plist-get (plist-get entry :q) :question)
               :live (plist-get entry :live-ids)
               :chunk (take kmax ids)
               :document
               (mapcar (lambda (d) (plist-get (car (plist-get d :passages)) :id))
                       (take kmax
                             (ordo-rollup
                              (cl-loop for id in ids for i from 0
                                       collect (list :id id
                                                     :source-id (plist-get (gethash id src)
                                                                           :source-id)
                                                     :score (float (- n i))))))))))
     (ordo-loop--cache-entries cache))))

(defun ordo-loop--group-ranks (q ids)
  "Rank question Q's expectation groups in IDS, a list of data ids, best first.
The source behind each id is read from this Emacs's index, never taken
from whoever supplied IDS."
  (unless (and (proper-list-p ids) (cl-every #'integerp ids))
    (error "ordo-loop: a ranking is not a list of ids: %S" ids))
  (let* ((ids (take (apply #'max ordo-eval-k) ids))
         (table (ordo-eval--id-sources ids))
         (sources (mapcar (lambda (id) (gethash id table)) ids)))
    (mapcar (lambda (g) (ordo-eval--group-rank g sources)) (ordo-eval--groups q))))

(defun ordo-loop--score (rankings)
  "Grade RANKINGS, the plists a score batch emitted, one per question.
Return (:ok t :objective OBJECTIVE :agrees (AGREE TOTAL) :folds NDCGS).
The questions, their expectations, the split and every metric are this
Emacs's own.  RANKINGS supplies ids and nothing else, so the code being
measured cannot grade itself.  Signal when RANKINGS does not answer the
eval set question for question.

:agrees counts the positive questions whose live top-k the offline fusion
reproduces.  Every number here is of the offline fusion, so where the two
disagree the numbers are of a retriever the caller does not run.  The check
is advisory: both lists come from the batch, so it catches a proposal whose
two paths drifted apart, and not one that copies a list into the other.

:folds is document nDCG at max(`ordo-eval-k') per fold of the measured
split.  Folds are cut by a hash of the question text, so the baseline and
the proposal partition the questions identically, and they never include a
held-out question."
  (let ((set (ordo-eval-read-set ordo-eval-set-file))
        (kmax (apply #'max ordo-eval-k))
        (buckets (make-vector ordo-loop-resample-folds nil))
        (total 0) (agree 0) chunk document)
    (unless (and (proper-list-p rankings) (= (length set) (length rankings)))
      (error "ordo-loop: the score batch did not rank every question"))
    (cl-loop
     for q in set for r in rankings
     for text = (plist-get q :question)
     do (unless (equal text (plist-get r :question))
          (error "ordo-loop: the score batch ranked %S where %S was asked"
                 (plist-get r :question) text))
     (unless (plist-get q :negative)
       (setq total (1+ total))
       ;; An absent list is no agreement: nil would equal nil.
       (when (and (consp (plist-get r :live))
                  (equal (plist-get r :live) (plist-get r :chunk)))
         (setq agree (1+ agree)))
       (when (eq (ordo-eval-question-split q) ordo-loop-eval-split)
         (let ((doc (ordo-loop--group-ranks q (plist-get r :document)))
               (fold (mod (string-to-number (substring (secure-hash 'sha1 text) 0 8) 16)
                          ordo-loop-resample-folds)))
           (push (ordo-loop--group-ranks q (plist-get r :chunk)) chunk)
           (push doc document)
           (aset buckets fold (cons doc (aref buckets fold)))))))
    (list :ok t
          :objective (ordo-eval--objective
                      (list :chunk (ordo-eval-metrics chunk)
                            :document (ordo-eval-metrics document)))
          :agrees (list agree total)
          :folds (cl-loop for bucket across buckets
                          collect (or (alist-get kmax (plist-get (ordo-eval-metrics bucket)
                                                                 :ndcg))
                                      0.0)))))

(defun ordo-loop--batch-main (cache-file result-file)
  "Rank the eval set's questions and write the rankings to RESULT-FILE.
Entry point of the generated batch driver: by the time this runs, the
driver has put its root on `load-path', so the retrieval that ranks is the
root's copy.  Nothing here grades; see `ordo-loop--score'."
  (let ((result
         (condition-case err
             (list :ok t :rankings (ordo-loop--rankings (ordo-loop--arm-cache cache-file)))
           (error (list :ok nil :error (format "%S" err))))))
    (with-temp-file result-file
      (let ((print-length nil) (print-level nil))
        (prin1 result (current-buffer))))))

(defun ordo-loop--driver-source (root cache-file result-file set-file)
  "Return the source of the generated batch driver.
The driver is generated rather than parametrised because it has to be
loaded from ROOT before anything else is: for a proposal, ROOT is the
patched copy, and the whole point is that the patched ordo is the ordo
that ranks.  SET-FILE is the question set it ranks."
  (let ((print-length nil) (print-level nil))
    (format ";;; generated by ordo-loop -- do not edit\n\
(setq package-user-dir %S)
(require 'package)
(package-initialize)
(setq ordo-sqlite-vec-path %S
      ordo-db-directory %S
      ;; The operator's embedder, not the compiled default: a batch Emacs
      ;; loads no init file, and `ordo-check-embedder' refuses a query from a
      ;; model the vectors were not made with.  A provider is a struct and
      ;; prints readably, as `ordo--async-do' relies on too.
      ordo-embeddings-provider '%S
      ordo-embedding-size %S
      ordo-db-read-only t
      ordo-eval-set-file %S)
(add-to-list 'load-path %S)
(require 'ordo-loop)
;; An unscoped question means `ordo-enabled-collections'.  A batch Emacs has
;; the DEFAULT for it -- one collection on this host, `builtin manuals' -- not
;; the operator's plan, so without this line the gate measures a corpus nobody
;; searches and reports percentages about the whole index.  That is the worst
;; bug this loop has had; see the section of the spec on the gate measuring the
;; wrong corpus.
(setq ordo-enabled-collections (mapcar #'car ordo-index-plan))
(ordo-loop--batch-main %S %S)
"
            package-user-dir ordo-sqlite-vec-path ordo-db-directory
            ordo-embeddings-provider ordo-embedding-size set-file
            root cache-file result-file)))

(defun ordo-loop--write-questions (file)
  "Write the eval set to FILE with every expectation withheld.
A positive question keeps a placeholder clause, because
`ordo-eval-read-set' refuses one that has none."
  (with-temp-file file
    (let ((print-length nil) (print-level nil))
      (prin1 (mapcar (lambda (q)
                       (append (list :question (plist-get q :question)
                                     :scope (plist-get q :scope))
                               (if (plist-get q :negative)
                                   '(:negative t)
                                 '(:expect ((:kind "withheld"))))))
                     (ordo-eval-read-set ordo-eval-set-file))
             (current-buffer)))))

(defun ordo-loop--batch-prepare (root cache-file &optional sandboxed)
  "Write the driver for a score batch and stage its cache.
Return (:command :environment :driver :result :cache :cache-file :sandboxed)
for `ordo-loop--batch-finish'.  The batch loads ordo from ROOT.

SANDBOXED runs it under `ordo-loop--sandbox' with ROOT, a proposal's
scratch copy, as the only writable directory.  The driver, its result and
the arm cache then live in ROOT, and so does the question set, written
there without its expectations: the eval set itself is never where a
proposal's code can read it."
  (ordo-loop--ensure-scratch-directory)
  (let* ((dir (if sandboxed root ordo-loop-scratch-directory))
         (driver (make-temp-file (file-name-concat dir "driver-") nil ".el"))
         (result (concat driver ".result"))
         (cache (if sandboxed
                    (expand-file-name (file-name-nondirectory cache-file) root)
                  cache-file))
         (set (if sandboxed (expand-file-name "questions.eld" root) ordo-eval-set-file)))
    (when sandboxed
      (when (file-exists-p cache-file) (copy-file cache-file cache t))
      (ordo-loop--write-questions set))
    (with-temp-file driver
      (insert (ordo-loop--driver-source root cache result set)))
    ;; `:net' because building an arm cache embeds every question through
    ;; the operator's endpoint.
    (list :command (append (and sandboxed (ordo-loop--sandbox root :index :net))
                           (list ordo-loop-emacs "-Q" "-batch" "-l" driver))
          ;; The batch Emacs reads the configuration file this session read,
          ;; even when `ordo-config-file' was set in init rather than through
          ;; ORDO_CONFIG.  The sandbox sets it again, to the same path, only
          ;; when it mounts it.
          :environment (and ordo-config-file
                            (list (concat "ORDO_CONFIG="
                                          (expand-file-name ordo-config-file))))
          :driver driver :result result :cache cache
          :cache-file cache-file :sandboxed sandboxed)))

(defun ordo-loop--plain-file-p (file)
  "Non-nil when FILE is a regular file and not a symbolic link.
A batch can leave a link where its result or cache belongs, and reading or
copying through one would hand it a file of the host's."
  (and (not (file-symlink-p file)) (file-regular-p file)))

(defun ordo-loop--batch-finish (prep exit output)
  "Grade the rankings of the batch PREP started, which exited EXIT with OUTPUT.
Return what `ordo-loop--score' makes of them, or (:ok nil :error STRING)
when the batch failed or died before writing any.  A sandboxed batch's
cache is copied out when the run built it, under a key only its own diff
has.  A batch killed at the timeout (EXIT 124) is neither read nor copied:
its processes inside the sandbox outlive the kill for a moment, and could
swap a file for a link after it was checked.  The driver and result files
are deleted."
  (let ((result (plist-get prep :result))
        (cache (plist-get prep :cache))
        (cache-file (plist-get prep :cache-file)))
    (unwind-protect
        (progn
          (when (and (plist-get prep :sandboxed) (not (eql exit 124))
                     (not (file-exists-p cache-file)) (ordo-loop--plain-file-p cache))
            (copy-file cache cache-file))
          (if (and (not (eql exit 124)) (ordo-loop--plain-file-p result))
              (let ((r (with-temp-buffer
                         (insert-file-contents result)
                         (read (current-buffer)))))
                (if (plist-get r :ok) (ordo-loop--score (plist-get r :rankings)) r))
            (list :ok nil :error (format "batch exited %s with no result\n%s"
                                         exit (ordo-loop--tail output 2000)))))
      (ignore-errors (delete-file (plist-get prep :driver)))
      (ignore-errors (delete-file result)))))

;;; The journal --------------------------------------------------------------

(defun ordo-loop--primary (objective)
  "Return OBJECTIVE's first element, the scalar the journal sorts on.
The tuple is what the decision uses; the scalar is what a human scans.  A
journal nobody can read is a table nobody queries, and then the loop
retries the same failed mutation forever."
  (car objective))

(defun ordo-loop--journal-insert (row)
  "Insert ROW, a plist, into the mutations table.  Return its id."
  (sqlite-execute
   (ordo-db)
   (format "INSERT INTO mutations (created_at, class, kind, target, diff,
                                  eval_set_hash, corpus_generation, static_gate,
                                  test_gate, objective_before, objective_after,
                                  dev_before, dev_after, status, note)
            VALUES (%d, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s);"
           (truncate (float-time))
           (ordo--sql-quote (plist-get row :class))
           (ordo--sql-quote (plist-get row :kind))
           (ordo--sql-quote (plist-get row :target))
           (ordo--sql-quote (plist-get row :diff))
           (ordo--sql-quote (plist-get row :eval-set-hash))
           (ordo--sql-quote (plist-get row :corpus-generation))
           (ordo--sql-quote (plist-get row :static-gate))
           (ordo--sql-quote (plist-get row :test-gate))
           (ordo--sql-quote (plist-get row :objective-before))
           (ordo--sql-quote (plist-get row :objective-after))
           (let ((v (plist-get row :dev-before))) (if v (format "%s" v) "NULL"))
           (let ((v (plist-get row :dev-after))) (if v (format "%s" v) "NULL"))
           (ordo--sql-quote (plist-get row :status))
           (ordo--sql-quote (plist-get row :note))))
  (caar (sqlite-select (ordo-db) "SELECT last_insert_rowid();")))

(defun ordo-loop--journal-row-to-plist (row)
  "Convert a mutations ROW to a plist."
  (list :id (nth 0 row) :created-at (nth 1 row) :class (nth 2 row)
        :kind (nth 3 row) :target (nth 4 row) :diff (nth 5 row)
        :eval-set-hash (nth 6 row) :corpus-generation (nth 7 row)
        :static-gate (nth 8 row) :test-gate (nth 9 row)
        :objective-before (nth 10 row) :objective-after (nth 11 row)
        :dev-before (nth 12 row) :dev-after (nth 13 row)
        :status (nth 14 row) :note (nth 15 row)))

;;;###autoload
(defun ordo-loop-journal (&optional limit)
  "Show the last LIMIT mutations, newest first.
LIMIT defaults to 30."
  (interactive "P")
  (let ((rows (sqlite-select
               (ordo-db)
               (format "SELECT id, created_at, class, kind, target, diff,
                               eval_set_hash, corpus_generation, static_gate,
                               test_gate, objective_before, objective_after,
                               dev_before, dev_after, status, note
                        FROM mutations ORDER BY id DESC LIMIT %d;"
                       (or limit 30)))))
    (with-current-buffer (get-buffer-create "*ordo-loop-journal*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "%-4s %-17s %-3s %-8s %-9s %-6s %-6s %s\n"
                        "id" "created" "cl" "status" "dev" "static" "test" "target"))
        (dolist (row rows)
          (let ((p (ordo-loop--journal-row-to-plist row)))
            (insert (format "%-4d %-17s %-3s %-8s %-6s %-6s %-6s %s\n"
                            (plist-get p :id)
                            (format-time-string "%F %R" (seconds-to-time
                                                         (plist-get p :created-at)))
                            (plist-get p :class)
                            (plist-get p :status)
                            (if (plist-get p :dev-after)
                                (format "%.4f" (plist-get p :dev-after)) "-")
                            (or (plist-get p :static-gate) "-")
                            (or (plist-get p :test-gate) "-")
                            (plist-get p :target)))))
        (goto-char (point-min))
        (special-mode))
      (pop-to-buffer (current-buffer)))))

(defun ordo-loop-journal-set-status (id status note)
  "Set row ID's status to STATUS, and append NOTE to its note on a new line.
A nil NOTE leaves the note as it is."
  (sqlite-execute (ordo-db)
                  "UPDATE mutations SET status = ?,
                          note = CASE WHEN ? IS NULL THEN note
                                      ELSE coalesce(note, '') || char(10) || ? END
                   WHERE id = ?;"
                  (list status note note id)))

(defun ordo-loop--journal-row (row before after)
  "Return ROW, a journal plist, with the objectives BEFORE and AFTER added."
  (append row
          (list :objective-before (and before (format "%S" before))
                :objective-after (and after (format "%S" after))
                :dev-before (and before (ordo-loop--primary before))
                :dev-after (and after (ordo-loop--primary after)))))

(defun ordo-loop--test-note (verdict)
  "The journal note for a failed suite VERDICT: its summary and failing names."
  (if (plist-get verdict :failures)
      (format "%s\n%s" (plist-get verdict :summary)
              (string-join (plist-get verdict :failures) "\n"))
    (plist-get verdict :summary)))

(defun ordo-loop--crash-note (base cand)
  "The journal note when the BASE or CAND score batch did not finish."
  (format "baseline %S candidate %S"
          (or (plist-get base :error) (plist-get base :objective))
          (or (plist-get cand :error) (plist-get cand :objective))))

(defun ordo-loop--disagreement-note (agrees)
  "The journal note when the offline fusion reproduces only AGREES live top-k.
AGREES is (AGREE TOTAL), from `ordo-loop--score'."
  (format "the offline fusion reproduces the live top-k for only %d of %d \
questions, so every score this loop can compute is of a retriever the caller does \
not run; a candidate accepted here would be an accident"
          (car agrees) (cadr agrees)))

;;; A proposal, gated without blocking -------------------------------------

;; Each stage below takes the gate's STATE and either ends the gate with
;; `ordo-loop--gate-end' or starts a process whose callback runs the next stage
;; through `ordo-loop--gate-step'.  STATE is one plist for the whole gate, and
;; `ordo-loop-gate-proposal' creates every key in it, so `plist-put' always
;; updates it in place: a stage that fails sees everything an earlier one
;; recorded, the scratch copy above all.

(defun ordo-loop--gate-step (state fn &rest args)
  "Call FN with STATE and ARGS; a signal ends the gate as `crashed'.
This runs inside a process sentinel, where an uncaught signal is only a
message and the caller would wait for a final verdict forever."
  (condition-case err
      (apply fn state args)
    (error (ordo-loop--gate-end state "crashed" (error-message-string err)))))

(defun ordo-loop--gate-verdict (state status)
  "The verdict plist for STATE with STATUS."
  (append (list :status status)
          (cl-loop for k in '(:stage :files :retrieval :head :static :test :before :after
                                     :note)
                   append (list k (plist-get state k)))))

(defun ordo-loop--gate-report (state stage)
  "Tell STATE's caller that STAGE has begun.  Return STATE with STAGE set."
  (let ((state (plist-put state :stage stage)))
    (funcall (plist-get state :callback) (ordo-loop--gate-verdict state "gating"))
    state))

(defun ordo-loop--gate-clean (state)
  "Delete what an earlier gate added to the top of STATE's scratch copy.
A sandbox can create files there and nowhere else in the copy, and the
next gate must neither load one nor find it mounted read-only."
  (dolist (p (directory-files (plist-get state :scratch) t
                              directory-files-no-dot-files-regexp))
    (unless (member p (plist-get state :kept))
      (if (and (file-directory-p p) (not (file-symlink-p p)))
          (delete-directory p t)
        (delete-file p)))))

(defun ordo-loop--gate-run (state name command next)
  "Start COMMAND, called NAME, in STATE's scratch copy.
When it exits, call NEXT with STATE, the exit code and the output."
  (let ((default-directory (file-name-as-directory (plist-get state :scratch))))
    (ordo-loop--start name command
                     (lambda (exit output)
                       (ordo-loop--gate-step state next exit output)))))

(defun ordo-loop--gate-end (state status &optional note)
  "End the gate in STATE with STATUS and NOTE: journal it, clean up, report.
The scratch copy goes first, so no later failure can leave it behind.  A
journal or callback error is reported as a message rather than signalled,
because the caller must still get exactly one final verdict."
  (dolist (key '(:scratch :baseline))
    (when-let* ((copy (plist-get state key)))
      (ignore-errors (delete-directory copy t))))
  (let* ((state (plist-put (plist-put state :stage nil) :note note))
         (scored (plist-get state :scored))
         (id (condition-case err
                 (ordo-loop--journal-insert
                  (ordo-loop--journal-row
                   (list :class (if scored "b" "-") :kind "proposal"
                         :target (string-join (plist-get state :files) ", ")
                         :diff (plist-get state :diff)
                         :eval-set-hash (if scored (plist-get state :eval-set-hash) "-")
                         :corpus-generation (and scored (plist-get state :corpus-generation))
                         :static-gate (plist-get state :static)
                         :test-gate (plist-get state :test)
                         :status status :note note)
                   (plist-get state :before) (plist-get state :after)))
               (error (message "ordo-loop: proposal not journaled: %s"
                               (error-message-string err))
                      nil))))
    (condition-case err
        (funcall (plist-get state :callback)
                 (append (ordo-loop--gate-verdict state status) (list :journal id)))
      (error (message "ordo-loop: proposal callback: %s" (error-message-string err))))))

;;;###autoload
(defun ordo-loop-gate-proposal (repo diff callback)
  "Gate DIFF, a whole-worktree proposal, against the live checkout REPO.
Call CALLBACK with a verdict plist when each stage begins, with :status
\"gating\" and :stage, and once at the end with the final :status and the
journal row's :journal.  The verdict's :head is REPO's HEAD when the gate
began, so an apply can tell that the checkout moved since.  Return nil at
once: every gate runs in a process."
  (let* ((files (ordo-loop-proposal-files diff))
         (state (list :repo repo :diff diff :callback callback
                      :files files :retrieval (and (ordo-loop-retrieval-p files) t)
                      :head nil :stage nil :static nil :test nil :before nil :after nil
                      :note nil :scratch nil :baseline nil :kept nil :needs-you nil :scored nil
                      :eval-set-hash nil :corpus-generation nil)))
    ;; HEAD is read before the scratch copy, so a commit in between makes
    ;; the recorded HEAD older than the gated code, and the apply refuses.
    (ordo-loop--start
     "gate-head" (list "git" "-C" repo "rev-parse" "HEAD")
     (lambda (exit output)
       (ordo-loop--gate-step
        state (lambda (state)
                (if (zerop exit)
                    (ordo-loop--gate-prepare (plist-put state :head (string-trim output)))
                  (ordo-loop--gate-end state "crashed"
                                      (format "git rev-parse HEAD failed: %s"
                                              (string-trim output)))))))))
  nil)

(defun ordo-loop--gate-prepare (state)
  "Refuse, or export the gated commit, apply the diff and go on to the static gate."
  (let* ((diff (plist-get state :diff))
         (files (plist-get state :files))
         (refusal (ordo-loop-proposal-refusal diff))
         (outside (cl-find-if-not #'ordo-loop--gated-file-p files)))
    (cond
     (refusal (ordo-loop--gate-end state "refused" refusal))
     (outside (ordo-loop--gate-end state "refused"
                                  (format "outside the gated tree: %s" outside)))
     ((not (ordo-loop--sandbox-available-p))
      (ordo-loop--gate-end state "gated-out" "no sandbox: install bubblewrap"))
     (t
      (let* ((scratch (ordo-loop--scratch-copy (plist-get state :repo)
                                              (plist-get state :head)))
             (state (plist-put state :scratch scratch))
             (before (ordo-loop-test-snapshot scratch files)))
        (if (not (ordo-loop--apply-diff scratch diff))
            (ordo-loop--gate-end state "gated-out" "does not apply to the live checkout")
          (plist-put state :kept (directory-files scratch t
                                                  directory-files-no-dot-files-regexp))
          (plist-put state :needs-you
                     (or (when-let* ((file (ordo-loop-changes-existing-tests-p
                                            before scratch)))
                           (format "changes an existing test: %s" file))
                         (when-let* ((file (ordo-loop-new-test-support-file before files)))
                           (format "adds a file the suites can load: %s" file))
                         (ordo-loop-proposal-needs-you diff)))
          (ordo-loop--gate-static state)))))))

(defun ordo-loop--gate-static (state)
  "Byte-compile the root-level `.el' files the proposal leaves in the scratch."
  (let* ((scratch (plist-get state :scratch))
         (els (cl-remove-if-not
               (lambda (f) (and (string-suffix-p ".el" f) (not (string-search "/" f))
                                (file-exists-p (expand-file-name f scratch))))
               (plist-get state :files))))
    (if (null els)
        (ordo-loop--gate-test (plist-put state :static "n/a"))
      (ordo-loop--gate-run (ordo-loop--gate-report state "static") "static"
                          (ordo-loop--static-command scratch els)
                          #'ordo-loop--gate-static-done))))

(defun ordo-loop--gate-static-done (state exit output)
  "Record the static gate's EXIT and OUTPUT, then run the suite or stop."
  (let* ((g (ordo-loop--static-verdict exit output))
         (state (plist-put state :static (plist-get g :status))))
    (if (equal (plist-get g :status) "pass")
        (ordo-loop--gate-test state)
      (ordo-loop--gate-end state "gated-out" (format "byte-compile:\n%s" (plist-get g :output))))))

(defun ordo-loop--gate-test (state)
  "Run the package's suite in the scratch copy, where no suite may skip."
  (ordo-loop--gate-clean state)
  ;; test/run.sh fails a run in which a suite skipped itself when this is set.
  (let ((process-environment (cons "ORDO_REQUIRE_VEC0=1" process-environment)))
    (ordo-loop--gate-run (ordo-loop--gate-report state "test") "test"
                        (ordo-loop--test-command (plist-get state :scratch))
                        #'ordo-loop--gate-test-done)))

(defun ordo-loop--gate-test-done (state exit output)
  "Record the suite's EXIT and OUTPUT, then score a retrieval change or decide."
  (let* ((g (ordo-loop--test-verdict exit output))
         (state (plist-put state :test (plist-get g :status)))
         (defined (ordo-loop--tests-defined (plist-get state :scratch))))
    (cond ((not (equal (plist-get g :status) "pass"))
           (ordo-loop--gate-end state "gated-out" (ordo-loop--test-note g)))
          ;; Exit 0 is not enough: a suite that stops early, or loses its
          ;; tests while loading, exits 0 as well.
          ((< (plist-get g :ran) defined)
           (ordo-loop--gate-end (plist-put state :test "fail") "gated-out"
                               (format "the suite ran %d of the %d tests the tree defines"
                                       (plist-get g :ran) defined)))
          ((plist-get state :retrieval) (ordo-loop--gate-score state))
          (t (ordo-loop--gate-decide state)))))

(defun ordo-loop--gate-batch (state root cache-file sandboxed next)
  "Start the score batch loading ordo from ROOT, with CACHE-FILE.
SANDBOXED confines it to ROOT.  Call NEXT with STATE and the result."
  (when sandboxed (ordo-loop--gate-clean state))
  (let ((prep (ordo-loop--batch-prepare root cache-file sandboxed)))
    (ordo-loop--start (if sandboxed "score-candidate" "score-baseline")
                     (plist-get prep :command)
                     (lambda (exit output)
                       (ordo-loop--gate-step
                        state (lambda (state)
                                (funcall next state
                                         (ordo-loop--batch-finish prep exit output)))))
                     (plist-get prep :environment))))

(defun ordo-loop--gate-score (state)
  "Check the preconditions, then score the baseline: the gated commit itself.
An export of it and not the checkout, so both sides of the comparison start
from the same code whatever the checkout has uncommitted.  A precondition
that signals is `crashed', through `ordo-loop--gate-step'."
  (ordo-loop--preconditions)
  (plist-put state :baseline (ordo-loop--scratch-copy (plist-get state :repo)
                                                     (plist-get state :head)))
  (plist-put state :eval-set-hash (ordo-loop--eval-set-hash))
  (plist-put state :corpus-generation (ordo-loop--corpus-generation))
  (plist-put state :scored t)
  (ordo-loop--gate-batch (ordo-loop--gate-report state "score") (plist-get state :baseline)
                        (ordo-loop--cache-file "b" nil :baseline
                                              (ordo-loop--retrieval-hash
                                               (plist-get state :baseline)))
                        nil #'ordo-loop--gate-baseline-done))

(defun ordo-loop--gate-baseline-done (state base)
  "Given the baseline's result BASE, score the candidate in its sandbox."
  (if (not (plist-get base :ok))
      (ordo-loop--gate-end state "crashed"
                          (ordo-loop--crash-note
                           base '(:ok nil :error "not run: the baseline failed")))
    (ordo-loop--gate-batch (plist-put state :before (plist-get base :objective))
                          (plist-get state :scratch)
                          (ordo-loop--cache-file "b" (plist-get state :diff)) t
                          (lambda (state cand)
                            (ordo-loop--gate-candidate-done state base cand)))))

(defun ordo-loop--gate-candidate-done (state base cand)
  "Decide on the score gate from the results BASE and CAND."
  (let ((state (plist-put state :after (plist-get cand :objective)))
        (agrees (plist-get cand :agrees)))
    (cond ((not (plist-get cand :ok))
           (ordo-loop--gate-end state "crashed" (ordo-loop--crash-note base cand)))
          ((not (equal (car agrees) (cadr agrees)))
           (ordo-loop--gate-end state "gated-out" (ordo-loop--disagreement-note agrees)))
          ((not (ordo-loop-no-regression-p base cand))
           (ordo-loop--gate-end state "rejected"
                               (format "regresses: the baseline wins %d of %d folds"
                                       (ordo-loop--folds-won cand base)
                                       ordo-loop-resample-folds)))
          (t (ordo-loop--gate-decide state)))))

(defun ordo-loop--gate-decide (state)
  "End a gate every stage passed: `needs-you' when a person has to look."
  (if-let* ((why (plist-get state :needs-you)))
      (ordo-loop--gate-end state "needs-you" why)
    (ordo-loop--gate-end state "accepted")))

(provide 'ordo-loop)
;;; ordo-loop.el ends here
