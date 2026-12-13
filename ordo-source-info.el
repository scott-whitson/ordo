;;; ordo-source-info.el --- Info manuals as sources -*- lexical-binding: t; -*-
;; Copyright (C) 2024, 2025 Free Software Foundation, Inc.
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Changes:
;; The Info parser is ELISA's, moved here and rewritten: upstream's
;; `ordo-parse-info-manual' opened a database connection and wrote each
;; node's chunks and embeddings directly (and stored the node name in a
;; generic `path' column, so a citation could not be rendered as an
;; [[info:]] link).  It is now a pure function that returns an alist of
;; (NODE . TEXT) for the caller to index -- the SQL it used to run is
;; Task 11's `ordo-index-source' job -- and this file gives each node its
;; own identity via :info-node, which is what an [[info:]] link needs.
;; `ordo--info-valid-p' and `ordo-get-builtin-manuals' are ELISA's, moved
;; here unchanged.

;;; Commentary:
;;
;; The Info manuals on this machine are sources too.  This file parses a
;; manual into its nodes and hands each node to the indexer as an
;; `info-node' source, so a citation can be rendered as an `info:' link.

;;; Code:

(require 'info)

(defun ordo--info-valid-p (name)
  "Return NAME if info is valid."
  (with-temp-buffer
    (ignore-errors
      (info name (current-buffer))
      name)))

(defun ordo-get-builtin-manuals ()
  "Get builtin manual names list."
  (mapcar
   #'file-name-base
   (cl-remove-if-not
    (lambda (s)
      (or (string-suffix-p ".info" s)
	  (string-suffix-p ".info.gz" s)))
    (directory-files (with-temp-buffer
		       (info "emacs" (current-buffer))
		       (file-name-directory Info-current-file))))))

(defun ordo-parse-info-manual (name)
  "Return an alist of (NODE . TEXT) for every node in Info manual NAME.
Walks the manual with `Info-forward-node' starting at its Top node,
capturing each node's full text as a single entry.  Stops when moving
forward signals an error (the manual's end) or would revisit a node
already seen (a manual whose last `Info-forward-node' wraps back to
its start)."
  (with-temp-buffer
    (let (nodes (continue t))
      (ignore-errors
        (info name (current-buffer))
        (while continue
          (let ((node-name Info-current-node))
            (if (assoc node-name nodes)
                (setq continue nil)
              (push (cons node-name
                          (buffer-substring-no-properties (point-min) (point-max)))
                    nodes)
              (condition-case nil
                  (funcall-interactively #'Info-forward-node)
                (error (setq continue nil)))))))
      (nreverse nodes))))

(defun ordo-info-sources (manuals)
  "Return a source plist per node across MANUALS, a list of manual names.
Each plist has :kind, :info-node and :chunks."
  (let (out)
    (dolist (manual manuals)
      (when (ordo--info-valid-p manual)
        (pcase-dolist (`(,node . ,text) (ordo-parse-info-manual manual))
          (push (list :kind "info"
                      :info-node (format "(%s)%s" manual node)
                      :chunks (list (list :text text :line-start 1 :line-end 1)))
                out))))
    (nreverse out)))

(provide 'ordo-source-info)
;;; ordo-source-info.el ends here
