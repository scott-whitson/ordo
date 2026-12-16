;;; ordo-db.el --- ordo schema and source rows -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:
;; The `sources' table is ordo's departure from upstream ELISA: every chunk
;; points at a row that knows precisely where it came from, which is what
;; makes a jumpable citation possible.
;;; Code:

(require 'sqlite)
(require 'cl-lib)
(require 'xdg)
(require 'json)
(require 'seq)

;; The default embeddings provider below is built when this file loads,
;; because a defcustom evaluates its default then, so `llm-openai' must
;; already be loaded.
(require 'llm-openai)
;; Before any defcustom in ordo: `ordo-config-load' runs when this loads and
;; binds the variables the operator's config file sets, which the
;; defcustoms here and in `ordo-scope' and `ordo-index' then keep.  Every
;; ordo module that defines one of those variables requires this file
;; first, so this one require covers every entry point.
(require 'ordo-config)

(defcustom ordo-embeddings-provider
  (make-llm-openai-compatible :url "http://127.0.0.1:8081/v1/"
                              :embedding-model "nomic-embed-text")
  "Embeddings provider to generate embeddings.
The default is a `llama-server' on this machine's port 8081 serving
nomic-embed-text.  The trailing slash in the URL is required: `llm'
appends `embeddings' to it."
  :type '(sexp :validate llm-standard-provider-p)
  :group 'ordo)

(defcustom ordo-db-directory (file-truename
			       (file-name-concat
				user-emacs-directory "ordo"))
  "Directory for ordo database."
  :type 'directory
  :group 'ordo)

(defcustom ordo-session-directory (expand-file-name "ordo/sessions" (xdg-data-home))
  "Directory holding one markdown transcript per session, named ID.md.
It is created on the first save.  The `sessions' collection indexes it.
It is defined here, beside the other storage locations, so the index can
name it without loading the session layer."
  :type 'directory
  :group 'ordo)

(defcustom ordo-embedding-size 768
  "Dimension of the embedding vectors ordo stores.
Must match the embedding model.  nomic-embed-text is 768.  Changing
this to a different model's dimension is not a matter of reindexing:
`data_embeddings' is a vec0 table created at a fixed width, and
`CREATE VIRTUAL TABLE IF NOT EXISTS' never re-creates it, so the old
table rejects the new vectors.  Set this to the model's dimension and
run `ordo-recalculate-embeddings', which re-embeds every chunk and swaps
in a table at this width.  Until it has, queries are refused: see
`ordo-check-embedder'."
  :type 'integer :group 'ordo)

(defcustom ordo-sqlite-vec-path (getenv "ORDO_VEC0_PATH")
  "Path to the sqlite-vec (vec0) loadable extension.
Defaults to the ORDO_VEC0_PATH environment variable (set by Nix)."
  :type '(choice (const nil) file)
  :group 'ordo)

(defvar ordo--db nil
  "Live sqlite connection, or nil before first use.")

(defvar ordo-db-read-only nil
  "Non-nil to open the database read-only and skip schema initialisation.
For a process that must not be able to write the index at all -- the
loop's score gate, which loads a candidate's code.  The schema is then
whatever the writer left; nothing is created or migrated.")

(defun ordo-data-embeddings-create-table-sql ()
  "Generate sql for creating the vec0 embeddings table."
  (format "CREATE VIRTUAL TABLE IF NOT EXISTS data_embeddings USING vec0(embedding float[%d]);"
	  ordo-embedding-size))

(defun ordo-data-fts-create-table-sql ()
  "Generate sql for create full text search table."
  "CREATE VIRTUAL TABLE IF NOT EXISTS data_fts USING FTS5(data);")

(defun ordo-collections-create-table-sql ()
  "Generate sql for create collections table."
  "CREATE TABLE IF NOT EXISTS collections (id INTEGER PRIMARY KEY, name TEXT UNIQUE, provenance TEXT);")

(defun ordo-collection-provenance (name)
  "Return the recorded provenance of collection NAME, or nil."
  (caar (sqlite-select (ordo-db)
                       (format "SELECT provenance FROM collections WHERE name = %s;"
                               (ordo--sql-quote name)))))

(defun ordo-set-collection-provenance (name value)
  "Record VALUE as collection NAME's provenance."
  (sqlite-execute (ordo-db)
                  (format "UPDATE collections SET provenance = %s WHERE name = %s;"
                          (ordo--sql-quote value) (ordo--sql-quote name))))

(defconst ordo-kind-list '("file" "info" "org-node" "nix-option" "hm-option")
  "The source kinds ordo understands, in schema order.")

(defconst ordo-db-schema-version 8
  "Current schema version.  Bump when adding a migration.
8 added `sessions.crew' and `sessions.distilled'.  Closing a session's
chat buffer distills it unless ordo-crew started it or a distill already
completed, and both facts must survive a restart to hold.

7 added `sessions.model': the model a session runs.  An ACP agent keeps
its own model, but a native session (ordo-native.el) has no agent to ask,
so a resumed one reads its model from here.

6 added `sessions': one row per agent session, so the list of sessions
survives Emacs.  The transcript is not stored here but in a markdown file
the indexer reads (see `ordo-session-save'); the row is what lets Emacs
list sessions and resume one without parsing files.

5 added `embedder': the model name and width the stored vectors were
made with.  Without it nothing could tell a query embedded by one model
from vectors stored by another, and KNN between the two returns
confident nonsense rather than an error.  See `ordo-check-embedder'.

4 added `mutations', the journal of a self-improvement loop ordo no
longer has.  The table is no longer created; a database that has it
keeps it, and nothing reads it.

3 added `collections.provenance': freshness for the kinds whose content
cannot change without an underlying store path or flake.lock changing.
Per-source hashing would be 37,780 hashes to learn one bit -- see
`ordo-freshness-report'.
2 added `sources.tags' -- org tags, colon-delimited -- so a query can
be scoped to a tag without ordo having to load org-roam's own database.")

(defun ordo-db-schema-version ()
  "Return the schema version recorded in the open database."
  (caar (sqlite-select (ordo-db) "PRAGMA user_version;")))

(defun ordo-sources-create-table-sql ()
  "Generate sql for creating the sources table."
  "CREATE TABLE IF NOT EXISTS sources (
  id INTEGER PRIMARY KEY,
  kind TEXT NOT NULL,
  path TEXT,
  org_id TEXT,
  option_name TEXT,
  info_node TEXT,
  hash TEXT,
  mtime INTEGER,
  indexed_at INTEGER,
  tags TEXT
);")

(defun ordo-sources-create-index-sql ()
  "Generate sql for the sources uniqueness index.
A source is identified by its kind plus whichever locator that kind
uses; COALESCE folds the unused columns to a constant so one index
covers all five kinds."
  "CREATE UNIQUE INDEX IF NOT EXISTS sources_identity
   ON sources (kind,
               COALESCE(path,''),
               COALESCE(org_id,''),
               COALESCE(option_name,''),
               COALESCE(info_node,''));")

(defun ordo-data-create-table-sql ()
  "Generate sql for creating the data table."
  "CREATE TABLE IF NOT EXISTS data (
  id INTEGER PRIMARY KEY,
  source_id INTEGER REFERENCES sources(id) ON DELETE CASCADE,
  collection_id INTEGER REFERENCES collections(id),
  chunk TEXT,
  line_start INTEGER,
  line_end INTEGER,
  title TEXT
);")

(defun ordo--sql-quote (value)
  "Return VALUE as a SQL literal: a quoted string, or NULL when nil."
  (if (null value) "NULL" (format "'%s'" (ordo-sqlite-escape (format "%s" value)))))

(defun ordo-source-tags-string (tags)
  "Render TAGS, a list of strings, as org's own colon-delimited form.
`(\"emacs\" \"nix\")' becomes \":emacs:nix:\".  The leading and trailing
colons matter: they are what let `:nix:' match as a substring without
also matching a tag merely ending in `nix'.  Returns nil for no tags,
so the column stays NULL rather than holding a meaningless \"::\"."
  (when tags (concat ":" (string-join tags ":") ":")))

(defun ordo-source-tags-parse (string)
  "Return the tag list parsed from STRING.
This is the inverse of `ordo-source-tags-string'."
  (and string (split-string string ":" t)))

(defun ordo--column-exists-p (db table column)
  "Return non-nil when TABLE in DB has a column named COLUMN."
  (seq-some (lambda (row) (equal (nth 1 row) column))
            (sqlite-select db (format "PRAGMA table_info(%s);" table))))

(defun ordo--ensure-column (db table column ddl-type)
  "Add COLUMN of DDL-TYPE to TABLE in DB unless it is already there.
Return non-nil when the column was added.  Checking the actual table
shape rather than trusting `user_version' makes this idempotent and
survivable: a database left half-migrated by an interrupted run is
repaired on the next open rather than skipped over because its version
number claims otherwise."
  (unless (ordo--column-exists-p db table column)
    (sqlite-execute db (format "ALTER TABLE %s ADD COLUMN %s %s;" table column ddl-type))
    t))

(defun ordo--migrate-db (db)
  "Bring DB's schema up to the variable `ordo-db-schema-version'.
Idempotent: safe to run on a fresh database, on a current one, and on
one interrupted midway through an earlier migration."
  (ordo--ensure-column db "sources" "tags" "TEXT")
  (ordo--ensure-column db "collections" "provenance" "TEXT")
  ;; A database from before version 5 has vectors and no record of who made
  ;; them.  The configured model is the only candidate, and the width is read
  ;; from the table itself, so a stored width can never claim more than the
  ;; vectors have.  Refusing every query until a full re-embed would be safer
  ;; in principle and an outage in practice.
  (sqlite-execute db "CREATE TABLE IF NOT EXISTS embedder (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  model TEXT NOT NULL,
  dimension INTEGER NOT NULL
);")
  (unless (sqlite-select db "SELECT 1 FROM embedder;")
    (ordo--record-embedder db (or (ordo--embeddings-table-width db) ordo-embedding-size)))
  ;; Version 6.  A new table needs no shape check beyond IF NOT EXISTS.
  (sqlite-execute db "CREATE TABLE IF NOT EXISTS sessions (
  id TEXT PRIMARY KEY,
  backend TEXT,
  backend_id TEXT,
  project TEXT,
  title TEXT,
  status TEXT,
  created REAL,
  updated REAL
);")
  ;; Version 7.
  (ordo--ensure-column db "sessions" "model" "TEXT")
  ;; Version 8.
  (ordo--ensure-column db "sessions" "crew" "INTEGER")
  (ordo--ensure-column db "sessions" "distilled" "REAL")
  ;; Created and filled by every open until 2026-12, and never queried.
  (sqlite-execute db "DROP TABLE IF EXISTS kinds;")
  (sqlite-execute db (format "PRAGMA user_version = %d;" ordo-db-schema-version)))

(defun ordo-embedder-model (&optional provider)
  "The embedding model name of PROVIDER, default `ordo-embeddings-provider'.
Read from the provider's `embedding-model' slot, which every `llm' provider
that embeds has; anything else is named by its type, which still changes
when the provider does."
  (let ((p (or provider ordo-embeddings-provider)))
    (format "%s" (or (ignore-errors (cl-struct-slot-value (type-of p) 'embedding-model p))
                     (type-of p)))))

(defun ordo--embeddings-table-width (db)
  "The width `data_embeddings' in DB was created with, or nil."
  (let ((sql (caar (sqlite-select
                    db "SELECT sql FROM sqlite_master WHERE name = 'data_embeddings';"))))
    (and sql (string-match "float\\[\\([0-9]+\\)\\]" sql)
         (string-to-number (match-string 1 sql)))))

(defun ordo--record-embedder (db dimension)
  "Record the configured embedder, at DIMENSION, as DB's stored one."
  (sqlite-execute db (format "INSERT OR REPLACE INTO embedder (id, model, dimension)
                              VALUES (1, %s, %d);"
                             (ordo--sql-quote (ordo-embedder-model)) dimension)))

(defun ordo-stored-embedder ()
  "The embedder the stored vectors were made with, as (MODEL DIMENSION)."
  (car (sqlite-select (ordo-db) "SELECT model, dimension FROM embedder;")))

(defun ordo-check-embedder ()
  "Signal unless the configured embedder is the one the vectors were made with.
Called before a query is embedded.  A query vector from one model compared
against stored vectors from another is not an error to sqlite-vec when the
widths agree, and when they do not the error names a width, not the cause."
  (pcase-let ((`(,model ,dimension) (ordo-stored-embedder)))
    (unless (and (equal model (ordo-embedder-model))
                 (eql dimension ordo-embedding-size))
      (user-error "ordo: The index was embedded with %s (%s dims) but the configured \
embedder is %s (%d dims); run `ordo-recalculate-embeddings'"
                  model dimension (ordo-embedder-model) ordo-embedding-size))))

(defun ordo-source-upsert (plist)
  "Insert or update the source described by PLIST.  Return its id.
PLIST keys: :kind (required), :path, :org-id, :option-name, :info-node,
:hash, :mtime."
  (let ((kind (or (plist-get plist :kind) (error "ordo: Source needs a :kind"))))
    (unless (member kind ordo-kind-list)
      (error "ordo: Unknown source kind %S" kind))
    (sqlite-execute
     (ordo-db)
     (format "INSERT INTO sources (kind, path, org_id, option_name, info_node, hash, mtime, indexed_at, tags)
              VALUES (%s, %s, %s, %s, %s, %s, %s, %d, %s)
              ON CONFLICT (kind, COALESCE(path,''), COALESCE(org_id,''),
                           COALESCE(option_name,''), COALESCE(info_node,''))
              DO UPDATE SET hash = excluded.hash,
                            mtime = excluded.mtime,
                            indexed_at = excluded.indexed_at,
                            tags = excluded.tags;"
             (ordo--sql-quote kind)
             (ordo--sql-quote (plist-get plist :path))
             (ordo--sql-quote (plist-get plist :org-id))
             (ordo--sql-quote (plist-get plist :option-name))
             (ordo--sql-quote (plist-get plist :info-node))
             (ordo--sql-quote (plist-get plist :hash))
             (or (plist-get plist :mtime) "NULL")
             (truncate (float-time))
             (ordo--sql-quote (ordo-source-tags-string (plist-get plist :tags)))))
    (caar (sqlite-select
           (ordo-db)
           (format "SELECT id FROM sources WHERE kind = %s
                    AND COALESCE(path,'') = COALESCE(%s,'')
                    AND COALESCE(org_id,'') = COALESCE(%s,'')
                    AND COALESCE(option_name,'') = COALESCE(%s,'')
                    AND COALESCE(info_node,'') = COALESCE(%s,'');"
                   (ordo--sql-quote kind)
                   (ordo--sql-quote (plist-get plist :path))
                   (ordo--sql-quote (plist-get plist :org-id))
                   (ordo--sql-quote (plist-get plist :option-name))
                   (ordo--sql-quote (plist-get plist :info-node)))))))

(defun ordo--source-row-to-plist (row)
  "Convert a sources ROW to a plist."
  (when row
    (list :id (nth 0 row) :kind (nth 1 row) :path (nth 2 row)
          :org-id (nth 3 row) :option-name (nth 4 row)
          :info-node (nth 5 row) :hash (nth 6 row) :mtime (nth 7 row)
          :tags (ordo-source-tags-parse (nth 8 row)))))

(defun ordo-source-get (id)
  "Return the source with ID as a plist, or nil."
  (ordo--source-row-to-plist
   (car (sqlite-select
         (ordo-db)
         (format "SELECT id, kind, path, org_id, option_name, info_node, hash, mtime, tags
                  FROM sources WHERE id = %d;" id)))))

(defun ordo-source-by-path (path)
  "Return the file source for PATH as a plist, or nil."
  (ordo--source-row-to-plist
   (car (sqlite-select
         (ordo-db)
         (format "SELECT id, kind, path, org_id, option_name, info_node, hash, mtime, tags
                  FROM sources WHERE kind = 'file' AND path = %s;"
                 (ordo--sql-quote path))))))

(defun ordo--delete-data-for-source (sid)
  "Delete every `data' row for source SID, plus its embeddings and FTS rows.
data_embeddings and data_fts are virtual tables: they
carry no foreign key, so ON DELETE CASCADE never reaches them, and
their rows must be deleted explicitly by rowid before `data' itself is
deleted -- otherwise reindexing (or removing a source) accumulates
orphan vectors and orphan FTS rows forever, silently corrupting
retrieval."
  (let ((ids (flatten-tree
              (sqlite-select (ordo-db) (format "SELECT id FROM data WHERE source_id = %d;" sid)))))
    (when ids
      (let ((idlist (ordo-sqlite-format-int-list ids)))
        (sqlite-execute (ordo-db) (format "DELETE FROM data_embeddings WHERE rowid IN %s;" idlist))
        (sqlite-execute (ordo-db) (format "DELETE FROM data_fts WHERE rowid IN %s;" idlist)))))
  (sqlite-execute (ordo-db) (format "DELETE FROM data WHERE source_id = %d;" sid)))

(defun ordo-source-delete (id)
  "Delete the source with ID and every row that belongs to it.
That is every chunk, embedding and FTS row of the source."
  (ordo--delete-data-for-source id)
  (sqlite-execute (ordo-db) (format "DELETE FROM sources WHERE id = %d;" id))
  nil)

(defun ordo-drop-collection (name)
  "Delete collection NAME and everything indexed under it.
Return the number of chunks deleted.  That is its chunks with their
vectors and FTS rows, its provenance, and every source no other
collection still holds, all in one transaction, so a failure leaves the
collection whole.  This is for a collection the index plan no longer
names: nothing else removes its rows, and they keep ranking in every
unscoped search."
  (let ((db (ordo-db)))
    (if-let* ((cid (caar (sqlite-select
                          db (format "SELECT id FROM collections WHERE name = %s;"
                                     (ordo--sql-quote name))))))
        (with-sqlite-transaction db
          (let* ((rows (sqlite-select
                        db (format "SELECT id, source_id FROM data WHERE collection_id = %d;" cid)))
                 (ids (mapcar #'car rows))
                 (sids (delete-dups (delq nil (mapcar #'cadr rows)))))
            (when ids
              (let ((idlist (ordo-sqlite-format-int-list ids)))
                (sqlite-execute db (format "DELETE FROM data_embeddings WHERE rowid IN %s;" idlist))
                (sqlite-execute db (format "DELETE FROM data_fts WHERE rowid IN %s;" idlist))
                (sqlite-execute db (format "DELETE FROM data WHERE id IN %s;" idlist))))
            (when sids
              (sqlite-execute
               db (format "DELETE FROM sources WHERE id IN %s
                           AND id NOT IN (SELECT source_id FROM data WHERE source_id IS NOT NULL);"
                          (ordo-sqlite-format-int-list sids))))
            (sqlite-execute db (format "DELETE FROM collections WHERE id = %d;" cid))
            (length ids)))
      0)))

(defun ordo--init-db (db)
  "Initialize the ordo DB.
A missing or nonexistent `ordo-sqlite-vec-path' is a hard error, not a
warning: opening the database without loading vec0 used to silently
skip every CREATE TABLE, so the db \"opened\" successfully but every
table was missing -- the failure only surfaced much later as a
confusing \"no such table: collections\" far from its real cause.
Signal here instead, naming both the variable and the path it tried."
  (unless (and ordo-sqlite-vec-path (file-exists-p ordo-sqlite-vec-path))
    (error "ordo: `ordo-sqlite-vec-path' (or ORDO_VEC0_PATH) does not point to an existing \
sqlite-vec vec0 extension: %S" ordo-sqlite-vec-path))
  (unless ordo-db-read-only (sqlite-pragma db "journal_mode=WAL"))
  (sqlite-pragma db "foreign_keys=ON")
  ;; Without it a second process -- the async reindex child, a gate's batch
  ;; Emacs, a test run -- gets `database is locked' the instant a writer holds
  ;; the lock, rather than waiting the few milliseconds a commit takes.
  (sqlite-pragma db "busy_timeout=5000")
  (unless (sqlite-load-extension db ordo-sqlite-vec-path)
    ;; `sqlite-load-extension's return value is the *only* place this
    ;; failure surfaces.  It never signals for a file that exists, is on
    ;; Emacs's own basename allow-list, and dlopens cleanly, but does not
    ;; actually register a `vec0' module -- e.g. a real vec0.so copied to
    ;; a wrong-but-allow-listed name such as `rtree.so' or
    ;; `libsqlite3_mod_vec0.so', or an unrelated library (zlib, say)
    ;; copied to a file literally named `vec0.so'.  Left unchecked, that
    ;; keeps `ordo--init-db' running for five more statements before it
    ;; fails at `CREATE VIRTUAL TABLE ... USING vec0' with SQLite's own
    ;; `no such module: vec0' far from its real cause.
    ;; Catch it here instead, naming the path and the likely cause.
    (error "ordo: `sqlite-load-extension' returned nil loading `ordo-sqlite-vec-path' \
(%S) -- the file exists and its name passed Emacs's allow-list, but it does \
not actually provide a working vec0 module (wrong basename for its real \
entry point, or not a sqlite-vec build at all); keep the file named \
exactly `vec0.so' (or your platform's loadable-module suffix)"
           ordo-sqlite-vec-path))
  (unless ordo-db-read-only
    (sqlite-execute db (ordo-collections-create-table-sql))
    (sqlite-execute db (ordo-sources-create-table-sql))
    (sqlite-execute db (ordo-sources-create-index-sql))
    (sqlite-execute db (ordo-data-create-table-sql))
    ;; `data' is read by source and by collection on every source write,
    ;; prune, preview and stats call, and its rows carry the chunk text:
    ;; without these each of those is a scan of the whole table, and a
    ;; full reindex is quadratic in the corpus.  The first also serves the
    ;; ON DELETE CASCADE from `sources'.  IF NOT EXISTS, so a database
    ;; from before them gains them at its next open.
    (sqlite-execute db "CREATE INDEX IF NOT EXISTS data_source ON data (source_id);")
    (sqlite-execute db "CREATE INDEX IF NOT EXISTS data_collection ON data (collection_id);")
    (sqlite-execute db (ordo-data-embeddings-create-table-sql))
    (sqlite-execute db (ordo-data-fts-create-table-sql))
    (ordo--migrate-db db)))

(defun ordo-db ()
  "Return the ordo database connection, opening and initializing it if needed.
If initialization signals (a bad `ordo-sqlite-vec-path', for instance),
the half-open handle is closed and `ordo--db' is left nil rather than
holding a broken connection -- a caller who fixes the misconfiguration
and calls `ordo-db' again must get a fresh, fully-initialized database,
not a table-less one silently reused from a failed first attempt."
  (unless (and ordo--db (sqlitep ordo--db))
    (let* ((file (file-name-concat ordo-db-directory "ordo.sqlite"))
           ;; `sqlite-open' takes READONLY from Emacs 31.  Emacs 30 has no
           ;; way to ask (a `file:...?mode=ro' URI is mangled by its
           ;; `expand-file-name'), so there the handle is read-only only when
           ;; the file system makes it so -- as the loop's sandbox does.
           (db (if ordo-db-read-only
                   (apply #'sqlite-open file
                          (and (>= (cdr (func-arity 'sqlite-open)) 2) '(t)))
                 (make-directory ordo-db-directory t)
                 (sqlite-open file))))
      (condition-case err
          (progn (ordo--init-db db)
                 (setq ordo--db db))
        (error (sqlite-close db)
               (signal (car err) (cdr err))))))
  ordo--db)

(defun ordo-close-db ()
  "Close the ordo database connection, if open.
`ordo-index-stats-cached' keys its cache on the connection, so nothing
here has to know that cache exists for a reopen to invalidate it."
  (interactive)
  (when (and ordo--db (sqlitep ordo--db))
    (sqlite-close ordo--db))
  (setq ordo--db nil))

(defun ordo--unit-vector (data)
  "Return DATA, a sequence of numbers, scaled to unit length.
DATA comes back as it is when it already has unit length, to within
float32 rounding, or is all zeros, which has no direction to keep."
  (let ((norm (sqrt (seq-reduce (lambda (acc x) (+ acc (* x x))) data 0.0))))
    (if (or (zerop norm) (< (abs (- norm 1.0)) 1e-6))
        data
      (cl-map 'vector (lambda (x) (/ x norm)) data))))

(defun ordo-vector-to-sqlite (data)
  "Convert DATA to sqlite vector representation, scaled to unit length.
Every vector ordo stores and every vector it queries with passes through
here, and the two vector paths measure distance differently: the KNN
operator orders by vec0's column metric, L2, while brute force orders
by `vec_distance_cosine'.  On unit vectors those orderings are the same
-- squared L2 distance is exactly twice cosine distance -- and on
anything else they are not, so a scope crossing
`ordo-scope-bruteforce-max' would change which chunks rank first.
Normalising here makes that impossible rather than true by luck.

It was true by luck: Ollama's /api/embed returns unit vectors for
`nomic-embed-text', and every stored vector measured unit length, but
its older /api/embeddings returns the same model's vectors unscaled
\(norm about 23), and nothing about another provider promises either.
A stored vector already of unit length is passed through untouched, so
this re-embeds nothing."
  (format "vec_f32('%s')" (json-encode (ordo--unit-vector data))))

(defun ordo-sqlite-escape (string)
  "Escape single quotes in STRING for sqlite.
SQL string literals have exactly one escape rule: a single quote is
doubled.  Backslash is an ordinary character to SQLite -- it is NOT an
escape introducer -- so mapping `\\=\\' to `\\=\\\\' here used to
corrupt every backslash a stored chunk contained (46 live chunks did,
quoting shell or elisp) by literally doubling it in the text that
comes back out.  A literal NUL byte is still mapped to a newline: it
cannot survive as a C string inside the SQL text this function's
caller builds by interpolation, backslash or not."
  (let ((reps '(("'" . "''")
                ("\0" . "\n"))))
    (replace-regexp-in-string
     (regexp-opt (mapcar #'car reps))
     (lambda (str) (alist-get str reps nil nil #'string=))
     string nil t)))

(defun ordo-sqlite-format-int-list (ids)
  "Convert list of integer IDS list to sqlite list representation."
  (format
   "(%s)"
   (mapconcat (lambda (id) (format "%d" id)) ids ", ")))

(defun ordo-sqlite-format-string-list (names)
  "Convert list of string NAMES list to sqlite list representation."
  (format
   "(%s)"
   (mapconcat (lambda (name)
		(format "'%s'"
			(ordo-sqlite-escape name)))
              names ", ")))

(provide 'ordo-db)
;;; ordo-db.el ends here
