;;; test-ordo-recalculate-embeddings.el --- a provider change rebuilds vectors -*- lexical-binding: t; -*-
(require 'ert)
(require 'cl-lib)
(defvar are-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path are-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-test-vec0)
(ordo-test-ensure-vec0-or-skip!)
(require 'ordo)
(require 'ordo-test-helpers)

(defun are--fake-embeddings (texts)
  "One fixed-width vector per TEXT, so no provider is contacted."
  (mapcar (lambda (_text) (make-vector ordo-embedding-size 0.1)) texts))

(defun are--seed-chunks ()
  "Insert one source and two chunks, and return the source id."
  (let ((sid (ordo-source-upsert '(:kind "file" :path "/tmp/are.nix" :hash "h"))))
    (sqlite-execute (ordo-db)
     (format "INSERT INTO data (source_id, chunk, line_start, line_end)
              VALUES (%d, 'alpha', 1, 1);" sid))
    (sqlite-execute (ordo-db)
     (format "INSERT INTO data (source_id, chunk, line_start, line_end)
              VALUES (%d, 'beta', 2, 2);" sid))
    sid))

(defun are--embedding-count ()
  (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data_embeddings;")))

(defun are--chunk-count ()
  (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data;")))

(ert-deftest are-recalculate-embeds-every-stored-chunk ()
  "The stale body read a `data' column the schema renamed to `chunk';
this is the end-to-end path that would have failed on it."
  (ordo-test-with-temp-db
   (are--seed-chunks)
   (should (= 0 (are--embedding-count)))
   (cl-letf (((symbol-function 'ordo-embeddings) #'are--fake-embeddings))
     (ordo-recalculate-embeddings))
   (should (= 2 (are--embedding-count)))
   (should (= 2 (are--chunk-count)))))

(ert-deftest are-recalculate-is-idempotent ()
  "Running it twice leaves one embedding per chunk, not two."
  (ordo-test-with-temp-db
   (are--seed-chunks)
   (cl-letf (((symbol-function 'ordo-embeddings) #'are--fake-embeddings))
     (ordo-recalculate-embeddings)
     (ordo-recalculate-embeddings))
   (should (= 2 (are--embedding-count)))
   (should (= 2 (are--chunk-count)))))

(ert-deftest are-recalculate-drops-emptied-chunks ()
  (ordo-test-with-temp-db
   (let ((sid (ordo-source-upsert '(:kind "file" :path "/tmp/are2.nix" :hash "h"))))
     (sqlite-execute (ordo-db)
      (format "INSERT INTO data (source_id, chunk, line_start, line_end)
               VALUES (%d, '', 1, 1);" sid))
     (sqlite-execute (ordo-db)
      (format "INSERT INTO data (source_id, chunk, line_start, line_end)
               VALUES (%d, 'keep', 2, 2);" sid)))
   (cl-letf (((symbol-function 'ordo-embeddings) #'are--fake-embeddings))
     (ordo-recalculate-embeddings))
   (should (= 1 (are--chunk-count)))
   (should (= 1 (are--embedding-count)))))

(ert-deftest are-recalculate-accepts-a-new-dimension ()
  "The point of the whole function: a width change is rebuilt, not rejected."
  (ordo-test-with-temp-db
   (are--seed-chunks)
   (let ((ordo-embedding-size 8))
     (cl-letf (((symbol-function 'ordo-embeddings)
                (lambda (texts) (mapcar (lambda (_t) (make-vector 8 0.1)) texts))))
       (ordo-recalculate-embeddings)))
   ;; The table now admits 8-wide vectors rather than the default 768.
   (should (string-match-p
            "float\\[8\\]"
            (caar (sqlite-select (ordo-db)
                    "SELECT sql FROM sqlite_master WHERE name='data_embeddings';"))))
   (should (= 2 (are--embedding-count)))))

(defun are--knn-ids ()
  "Row ids the stored vectors answer a KNN query with."
  (flatten-tree
   (sqlite-select (ordo-db)
                  (format "SELECT rowid FROM data_embeddings WHERE embedding MATCH %s AND k = 5;"
                          (ordo-vector-to-sqlite (make-vector ordo-embedding-size 0.1))))))

(ert-deftest are-a-failure-midway-leaves-the-old-vectors-answering ()
  "The old version dropped the table first, so an embedder that died on batch
N left semantic search empty until a rerun completed."
  (let ((ordo-embedding-size 3)
        (ordo-batch-size 1))
    (ordo-test-with-temp-db
     (are--seed-chunks)
     (cl-letf (((symbol-function 'ordo-embeddings) #'are--fake-embeddings))
       (ordo-recalculate-embeddings))
     (should (= 2 (length (are--knn-ids))))
     (let ((calls 0))
       (cl-letf (((symbol-function 'ordo-embeddings)
                  (lambda (texts)
                    (when (= 2 (cl-incf calls)) (error "embedder went away"))
                    (are--fake-embeddings texts))))
         (should-error (ordo-recalculate-embeddings))))
     (should (= 2 (length (are--knn-ids))))
     (should-not (sqlite-select (ordo-db)
                                "SELECT 1 FROM sqlite_master WHERE name = 'data_embeddings_staging';")))))

(ert-deftest are-a-wrong-width-rolls-back-the-swap ()
  "A vector the new table rejects fails inside the swap transaction, which
restores the old table rather than leaving half of one."
  (let ((ordo-embedding-size 3))
    (ordo-test-with-temp-db
     (are--seed-chunks)
     (cl-letf (((symbol-function 'ordo-embeddings) #'are--fake-embeddings))
       (ordo-recalculate-embeddings))
     (cl-letf (((symbol-function 'ordo-embeddings)
                (lambda (texts) (mapcar (lambda (_t) (make-vector 5 0.1)) texts))))
       (should-error (ordo-recalculate-embeddings)))
     (should (= 2 (length (are--knn-ids)))))))

(ert-deftest are-recalculate-keeps-up-with-writes-made-while-it-runs ()
  "The recalculation runs for hours in a child while the parent's watcher
keeps indexing.  Staging was a snapshot from the start and the swap
replaced `data_embeddings' wholesale: a chunk written meanwhile lost its
vector, a deleted one left a vector naming no chunk, and a replaced
source's freed rowid kept the vector of the text it used to hold."
  (ordo-test-with-temp-db
   (are--seed-chunks)
   (let ((embedded nil) (raced nil))
     (cl-letf (((symbol-function 'ordo-embeddings)
                (lambda (texts)
                  (setq embedded (append texts embedded))
                  (unless raced
                    (setq raced t)
                    ;; `beta' holds the highest rowid; deleting it and
                    ;; inserting hands the same rowid to `gamma'.
                    (sqlite-execute (ordo-db) "DELETE FROM data WHERE chunk = 'alpha';")
                    (sqlite-execute (ordo-db) "DELETE FROM data WHERE chunk = 'beta';")
                    (let ((sid (ordo-source-upsert
                                '(:kind "file" :path "/tmp/are-new.nix" :hash "h"))))
                      (sqlite-execute
                       (ordo-db)
                       (format "INSERT INTO data (source_id, chunk) VALUES (%d, 'gamma');"
                               sid))))
                  (are--fake-embeddings texts))))
       (ordo-recalculate-embeddings))
     (should (member "gamma" embedded))
     (should (equal (sqlite-select (ordo-db) "SELECT id FROM data ORDER BY id;")
                    (sqlite-select (ordo-db)
                                   "SELECT rowid FROM data_embeddings ORDER BY rowid;"))))))

(ert-deftest are-a-changed-embedder-is-refused-until-recalculated ()
  "A query embedded by one model against vectors from another is not an error
to sqlite-vec when the widths agree.  The refusal names the fix."
  (let ((ordo-embedding-size 3))
    (ordo-test-with-temp-db
     (are--seed-chunks)
     (should (equal (list (ordo-embedder-model) 3) (ordo-stored-embedder)))
     (ordo-check-embedder)
     (let ((ordo-embeddings-provider (make-llm-openai-compatible :url "http://x/v1/"
                                                                  :embedding-model "other-embed")))
       (let ((err (should-error (ordo-check-embedder) :type 'user-error)))
         (should (string-match-p "ordo-recalculate-embeddings" (cadr err))))
       (should-error (ordo--find-similar "alpha" nil 'semantic) :type 'user-error)
       ;; The keyword arm embeds nothing, so it has nothing to refuse.
       (should (ordo--find-similar "alpha" nil 'keyword))
       (cl-letf (((symbol-function 'ordo-embeddings) #'are--fake-embeddings))
         (ordo-recalculate-embeddings))
       (should (equal '("other-embed" 3) (ordo-stored-embedder)))
       (ordo-check-embedder)))))

(provide 'test-ordo-recalculate-embeddings)
;;; test-ordo-recalculate-embeddings.el ends here
