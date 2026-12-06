;;; test-ordo-collections.el --- the corpus is every part of ~ that is data -*- lexical-binding: t; -*-
;;
;; ordo used to index three directories, one of which (`eminix') did not exist.
;; The layout now covers $HOME whole, split by chunker rather than by topic:
;; `vault' keeps the org chunker over ~/docs/org, `home' takes everything else
;; visible under ~, and the three dotted roots that hold data get their own
;; collections because `ordo-ignore-invisible-files' excludes them from `home' by
;; construction.  `mail' is configured but out of the plan: indexing mail should
;; be a deliberate act.
(require 'ert)
(require 'cl-lib)
(defvar acl-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path acl-root)
(require 'ordo-index)
(require 'ordo-scope)

(ert-deftest acl-every-planned-collection-has-a-directory ()
  "A plan entry with no directory signals at index time; catch it here."
  (dolist (entry ordo-index-plan)
    (let ((name (car entry)))
      ;; The option collections are synthesised, not read from a directory.
      (unless (memq (cdr entry) '(nixopt hmopt info))
        (should (ordo-collection-directory name))))))

(ert-deftest acl-vault-keeps-the-org-chunker ()
  "Dropping ~/docs/org to the file chunker would lose org ids and titles,
which `ordo-eval''s :org-id matching depends on."
  (should (eq 'org (alist-get "vault" ordo-index-plan nil nil #'equal))))

(ert-deftest acl-dotted-data-roots-are-their-own-collections ()
  "`home' cannot reach them: `ordo-ignore-invisible-files' is t."
  (dolist (name '("emacs" "claude" "agent-shell" "pi"))
    (should (assoc name ordo-collection-directory-alist))
    (should (eq 'file (alist-get name ordo-index-plan nil nil #'equal)))))

(ert-deftest acl-pi-skill-collections-live-inside-pi-and-are-planned ()
  "The three package skill trees are INSIDE ~/.pi/agent, so they overlap
`pi' by construction, and an overlap that is not excluded is reported by
`ordo-reindex-all'.  What keeps these from being reported is
`~/.pi/agent/.ordoignore' naming `node_modules/' -- a file outside this
repository, since an ignore file can only live at a collection's own
root.  So what is asserted here is the shape that file depends on: the
paths are nested under `pi', they sit under a `node_modules' directory,
and all three are planned rather than configured and forgotten."
  (let ((pi (file-name-as-directory (ordo-collection-directory "pi"))))
    (dolist (name '("pi-lens" "pi-intercom" "pi-subagents"))
      (should (eq 'file (alist-get name ordo-index-plan nil nil #'equal)))
      (let ((dir (file-name-as-directory (ordo-collection-directory name))))
        (should (string-prefix-p pi dir))
        (should (string-match-p "/node_modules/" dir))))))

(ert-deftest acl-mail-is-configured-but-not-planned ()
  "Opt-in, not surprise."
  (should (assoc "mail" ordo-collection-directory-alist))
  (should-not (assoc "mail" ordo-index-plan)))

(ert-deftest acl-retired-collections-are-gone ()
  "`home' subsumes both; `eminix' never existed on this host anyway."
  (should-not (assoc "dotfiles" ordo-collection-directory-alist))
  (should-not (assoc "eminix" ordo-collection-directory-alist))
  (should-not (assoc "dotfiles" ordo-index-plan))
  (should-not (assoc "eminix" ordo-index-plan)))

(ert-deftest acl-no-collection-hardcodes-a-home-path ()
  "This repo is public; every path derives from $HOME."
  (dolist (cell ordo-collection-directory-alist)
    (should (string-prefix-p (expand-file-name "~")
                     (ordo-collection-resolve-directory (cdr cell))))))

(ert-deftest acl-scope-presets-name-only-planned-collections ()
  "A preset naming a collection outside `ordo-index-plan' matches nothing
and signals nothing -- see `ordo-scope-presets''s docstring.  This is the
generalisation of the `dotfiles' bug: any future collection rename must
not leave a preset pointing at a name the plan no longer builds."
  (dolist (preset ordo-scope-presets)
    (dolist (name (plist-get (cdr preset) :collections))
      (should (assoc name ordo-index-plan)))))

;;; --- Final review I4: the overlap nothing repo-side could see -------
;; `vault' is ~/docs/org and `home' is $HOME, so `home' contains `vault'
;; and only an operator-written ~/.ordoignore -- a file outside this
;; repository -- keeps the two apart.  A fresh operator who builds the
;; index before writing that file gets ~/docs/org walked twice, the second
;; copy chunked by `file' with no org id, no title and no citable link,
;; competing in every ranking and doubling the embedding cost of the
;; largest curated collection.  Silently: two collections indexing one
;; file is not an error at any other layer.

(defmacro acl-with-overlapping-plan (ordoignore &rest body)
  "Run BODY with `home' and `vault' planned, `vault' inside `home'.
ARCIGNORE, when non-nil, is written to `home''s .ordoignore first."
  (declare (indent 1))
  `(let* ((home (make-temp-file "acl-home" t))
          (vault (expand-file-name "docs/org" home))
          (ordo-collection-directory-alist
           (list (cons "home" home) (cons "vault" vault)))
          (ordo-index-plan '(("home" . file) ("vault" . org))))
     (unwind-protect
         (progn
           (make-directory vault t)
           (when ,ordoignore
             (with-temp-file (expand-file-name ".ordoignore" home)
               (insert ,ordoignore)))
           ,@body)
       (delete-directory home t))))

(ert-deftest acl-an-unexcluded-overlap-is-reported ()
  (acl-with-overlapping-plan nil
    (let ((overlaps (ordo-index--collection-overlaps)))
      (should (= 1 (length overlaps)))
      (should (equal "home" (nth 0 (car overlaps))))
      (should (equal "vault" (nth 1 (car overlaps)))))))

(ert-deftest acl-an-ordoignored-overlap-is-not-reported ()
  "The documented fix must actually silence it, or the warning is noise."
  (acl-with-overlapping-plan "docs/org/\n"
    (should (null (ordo-index--collection-overlaps)))))

(ert-deftest acl-a-dotted-collection-root-is-not-an-overlap ()
  "`ordo-ignore-invisible-files' already keeps `home' out of ~/.config/emacs,
~/.claude and ~/.agent-shell.  Warning about those three on every
reindex would train the operator to ignore the warning that matters."
  (let* ((home (make-temp-file "acl-home" t))
         (emacs-dir (expand-file-name ".config/emacs" home))
         (ordo-collection-directory-alist
          (list (cons "home" home) (cons "emacs" emacs-dir)))
         (ordo-index-plan '(("home" . file) ("emacs" . file))))
    (unwind-protect
        (progn
          (make-directory emacs-dir t)
          (should (null (ordo-index--collection-overlaps))))
      (delete-directory home t))))

(ert-deftest acl-a-collection-does-not-overlap-itself ()
  (let* ((dir (make-temp-file "acl-solo" t))
         (ordo-collection-directory-alist (list (cons "home" dir)))
         (ordo-index-plan '(("home" . file))))
    (unwind-protect (should (null (ordo-index--collection-overlaps)))
      (delete-directory dir t))))

(ert-deftest acl-reindex-all-warns-about-an-unexcluded-overlap ()
  "Loudly, once, naming both collections and the fix -- and it must warn
rather than refuse: an overlap is a misconfiguration, not a corruption."
  (acl-with-overlapping-plan nil
    (let ((warnings '()))
      (cl-letf (((symbol-function 'ordo--reindex-all-sync) (lambda (&rest _) nil))
                ((symbol-function 'display-warning)
                 (lambda (_type message &rest _) (push message warnings))))
        (ordo-reindex-all))
      (should (= 1 (length warnings)))
      (should (string-match-p "vault" (car warnings)))
      (should (string-match-p "home" (car warnings)))
      (should (string-match-p "\\.ordoignore" (car warnings))))))

(ert-deftest acl-reindex-all-is-silent-when-the-overlap-is-excluded ()
  (acl-with-overlapping-plan "docs/org/\n"
    (let ((warnings '()))
      (cl-letf (((symbol-function 'ordo--reindex-all-sync) (lambda (&rest _) nil))
                ((symbol-function 'display-warning)
                 (lambda (_type message &rest _) (push message warnings))))
        (ordo-reindex-all))
      (should (null warnings)))))

;;; --- Final review I2: no live reference to a retired collection ------

(defconst acl-retired-collection-exempt-basenames
  '("ordo-scope.el" "ordo-source-nixopt.el" "test-ordo-collections.el")
  "Files that name the retired collection ON PURPOSE.
`ordo-scope.el' records why the \"dotfiles\" preset became \"home\" and
what the old corpus's nearest neighbours looked like; `ordo-source-nixopt.el'
uses `dotfiles' as what it still is, a DIRECTORY (`ordo-nixopt-flake');
and this file asserts about the name rather than using it.")

(ert-deftest acl-no-live-reference-to-a-retired-collection ()
  "Task 3 deleted the `dotfiles' collection and a fix round caught
`ordo-scope-presets' alone.  Six live references survived it, including
the README's only bin/ordo example -- which errored with `unknown scope
\"dotfiles\"' -- an `ordo-reindex-all' example that had become a silent
no-op, and an `ordo-enabled-collections' example that set up exactly the
silently-empty scope `ordo-scope-presets' warns about.

The name is only a defect when it names a COLLECTION, which in elisp
and in the README means the quoted string or a `--scope' argument; it
remains a perfectly good directory name, which is why the pattern is
narrow and the exemptions are by basename."
  (let ((offenders '()))
    (dolist (file (append (directory-files acl-root t "\\.el\\'")
                          (list (expand-file-name "README.org" acl-root))))
      (when (and (file-regular-p file)
                 (not (member (file-name-nondirectory file)
                              acl-retired-collection-exempt-basenames)))
        (with-temp-buffer
          (insert-file-contents file)
          (goto-char (point-min))
          ;; The optional backslashes catch the name quoted INSIDE a
          ;; docstring, which is where ordo.el's stale example lived.
          (while (re-search-forward "\\\\?\"dotfiles\\\\?\"\\|--scope +dotfiles" nil t)
            (push (format "%s:%d" (file-relative-name file acl-root)
                          (line-number-at-pos))
                  offenders)))))
    (should (equal offenders '()))))

(provide 'test-ordo-collections)
;;; test-ordo-collections.el ends here
