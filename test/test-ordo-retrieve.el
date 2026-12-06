;;; test-ordo-retrieve.el --- ordo--retrieve-rows' schema-aware row lookup -*- lexical-binding: t; -*-
(require 'ert)
(require 'cl-lib)
(defvar ar-root (expand-file-name ".." (file-name-directory
                                        (or load-file-name buffer-file-name))))
(add-to-list 'load-path ar-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-test-vec0)
(ordo-test-ensure-vec0-or-skip!)
(require 'ordo)
(require 'ordo-index)
(require 'ordo-test-helpers)

(ert-deftest ar-retrieve-rows-joins-source-and-chunk-for-a-file ()
  "A file chunk's row must carry its path and text, across the sources join."
  (ordo-test-with-temp-db
   (let* ((id (ordo-index-source
               '(:kind "file" :path "/tmp/x.nix"
                 :chunks ((:text "alpha" :line-start 1 :line-end 1)))
               "test"))
          (rowid (caar (sqlite-select (ordo-db) "SELECT id FROM data;")))
          (rows (ordo--retrieve-rows (list rowid))))
     (ignore id)
     (should (= (length rows) 1))
     (should (equal (nth 0 (car rows)) "file"))
     (should (equal (nth 1 (car rows)) "/tmp/x.nix"))
     (should (equal (nth 5 (car rows)) "alpha")))))

(ert-deftest ar-retrieve-rows-joins-source-and-chunk-for-info ()
  (ordo-test-with-temp-db
   (ordo-index-source
    '(:kind "info" :info-node "(emacs)Top"
      :chunks ((:text "welcome to emacs" :line-start 1 :line-end 1)))
    "test")
   (let* ((rowid (caar (sqlite-select (ordo-db) "SELECT id FROM data;")))
          (row (car (ordo--retrieve-rows (list rowid)))))
     (should (equal (nth 0 row) "info"))
     (should (equal (nth 2 row) "(emacs)Top"))
     (should (equal (nth 5 row) "welcome to emacs")))))

(ert-deftest ar-retrieve-rows-empty-ids-yields-nil ()
  (ordo-test-with-temp-db
   (should (null (ordo--retrieve-rows nil)))))

;; The former answer/context tests belonged to the deleted prose path. This
;; suite now covers only schema-aware retrieval and scope normalization.

(ert-deftest ar-rerank-request-query-shape-matches-the-real-schema ()
  "`ordo--rerank-request' selected `rowid, data FROM data' -- the `data'
table has had no `data' column since Task 4 (it is `chunk'), so this
raised `sqlite-error' the moment the reranker actually ran.
`ordo-reranker-enabled' defaults to nil, which is exactly why nothing
caught it: this test exercises the query shape against a real schema
so it cannot rot silently again, reranker on or not."
  (ordo-test-with-temp-db
   (let ((ordo-embedding-size 3))
     (cl-letf (((symbol-function 'llm-embedding) (lambda (&rest _) (vector 0.1 0.2 0.3))))
       (ordo-index-source
        '(:kind "file" :path "/tmp/x.nix"
          :chunks ((:text "alpha" :line-start 1 :line-end 1)
                   (:text "beta"  :line-start 2 :line-end 2)))
        "test")))
   (let* ((ids (flatten-tree (sqlite-select (ordo-db) "SELECT id FROM data ORDER BY id;")))
          (body (json-parse-string (ordo--rerank-request "a prompt" ids)
                                    :object-type 'alist :array-type 'list))
          (docs (alist-get 'documents body)))
     (should (equal (alist-get 'query body) "a prompt"))
     (should (= (length docs) 2))
     (should (member "alpha" (mapcar (lambda (d) (alist-get 'text d)) docs)))
     (should (member "beta" (mapcar (lambda (d) (alist-get 'text d)) docs))))))

(ert-deftest er-normalize-scope-accepts-a-name-list ()
  "README documents (ordo-ask \"prompt\" '(\"vault\")).  That must keep working."
  (should (equal (ordo-scope-normalize '("vault"))
                 (ordo-scope :collections '("vault"))))
  (should (equal (ordo-scope-normalize '("a" "b"))
                 (ordo-scope :collections '("a" "b")))))

(ert-deftest er-normalize-scope-passes-a-plist-through ()
  (let ((s (ordo-scope :kinds '("org-node"))))
    (should (equal (ordo-scope-normalize s) s))))

(ert-deftest er-normalize-scope-nil-uses-enabled-collections ()
  (let ((ordo-enabled-collections '("builtin manuals")))
    (should (equal (ordo-scope-normalize nil)
                   (ordo-scope :collections '("builtin manuals"))))))
