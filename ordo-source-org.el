;;; ordo-source-org.el --- org-roam nodes as chunks -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:
;; Upstream indexed .org files as flat text, discarding ids, titles and
;; structure -- so an answer could never cite a node.  ordo indexes by NODE:
;; a file with an ID property is one node, and every heading with an ID is
;; another, scoped to its own subtree.
;;
;; Nodes are parsed with `org-entry-get'/`org-map-entries', not
;; `org-roam-db', so the chunker works on any org tree and the tests need
;; no database.  Fixtures are read via `insert-file-contents' into a temp
;; buffer, which leaves `buffer-file-name' nil -- `org-map-entries' SCOPE
;; `file' silently visits zero entries in that case, since it resolves
;; that scope to `(list buffer-file-name)'.  SCOPE nil ("the current
;; buffer, respecting the restriction if any") is used instead, and is
;; correct here because the buffer is freshly widened.
;;
;; The directory walk never descends into a dot-directory (.git,
;; .stversions, and anything of that shape).  Syncthing keeps stale
;; historical copies of every note under .stversions, some of them still
;; carrying their live original's :ID: -- walked in unfiltered, those
;; duplicate ids make `[[id:...]]' citations ambiguous, which is exactly
;; the capability this file exists to deliver.
;;
;; A file's id may also appear as a `#+id:' KEYWORD, and ordo reads that
;; as a fallback.  The keyword is not an org-property, so
;; `org-entry-get' never returns it; a tree that carries only the
;; keyword therefore indexed as nothing at all, silently -- 22 files in
;; this machine's notes tree were in exactly that state, including every
;; page of a published website whose template prints the id from
;; `#+id:' into the page footer, which is why the keyword is there and
;; why it is stable enough to cite by.  The property drawer remains the
;; real thing: when both are present the drawer wins, because a drawer
;; is what org itself resolves `[[id:...]]' links against.
;;; Code:

(require 'org)
(require 'org-element)
(require 'subr-x)
(require 'ordo-chunk) ; ordo-chunk-text, for oversized nodes -- see ordo--org-node-chunks
(require 'ordo-source-file) ; ordo-file-hash, so a node carries its file's hash

(defun ordo--org-file-keyword (key)
  "Return the value of #+KEY in the current buffer, or nil."
  (save-excursion
    (goto-char (point-min))
    (when (re-search-forward (format "^#\\+%s:[ \t]*\\(.*\\)$" (regexp-quote key)) nil t)
      (string-trim (match-string-no-properties 1)))))

(defun ordo--org-filetags ()
  "Return #+filetags of the current buffer as a list of strings."
  (let ((raw (ordo--org-file-keyword "filetags")))
    (and raw (split-string raw ":" t))))

(defun ordo--org-header-keyword (key)
  "Return file-level #+KEY from the header region, or nil.

The header is everything before the first headline.  A match inside a
source, example or export block does not count either: `org-mode' reads
such a line as block CONTENT, not as a keyword, so a note that documents
the `#+id:' syntax would otherwise lend the file an id it does not have
-- and a fabricated id is a citation target that resolves to nothing.

`ordo--org-file-keyword' is deliberately left naive: it also serves
`title' and `filetags', where a stricter read would change the titles of
notes that are already indexed."
  (save-restriction
    (save-excursion
      (goto-char (point-min))
      (when (re-search-forward "^\\*+ " nil t)
        (narrow-to-region (point-min) (match-beginning 0)))
      ;; Point is past the new point-max after narrowing -- the headline
      ;; match ended there -- so it must be reset before searching, or the
      ;; keyword search starts at the end of the restriction and finds
      ;; nothing.  (This is the bug the suite caught when the narrowing was
      ;; first added; the naive `ordo--org-file-keyword' never had it because
      ;; it does its own `goto-char'.)
      (goto-char (point-min))
      (let ((pattern (format "^#\\+%s:[ \t]*\\(.*\\)$" (regexp-quote key)))
            value)
        (while (and (not value) (re-search-forward pattern nil t))
          (unless (org-in-block-p '("src" "example" "export" "comment" "verse"))
            (setq value (string-trim (match-string-no-properties 1)))))
        value))))

(defun ordo--org-file-id ()
  "Return the current buffer's file-level org id, or nil.
The `:ID:' property drawer is the real id and wins when present.  The
`#+id:' keyword is accepted as a fallback for trees that carry the id
that way -- see this file's Commentary.  An empty or whitespace-only
value is treated as no id rather than indexed as one, so a stub keyword
left behind by a template cannot put an empty string in a citation."
  (let ((drawer (org-entry-get (point-min) "ID"))
        (keyword (ordo--org-header-keyword "id")))
    (or (and (stringp drawer)
             (not (string-empty-p (string-trim drawer)))
             (string-trim drawer))
        (and keyword (not (string-empty-p keyword)) keyword))))

(defun ordo--org-node-chunks (text)
  "Return TEXT as a list of chunk plists, splitting it if it is oversized.
`ordo-chunk-text' (ordo-chunk.el) keeps a small node -- the overwhelming
majority -- as exactly one chunk, and only splits on paragraph
boundaries once TEXT exceeds `ordo-chunk-size-ceiling'.  This matters
for org-roam nodes specifically: live notes as large as 436 KB have
been seen as a single node, and `nomic-embed-text' truncates far below
that, so the one chunk ordo used to emit for an oversized node embedded
a vector describing only a couple of percent of its actual content."
  (ordo-chunk-text text))

(defun ordo--org-file-node (path)
  "Return the file-level node plist for PATH, or nil if it has no id.
The id comes from `ordo--org-file-id', so either the `:ID:' drawer or the
`#+id:' keyword qualifies; a file with neither produces no node."
  (save-excursion
    (goto-char (point-min))
    (let ((id (ordo--org-file-id)))
      (when id
        (let ((text (buffer-substring-no-properties (point-min) (point-max))))
          (list :kind "org-node" :org-id id :path path
                :title (or (ordo--org-file-keyword "title")
                           (file-name-base path))
                :tags (ordo--org-filetags)
                :hash (ordo-file-hash path)
                :mtime (truncate (float-time
                                  (file-attribute-modification-time
                                   (file-attributes path))))
                :text text
                :chunks (ordo--org-node-chunks text)))))))

(defun ordo--org-heading-nodes (path)
  "Return node plists for every ID-carrying heading in the current buffer.
PATH is the file the buffer holds, hashed into each node."
  (let ((hash (ordo-file-hash path))
        nodes)
    (org-map-entries
     (lambda ()
       (let ((id (org-entry-get (point) "ID")))
         (when id
           (let ((text (save-restriction
                         (org-narrow-to-subtree)
                         (buffer-substring-no-properties (point-min) (point-max)))))
             (push (list :kind "org-node" :org-id id :path path
                         :title (org-get-heading t t t t)
                         :tags (org-get-tags)
                         ;; The FILE's hash, deliberately, not the node's:
                         ;; `ordo-file-changed-p' then works identically for
                         ;; org nodes and plain files, and one staleness rule
                         ;; beats two. A file edit marks all its nodes stale,
                         ;; which is correct -- any of them may have moved.
                         :hash hash
                         :mtime (truncate (float-time
                                           (file-attribute-modification-time
                                            (file-attributes path))))
                         :text text
                         :chunks (ordo--org-node-chunks text))
                   nodes)))))
     nil nil)
    (nreverse nodes)))

(defun ordo--org-not-dotdir-p (dir)
  "Return non-nil unless DIR is a dot-directory such as .git or .stversions.
Used as `directory-files-recursively''s descend predicate so state that
a tool hides in a dot-directory -- Syncthing's .stversions, .git, and
anything of that shape -- is never walked into, whatever its name is."
  (not (string-prefix-p "." (file-name-nondirectory (directory-file-name dir)))))

(defun ordo-org-nodes-in-file (path)
  "Return node plists for the single org file PATH.
Factored out of `ordo-org-nodes' so re-indexing one saved file parses it
exactly as a full walk does."
  (with-temp-buffer
    (insert-file-contents path)
    ;; `delay-mode-hooks': this buffer exists to be parsed.  Without it
    ;; every indexed file, and every file the freshness probe opens, ran
    ;; the operator's `org-mode-hook', `text-mode-hook' and
    ;; `after-change-major-mode-hook' -- org-roam, flyspell, whatever
    ;; they hold -- thousands of times a reindex, some of them prompting.
    (let ((org-inhibit-startup t))
      (delay-mode-hooks (org-mode)))
    (append (delq nil (list (ordo--org-file-node path)))
            (ordo--org-heading-nodes path))))

(defun ordo-org-files (directory)
  "Return every org file under DIRECTORY that `ordo-org-nodes' can parse.
Dot-directories (.git, .stversions, and the like) are never descended
into.  Split out so the asynchronous reindex, the census and the
freshness check enumerate exactly the files the walk does without
parsing any of them."
  (directory-files-recursively directory "\\.org\\'" nil #'ordo--org-not-dotdir-p))

(defun ordo-org-nodes (directory)
  "Return node plists for every org file under DIRECTORY.
Dot-directories (.git, .stversions, and the like) are never descended
into, so a stale or hidden copy of a note never shadows or duplicates
its live :org-id."
  (let (out)
    (dolist (path (ordo-org-files directory))
      (setq out (nconc out (ordo-org-nodes-in-file path))))
    out))

(provide 'ordo-source-org)
;;; ordo-source-org.el ends here
