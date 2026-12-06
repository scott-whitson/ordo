;;; test-ordo-init.el -*- lexical-binding: t; -*-
(require 'ert)
(add-to-list 'load-path
             (expand-file-name ".." (file-name-directory
                                     (or load-file-name buffer-file-name))))
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-test-vec0)
(ordo-test-ensure-vec0-or-skip!)
(require 'ordo)
(require 'ordo-test-helpers)

(ert-deftest ei-no-vss-symbols ()
  (ordo-test-with-temp-db
   (should (boundp 'ordo-sqlite-vec-path))
   (should-not (fboundp 'ordo--vss-path))
   (should-not (fboundp 'ordo-download-sqlite-vss))
   (should-not (boundp 'ordo-sqlite-vss-path))))

(ert-deftest ei-embeddings-table-is-vec0 ()
  (ordo-test-with-temp-db
   ;; data_embeddings must exist and be a vec0 virtual table
   (let ((sql (caar (sqlite-select
                     (ordo-db)
                     "SELECT sql FROM sqlite_master WHERE name = 'data_embeddings';"))))
     (should (string-match-p "USING vec0" sql)))))
