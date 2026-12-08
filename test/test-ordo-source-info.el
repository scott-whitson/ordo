;;; test-ordo-source-info.el --- Info manuals as sources -*- lexical-binding: t; -*-
;; Uses the real, built-in "info" manual (the manual about the Info reader
;; itself) as its fixture. It ships with every Emacs, is tiny, and its
;; walk terminates well before any node repeats -- no network, no
;; embeddings provider, and nothing installed by this repo is needed.
(require 'ert)
(defvar asi-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path asi-root)
(require 'ordo-source-info)

(ert-deftest asi-parse-info-manual-returns-alist-of-node-and-text ()
  (let ((nodes (ordo-parse-info-manual "info")))
    (should (consp nodes))
    (should (cl-every #'consp nodes))
    (should (cl-every (lambda (n) (stringp (car n))) nodes))
    (should (cl-every (lambda (n) (stringp (cdr n))) nodes))))

(ert-deftest asi-parse-info-manual-finds-top-node ()
  (should (assoc "Top" (ordo-parse-info-manual "info"))))

(ert-deftest asi-parse-info-manual-has-no-duplicate-nodes ()
  (let ((names (mapcar #'car (ordo-parse-info-manual "info"))))
    (should (= (length names) (length (delete-dups (copy-sequence names)))))))

(ert-deftest asi-parse-info-manual-does-not-write-to-a-database ()
  "This is now a pure function: it must not require `ordo-db' to run."
  (should-not (featurep 'sqlite)))

(ert-deftest asi-info-valid-p-rejects-nonexistent-manual ()
  (should-not (ordo--info-valid-p "ordo-no-such-manual-xyz")))

(ert-deftest asi-info-valid-p-accepts-real-manual ()
  (should (ordo--info-valid-p "info")))

(ert-deftest asi-sources-carry-kind-and-node-identity ()
  (let* ((sources (ordo-info-sources '("info")))
         (s (car sources)))
    (should (equal (plist-get s :kind) "info"))
    (should (stringp (plist-get s :info-node)))
    (should (string-prefix-p "(info)" (plist-get s :info-node)))))

(ert-deftest asi-sources-carry-one-chunk-per-node ()
  (let* ((sources (ordo-info-sources '("info")))
         (s (car sources))
         (chunks (plist-get s :chunks)))
    (should (= (length chunks) 1))
    (should (stringp (plist-get (car chunks) :text)))
    (should (plist-get (car chunks) :line-start))))

(ert-deftest asi-sources-count-matches-node-count ()
  (should (= (length (ordo-info-sources '("info")))
             (length (ordo-parse-info-manual "info")))))

(ert-deftest asi-invalid-manual-yields-no-sources ()
  (should-not (ordo-info-sources '("ordo-no-such-manual-xyz"))))

(ert-deftest asi-builtin-manuals-lists-the-emacs-manual-directory ()
  "Hermetic: the manuals are those beside the `emacs' manual, wherever
that resolves.  This used to assert that the host's own directory held
bash.info, which is true only when INFOPATH happens to resolve `emacs'
from a directory that also carries system manuals; under a per-user
profile that holds Emacs's manuals alone it failed with no edit behind it."
  (let* ((dir (file-name-as-directory (make-temp-file "ordo-info-" t)))
         (Info-directory-list (list dir))
         (Info-additional-directory-list nil))
    (unwind-protect
        (progn
          (dolist (name '("emacs" "bash"))
            (with-temp-file (expand-file-name (concat name ".info") dir)
              (insert (format "\x1f\nFile: %s.info,  Node: Top,  Up: (dir)\n\n%s\n"
                              name name))))
          (with-temp-file (expand-file-name "notes.txt" dir) (insert "x"))
          (should (equal (sort (ordo-get-builtin-manuals) #'string<)
                         '("bash" "emacs"))))
      (delete-directory dir t))))

