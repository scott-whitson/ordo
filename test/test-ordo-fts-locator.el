;;; test-ordo-fts-locator.el --- the keyword arm must see identifiers -*- lexical-binding: t; -*-
(require 'ert)
(require 'cl-lib)
(defvar afl-root (expand-file-name ".." (file-name-directory
                                        (or load-file-name buffer-file-name))))
(add-to-list 'load-path afl-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-test-vec0)
(ordo-test-ensure-vec0-or-skip!)
(require 'ordo)
(require 'ordo-index)
(require 'ordo-test-helpers)

(defmacro afl-with-indexed (&rest body)
  "Index one file source whose CONTENT never names its own path, then BODY."
  (declare (indent 0))
  `(let ((ordo-embedding-size 3))
     (ordo-test-with-temp-db
      (cl-letf (((symbol-function 'llm-embedding) (lambda (_p _t) [0.1 0.2 0.3])))
        (ordo-index-source
         (list :kind "file" :path "/home/u/dotfiles/ioshi/hi-hardware/disko/rafik.nix"
               :chunks (list (list :text "fileSystems.\"/\".device = \"/dev/disk/by-label/nixos\";"
                                   :line-start 1 :line-end 1)))
         "dots")
        (ordo-index-source
         (list :kind "hm-option" :option-name "programs.zsh.enable"
               :chunks (list (list :text "Whether to enable Z shell." :line-start nil :line-end nil)))
         "hm")
        ,@body))))

(defun afl--fts-search (q)
  "Return the chunk ids matching Q, via the real FTS query builder."
  (flatten-tree
   (sqlite-select (ordo-db)
                  (format "SELECT rowid FROM data_fts WHERE data_fts MATCH '%s';"
                          (ordo-fts-query q)))))

(ert-deftest afl-a-path-is-searchable-though-the-content-never-names-it ()
  "The defect this exists for: 0 of 8548 file chunks contained their own
path, so a question naming a FILE could not match it."
  (afl-with-indexed
    (should (afl--fts-search "disko rafik"))
    ;; and the chunk text really does not contain those words
    (let ((chunk (caar (sqlite-select (ordo-db)
                                      "SELECT chunk FROM data WHERE chunk LIKE '%fileSystems%';"))))
      (should-not (string-match-p "disko" chunk))
      (should-not (string-match-p "rafik" chunk)))))

(ert-deftest afl-an-option-name-is-searchable ()
  (afl-with-indexed
    (should (afl--fts-search "programs zsh enable"))))

(ert-deftest afl-the-chunk-text-itself-is-unchanged ()
  "Only `data_fts' gains the locator. `data.chunk' is what the model is
shown and what citations quote; polluting it would change answers."
  (afl-with-indexed
    (let ((chunks (flatten-tree (sqlite-select (ordo-db) "SELECT chunk FROM data;"))))
      (should (cl-every (lambda (c) (not (string-match-p "disko/rafik" c))) chunks)))))

(ert-deftest afl-rebuild-agrees-with-the-insert-path ()
  "`ordo--fts-locator' (elisp, insert time) and `ordo--fts-locator-sql'
(SQL, rebuild time) are two spellings of one rule. If they drift, a
rebuild silently changes what is searchable."
  (afl-with-indexed
    (let ((before (sqlite-select (ordo-db) "SELECT rowid, data FROM data_fts ORDER BY rowid;")))
      (ordo-index-rebuild-fts)
      (should (equal before
                     (sqlite-select (ordo-db) "SELECT rowid, data FROM data_fts ORDER BY rowid;"))))))

(ert-deftest afl-rebuild-does-not-touch-embeddings ()
  "The whole point of the rebuild being cheap."
  (afl-with-indexed
    (let ((before (sqlite-select (ordo-db) "SELECT count(*) FROM data_embeddings;")))
      (ordo-index-rebuild-fts)
      (should (equal before (sqlite-select (ordo-db) "SELECT count(*) FROM data_embeddings;"))))))

(ert-deftest afl-rebuild-is-idempotent ()
  (afl-with-indexed
    (ordo-index-rebuild-fts)
    (let ((once (sqlite-select (ordo-db) "SELECT rowid, data FROM data_fts ORDER BY rowid;")))
      (ordo-index-rebuild-fts)
      (should (equal once (sqlite-select (ordo-db) "SELECT rowid, data FROM data_fts ORDER BY rowid;"))))))

(ert-deftest afl-rebuild-bumps-the-write-generation ()
  "The header line's cache must notice."
  (afl-with-indexed
    (let ((before ordo-index--write-generation))
      (ordo-index-rebuild-fts)
      (should (> ordo-index--write-generation before)))))

;;; --- the FTS expression builder -----------------------------------------
;;
;; `ordo-fts-query' used to strip every double quote and OR-join the words,
;; so a quoted phrase was silently answered as "its words, anywhere".  It
;; now keeps an FTS5 phrase, and refuses an unbalanced quote outright
;; rather than dropping it and answering a different query.

(defmacro afl-with-fts-chunks (chunks &rest body)
  "Index CHUNKS, a list of (TEXT . PATH), as one-chunk file sources, then BODY."
  (declare (indent 1))
  `(let ((ordo-embedding-size 3))
     (ordo-test-with-temp-db
      (cl-letf (((symbol-function 'llm-embedding) (lambda (_p _t) [0.1 0.2 0.3])))
        (dolist (cell ',chunks)
          (ordo-index-source
           (list :kind "file" :path (cdr cell)
                 :chunks (list (list :text (car cell) :line-start 1 :line-end 1)))
           "test"))
        ,@body))))

(ert-deftest afl-a-quoted-phrase-matches-adjacency-not-either-word ()
  "The quote asks for adjacency; the OR-join cannot express it."
  (afl-with-fts-chunks (("disk layout plan" . "/tmp/adjacent.txt")
                        ("the disk needs a layout" . "/tmp/scattered.txt"))
    ;; both chunks contain the two words, so an OR-join matches both
    (should (= 2 (length (afl--fts-search "disk layout"))))
    ;; only the adjacent pair is a phrase match
    (let ((ids (afl--fts-search "\"disk layout\"")))
      (should (= 1 (length ids)))
      (should (equal (caar (sqlite-select
                            (ordo-db)
                            (format "SELECT chunk FROM data WHERE id = %d;" (car ids))))
                     "disk layout plan")))))

(ert-deftest afl-an-unbalanced-quote-names-the-query ()
  (let ((prompt "disk \"layout"))
    (let ((err (condition-case e
                   (progn (ordo-fts-query prompt) nil)
                 (user-error e))))
      (should err)
      ;; `%S' renders the quote escaped, so compare the whole rendered
      ;; message rather than a substring of the raw prompt.
      (should (equal (error-message-string err)
                     (format-message "ordo: unmatched double quote in query %S" prompt))))))

(ert-deftest afl-an-unquoted-query-is-still-or-joined ()
  "The measured default must not move: unquoted words stay OR'd."
  (should (equal (ordo-fts-query "How do the") "how OR do OR the")))
