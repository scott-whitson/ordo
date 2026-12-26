;;; test-ordo-ui.el --- ordo's copied display libraries -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; Covers ordo-ui, ordo-markdown, ordo-faces, ordo-styles and ordo-shell,
;; which are agent-shell's and shell-maker's code under ordo's names.

;;; Code:

(require 'ert)
(require 'cl-lib)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-ui)
(require 'ordo-markdown)
(require 'ordo-faces)
(require 'ordo-styles)
(require 'ordo-shell)

(defconst atui--root
  (expand-file-name ".." (file-name-directory (or load-file-name buffer-file-name))))

(ert-deftest atui-fragment-roundtrip ()
  "A fragment collapses and expands, hiding and showing its body."
  (with-temp-buffer
    (let ((inhibit-read-only t))
      (ordo-ui-update-fragment
       (ordo-ui-make-fragment-model :namespace-id "1" :block-id "b"
                                   :label-left "Label" :body "the body text")
       :expanded t)
      (goto-char (point-min))
      (search-forward "the body text")
      (should-not (invisible-p (match-beginning 0)))
      (goto-char (point-min))
      (search-forward "Label")
      (ordo-ui-toggle-fragment)
      (goto-char (point-min))
      (search-forward "the body text")
      (should (invisible-p (match-beginning 0)))
      (goto-char (point-min))
      (search-forward "Label")
      (ordo-ui-toggle-fragment)
      (goto-char (point-min))
      (search-forward "the body text")
      (should-not (invisible-p (match-beginning 0))))))

(ert-deftest atui-no-symbol-collision ()
  "The five copied files define no symbol another ordo*.el or Emacs defines."
  (let* ((five '("ordo-ui" "ordo-markdown" "ordo-faces" "ordo-styles" "ordo-shell"))
         (others (cl-remove-if
                  (lambda (f) (member (file-name-base f) five))
                  (directory-files atui--root t "\\`ordo.*\\.el\\'")))
         (expr (format "(let (before)
  (dolist (f '%S) (load f nil t))
  (dolist (e load-history)
    (when (and (stringp (car e))
               (not (string-match-p \"/ordo-\\\\(ui\\\\|markdown\\\\|faces\\\\|styles\\\\|shell\\\\)\\\\.el\" (car e))))
      (dolist (x (cdr e))
        (let ((s (if (consp x) (and (not (memq (car x) '(provide require))) (cdr x)) x)))
          (when (and s (symbolp s)) (push s before))))))
  (let ((seen (make-hash-table :test 'eq)) dup)
    (dolist (s before) (puthash s t seen))
    (dolist (n '%S) (load (expand-file-name n \"%s\") nil t))
    (dolist (e load-history)
      (when (and (stringp (car e))
                 (string-match-p \"/ordo-\\\\(ui\\\\|markdown\\\\|faces\\\\|styles\\\\|shell\\\\)\\\\.el\" (car e)))
        (dolist (x (cdr e))
          (let ((s (if (consp x) (and (not (memq (car x) '(provide require))) (cdr x)) x)))
            (when (and s (symbolp s) (gethash s seen)) (push s dup))))))
    (princ (format \"%%S\" (delete-dups dup)))))"
                       others five atui--root))
         (out (with-temp-buffer
                (call-process (expand-file-name invocation-name invocation-directory)
                              nil '(t nil) nil "-Q" "-batch" "-L" atui--root
                              "--eval" "(progn (require 'package) (package-initialize))"
                              "--eval" expr)
                (buffer-string))))
    (should (equal out "nil"))))

(ert-deftest ordo-ui/fence-language-resolves-only-to-a-major-mode ()
  "A fence's language is agent text, and the mode it names is called."
  (dolist (lang '("server" "desktop-save" "global-auto-revert" "auto-fill"
                  "read-only" "normal" "view" "whitespace" "hs-minor"))
    (should-not (ordo-markdown--resolve-lang-mode lang)))
  (should (eq (ordo-markdown--resolve-lang-mode "python") 'python-mode))
  (should (eq (ordo-markdown--resolve-lang-mode "emacs-lisp") 'emacs-lisp-mode))
  (should (eq (ordo-markdown--resolve-lang-mode " ELisp ") 'emacs-lisp-mode))
  (should (eq (ordo-markdown--resolve-lang-mode "sh") 'sh-mode))
  ;; These have no parent mode, which is how a careless test of the
  ;; parent alone would lose them.
  (dolist (lang '("diff" "text" "prog" "conf" "fundamental"))
    (should (ordo-markdown--resolve-lang-mode lang)))
  (when (fboundp 'nix-mode)
    (should (eq (ordo-markdown--resolve-lang-mode "nix") 'nix-mode)))
  (should-not (ordo-markdown--resolve-lang-mode "no-such-language"))
  (should-not (ordo-markdown--resolve-lang-mode " ")))

(ert-deftest ordo-ui/fence-with-a-minor-mode-name-turns-nothing-on ()
  "The refused language leaves the code as it was and calls no mode."
  (let ((called nil))
    (cl-letf (((symbol-function 'auto-fill-mode) (lambda (&rest _) (setq called t))))
      (should (equal (ordo-markdown--highlight-code "x = 1" "auto-fill") "x = 1"))
      (should-not called)))
  (should (equal (ordo-markdown--highlight-code "x = 1" "no-such-language") "x = 1"))
  (should (equal (substring-no-properties (ordo-markdown--highlight-code "x = 1" "python"))
                 "x = 1")))

;;;; Remote names in agent text

(defmacro atui--with-remote-handler (touched &rest body)
  "Run BODY with a stand-in handler for /mdremote: names.
TOUCHED collects every operation it is asked for but `file-remote-p'."
  (declare (indent 1))
  `(let* ((,touched nil)
          (file-name-handler-alist
           (list (cons "\\`/mdremote:"
                       (lambda (op &rest args)
                         (if (eq op 'file-remote-p)
                             "/mdremote:h:"
                           (push op ,touched)
                           (let ((file-name-handler-alist nil)) (apply op args))))))))
     ,@body
     ;; Expanding or probing a remote name runs its handler, which for a
     ;; real remote method can open the connection.
     (should-not ,touched)))

(ert-deftest ordo-ui/a-remote-image-is-not-looked-at-when-rendering ()
  "An image url is agent text, and rendering it takes no action from the user."
  (let ((default-directory "/tmp/"))
    (atui--with-remote-handler touched
      (dolist (url '("/mdremote:h:/x.png" "file:///mdremote:h:/x.png"
                     "file:/mdremote:h:/x.png" "/x/../mdremote:h:/x.png"
                     "../mdremote:h:/x.png"))
        ;; Nil is what a missing image resolves to, so it reads as one.
        (should-not (ordo-markdown--resolve-image-url url :allow-bare-relative t))
        ;; Both renderers go through the resolver; a batch run has no
        ;; graphic display, so only the handler's record says anything.
        (dolist (text (list (format "![a](%s)" url) url))
          (with-temp-buffer
            (insert text)
            (ordo-markdown--replace-images)
            (ordo-markdown--replace-image-file-paths)))))))

(ert-deftest ordo-ui/a-remote-link-is-refused-when-followed ()
  "A link target is agent text; following it must not open a connection."
  (let ((default-directory "/tmp/")
        (opened nil))
    (cl-letf (((symbol-function 'browse-url) (lambda (&rest args) (push args opened)))
              (ordo-markdown-open-file-function (lambda (path) (push path opened) nil)))
      (atui--with-remote-handler touched
        ;; The encoded and `localhost' ones are not local links to the
        ;; parser, and `browse-url' would decode them and visit the file.
        (dolist (url '("/mdremote:h:/y" "file:///mdremote:h:/y" "/mdremote:h:/y#L3"
                       "/x/../mdremote:h:/y" "../mdremote:h:/y"
                       "file:///%6ddremote:h:/y" "file://localhost/mdremote:h:/y"
                       "file:///x/..%2Fmdremote:h:/y"))
          (let ((err (should-error (ordo-markdown--open-link url) :type 'user-error)))
            (should (string-search "mdremote:h:/y" (cadr err)))))
        (should-not opened)))))

(ert-deftest ordo-ui/a-remote-default-directory-does-not-stop-rendering ()
  "A chat's `default-directory' is its project, which nothing keeps local."
  (atui--with-remote-handler touched
    (with-temp-buffer
      (setq default-directory "/mdremote:h:/proj/")
      (insert "Meeting at 12:30, see notes.md:4 and ![a](logo.png)")
      (ordo-markdown--linkify-file-references)
      (ordo-markdown--replace-images)
      (should-not (ordo-markdown--parse-local-link "notes.md:4")))))

(provide 'test-ordo-ui)
;;; test-ordo-ui.el ends here
