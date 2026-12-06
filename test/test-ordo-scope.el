;;; test-ordo-scope.el --- scope construction and its SQL -*- lexical-binding: t; -*-
(require 'ert)
(defvar as-root (expand-file-name ".." (file-name-directory
                                        (or load-file-name buffer-file-name))))
(add-to-list 'load-path as-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-test-vec0)
(ordo-test-ensure-vec0-or-skip!)
(require 'ordo)
(require 'ordo-scope)
(require 'ordo-test-helpers)

(ert-deftest as-empty-scope-is-empty ()
  (should (ordo-scope-empty-p nil))
  (should (ordo-scope-empty-p (ordo-scope)))
  (should (ordo-scope-empty-p (ordo-scope :collections nil :kinds nil)))
  (should-not (ordo-scope-empty-p (ordo-scope :collections '("vault")))))

(ert-deftest as-empty-scope-predicate-is-always-true ()
  (should (equal (ordo-scope-predicate nil) "1"))
  (should (equal (ordo-scope-predicate (ordo-scope)) "1")))

(ert-deftest as-collection-predicate ()
  (should (equal (ordo-scope-predicate (ordo-scope :collections '("vault")))
                 "d.collection_id IN (SELECT id FROM collections WHERE name IN ('vault'))")))

(ert-deftest as-kind-predicate ()
  (should (equal (ordo-scope-predicate (ordo-scope :kinds '("nix-option" "hm-option")))
                 "s.kind IN ('nix-option', 'hm-option')")))

(ert-deftest as-tag-predicate-anchors-on-colons ()
  (should (equal (ordo-scope-predicate (ordo-scope :tags '("emacs")))
                 "(s.tags LIKE '%:emacs:%' ESCAPE '\\')")))

(ert-deftest as-tag-predicate-escapes-like-wildcards ()
  "Org tags may contain `_', which LIKE reads as a one-character wildcard."
  (should (equal (ordo-scope-predicate (ordo-scope :tags '("work_notes")))
                 "(s.tags LIKE '%:work\\_notes:%' ESCAPE '\\')")))

(ert-deftest as-path-prefix-predicate ()
  (should (equal (ordo-scope-predicate (ordo-scope :path-prefix "/home/u/docs"))
                 "s.path LIKE '/home/u/docs%' ESCAPE '\\'")))

(ert-deftest as-predicates-combine-with-and ()
  (should (equal (ordo-scope-predicate (ordo-scope :collections '("vault") :kinds '("org-node")))
                 "d.collection_id IN (SELECT id FROM collections WHERE name IN ('vault')) AND s.kind IN ('org-node')")))

(ert-deftest as-quotes-are-escaped ()
  (should (string-match-p "O''Brien" (ordo-scope-predicate (ordo-scope :collections '("O'Brien")))))
  (should (string-match-p "O''Brien" (ordo-scope-predicate (ordo-scope :tags '("O'Brien")))))
  (should (string-match-p "O''Brien" (ordo-scope-predicate (ordo-scope :path-prefix "/home/O'Brien")))))

(ert-deftest as-describe ()
  (should (equal (ordo-scope-describe nil) "everything"))
  (should (equal (ordo-scope-describe (ordo-scope :collections '("vault"))) "vault"))
  (should (equal (ordo-scope-describe (ordo-scope :collections '("nix options" "hm options")))
                 "nix options, hm options"))
  (should (equal (ordo-scope-describe (ordo-scope :kinds '("org-node"))) "kinds org-node"))
  (should (equal (ordo-scope-describe (ordo-scope :tags '("emacs"))) "tags emacs"))
  (should (equal (ordo-scope-describe (ordo-scope :path-prefix "/x")) "under /x")))

(defun as--seed (db)
  "Seed DB with two collections of known size: vault 3 rows, dotfiles 5."
  (sqlite-execute db "INSERT INTO collections (name) VALUES ('vault'), ('dotfiles');")
  (let ((vault (caar (sqlite-select db "SELECT id FROM collections WHERE name='vault'")))
        (dots  (caar (sqlite-select db "SELECT id FROM collections WHERE name='dotfiles'"))))
    (dotimes (i 3)
      (let ((sid (ordo-source-upsert (list :kind "org-node" :org-id (format "n%d" i)
                                          :path (format "/vault/n%d.org" i)
                                          :tags (if (= i 0) '("emacs") nil)))))
        (sqlite-execute db (format "INSERT INTO data (source_id, collection_id, chunk) VALUES (%d, %d, 'v%d');"
                                   sid vault i))))
    (dotimes (i 5)
      (let ((sid (ordo-source-upsert (list :kind "file" :path (format "/dots/f%d.nix" i)))))
        (sqlite-execute db (format "INSERT INTO data (source_id, collection_id, chunk) VALUES (%d, %d, 'd%d');"
                                   sid dots i))))))

(ert-deftest as-count-and-total ()
  (ordo-test-with-temp-db
   (as--seed (ordo-db))
   (should (= (ordo-scope-total) 8))
   (should (= (ordo-scope-count nil) 8))
   (should (= (ordo-scope-count (ordo-scope :collections '("vault"))) 3))
   (should (= (ordo-scope-count (ordo-scope :collections '("dotfiles"))) 5))
   (should (= (ordo-scope-count (ordo-scope :kinds '("org-node"))) 3))
   (should (= (ordo-scope-count (ordo-scope :tags '("emacs"))) 1))
   (should (= (ordo-scope-count (ordo-scope :path-prefix "/vault")) 3))
   (should (= (ordo-scope-count (ordo-scope :collections '("nope"))) 0))))

(ert-deftest as-total-and-count-agree-on-orphaned-data ()
  "A `data' row whose `source_id' resolves to no `sources' row must not
make `ordo-scope-total' and an unscoped `ordo-scope-count' disagree --
Task 4 divides one by the other to scale k, so any divergence between
what they each count would silently pick a wrong retrieval strategy."
  (ordo-test-with-temp-db
   (as--seed (ordo-db))
   (sqlite-execute (ordo-db) "INSERT INTO data (source_id, chunk) VALUES (NULL, 'orphan');")
   (should (= (ordo-scope-total) (ordo-scope-count nil)))))

(ert-deftest as-plan-unscoped-uses-plain-knn ()
  (ordo-test-with-temp-db
   (as--seed (ordo-db))
   (should (equal (ordo-scope-vector-plan nil) (cons 'knn ordo-knn-candidates)))))

(ert-deftest as-plan-small-scope-uses-brute-force ()
  (ordo-test-with-temp-db
   (as--seed (ordo-db))
   ;; 3 rows is far under `ordo-scope-bruteforce-max'.
   (should (equal (ordo-scope-vector-plan (ordo-scope :collections '("vault")))
                  '(brute . nil)))))

(ert-deftest as-plan-large-scope-raises-k-proportionally ()
  "A scope too big to brute-force gets a k scaled by how much of the
corpus it excludes, so roughly `ordo-knn-candidates' land in scope."
  (ordo-test-with-temp-db
   (as--seed (ordo-db))
   (let ((ordo-scope-bruteforce-max 1)      ; force the knn branch
         (ordo-knn-candidates 40))
     ;; vault is 3 of 8 rows; 40 * 8/3 = 106.67 -> 107
     (should (equal (ordo-scope-vector-plan (ordo-scope :collections '("vault")))
                    '(knn . 107))))))

(ert-deftest as-plan-falls-back-to-brute-force-past-the-k-ceiling ()
  "vec0 refuses k > 4096.  Correctness of the scope wins over speed."
  (ordo-test-with-temp-db
   (as--seed (ordo-db))
   (let ((ordo-scope-bruteforce-max 1)
         (ordo-knn-candidates 40000))       ; forces a k far past the ceiling
     (should (equal (ordo-scope-vector-plan (ordo-scope :collections '("vault")))
                    '(brute . nil))))))

(ert-deftest as-plan-empty-scope-does-not-divide-by-zero ()
  (ordo-test-with-temp-db
   (as--seed (ordo-db))
   (let ((ordo-scope-bruteforce-max 0))
     (should (equal (ordo-scope-vector-plan (ordo-scope :collections '("nope")))
                    '(brute . nil))))))

(ert-deftest as-k-ceiling-matches-what-vec0-actually-enforces ()
  "Measured, not assumed: k = 4097 must be refused and k = 4096 accepted.

vec0 itself enforces this at the C level -- confirmed independently
via Python's `sqlite3' binding against this exact table, which raises
\"k value in knn query too large, provided 4097 and the limit is 4096\"
for k = 4097.  But Emacs 30.2's `sqlite-select' does not propagate that
particular vtab `xFilter' error as a Lisp signal when it is the very
first row fetched: in list mode (the default, `RETURN-TYPE' nil) it
silently returns nil, as if the query had matched zero rows, instead
of raising `sqlite-error'.  A plain SQL syntax error on the same
connection still signals normally -- `(sqlite-select db \"SLECT ...\")'
does raise -- so this is specific to an error surfaced from a virtual
table's `xFilter' on the first `sqlite3_step', not a general breakage
of error propagation.  `RETURN-TYPE' `set' plus `sqlite-next' does
propagate it correctly, and is what this test uses.

This matters beyond the test itself: it means `ordo-scope-vector-plan'
must never depend on vec0 refusing an oversized `k' as a catchable
error.  In this Emacs, that failure mode is not an exception to catch
-- it is a silent, wrong, empty result set from ordinary list-mode
`sqlite-select'.  Whichever later task issues the real KNN query
against a computed `k' should use `set' plus `sqlite-next' (or
otherwise avoid ever asking for `k' > `ordo-vec0-k-ceiling') for exactly
this reason."
  (let ((db (sqlite-open)))
    (sqlite-load-extension db ordo-sqlite-vec-path)
    (sqlite-execute db "CREATE VIRTUAL TABLE data_embeddings USING vec0(embedding float[3]);")
    (sqlite-execute db (format "INSERT INTO data_embeddings(rowid, embedding) VALUES (1, %s);"
                               (ordo-vector-to-sqlite [1.0 0.0 0.0])))
    (let ((q (ordo-vector-to-sqlite [1.0 0.0 0.0])))
      (should (sqlite-next
               (sqlite-select db (format "SELECT rowid FROM data_embeddings WHERE embedding MATCH %s AND k = %d;"
                                        q ordo-vec0-k-ceiling)
                              nil 'set)))
      (should-error (sqlite-next
                     (sqlite-select db (format "SELECT rowid FROM data_embeddings WHERE embedding MATCH %s AND k = %d;"
                                              q (1+ ordo-vec0-k-ceiling))
                                    nil 'set))))))

;;; --- the scope entry points now live here ---------------------------------
;;
;; `ordo-ask-normalize-scope' was defined in ordo.el and named for `ordo-ask', a
;; command that is being removed.  The retrieval consumers need the
;; normalizer before that deletion, so it moved down here rather than dying
;; with the answer path.  `ordo-enabled-collections' came with it: the
;; function's only other dependency, and a scope concept in its own right.

(ert-deftest as-normalize-accepts-all-three-shapes ()
  "nil, a bare list of names, and a scope plist."
  (let ((ordo-enabled-collections '("vault")))
    (should (equal (ordo-scope-normalize nil)
                   (ordo-scope :collections '("vault")))))
  (should (equal (ordo-scope-normalize '("vault" "home"))
                 (ordo-scope :collections '("vault" "home"))))
  (let ((plist (ordo-scope :collections '("home"))))
    (should (equal (ordo-scope-normalize plist) plist))))

(ert-deftest as-normalize-is-reachable-without-loading-ordo ()
  "ordo-scope.el loads without loading ordo.el.
This is a separate batch Emacs because this suite requires `ordo' above for
its database fixtures; checking `featurep' in this process would therefore
only prove the test file's load order."
  (let ((emacs (or (executable-find invocation-name) invocation-name))
        (probe (concat
                "(progn "
                "(require 'ordo-scope) "
                "(if (and (featurep 'ordo-scope) "
                "         (fboundp 'ordo-scope-normalize) "
                "         (boundp 'ordo-enabled-collections) "
                "         (not (featurep 'ordo))) "
                "    (princ \"ok\") "
                "  (kill-emacs 2)))")))
    (with-temp-buffer
      (should (= (call-process emacs nil (list t t) nil
                               "-Q" "-batch" "-L" as-root
                               "--eval" probe)
                 0))
      ;; Emacs 31 may print obsolete-macro warnings from `ordo-scope.el'
      ;; before the probe's sentinel.  The sentinel must still be the final
      ;; non-whitespace output; warnings are not a failed probe.
      (should (string-suffix-p "ok" (string-trim (buffer-string)))))))

(ert-deftest as-old-normalize-name-is-obsolete-not-gone ()
  "This package is public; a moved function keeps a deprecation path."
  (should (fboundp 'ordo-ask-normalize-scope))
  (should (get 'ordo-ask-normalize-scope 'byte-obsolete-info))
  (let ((ordo-enabled-collections '("vault")))
    (should (equal (ordo-ask-normalize-scope nil)
                   (ordo-scope :collections '("vault")))))
  (should (equal (ordo-ask-normalize-scope '("vault" "home"))
                 (ordo-scope :collections '("vault" "home"))))
  (let ((scope (ordo-scope :collections '("home"))))
    (should (equal (ordo-ask-normalize-scope scope) scope))))
