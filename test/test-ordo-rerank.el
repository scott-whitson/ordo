;;; test-ordo-rerank.el --- the reranker path, which has never run -*- lexical-binding: t; -*-
(require 'cl-lib)
(require 'ert)
(defvar ar-root (expand-file-name ".." (file-name-directory
                                        (or load-file-name buffer-file-name))))
(add-to-list 'load-path ar-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-test-vec0)
(ordo-test-ensure-vec0-or-skip!)
(require 'ordo)
(require 'ordo-test-helpers)

(ert-deftest ar-reranker-function-dispatches-with-prompt-and-ids ()
  "A configured provider receives the query and candidate ids directly."
  (let (received)
    (let ((ordo-reranker-function
           (lambda (prompt ids)
             (setq received (list prompt ids))
             '(7 3))))
      (should (equal (ordo-rerank "question" '(1 2 3)) '(7 3))))
    (should (equal received '("question" (1 2 3))))))

(ert-deftest ar-reranker-enabled-selects-reranker-limit ()
  "Enabling the reranker changes the candidate budget, not ordo-limit."
  (let ((ordo-limit 4)
        (ordo-reranker-limit 12))
    (let ((ordo-reranker-enabled nil))
      (should (= (ordo-get-limit) 4)))
    (let ((ordo-reranker-enabled t))
      (should (= (ordo-get-limit) 12)))))

(ert-deftest ar-request-body-selects-the-chunk-column ()
  "`data' has had no `data' column since the schema rewrite.  The
reranker asked for one anyway, and nothing noticed for two phases
because the feature defaults to off."
  (ordo-test-with-temp-db
   (let* ((db (ordo-db))
          (sid (ordo-source-upsert (list :kind "file" :path "/x.txt"))))
     (sqlite-execute db (format "INSERT INTO data (source_id, collection_id, chunk) VALUES (%d, NULL, 'hello world');" sid))
     (let* ((rid (caar (sqlite-select db "SELECT last_insert_rowid();")))
            (body (ordo--rerank-request "q" (list rid))))
       (should (string-match-p "hello world" body))
       (should (string-match-p "\"query\":\"q\"" body))))))

(ert-deftest ar-threshold-nil-keeps-everything ()
  (let ((ordo-reranker-similarity-threshold nil)
        (ordo-limit 3))
    (cl-letf (((symbol-function 'ordo--do-rerank-request)
               (lambda (_p _i) '(((id . 1) (similarity . 0.9))
                                 ((id . 2) (similarity . 0.1))
                                 ((id . 3) (similarity . -0.4))))))
      (should (equal (ordo-rerank "q" '(1 2 3)) '(1 2 3))))))

(ert-deftest ar-threshold-drops-below-cutoff ()
  (let ((ordo-reranker-similarity-threshold 0.5)
        (ordo-limit 3))
    (cl-letf (((symbol-function 'ordo--do-rerank-request)
               (lambda (_p _i) '(((id . 1) (similarity . 0.9))
                                 ((id . 2) (similarity . 0.1))))))
      (should (equal (ordo-rerank "q" '(1 2)) '(1))))))

(ert-deftest ar-threshold-can-refuse-everything ()
  "A threshold that filters every candidate must yield nil, which
`ordo-ask' then turns into a refusal -- not an empty context block."
  (let ((ordo-reranker-similarity-threshold 0.99)
        (ordo-limit 3))
    (cl-letf (((symbol-function 'ordo--do-rerank-request)
               (lambda (_p _i) '(((id . 1) (similarity . 0.2))))))
      (should (null (ordo-rerank "q" '(1)))))))

(ert-deftest ar-empty-ids-makes-no-request ()
  (let ((called nil))
    (cl-letf (((symbol-function 'plz) (lambda (&rest _) (setq called t) nil)))
      (should (null (ordo--do-rerank-request "q" nil)))
      (should-not called))))

(ert-deftest ar-threshold-defaults-to-nil-not-zero ()
  "`0' reads as \"off\" but is not: it silently discards every
negatively-scored chunk.  `nil' is the value that means no filtering.
This test exists because every other test in this file `let'-binds the
threshold and so cannot notice the default regressing."
  (should (null (default-value 'ordo-reranker-similarity-threshold))))
