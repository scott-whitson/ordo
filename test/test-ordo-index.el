;;; test-ordo-index.el --- indexing writes chunks and embeddings -*- lexical-binding: t; -*-
(require 'ert)
(defvar ai-root (expand-file-name ".." (file-name-directory
                                        (or load-file-name buffer-file-name))))
(add-to-list 'load-path ai-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-test-vec0)
(ordo-test-ensure-vec0-or-skip!)
(require 'ordo)
(require 'ordo-index)

(defmacro ai-with-temp-db (&rest body)
  `(let* ((ordo-db-directory (make-temp-file "ordo-idx" t))
          (ordo--db nil)
          (ordo-embedding-size 3))
     (cl-letf (((symbol-function 'llm-embedding)
                (lambda (&rest _) (vector 0.1 0.2 0.3))))
       (unwind-protect (progn ,@body)
         (ordo-close-db)
         (delete-directory ordo-db-directory t)))))

(ert-deftest ai-indexes-a-file-source ()
  (ai-with-temp-db
   (let ((n (ordo-index-source
             '(:kind "file" :path "/tmp/x.nix" :hash "abc" :mtime 1
               :chunks ((:text "alpha" :line-start 1 :line-end 2)
                        (:text "beta"  :line-start 4 :line-end 5)))
             "test")))
     (should (= n 2))
     (should (= 2 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data;"))))
     (should (= 2 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data_embeddings;")))))))

(ert-deftest ai-line-numbers-survive-the-round-trip ()
  (ai-with-temp-db
   (ordo-index-source
    '(:kind "file" :path "/tmp/x.nix" :chunks ((:text "alpha" :line-start 7 :line-end 9)))
    "test")
   (should (= 7 (caar (sqlite-select (ordo-db) "SELECT line_start FROM data;"))))))

(ert-deftest ai-reindexing-replaces-rather-than-duplicates ()
  (ai-with-temp-db
   (let ((src '(:kind "file" :path "/tmp/x.nix" :hash "abc"
                :chunks ((:text "alpha" :line-start 1 :line-end 1)))))
     (ordo-index-source src "test")
     (ordo-index-source src "test")
     (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data;"))))
     ;; the virtual tables must not accumulate orphans across reindexes
     (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data_embeddings;"))))
     (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data_fts;")))))))

(ert-deftest ai-stats-report-per-kind-counts ()
  (ai-with-temp-db
   (ordo-index-source '(:kind "file" :path "/tmp/x.nix"
                         :chunks ((:text "a" :line-start 1 :line-end 1))) "test")
   (ordo-index-source '(:kind "nix-option" :option-name "services.foo.enable"
                         :chunks ((:text "b" :line-start 1 :line-end 1))) "test")
   (let ((stats (ordo-index-stats)))
     (should (= (alist-get "file" stats 0 nil #'equal) 1))
     (should (= (alist-get "nix-option" stats 0 nil #'equal) 1)))))

(ert-deftest ai-sanitize-text-replaces-undecodable-bytes ()
  "A raw-byte pseudo-character must be built via `unibyte-char-to-multibyte',
not the char literal `?\\x3FFF80' -- the Lisp reader normalizes that literal
straight back down to plain byte 128 (a real `?\\x80' Unicode char), which
never matches the sanitizer's raw-byte-only regexp, so a test built that
way silently tests nothing."
  (let ((bad (concat "hello " (string (unibyte-char-to-multibyte ?\x80)) " world")))
    (should (equal (ordo--sanitize-text bad) (concat "hello " (string ?\uFFFD) " world")))
    (should (equal (ordo--sanitize-text "plain ascii") "plain ascii"))))

(ert-deftest ai-indexing-a-chunk-with-undecodable-bytes-does-not-crash ()
  "A real org-roam node hit this: a byte sequence its buffer's coding
system could not decode reached `llm-embedding' as an Emacs internal
raw-byte character and could not be JSON-encoded, crashing the whole
run far from the node responsible. Indexing must sanitize instead of
crashing, and still write the (now-clean) chunk."
  (ai-with-temp-db
   (let ((n (ordo-index-source
             (list :kind "org-node" :org-id "x"
                   :chunks (list (list :text (concat "alpha " (string (unibyte-char-to-multibyte ?\x80)) " beta")
                                       :line-start 1 :line-end 1)))
             "test")))
     (should (= n 1))
     (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data;"))))
     (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data_embeddings;")))))))

(ert-deftest ai-reindex-all-info-branch-honors-the-cap ()
  "ordo-reindex-all's `info' branch had no bound of its own at all --
running it embedded every node in every builtin manual unconditionally.
A fake `ordo-info-sources' returning more sources than the cap must
still only get `ordo-index-info-cap' of them actually indexed."
  (ai-with-temp-db
   (let* ((ordo-index-plan '(("builtin manuals" . info)))
          (ordo-index-info-cap 2)
          (fake-sources
           (list '(:kind "info" :info-node "(m)One"
                   :chunks ((:text "one" :line-start 1 :line-end 1)))
                 '(:kind "info" :info-node "(m)Two"
                   :chunks ((:text "two" :line-start 1 :line-end 1)))
                 '(:kind "info" :info-node "(m)Three"
                   :chunks ((:text "three" :line-start 1 :line-end 1))))))
     (cl-letf (((symbol-function 'ordo-get-builtin-manuals) (lambda () '("m")))
               ((symbol-function 'ordo-info-sources)
                (lambda (_manuals &optional cap) (if cap (take cap fake-sources) fake-sources))))
       (ordo-reindex-all))
     (should (= 2 (caar (sqlite-select
                         (ordo-db)
                         "SELECT count(*) FROM sources WHERE kind = 'info';")))))))

(ert-deftest ai-reindex-all-info-branch-nil-cap-means-unlimited ()
  "A nil `ordo-index-info-cap' must index every source `ordo-info-sources'
returns -- the full-ingest escape hatch has to actually be one edit."
  (ai-with-temp-db
   (let* ((ordo-index-plan '(("builtin manuals" . info)))
          (ordo-index-info-cap nil)
          (fake-sources
           (list '(:kind "info" :info-node "(m)One"
                   :chunks ((:text "one" :line-start 1 :line-end 1)))
                 '(:kind "info" :info-node "(m)Two"
                   :chunks ((:text "two" :line-start 1 :line-end 1)))
                 '(:kind "info" :info-node "(m)Three"
                   :chunks ((:text "three" :line-start 1 :line-end 1))))))
     (cl-letf (((symbol-function 'ordo-get-builtin-manuals) (lambda () '("m")))
               ((symbol-function 'ordo-info-sources)
                (lambda (_manuals &optional cap) (if cap (take cap fake-sources) fake-sources))))
       (ordo-reindex-all))
     (should (= 3 (caar (sqlite-select
                         (ordo-db)
                         "SELECT count(*) FROM sources WHERE kind = 'info';")))))))

(ert-deftest ai-reindex-all-collections-argument-scopes-the-rebuild ()
  "Passing COLLECTIONS to ordo-reindex-all must rebuild only the named
plan entries and leave every other collection alone -- this is what
lets a caller (emanix/ordo-reindex, emanix/ordo-reindex-notes) rebuild
just its own collections instead of the whole plan."
  (ai-with-temp-db
   (let* ((ordo-index-plan '(("manuals-a" . info) ("manuals-b" . info)))
          (ordo-index-info-cap nil)
          (calls 0))
     (cl-letf (((symbol-function 'ordo-get-builtin-manuals) (lambda () '("m")))
               ((symbol-function 'ordo-info-sources)
                (lambda (_manuals &optional _cap)
                  (setq calls (1+ calls))
                  (list (list :kind "info" :info-node "(m)Node"
                              :chunks (list (list :text "x" :line-start 1 :line-end 1)))))))
       (ordo-reindex-all '("manuals-b")))
     ;; only the requested plan entry ran ordo-info-sources at all
     (should (= 1 calls))
     (should (= 0 (caar (sqlite-select
                         (ordo-db)
                         "SELECT count(*) FROM data WHERE collection_id =
                          (SELECT id FROM collections WHERE name = 'manuals-a');"))))
     (should (= 1 (caar (sqlite-select
                         (ordo-db)
                         "SELECT count(*) FROM data WHERE collection_id =
                          (SELECT id FROM collections WHERE name = 'manuals-b');")))))))

;;; --- I4: every producer's output carries :chunks, not just :text ----

(ert-deftest ai-every-producer-emits-chunks ()
  "`ordo-index-source' reads only :chunks; a producer emitting bare :text
with no :chunks would silently write zero rows if `ordo-index-source'
were ever called on its output directly -- which is exactly what used
to happen for org-node and nix/hm-option sources outside
`ordo-reindex-all''s own three now-deleted `plist-put' adapters.  All
five kinds must carry :chunks straight from the producer."
  (let ((dir (make-temp-file "ordo-chunks-file-tree" t)))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "a.txt" dir) (insert "hello\n"))
          (should (cl-every (lambda (s) (consp (plist-get s :chunks))) (ordo-file-sources dir))))
      (delete-directory dir t)))
  (should (cl-every (lambda (s) (consp (plist-get s :chunks)))
                    (ordo-org-nodes (expand-file-name "test/fixtures/roam" ai-root))))
  (let ((fixture (expand-file-name "test/fixtures/options-sample.json" ai-root)))
    (should (cl-every (lambda (s) (consp (plist-get s :chunks)))
                      (ordo-nixopt-parse-json fixture "nix-option")))
    (should (cl-every (lambda (s) (consp (plist-get s :chunks)))
                      (ordo-nixopt-parse-json fixture "hm-option"))))
  (should (cl-every (lambda (s) (consp (plist-get s :chunks))) (ordo-info-sources '("info")))))

;;; --- I6: ordo-reindex-all prunes sources the corpus no longer yields --

(ert-deftest ai-reindex-all-prunes-sources-removed-from-the-corpus ()
  "Upstream's directory walk deleted rows for paths the current walk no
longer yielded; nothing replaced that when `sources' gained its own
identity, so anything deleted, newly gitignored, or newly excluded
from the corpus stayed citable forever.  Index two files, remove one
from the tree, reindex, and confirm its source -- and every row that
depended on it, including the virtual-table ones -- is gone, while the
other survives."
  (ai-with-temp-db
   (let ((dir (make-temp-file "ordo-prune-tree" t)))
     (unwind-protect
         (progn
           (with-temp-file (expand-file-name "a.txt" dir) (insert "keep me\n"))
           (with-temp-file (expand-file-name "b.txt" dir) (insert "delete me\n"))
           (let ((ordo-index-plan '(("prune-test" . file)))
                 (ordo-collection-directory-alist `(("prune-test" . ,dir))))
             (ordo-reindex-all)
             (should (= 2 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;"))))
             (delete-file (expand-file-name "b.txt" dir))
             (ordo-reindex-all)
             (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;"))))
             (should (= 1 (caar (sqlite-select
                                 (ordo-db) "SELECT count(*) FROM sources WHERE path LIKE '%a.txt';"))))
             (should (= 0 (caar (sqlite-select
                                 (ordo-db) "SELECT count(*) FROM sources WHERE path LIKE '%b.txt';"))))
             (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data;"))))
             (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data_embeddings;"))))
             (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data_fts;"))))))
       (delete-directory dir t)))))

;;; --- I7: priority-ordered manuals + I8: skip a missing directory ----

(ert-deftest ai-prioritize-manuals-reorders-matches-first ()
  (should (equal (ordo--prioritize-manuals '("auth" "autotype" "bash" "emacs" "elisp" "org" "zsh")
                                          '("emacs" "elisp" "org"))
                 '("emacs" "elisp" "org" "auth" "autotype" "bash" "zsh"))))

(ert-deftest ai-prioritize-manuals-matches-gzip-suffixed-spelling ()
  "On a host whose Info pages are gzip-compressed, `file-name-base'
leaves a manual as e.g. \"emacs.info\" rather than \"emacs\" -- the
priority list must still find it."
  (should (equal (ordo--prioritize-manuals '("auth.info" "emacs.info" "elisp.info" "org.info" "zsh")
                                          '("emacs" "elisp" "org"))
                 '("emacs.info" "elisp.info" "org.info" "auth.info" "zsh"))))

(ert-deftest ai-prioritize-manuals-tolerates-a-missing-priority-entry ()
  (should (equal (ordo--prioritize-manuals '("auth" "bash") '("emacs" "elisp" "org"))
                 '("auth" "bash"))))

(ert-deftest ai-reindex-all-skips-a-missing-collection-directory-without-erroring ()
  "`ordo-collection-directory-alist' can name a directory absent on this
host (a collection whose checkout this host does not have, for instance); this
must be a reported skip, not a `file-missing' error that aborts every
collection still queued behind it in `ordo-index-plan'."
  (ai-with-temp-db
   (let ((dir (make-temp-file "ordo-present-tree" t)))
     (unwind-protect
         (progn
           (with-temp-file (expand-file-name "a.txt" dir) (insert "hello\n"))
           (let ((ordo-index-plan '(("gone" . file) ("still-here" . file)))
                 (ordo-collection-directory-alist
                  `(("gone" . ,(expand-file-name "nope" (make-temp-name (expand-file-name "ordo-missing-"
                                                                                           temporary-file-directory))))
                    ("still-here" . ,dir))))
             ;; must not signal file-missing
             (ordo-reindex-all)
             (should (= 1 (caar (sqlite-select
                                 (ordo-db) "SELECT count(*) FROM sources WHERE kind = 'file';"))))))
       (delete-directory dir t)))))

(ert-deftest ai-reindex-all-does-not-prune-a-collection-whose-directory-went-missing ()
  "A collection directory present at the last full index but gone now
must be skipped, not mistaken for \"the walk found nothing\" and used
as a reason to delete every source this collection already has -- the
corpus here was never walked this run, not emptied."
  (ai-with-temp-db
   (let ((dir (make-temp-file "ordo-vanishing-tree" t)))
     (with-temp-file (expand-file-name "a.txt" dir) (insert "hello\n"))
     (let ((ordo-index-plan '(("vanishing" . file)))
           (ordo-collection-directory-alist `(("vanishing" . ,dir))))
       (ordo-reindex-all)
       (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;"))))
       (delete-directory dir t)
       (ordo-reindex-all)
       (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;"))))))))

;;; --- ordo-index-source: a `C-g' mid-embedding must not truncate -------

(ert-deftest ai-index-source-quit-mid-embedding-leaves-old-content-intact ()
  "A `C-g' (signalled here as `quit') partway through embedding a
multi-chunk source's replacement chunks must leave that source's OLD
content completely intact -- not cut down to whichever chunks had
already been embedded when the quit landed.  Reproduced against the
unfixed version of `ordo-index-source' (which deleted a source's old
chunks up front, then wrote each new one via a per-chunk transaction as
it was embedded): a 10-chunk source interrupted after chunk 3 lost 7 of
its chunks.  The fixed version embeds every chunk first and only then
calls `ordo--replace-source-chunks' once, so a quit during embedding
never reaches that call at all for this reindex, and the source is
left exactly as the baseline run left it."
  (ai-with-temp-db
   (let ((source '(:kind "file" :path "/tmp/big.nix"
                    :chunks ((:text "one" :line-start 1 :line-end 1)
                             (:text "two" :line-start 2 :line-end 2)
                             (:text "three" :line-start 3 :line-end 3)
                             (:text "four" :line-start 4 :line-end 4)
                             (:text "five" :line-start 5 :line-end 5)
                             (:text "six" :line-start 6 :line-end 6)
                             (:text "seven" :line-start 7 :line-end 7)
                             (:text "eight" :line-start 8 :line-end 8)
                             (:text "nine" :line-start 9 :line-end 9)
                             (:text "ten" :line-start 10 :line-end 10)))))
     ;; baseline: fully index the source, no interruption
     (ordo-index-source source "test")
     (should (= 10 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data;"))))
     ;; reindex again; `C-g' (quit) lands partway through embedding,
     ;; after only 3 of the 10 replacement chunks have been embedded
     (let ((calls 0))
       (cl-letf (((symbol-function 'llm-embedding)
                  (lambda (&rest _)
                    (cl-incf calls)
                    (if (= calls 4) (signal 'quit nil) (vector 0.1 0.2 0.3)))))
         (condition-case nil
             (ordo-index-source source "test")
           (quit nil))))
     ;; old content -- all 10 chunks -- survives completely intact
     (should (= 10 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data;"))))
     (should (= 10 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data_embeddings;"))))
     (should (= 10 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data_fts;")))))))

;;; --- Round 5, item 1: an empty (but present) directory must not prune -

(ert-deftest ai-reindex-all-does-not-prune-a-collection-whose-directory-is-empty ()
  "A collection directory that exists but currently has nothing in it
-- e.g. mounted but not yet caught up by a sync tool -- must not be
mistaken for \"every source in this collection was deleted\": an empty
enumeration is indistinguishable, from `ordo--prune-departed', from a
directory that is merely momentarily empty, and deleting a whole
collection is never the right answer to that ambiguity.  Reproduced
against the unfixed version: 2 real sources went to 0 on exactly this
sequence, because an empty KEPT-IDS dropped the `NOT IN' clause
entirely and matched every source with data in the collection."
  (ai-with-temp-db
   (let ((dir (make-temp-file "ordo-empty-tree" t)))
     (unwind-protect
         (progn
           (with-temp-file (expand-file-name "a.txt" dir) (insert "alpha\n"))
           (with-temp-file (expand-file-name "b.txt" dir) (insert "beta\n"))
           (let ((ordo-index-plan '(("empty-test" . file)))
                 (ordo-collection-directory-alist `(("empty-test" . ,dir))))
             (ordo-reindex-all)
             (should (= 2 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;"))))
             ;; the directory itself survives (unlike the missing-directory
             ;; case) but is now empty -- Syncthing mid-catch-up, say
             (delete-file (expand-file-name "a.txt" dir))
             (delete-file (expand-file-name "b.txt" dir))
             (should (file-directory-p dir))
             (ordo-reindex-all)
             ;; nothing was pruned: both sources are still there
             (should (= 2 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;"))))))
       (delete-directory dir t)))))

(ert-deftest ai-prune-departed-refuses-an-empty-enumeration ()
  "Direct unit test of the guard in `ordo--prune-departed' itself: called
with nothing enumerated against a collection that has real data in it,
it must remove nothing and return 0 -- an empty walk is
indistinguishable from a directory that is not ready yet."
  (ai-with-temp-db
   (ordo-index-source '(:kind "file" :path "/tmp/x.txt" :chunks ((:text "a" :line-start 1 :line-end 1)))
                      "test")
   (let ((cid (ordo--collection-id "test")))
     (should (= 0 (ordo--prune-departed cid (make-hash-table :test 'equal) 0)))
     (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;")))))))

(ert-deftest ai-prune-departed-keeps-by-identity ()
  (ai-with-temp-db
   (ordo-index-source '(:kind "file" :path "/tmp/keep.txt" :chunks ((:text "a" :line-start 1 :line-end 1)))
                      "test")
   (ordo-index-source '(:kind "file" :path "/tmp/gone.txt" :chunks ((:text "b" :line-start 1 :line-end 1)))
                      "test")
   (let* ((cid (ordo--collection-id "test"))
          (enumeration (ordo--enumeration-keep
                        '((:kind "file" :path "/tmp/keep.txt" :chunks ((:text "a")))))))
     (should (= 1 (ordo--prune-departed cid (car enumeration) (cdr enumeration))))
     (should (equal '(("/tmp/keep.txt")) (sqlite-select (ordo-db) "SELECT path FROM sources;")))
     (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data_embeddings;"))))
     (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data_fts;")))))))

(ert-deftest ai-emptying-a-collections-only-source-removes-it ()
  "The documented gap, closed: a collection's sole source edited down to
zero chunks used to keep its OLD content indexed and citable forever,
because the run wrote nothing and an empty written-id list is refused.
The file is still enumerated -- it exists, it is merely empty -- so the
prune now has the evidence it needs."
  (ai-with-temp-db
   (let ((dir (make-temp-file "ordo-sole" t)))
     (unwind-protect
         (let ((f (expand-file-name "only.txt" dir))
               (ordo-index-plan '(("sole" . file)))
               (ordo-collection-directory-alist `(("sole" . ,dir))))
           (with-temp-file f (insert "old content worth citing\n"))
           (ordo-reindex-all)
           (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data;"))))
           (with-temp-file f (insert "   \n"))
           (ordo-reindex-all)
           (should (= 0 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;"))))
           (should (= 0 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data;"))))
           (should (= 0 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data_embeddings;")))))
       (delete-directory dir t)))))

;;; --- Round 5, item 2: no eager upsert ahead of a source's real write -

(ert-deftest ai-interrupted-sync-reindex-of-a-new-source-creates-no-phantom-row ()
  "A source whose embedding fails partway through its very first index
must leave no `sources' row behind at all.  Reproduced against the
unfixed version: `ordo--index-sources-with-progress' upserted every
source eagerly, before indexing it, so an embedding failure for a
brand-new source still left its (chunkless) row sitting in `sources'
forever -- `ordo--prune-departed' joins through `data' and can never
see, let alone remove, a row with no `data' rows of its own."
  (ai-with-temp-db
   (let ((dir (make-temp-file "ordo-interrupt-tree" t)))
     (unwind-protect
         (let ((ok-path (expand-file-name "ok.txt" dir))
               (bad-path (expand-file-name "bad.txt" dir)))
           (with-temp-file ok-path (insert "fine\n"))
           (let ((ordo-index-plan '(("interrupt-test" . file)))
                 (ordo-collection-directory-alist `(("interrupt-test" . ,dir))))
             (ordo-reindex-all)
             (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;"))))
             ;; a brand-new file appears; embedding it fails outright
             (with-temp-file bad-path (insert "trouble\n"))
             (cl-letf (((symbol-function 'llm-embedding)
                        (lambda (_provider text)
                          (if (string-match-p "trouble" text)
                              (error "embedding backend unreachable")
                            (vector 0.1 0.2 0.3)))))
               (condition-case nil (ordo-reindex-all) (error nil)))
             ;; no phantom row for bad.txt
             (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;"))))
             (should (= 0 (caar (sqlite-select
                                 (ordo-db) "SELECT count(*) FROM sources WHERE path LIKE '%bad.txt';"))))))
       (delete-directory dir t)))))

(ert-deftest ai-interrupted-sync-reindex-leaves-a-stale-file-reported-as-changed ()
  "A source whose content changed on disk, then whose re-embedding fails
partway through, must still be reported by `ordo-file-changed-p' as
changed on the *next* run -- not silently \"unchanged\" because a
now-stale row's `hash' column was already overwritten with the new
content's hash before any of that new content was actually written.
Reproduced against the unfixed version: the eager `ordo-source-upsert'
call wrote SOURCE's (already-new) :hash ahead of indexing, so a file
that failed to re-embed was, from then on, never reindexed again --
its stale old chunks kept answering queries under the new hash."
  (ai-with-temp-db
   (let ((dir (make-temp-file "ordo-stale-hash-tree" t)))
     (unwind-protect
         (let ((path (expand-file-name "a.txt" dir)))
           (with-temp-file path (insert "original\n"))
           (let ((ordo-index-plan '(("stale-test" . file)))
                 (ordo-collection-directory-alist `(("stale-test" . ,dir))))
             (ordo-reindex-all)
             (should-not (ordo-file-changed-p path))
             ;; the file changes on disk, but re-embedding it fails outright
             (with-temp-file path (insert "changed content\n"))
             (cl-letf (((symbol-function 'llm-embedding)
                        (lambda (&rest _) (error "embedding backend unreachable"))))
               (condition-case nil (ordo-reindex-all) (error nil)))
             ;; the old chunk is untouched...
             (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data;"))))
             ;; ...and the file must still be reported as changed
             (should (ordo-file-changed-p path))))
       (delete-directory dir t)))))

;;; --- Round 5, item 3: a source with no chunks gets no `sources' row -

(ert-deftest ai-index-source-with-no-chunks-creates-no-sources-row ()
  "`ordo-index-source' offered a source with zero :chunks (what
`ordo-file-sources' produces for an empty or whitespace-only file) must
create no `sources' row at all -- one with no `data' rows for
`ordo--prune-departed' to join through, and so never be able to
remove, is exactly the \"phantom source\" this file's own docstrings
already promise cannot happen."
  (ai-with-temp-db
   (let ((n (ordo-index-source '(:kind "file" :path "/tmp/empty.txt" :hash "abc" :chunks nil) "test")))
     (should (= n 0))
     (should (= 0 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;")))))))

(ert-deftest ai-reindex-all-of-a-whitespace-only-file-creates-no-sources-row ()
  "End-to-end version of the above via the real chunker: a file that is
present, readable and text but entirely blank must not become a
`sources' row with nothing in `data' -- ordinary input, not a
contrived plist, reaches this."
  (ai-with-temp-db
   (let ((dir (make-temp-file "ordo-blank-tree" t)))
     (unwind-protect
         (progn
           (with-temp-file (expand-file-name "blank.txt" dir) (insert "   \n\t\n  \n"))
           (let ((ordo-index-plan '(("blank-test" . file)))
                 (ordo-collection-directory-alist `(("blank-test" . ,dir))))
             (ordo-reindex-all)
             (should (= 0 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;"))))))
       (delete-directory dir t)))))
