;;; test-ordo-entrypoints.el --- the scoped entry points -*- lexical-binding: t; -*-
(require 'cl-lib)
(require 'ert)
(defvar ae-root (expand-file-name ".." (file-name-directory
                                        (or load-file-name buffer-file-name))))
(add-to-list 'load-path ae-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-test-vec0)
(ordo-test-ensure-vec0-or-skip!)
(require 'ordo)

(ert-deftest ae-command-map-has-surviving-entry-points ()
  (should (eq (keymap-lookup ordo-command-map "R") #'ordo-reindex-all))
  (should (eq (keymap-lookup ordo-command-map "c") #'ordo-reindex-cancel))
  (should-not (keymap-lookup ordo-command-map "m"))
  (should-not (keymap-lookup ordo-command-map "i"))
  (should-not (keymap-lookup ordo-command-map "n"))
  (should-not (keymap-lookup ordo-command-map "o")))

(ert-deftest ae-every-surviving-entry-point-is-interactive ()
  (dolist (cmd '(ordo-reindex-all ordo-reindex-cancel))
    (should (commandp cmd))))
