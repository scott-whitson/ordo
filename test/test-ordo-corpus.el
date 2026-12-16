;;; test-ordo-corpus.el --- the corpus configuration and its keys -*- lexical-binding: t; -*-
;;
;; ordo-corpus.el points ordo at this machine and owns the `C-c i' map.  A
;; scoped search must reach `ordo-search-show' with its preset, and a scoped
;; request whose preset is missing must signal rather than broaden into an
;; unscoped search.  The search itself is stubbed, so no database or
;; embedder is part of this suite.
;;; Code:

(require 'ert)
(require 'cl-lib)
(defvar aco-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path aco-root)
(require 'ordo-corpus)

(ert-deftest aco-search-dispatches-to-search-show ()
  (let (calls)
    (cl-letf (((symbol-function 'ordo-search-show)
               (lambda (query &optional scope) (push (list query scope) calls))))
      (ordo-corpus-search "general"))
    (should (equal calls '(("general" nil))))))

(ert-deftest aco-scoped-search-passes-the-scope-preset ()
  (let (calls)
    (cl-letf (((symbol-function 'ordo-search-show)
               (lambda (query &optional scope) (push (list query scope) calls))))
      (let ((ordo-scope-presets
             '(("vault" . (:collections ("vault")))
               ("options" . (:collections ("nix options" "hm options"))))))
        (ordo-corpus-search-vault "v")
        (ordo-corpus-search-options "o")))
    (should (equal calls
                   '(("o" (:collections ("nix options" "hm options")))
                     ("v" (:collections ("vault"))))))))

(ert-deftest aco-scoped-search-signals-without-a-preset ()
  (cl-letf (((symbol-function 'ordo-search-show)
             (lambda (&rest _) (error "Unscoped retrieval path selected"))))
    (let ((ordo-scope-presets nil))
      (should-error (ordo-corpus-search-vault "v") :type 'user-error)
      (should-error (ordo-corpus-search-options "o") :type 'user-error))))

(ert-deftest aco-the-map-has-its-commands ()
  (dolist (binding '(("i" . ordo-corpus-search)
                     ("n" . ordo-corpus-search-vault)
                     ("o" . ordo-corpus-search-options)
                     ("R" . ordo-reindex-all)
                     ("c" . ordo-reindex-cancel)))
    (should (eq (keymap-lookup ordo-corpus-command-map (car binding))
                (cdr binding))))
  (should (eq (keymap-lookup global-map "C-c i") ordo-corpus-command-map)))

(ert-deftest aco-every-planned-collection-is-enabled ()
  (should (equal ordo-enabled-collections (mapcar #'car ordo-index-plan))))

(ert-deftest aco-the-capture-fallbacks-are-gone ()
  ;; dotfiles' emanix-ordo.el filed answer subtrees with these.  The answer
  ;; buffer they filed from is gone, so ordo-corpus.el dropped them; a
  ;; verbatim port would bring them back.  The ordo-ask fallbacks are
  ;; test-ordo-no-back-glue.el's.
  (should-not (boundp 'emanix/ordo-capture-target))
  (should-not (fboundp 'emanix/ordo-capture)))

(provide 'test-ordo-corpus)
;;; test-ordo-corpus.el ends here
