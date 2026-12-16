;;; test-ordo-db.el --- schema and source-row round trips -*- lexical-binding: t; -*-
(require 'ert)
(defvar adb-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path adb-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-test-vec0)
(ordo-test-ensure-vec0-or-skip!)
(require 'ordo)
(require 'ordo-test-helpers)

(ert-deftest adb-schema-version-is-set ()
  (ordo-test-with-temp-db
   (should (= (ordo-db-schema-version) ordo-db-schema-version))))

(ert-deftest adb-data-is-indexed-by-source-and-collection ()
  "Every source write, prune and preview reads `data' by source, and its
rows carry the chunk text: unindexed, each was a scan of the whole table
and a full reindex was quadratic.  A database from before the indexes
gains them at its next open."
  (ordo-test-with-temp-db
   (ordo-db)
   (sqlite-execute ordo--db "DROP INDEX data_source;")
   (sqlite-execute ordo--db "DROP INDEX data_collection;")
   (ordo-close-db)
   (dolist (column '("source_id" "collection_id"))
     (let ((plan (format "%S" (sqlite-select
                               (ordo-db)
                               (format "EXPLAIN QUERY PLAN SELECT id FROM data WHERE %s = 7;"
                                       column)))))
       (should (string-match-p "USING .*INDEX" plan))))))

(defun adb--seed (collection path text)
  "Index TEXT as one chunk of PATH in COLLECTION, with a vector and an FTS row.
Return the chunk's id."
  (let* ((cid (ordo--collection-id collection))
         (sid (ordo-source-upsert (list :kind "file" :path path :hash "h")))
         (id (progn
               (sqlite-execute (ordo-db)
                (format "INSERT INTO data (source_id, collection_id, chunk) VALUES (%d, %d, %s);"
                        sid cid (ordo--sql-quote text)))
               (caar (sqlite-select (ordo-db) "SELECT last_insert_rowid();")))))
    (sqlite-execute (ordo-db)
     (format "INSERT INTO data_embeddings (rowid, embedding) VALUES (%d, %s);"
             id (ordo-vector-to-sqlite (make-vector ordo-embedding-size 1.0))))
    (sqlite-execute (ordo-db)
     (format "INSERT INTO data_fts (rowid, data) VALUES (%d, %s);" id (ordo--sql-quote text)))
    id))

(defun adb--count (sql)
  (caar (sqlite-select (ordo-db) sql)))

(ert-deftest adb-dropping-a-collection-deletes-only-its-rows ()
  "A dead collection's chunks, vectors, FTS rows, provenance and the sources
only it held go; a source another collection shares stays, with that
collection's rows."
  (ordo-test-with-temp-db
   (let ((dead (adb--seed "dead" "/tmp/adb-dead.txt" "alpha"))
         (shared-dead (adb--seed "dead" "/tmp/adb-shared.txt" "beta"))
         (live (adb--seed "live" "/tmp/adb-shared.txt" "gamma")))
     (ordo-set-collection-provenance "dead" "rev")
     (should (= 2 (ordo-drop-collection "dead")))
     (dolist (id (list dead shared-dead))
       (dolist (table '("data" "data_embeddings" "data_fts"))
         (should (= 0 (adb--count (format "SELECT count(*) FROM %s WHERE rowid = %d;"
                                          table id))))))
     (dolist (table '("data" "data_embeddings" "data_fts"))
       (should (= 1 (adb--count (format "SELECT count(*) FROM %s WHERE rowid = %d;"
                                        table live)))))
     (should (= 0 (adb--count "SELECT count(*) FROM collections WHERE name = 'dead';")))
     (should-not (ordo-source-by-path "/tmp/adb-dead.txt"))
     (should (ordo-source-by-path "/tmp/adb-shared.txt"))
     (should (= 0 (ordo-drop-collection "dead"))))))

(ert-deftest adb-sources-table-exists ()
  (ordo-test-with-temp-db
   (let ((sql (caar (sqlite-select (ordo-db)
                     "SELECT sql FROM sqlite_master WHERE name='sources';"))))
     (should sql)
     (should (string-match-p "kind" sql))
     (should (string-match-p "org_id" sql))
     (should (string-match-p "option_name" sql)))))

(ert-deftest adb-source-round-trip ()
  (ordo-test-with-temp-db
   (let* ((id (ordo-source-upsert
               '(:kind "file" :path "/tmp/x.nix" :hash "abc" :mtime 100)))
          (got (ordo-source-get id)))
     (should (integerp id))
     (should (equal (plist-get got :kind) "file"))
     (should (equal (plist-get got :path) "/tmp/x.nix"))
     (should (equal (plist-get got :hash) "abc"))
     (should (null (plist-get got :org-id))))))

(ert-deftest adb-source-upsert-is-idempotent-on-path ()
  (ordo-test-with-temp-db
   (let ((a (ordo-source-upsert '(:kind "file" :path "/tmp/x.nix" :hash "abc")))
         (b (ordo-source-upsert '(:kind "file" :path "/tmp/x.nix" :hash "def"))))
     (should (= a b))
     (should (equal (plist-get (ordo-source-get a) :hash) "def")))))

(ert-deftest adb-source-upsert-is-idempotent-on-option-name ()
  (ordo-test-with-temp-db
   (let ((a (ordo-source-upsert '(:kind "nix-option" :option-name "services.foo.enable")))
         (b (ordo-source-upsert '(:kind "nix-option" :option-name "services.foo.enable"))))
     (should (= a b)))))

(ert-deftest adb-delete-cascades-to-data ()
  (ordo-test-with-temp-db
   (let ((id (ordo-source-upsert '(:kind "file" :path "/tmp/x.nix"))))
     (sqlite-execute (ordo-db)
      (format "INSERT INTO data (source_id, chunk, line_start, line_end) VALUES (%d, 'hi', 1, 2);" id))
     (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data;"))))
     (ordo-source-delete id)
     (should (= 0 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data;")))))))

(ert-deftest adb-delete-also-removes-orphan-embeddings-and-fts-rows ()
  "data_embeddings and data_fts are virtual tables with no foreign key,
so `ordo-source-delete' must remove their rows explicitly by rowid --
relying on `data's ON DELETE CASCADE alone leaves them behind forever."
  (let ((ordo-embedding-size 3))
    (ordo-test-with-temp-db
     (let ((id (ordo-source-upsert '(:kind "file" :path "/tmp/x.nix"))))
       (sqlite-execute (ordo-db)
        (format "INSERT INTO data (source_id, chunk, line_start, line_end) VALUES (%d, 'hi', 1, 2);" id))
       (let ((rowid (caar (sqlite-select (ordo-db) "SELECT last_insert_rowid();"))))
         (sqlite-execute (ordo-db)
          (format "INSERT INTO data_embeddings (rowid, embedding) VALUES (%d, vec_f32('[0.1,0.2,0.3]'));" rowid))
         (sqlite-execute (ordo-db)
          (format "INSERT INTO data_fts (rowid, data) VALUES (%d, 'hi');" rowid))
         (ordo-source-delete id)
         (should (= 0 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data_embeddings;"))))
         (should (= 0 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data_fts;")))))))))

(ert-deftest adb-foreign-keys-pragma-is-on ()
  (ordo-test-with-temp-db
   (should (= (caar (sqlite-select (ordo-db) "PRAGMA foreign_keys;")) 1))))

(ert-deftest adb-journal-mode-is-wal ()
  (ordo-test-with-temp-db
   (should (string-equal (caar (sqlite-select (ordo-db) "PRAGMA journal_mode;")) "wal"))))

(ert-deftest adb-busy-timeout-is-set ()
  "A second process waits for the writer instead of failing at once with
`database is locked'."
  (ordo-test-with-temp-db
   (should (= (caar (sqlite-select (ordo-db) "PRAGMA busy_timeout;")) 5000))))

(ert-deftest adb-raw-delete-cascades-to-data ()
  "The ON DELETE CASCADE itself must fire, not just `ordo-source-delete's
explicit DELETE FROM data.  Deleting straight out of `sources' with no
help from ordo-source-delete must still remove the row's `data' via the
foreign key -- this is the only thing that can catch `foreign_keys'
silently failing to turn on."
  (ordo-test-with-temp-db
   (let ((id (ordo-source-upsert '(:kind "file" :path "/tmp/x.nix"))))
     (sqlite-execute (ordo-db)
      (format "INSERT INTO data (source_id, chunk, line_start, line_end) VALUES (%d, 'hi', 1, 2);" id))
     (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data;"))))
     (sqlite-execute (ordo-db) (format "DELETE FROM sources WHERE id = %d;" id))
     (should (= 0 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data;")))))))

(ert-deftest adb-bad-vec-path-signals-a-hard-error-not-a-broken-handle ()
  "A missing or nonexistent `ordo-sqlite-vec-path' must signal at open
time, naming the variable and the path -- not warn and hand back a
db with no tables, which is exactly how the previous run's confusing
\"no such table: collections\" error came about far from its cause."
  (ordo-test-with-temp-db
   (let ((ordo-sqlite-vec-path "/nonexistent/vec0.so"))
     (let ((err (should-error (ordo-db) :type 'error)))
       (should (string-match-p "ordo-sqlite-vec-path" (cadr err)))
       (should (string-match-p "/nonexistent/vec0.so" (cadr err)))))
   ;; the failed attempt must not leave a broken handle behind: ordo--db
   ;; stays nil, so a caller who fixes the path and retries gets a
   ;; fresh, fully-initialized database rather than a table-less one.
   (should (null ordo--db))
   (let ((ordo-sqlite-vec-path (getenv "ORDO_VEC0_PATH")))
     (should (= (ordo-db-schema-version) ordo-db-schema-version)))))

(ert-deftest adb-broken-vec0-extension-signals-clear-error-naming-path ()
  "A file that exists, passes Emacs's own `sqlite-load-extension' \
basename allow-list, and \"loads\" without Emacs ever signalling --
but does not actually register a working vec0 module, because SQLite
resolves its entry point from the (wrong) basename -- must be caught
immediately by `ordo--init-db' checking `sqlite-load-extension's return
value (nil in exactly this case, measured on Emacs 30.2 by copying a
real vec0.so to `rtree.so'), not left to surface much later and far
from its cause as `(sqlite-error \"no such module: vec0\")' from
`CREATE VIRTUAL TABLE ... USING vec0'."
  (let* ((real-vec0 (getenv "ORDO_VEC0_PATH"))
         (dir (make-temp-file "ordo-vec0-wrongname" t))
         (wrong-path (expand-file-name "rtree.so" dir)))
    (unwind-protect
        (progn
          (copy-file real-vec0 wrong-path)
          (ordo-test-with-temp-db
           (let ((ordo-sqlite-vec-path wrong-path))
             (let ((err (should-error (ordo-db) :type 'error)))
               (should (string-match-p (regexp-quote wrong-path) (cadr err)))
               (should (string-match-p "returned nil" (cadr err)))
               ;; must not be confused with the "missing path" error --
               ;; this path DOES exist, so that message would be wrong.
               (should-not (string-match-p "does not point to an existing" (cadr err)))))
           (should (null ordo--db))))
      (delete-directory dir t))))

(ert-deftest adb-sqlite-escape-round-trips-backslash-quote-and-apostrophe ()
  "SQLite string literals have no backslash-escape rule -- only a
doubled single quote means anything.  `ordo-sqlite-escape' used to map
`\\=\\' to `\\=\\\\' anyway, so a stored chunk containing a backslash
came back with it doubled.  Storing this text and reading it back via
a real round trip through `ordo-db' must reproduce it byte-identical."
  (ordo-test-with-temp-db
   (let* ((text "C:\\Users\\someone, a \"quote\", and it's got an apostrophe")
          (id (ordo-source-upsert '(:kind "file" :path "/tmp/rt.nix"))))
     (sqlite-execute
      (ordo-db)
      (format "INSERT INTO data (source_id, chunk, line_start, line_end) VALUES (%d, %s, 1, 1);"
              id (ordo--sql-quote text)))
     (should (equal (caar (sqlite-select (ordo-db) "SELECT chunk FROM data;")) text)))))

(ert-deftest ed-tags-string-formats-org-style ()
  (should (equal (ordo-source-tags-string '("emacs" "nix")) ":emacs:nix:"))
  (should (equal (ordo-source-tags-string '("solo")) ":solo:"))
  (should (null (ordo-source-tags-string nil)))
  (should (null (ordo-source-tags-string '()))))

(ert-deftest ed-upsert-persists-tags ()
  (ordo-test-with-temp-db
   (let ((sid (ordo-source-upsert
               (list :kind "org-node" :org-id "abc-123" :path "/tmp/n.org"
                     :tags '("emacs" "nix")))))
     (should (equal (caar (sqlite-select
                           (ordo-db)
                           (format "SELECT tags FROM sources WHERE id = %d;" sid)))
                    ":emacs:nix:")))))

(ert-deftest ed-upsert-tags-nil-stays-null ()
  (ordo-test-with-temp-db
   (let ((sid (ordo-source-upsert (list :kind "file" :path "/tmp/x.txt"))))
     (should (null (caar (sqlite-select
                          (ordo-db)
                          (format "SELECT tags FROM sources WHERE id = %d;" sid))))))))

(ert-deftest ed-upsert-updates-tags-on-conflict ()
  "Re-indexing a node whose tags changed must not keep the old ones."
  (ordo-test-with-temp-db
   (ordo-source-upsert (list :kind "org-node" :org-id "abc-123" :tags '("old")))
   (let ((sid (ordo-source-upsert (list :kind "org-node" :org-id "abc-123" :tags '("new")))))
     (should (equal (caar (sqlite-select
                           (ordo-db)
                           (format "SELECT tags FROM sources WHERE id = %d;" sid)))
                    ":new:")))))

(ert-deftest ed-source-row-plist-carries-tags ()
  (ordo-test-with-temp-db
   (ordo-source-upsert (list :kind "org-node" :org-id "t-1" :tags '("a" "b")))
   (let* ((row (car (sqlite-select
                     (ordo-db)
                     "SELECT id, kind, path, org_id, option_name, info_node, hash, mtime, tags
                      FROM sources WHERE org_id = 't-1';")))
          (pl (ordo--source-row-to-plist row)))
     (should (equal (plist-get pl :tags) '("a" "b"))))))

(ert-deftest ed-getters-carry-tags ()
  "ordo-source-get and ordo-source-by-path must not silently drop tags --
each is a distinct SELECT that has to list `tags' itself; a passing
`ed-source-row-plist-carries-tags' does not exercise either one."
  (ordo-test-with-temp-db
   (let ((id (ordo-source-upsert
              (list :kind "org-node" :org-id "get-1" :tags '("a" "b")))))
     (should (equal (plist-get (ordo-source-get id) :tags) '("a" "b")))))
  (ordo-test-with-temp-db
   (ordo-source-upsert
    (list :kind "file" :path "/tmp/getters.txt" :tags '("c" "d")))
   (should (equal (plist-get (ordo-source-by-path "/tmp/getters.txt") :tags)
                  '("c" "d")))))
