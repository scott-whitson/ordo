;;; ordo-search-ui.el --- search surfaces for ordo -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Two surfaces onto `ordo-search-documents', because the two speeds
;; retrieval offers deserve different rooms.  The minibuffer source
;; (below, and only when consult is installed) is for the 46 ms keyword
;; arm: type, narrow, jump.  The results buffer is for the 150 ms hybrid:
;; somewhere to stand and read, with every passage reachable.
;;
;; consult is an optional dependency.  Everything in this file that does
;; not mention consult works without it.

;;; Code:

(require 'cl-lib)
(require 'ordo-search)
(require 'ordo-scope)
(require 'ordo-source)

(defconst ordo-search-results-buffer-name "*ordo-search*"
  "Buffer `ordo-search-render' renders into.")

(defvar-local ordo-search--query nil
  "The query this results buffer last rendered.")

(defvar-local ordo-search--scope nil
  "The scope this results buffer last rendered.")

(defvar-local ordo-search--docs nil
  "The document list this results buffer last rendered.
`ordo-search-render' sets this to the exact list it just rendered, so
`ordo-search-toggle-passages' can splice one expanded document back in
without discarding the rest -- see that function's commentary.")

(defvar ordo-results-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'ordo-search-visit)
    (define-key map (kbd "TAB") #'ordo-search-toggle-passages)
    (define-key map (kbd "g") #'ordo-search-refresh)
    (define-key map (kbd "s") #'ordo-search-change-scope)
    (define-key map (kbd "n") #'next-line)
    (define-key map (kbd "p") #'previous-line)
    map)
  "Keymap for `ordo-results-mode'.")

(define-derived-mode ordo-results-mode special-mode "ordo-search"
  "Major mode for ordo search results.
Each document line carries its plist on the `ordo-document' text
property; every command here reads that rather than re-parsing the
buffer."
  (setq truncate-lines t))

(defun ordo-search--document-at-point ()
  "Return the document plist at point, or signal."
  (or (get-text-property (point) 'ordo-document)
      (user-error "ordo-search: No document on this line")))

(defun ordo-search--passage-locator (doc p)
  "Return a \"path:line\" locator string for passage P of DOC, or nil.

Only a \"file\" document has a `:path' at all -- `info', `nix-option'
and `hm-option' sources do not, which on a typical corpus is 37,780 of
38,437 sources.  Formatting `(or (plist-get doc :path) \"\")'
unconditionally rendered a bare \":1\" or \":\" for every one of them: a
locator built entirely out of punctuation, pointing at nothing.  Nil
here means \"this passage has no locator\", not \"an empty one\" --
`ordo-search--insert-document' omits the prefix rather than printing it
with nothing on either side."
  (when-let* ((path (plist-get doc :path)))
    (format "%s:%s" path (or (plist-get p :line-start) ""))))

(defun ordo-search--insert-document (doc)
  "Insert one line for DOC, plus its passages, propertised with DOC."
  (let ((start (point))
        (label (ordo-source-label doc)))
    (insert (format "%s  %s\n"
                    label
                    (if (> (plist-get doc :chunk-count) 1)
                        (format "(%d matches)" (plist-get doc :chunk-count))
                      "(1 match)")))
    (dolist (p (plist-get doc :passages))
      (let ((locator (ordo-search--passage-locator doc p)))
        (insert (format "    %s%s\n"
                        (if locator (concat locator "  ") "")
                        (string-trim
                         (replace-regexp-in-string
                          "[ \t\n]+" " " (or (plist-get p :chunk) "")))))))
    (insert "\n")
    (put-text-property start (point) 'ordo-document doc)))

(defun ordo-search-render (docs query scope)
  "Render DOCS, found for QUERY in SCOPE, into the results buffer.
Records DOCS on the buffer-local `ordo-search--docs' as it renders
them, so `ordo-search-toggle-passages' has the exact list it is
looking at to splice into rather than having to reconstruct it."
  (with-current-buffer (get-buffer-create ordo-search-results-buffer-name)
    (let ((inhibit-read-only t))
      (erase-buffer)
      (ordo-results-mode)
      (setq ordo-search--query query
            ordo-search--scope scope
            ordo-search--docs docs)
      (insert (format "ordo search: %s\n%d document%s  ·  %s\n\n"
                      query
                      (length docs)
                      (if (= (length docs) 1) "" "s")
                      (ordo-scope-describe scope)))
      (if (null docs)
          (insert "No documents matched.\n")
        (dolist (doc docs) (ordo-search--insert-document doc)))
      (goto-char (point-min)))
    (current-buffer)))

;;;###autoload
(defun ordo-search-show (query &optional scope)
  "Search for QUERY in SCOPE and show the results buffer."
  (interactive "sordo search: ")
  (let ((scope (ordo-scope-normalize scope)))
    (ordo-search-render (ordo-search-documents query scope) query scope)
    (display-buffer ordo-search-results-buffer-name)))

(defun ordo-search--document-link (doc)
  "Return an org link string for DOC, targeting its best-matched line.
`ordo-source-link' defaults to line 1 when given no LINE, which is
wrong for a \"file\" result: the passage that actually matched is
almost never the first line of the file.  DOC's first passage is its
best-scoring chunk (`ordo-rollup' keeps passages best-first), so its
`:line-start' is passed through as LINE.  A document with no passages,
or whose first passage carries no `:line-start', falls back to
`ordo-source-link's own one-argument form rather than passing a nil
LINE through -- `ordo-source-link's \"file\" branch does `(or line 1)'
so this fallback only matters for readability, not correctness, but a
nil arms-length LINE reads as a mistake even where it happens to work.
LINE is ignored by `ordo-source-link' for every other kind, so passing
it through for those too is harmless."
  (let ((line (plist-get (car (plist-get doc :passages)) :line-start)))
    (if line (ordo-source-link doc line) (ordo-source-link doc))))

(defun ordo-search-visit ()
  "Visit the document at point, jumping to its best-matched line."
  (interactive)
  (let ((doc (ordo-search--document-at-point)))
    (org-link-open-from-string (ordo-search--document-link doc))))

(defun ordo-search--splice-document (docs full)
  "Return DOCS with the entry matching FULL's `:source-id' replaced by FULL.
Every other document is returned unchanged, in its original position --
this is the piece the brief's version skipped, mapping over a
one-element list and discarding the rest of the result set instead of
splicing into it.  If no entry in DOCS matches FULL's `:source-id',
DOCS is returned unchanged."
  (let ((sid (plist-get full :source-id)))
    (mapcar (lambda (d) (if (equal (plist-get d :source-id) sid) full d))
            docs)))

(defun ordo-search--rerender-preserving-point (docs)
  "Re-render DOCS into the results buffer, keeping point on its document.
Reads the `:source-id' at point before re-rendering and searches for
that same source id afterwards, so an expand-in-place command does not
throw the reader back to the top of the buffer."
  (let ((sid (plist-get (ordo-search--document-at-point) :source-id)))
    (ordo-search-render docs ordo-search--query ordo-search--scope)
    (let ((pos (point-min)))
      (catch 'found
        (while (setq pos (next-single-property-change pos 'ordo-document))
          (when (equal (plist-get (get-text-property pos 'ordo-document) :source-id) sid)
            (goto-char pos)
            (throw 'found t)))))))

(defun ordo-search-toggle-passages ()
  "Expand the document at point to all of its matching chunks.
Re-queries with `ordo-rollup-passages' bound high enough to return
every chunk, then splices the expanded document into
`ordo-search--docs' at its existing position via
`ordo-search--splice-document' -- every other document on the buffer
is left untouched, unlike the version this replaces, which rendered
`(list full)' and so discarded every other result on the very first
TAB.  If the re-query no longer finds a matching document (the corpus
changed underneath), the buffer is left exactly as it was rather than
erroring or blanking it."
  (interactive)
  (let* ((doc (ordo-search--document-at-point))
         (ordo-rollup-passages most-positive-fixnum)
         (full (cl-find (plist-get doc :source-id)
                        (ordo-search-documents ordo-search--query
                                              ordo-search--scope)
                        :key (lambda (d) (plist-get d :source-id)))))
    (when full
      (ordo-search--rerender-preserving-point
       (ordo-search--splice-document ordo-search--docs full)))))

(defun ordo-search-refresh ()
  "Re-run this buffer's query."
  (interactive)
  (unless ordo-search--query (user-error "ordo-search: Nothing to refresh"))
  (ordo-search-show ordo-search--query ordo-search--scope))

(defun ordo-search-change-scope ()
  "Re-run this buffer's query at a scope chosen from `ordo-scope-presets'."
  (interactive)
  (unless ordo-search--query (user-error "ordo-search: Nothing to re-scope"))
  (let* ((name (completing-read "scope: " (mapcar #'car ordo-scope-presets) nil t))
         (scope (alist-get name ordo-scope-presets nil nil #'equal)))
    (ordo-search-show ordo-search--query scope)))

(defun ordo-search--annotate (doc)
  "Return the annotation suffix for DOC."
  (format "  %s%s"
          (if (> (plist-get doc :chunk-count) 1)
              (format "%d matches" (plist-get doc :chunk-count))
            "1 match")
          (if (plist-get doc :kind)
              (format " · %s" (plist-get doc :kind))
            "")))

(defun ordo-search--stage-annotation (cand)
  "Return the marginalia annotation for CAND: which arm actually found it.

The spec calls for the active stage to be \"visible in the marginalia
annotation\" -- this is that surface.  Reads the `ordo-search-arm' text
property `ordo-search--candidates' propertizes each candidate with, so
it says `keyword' while the fast BM25-only paint is on screen and
`fused' once `ordo-search--two-stage's flush-then-replace has landed
the hybrid's own ranking (see that function's commentary for why the
replacement, not an append, is what makes the fused arm's order the
one that survives)."
  (when-let* ((arm (get-text-property 0 'ordo-search-arm cand)))
    (format "  %s" (symbol-name arm))))

(defun ordo-search--candidates (query scope arm)
  "Return propertised candidate strings for QUERY in SCOPE using ARM.

Returns nil for a blank QUERY: consult calls a dynamic source on every
keystroke including the first empty one, and that must not become a
full-corpus query.

Never signals.  A failure here is most often an unreachable embedding
endpoint on the hybrid arm, and the correct response is to fall back to
the keyword arm rather than throw the user out of the minibuffer.

Each candidate carries the arm that *actually* produced it on its
`ordo-search-arm' text property -- not necessarily the ARM requested,
since a dead embedding endpoint falls back to the keyword arm's
results, and tagging that fallback `fused' would claim a re-rank in the
marginalia annotation (`ordo-search--stage-annotation') that never
happened."
  (if (string-empty-p (string-trim (or query "")))
      nil
    (let* ((actual-arm (or arm 'fused))
           (docs (condition-case _
                     (ordo-search-documents query scope arm)
                   (error
                    (unless (eq arm 'keyword)
                      (setq actual-arm 'keyword)
                      (condition-case _
                          (ordo-search-documents query scope 'keyword)
                        (error nil)))))))
      (mapcar (lambda (doc)
                (propertize (concat (ordo-source-label doc)
                                    (ordo-search--annotate doc))
                            'ordo-document doc
                            'ordo-search-arm actual-arm))
              docs))))

(defun ordo-search--two-stage (input scope callback)
  "Compute two-stage candidates for INPUT in SCOPE, calling CALLBACK.

Calls CALLBACK once with the keyword arm's candidates -- the fast,
~50ms first paint that needs no embedding call -- then, still within
this same invocation, `flush' to clear that paint, then once more with
the fused arm's full, independently-ranked result set.

An earlier version sent only the fused documents the keyword arm had
missed, appended after the first paint, because the sink this feeds
\(`consult--async-dynamic') only clears its display on the FIRST
callback and APPENDS on every later one.  That kept BM25's order frozen
for every document it found and let the fused arm only order the tail
-- which discarded exactly the re-ranking this whole hybrid exists to
provide.  `consult--async-dynamic' passes a non-nil callback argument
straight to the sink as an action (see its `compute' closure around
`(funcall sink response)'), and the sink's action protocol
\(`consult--async-sink') treats the symbol `flush' as \"clear the
candidate list\" -- so calling CALLBACK with `flush' between the two
result sets clears the first paint before the second one lands, and
the fused arm's own order survives untouched. Verified against a real
`consult--dynamic-collection' pipeline (`consult--async-wrap' plus
`consult--async-sink') in a throwaway daemon: the resulting candidate
order after keyword-then-flush-then-fused was byte-for-byte the order
`ordo-search-documents' returns for the fused arm alone, where the
previous append-only version was not.

No dedupe is needed on the second call now that it replaces rather
than appends -- every duplicate the fused arm and the keyword arm
share is exactly one entry in the fused arm's own ranked list.

Never calls CALLBACK after returning, matching the contract
`consult--async-dynamic' documents for its FUN argument. Never signals:
`ordo-search--candidates' already fails soft per arm, so a dead
embedding endpoint here still delivers the keyword-arm callback, then
`flush', then whatever `ordo-search--candidates' falls back to for a
failed fused arm -- which is the same keyword-arm query again, so the
display ends up back where it started rather than blanked."
  (funcall callback (ordo-search--candidates input scope 'keyword))
  (funcall callback 'flush)
  (funcall callback (ordo-search--candidates input scope nil)))

(when (require 'consult nil t)

  (declare-function consult--read "consult")
  (declare-function consult--dynamic-collection "consult")
  ;; `ordo-search--consult-lookup' and `ordo-search-to-buffer' are both
  ;; defined further down in this very `when' block, but the byte
  ;; compiler does not track defuns nested inside a runtime conditional
  ;; for forward-reference purposes -- each would otherwise be flagged
  ;; "not known to be defined" despite being defined right here.
  (declare-function ordo-search--consult-lookup nil)
  (declare-function ordo-search-to-buffer nil)

  (defvar ordo-search--session-scope nil
    "Scope of the in-flight `ordo-search' minibuffer session.

Plain `defvar', deliberately distinct from the Task 5 buffer-locals
\(`ordo-search--query', `ordo-search--scope', `ordo-search--docs'\), which
belong to the results buffer and must not be redeclared here.  `ordo-search'
lets this dynamically for the extent of its `consult--read' call so that
`ordo-search-to-buffer', invoked from that session's minibuffer keymap,
can read the session's scope without threading it through consult's own
API.")

  (defun ordo-search--consult-lookup (selected candidates &rest _)
    "Return the document plist behind SELECTED among CANDIDATES."
    (when-let* ((match (car (member selected candidates))))
      (get-text-property 0 'ordo-document match)))

  (defun ordo-search-to-buffer ()
    "Send the current `ordo-search' minibuffer query to the results buffer.

Reads the minibuffer's current input, exits the minibuffer, and then
calls `ordo-search-show' with that input and the session's scope
\(`ordo-search--session-scope'\).

Deliberately re-queries rather than trying to extract consult's live
candidate list: re-querying is simpler, cannot desync from whatever
consult happens to be holding, and always hands the buffer the full
hybrid result set regardless of which arm the minibuffer was displaying
when M-RET was pressed.  Do not \"optimise\" this into reusing whatever
candidates are already on screen.

`exit-minibuffer' throws immediately, so the call to `ordo-search-show'
is scheduled with `run-at-time' rather than placed after it in this
function's body -- code after `exit-minibuffer' in the same command
does not run."
    (interactive)
    (let ((query (minibuffer-contents-no-properties))
          (scope ordo-search--session-scope))
      (run-at-time 0 nil #'ordo-search-show query scope)
      (exit-minibuffer)))

  (defvar ordo-search--session-keymap
    (let ((map (make-sparse-keymap)))
      (define-key map (kbd "M-RET") #'ordo-search-to-buffer)
      map)
    "Keymap for the `ordo-search' minibuffer session.
Passed as consult's `:keymap', which composes it on top of the ambient
minibuffer map rather than replacing it -- see `consult--setup-keymap'.")

  ;; Deliberately no `;;;###autoload' cookie here. Cookie extraction is
  ;; line-based and does not track that this defun is nested inside `(when
  ;; (require 'consult nil t) ...)': a cookie on this line would generate
  ;; an unconditional autoload, so `M-x ordo-search' would appear in
  ;; completion, load this file, and only then fail as undefined on a
  ;; machine without consult installed.
  (defun ordo-search (&optional scope)
    "Search ordo's documents from the minibuffer.

Paints the keyword arm's results first -- no embedding call, tens of
milliseconds -- then the same invocation replaces that paint with the
fused arm's own, independently-ranked result set, per
`ordo-search--two-stage'.  The replacement is a real re-rank, not just
an appended tail: the fused arm's ordering governs the whole list, BM25
hits included, rather than freezing BM25's order for what it already
found.  There is no idle delay to tune: `consult--async-dynamic' wraps
the computation in `while-no-input' and restarts it after
`consult-async-input-debounce' if a keystroke interrupts it, which is
what makes a still-typing user see the keyword arm and a paused one see
the sharpened result, without this command hand-rolling the same thing
on top.  Nothing is computed for the first
`consult-async-min-input' (3, by default) characters typed -- that is
consult's own standard behaviour, not a bug here.  \\<minibuffer-local-map>
\\[exit-minibuffer] visits the document; \\<ordo-search--session-keymap>
\\[ordo-search-to-buffer] sends the whole result set to the results
buffer."
    (interactive)
    (let* ((scope (ordo-scope-normalize scope))
           (ordo-search--session-scope scope)
           (doc (consult--read
                 (consult--dynamic-collection
                  (lambda (input callback)
                    (ordo-search--two-stage input scope callback)))
                 :prompt "ordo search: "
                 :lookup #'ordo-search--consult-lookup
                 :sort nil
                 :require-match t
                 :keymap ordo-search--session-keymap
                 :category 'ordo-document
                 :annotate #'ordo-search--stage-annotation)))
      (when doc
        (org-link-open-from-string (ordo-search--document-link doc))))))

(provide 'ordo-search-ui)
;;; ordo-search-ui.el ends here
