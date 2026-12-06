;;; test-ordo-lazy.el --- loading ordo must not touch the model -*- lexical-binding: t; -*-
(require 'ert)
(defvar al-root (expand-file-name ".." (file-name-directory
                                        (or load-file-name buffer-file-name))))
(add-to-list 'load-path al-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-test-vec0)
(ordo-test-ensure-vec0-or-skip!)

(ert-deftest al-require-does-not-touch-disk-or-model ()
  "Requiring ordo must not create the database file or call the embedding model."
  (when (featurep 'ordo)
    (unload-feature 'ordo t))
  (let* ((tmp (make-temp-file "ordo-lazy-test-" t))
         (ordo-db-directory tmp))
    (unwind-protect
        (progn
          (require 'ordo)
          (should-not (directory-files-recursively tmp "\\`ordo\\.sqlite\\'"))
          (should (null ordo--db)))
      (delete-directory tmp t))))

(ert-deftest al-db-is-a-function ()
  (require 'ordo)
  (should (fboundp 'ordo-db))
  (should-not (and (boundp 'ordo-db) (sqlitep (symbol-value 'ordo-db)))))

(ert-deftest al-embedding-size-is-configurable ()
  (require 'ordo)
  (should (integerp ordo-embedding-size)))
