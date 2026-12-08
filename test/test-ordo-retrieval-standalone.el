;;; test-ordo-retrieval-standalone.el --- ordo retrieves with no chat model -*- lexical-binding: t; -*-
;;
;; The deletion suite proves the answer path is absent.  This one proves the
;; remaining program is whole: that a caller can load ordo, scope a query,
;; retrieve ranked chunks and get them back as JSON, without any chat model
;; existing in the image.  If ordo had quietly depended on the answer layer for
;; something structural, this is where it shows.
(require 'ert)
(require 'cl-lib)
(require 'json)
(defvar ars-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path ars-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-test-vec0)
(ordo-test-ensure-vec0-or-skip!)
(require 'ordo-test-helpers)
(require 'ordo)
(require 'ordo-tool)
(require 'ordo-search-ui)

(ert-deftest ars-ordo-loads-without-a-chat-model ()
  "Loading the package must not require, reference or construct one."
  (should (featurep 'ordo))
  (should-not (boundp 'ordo-chat-provider))
  (should (boundp 'ordo-embeddings-provider)))

(defun ars--with-vault-fixture (function)
  "Index a temporary file through the real file-source path, then call FUNCTION.
The embedding function is stubbed so indexing itself stays Ollama-free; the
retrieval assertions below use the keyword arm and never call embeddings."
  (let ((path (make-temp-file "ordo-standalone-vault-" nil ".txt")))
    (unwind-protect
        (progn
          (with-temp-file path
            (insert "ordo standalone keyword fixture\n"))
          (cl-letf (((symbol-function 'llm-embedding)
                     (lambda (&rest _)
                       (make-vector ordo-embedding-size 0.0))))
            (ordo-index-source (ordo-file-source path) "vault"))
          (funcall function path))
      (when (file-exists-p path)
        (delete-file path)))))

(defun ars--parse-json (string)
  "Parse STRING as an alist with list-valued JSON arrays."
  (let ((json-object-type 'alist)
        (json-array-type 'list))
    (json-read-from-string string)))

(ert-deftest ars-the-keyword-arm-retrieves-with-no-model-at-all ()
  "The `keyword' arm returns an indexed source without calling Ollama."
  (ordo-test-with-temp-db
   (ars--with-vault-fixture
    (lambda (path)
      (cl-letf (((symbol-function 'llm-embedding)
                 (lambda (&rest _)
                   (error "standalone test must not call Ollama"))))
        (let* ((query-text "standalone keyword")
               (scope (ordo-scope-normalize '("vault")))
               (query (ordo--find-similar query-text scope 'keyword))
               (ids (flatten-tree (sqlite-select (ordo-db) query)))
               (sources (mapcar #'ordo-row-to-source
                                (ordo--retrieve-rows ids))))
          (should sources)
          (should (equal (plist-get (car sources) :path) path))
          (should (string-match-p "ordo standalone keyword fixture"
                                  (plist-get (car sources) :chunk)))))))))

(ert-deftest ars-the-tool-surface-returns-the-same-keyword-result ()
  "`ordo-tool-search-filtered' returns parseable JSON for the indexed fixture."
  (ordo-test-with-temp-db
   (ars--with-vault-fixture
    (lambda (path)
      (cl-letf (((symbol-function 'llm-embedding)
                 (lambda (&rest _)
                   (error "standalone test must not call Ollama"))))
        (let* ((out (ars--parse-json
                     (ordo-tool-search-filtered "standalone keyword" "vault" 10 'keyword)))
               (results (alist-get 'results out))
               (first (car results))
               (passage (car (alist-get 'passages first))))
          (should (equal (alist-get 'query out) "standalone keyword"))
          (should (equal (alist-get 'arm out) "keyword"))
          (should results)
          (should (= (alist-get 'count out) 1))
          (should (equal (alist-get 'path first) path))
          (should (string-match-p "ordo standalone keyword fixture"
                                  (alist-get 'text passage)))))))))

(ert-deftest ars-the-tool-surface-answers-a-caller ()
  "ordo-tool.el is how an outside agent reaches retrieval now.
`ordo-search' is guarded behind consult and must not be asserted here;
`ordo-search-show' is the unconditional entry point."
  (should (fboundp 'ordo-tool-search-filtered))
  (should (fboundp 'ordo-tool-scopes))
  (should (fboundp 'ordo-search-show)))

(provide 'test-ordo-retrieval-standalone)
;;; test-ordo-retrieval-standalone.el ends here
