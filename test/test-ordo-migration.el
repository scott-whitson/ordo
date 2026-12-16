;;; test-ordo-migration.el --- schema migrations land and stay idempotent -*- lexical-binding: t; -*-
(require 'ert)
(defvar am-root (expand-file-name ".." (file-name-directory
                                        (or load-file-name buffer-file-name))))
(add-to-list 'load-path am-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-test-vec0)
(ordo-test-ensure-vec0-or-skip!)
(require 'ordo)
(require 'ordo-test-helpers)

(ert-deftest am-adds-tags-column-to-a-v1-database ()
  "A database created before Task 2 must gain `tags' without losing rows."
  (ordo-test-with-temp-db
   ;; Build a v1-shaped sources table by hand, then let ordo open it.
   (let ((db (ordo-db)))
     (sqlite-execute db "DROP TABLE IF EXISTS sources;")
     (sqlite-execute db "CREATE TABLE sources (
  id INTEGER PRIMARY KEY, kind TEXT NOT NULL, path TEXT, org_id TEXT,
  option_name TEXT, info_node TEXT, hash TEXT, mtime INTEGER, indexed_at INTEGER);")
     (sqlite-execute db "INSERT INTO sources (kind, path) VALUES ('file', '/tmp/pre-existing.txt');")
     (sqlite-execute db "PRAGMA user_version = 1;")
     (should-not (ordo--column-exists-p db "sources" "tags"))
     (ordo--migrate-db db)
     (should (ordo--column-exists-p db "sources" "tags"))
     (should (= 1 (caar (sqlite-select db "SELECT count(*) FROM sources;"))))
     ;; The constant, not a literal: a migration lands with its own test,
     ;; and pinning the number here means every future one also fails a
     ;; test about tags, which reads like an unrelated regression.
     (should (= ordo-db-schema-version
                (caar (sqlite-select db "PRAGMA user_version;")))))))

(ert-deftest am-a-v4-database-records-the-width-its-vectors-have ()
  "A v4 database has vectors and no record of their embedder.  The migration
takes the configured model and the width the table was created at -- not
`ordo-embedding-size', which may already name the next model."
  (ordo-test-with-temp-db
   (let ((db (ordo-db)))
     (sqlite-execute db "DROP TABLE embedder;")
     (sqlite-execute db "DROP TABLE data_embeddings;")
     (sqlite-execute db "CREATE VIRTUAL TABLE data_embeddings USING vec0(embedding float[4]);")
     (sqlite-execute db "PRAGMA user_version = 4;")
     (ordo--migrate-db db)
     (should (equal (list (ordo-embedder-model) 4) (ordo-stored-embedder)))
     (should (= ordo-db-schema-version
                (caar (sqlite-select db "PRAGMA user_version;"))))
     ;; Idempotent: a second open does not overwrite the record.
     (let ((ordo-embedding-size 9)) (ordo--migrate-db db))
     (should (equal 4 (nth 1 (ordo-stored-embedder)))))))

(ert-deftest am-a-v5-database-gains-the-sessions-table ()
  (ordo-test-with-temp-db
   (let ((db (ordo-db)))
     (sqlite-execute db "DROP TABLE sessions;")
     (sqlite-execute db "PRAGMA user_version = 5;")
     (should-not (sqlite-select db "SELECT name FROM sqlite_master WHERE name = 'sessions';"))
     (ordo--migrate-db db)
     (should (equal '("id" "backend" "backend_id" "project" "title" "status" "created" "updated"
                      "model" "crew" "distilled")
                    (mapcar (lambda (row) (nth 1 row))
                            (sqlite-select db "PRAGMA table_info(sessions);"))))
     (should (= ordo-db-schema-version
                (caar (sqlite-select db "PRAGMA user_version;"))))
     ;; Idempotent: a second run keeps the rows.
     (sqlite-execute db "INSERT INTO sessions (id) VALUES ('s1');")
     (ordo--migrate-db db)
     (should (= 1 (caar (sqlite-select db "SELECT count(*) FROM sessions;")))))))

(ert-deftest am-a-v6-database-gains-the-model-column ()
  (ordo-test-with-temp-db
   (let ((db (ordo-db)))
     ;; A version 6 sessions table, which has no model column.
     (sqlite-execute db "DROP TABLE sessions;")
     (sqlite-execute db "CREATE TABLE sessions (id TEXT PRIMARY KEY, backend TEXT,
backend_id TEXT, project TEXT, title TEXT, status TEXT, created REAL, updated REAL);")
     (sqlite-execute db "INSERT INTO sessions (id, backend) VALUES ('s1', 'openrouter');")
     (sqlite-execute db "PRAGMA user_version = 6;")
     (should-not (ordo--column-exists-p db "sessions" "model"))
     (ordo--migrate-db db)
     (should (ordo--column-exists-p db "sessions" "model"))
     (should (= ordo-db-schema-version (caar (sqlite-select db "PRAGMA user_version;"))))
     ;; The row survives, and a second run changes nothing.
     (ordo--migrate-db db)
     (should (equal '(("s1" "openrouter" nil))
                    (sqlite-select db "SELECT id, backend, model FROM sessions;"))))))

(ert-deftest am-migration-is-idempotent ()
  (ordo-test-with-temp-db
   (let ((db (ordo-db)))
     (ordo--migrate-db db)
     (ordo--migrate-db db)
     (should (ordo--column-exists-p db "sources" "tags")))))


(ert-deftest am-a-v7-database-gains-the-crew-and-distilled-columns ()
  (ordo-test-with-temp-db
   (let ((db (ordo-db)))
     (sqlite-execute db "DROP TABLE sessions;")
     (sqlite-execute db "CREATE TABLE sessions (id TEXT PRIMARY KEY, backend TEXT,
backend_id TEXT, project TEXT, title TEXT, status TEXT, created REAL, updated REAL,
model TEXT);")
     (sqlite-execute db "INSERT INTO sessions (id, backend) VALUES ('s1', 'claude');")
     (sqlite-execute db "PRAGMA user_version = 7;")
     (ordo--migrate-db db)
     (should (= ordo-db-schema-version (caar (sqlite-select db "PRAGMA user_version;"))))
     ;; The existing row reads as neither crew nor distilled.
     (should (equal '(("s1" nil nil))
                    (sqlite-select db "SELECT id, crew, distilled FROM sessions;"))))))

(provide 'test-ordo-migration)
;;; test-ordo-migration.el ends here
