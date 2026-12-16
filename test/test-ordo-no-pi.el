;;; test-ordo-no-pi.el --- no live file names a pi program or path -*- lexical-binding: t; -*-
;;
;; pi was ordo's default backend and the owner of three indexed skill trees.
;; The commit that made the native provider the default removed all of it, and
;; this suite pins the absence: a docstring example or a default can put pi
;; back -- as `ordo-session-backends', a collection row, or a `pi-bolt' command
;; -- with every other suite still green.  Deletions rot back in through a
;; stray default or a stale example far more easily than features rot out; see
;; test-ordo-emanix.el and test-ordo-no-back-glue.el for the same pattern.
;;
;; The scan is narrow: it looks for the programs, the package name and the
;; ~/.pi/ path, never for the bare word "pi", which legitimate prose still
;; uses (a native session's own tools are `mcp__crew__...', and comments that
;; explain why ordo exists name pi on purpose).  test-ordo-collections.el
;; asserts the four collection names are gone from the alists it owns; this
;; file covers the backend name and the live ordo*.el and README.org text.
;;; Code:

(require 'ert)
(defvar anp-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path anp-root)
(require 'ordo-session)

(defconst anp-pi-artifacts
  '("pi-bolt" "pi-acp" "pi-subagents" "pi-web-access" "~/.pi/")
  "Program, package and directory names no live file may carry.
A live file that names one makes pi a current participant again, which is
exactly what the deletion was for.")

(ert-deftest anp-the-shipped-backend-is-not-pi ()
  "`ordo-session-backends' ships no pi agent, so no name resolves to it."
  (should-not (assoc "pi" ordo-session-backends))
  (dolist (backend ordo-session-backends)
    (should-not (string-match-p "\\`pi\\(-bolt\\)?\\'"
                                (file-name-nondirectory (cadr backend))))))

(ert-deftest anp-no-live-file-names-a-pi-artifact ()
  "No root ordo*.el and no README.org names a pi program, package or path.
The pattern is narrowed to those literals; `pi' alone is legitimate prose."
  (let ((pattern (regexp-opt anp-pi-artifacts))
        (offenders '()))
    (dolist (file (append (directory-files anp-root t "\\`ordo.*\\.el\\'")
                          (list (expand-file-name "README.org" anp-root))))
      (when (file-regular-p file)
        (with-temp-buffer
          (insert-file-contents file)
          (goto-char (point-min))
          (while (re-search-forward pattern nil t)
            (push (format "%s:%d" (file-relative-name file anp-root)
                          (line-number-at-pos))
                  offenders)))))
    (should (equal offenders '()))))

(provide 'test-ordo-no-pi)
;;; test-ordo-no-pi.el ends here
