;;; ordo-watch.el --- keep the mutable corpus current -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Re-indexes a source when it changes, so the corpus does not quietly rot
;; between manual reindexes.  Only the MUTABLE kinds are watched -- files and
;; org nodes, roughly 11,000 sources of this ~272,000-chunk corpus.  The rest
;; are derived from a Nix store path or a flake.lock revision and cannot
;; change without that input changing; `ordo-freshness-report' notices when it
;; does.
;;
;; DELIBERATE NON-GOAL: derived collections are never reindexed automatically.
;; The spec asked for "options reindex when the flake.lock hash changes", and
;; that is the wrong shape here. Rebuilding the option collections means
;; embedding 30,174 chunks -- roughly 40 minutes of GPU on this machine --
;; and a NixOS rebuild changes flake.lock routinely. A switch must not
;; silently start a 40-minute background job. ordo reports the staleness and
;; leaves `ordo-reindex-all' to the operator, who knows whether now is a good
;; time.
;;
;; Everything here is bounded on purpose. A save re-indexes exactly one
;; source. The idle sweep does at most `ordo-watch-sweep-batch' sources per
;; tick and remembers where it stopped, because the alternative -- rehashing
;; the whole mutable half (roughly 11,000 paths) and re-embedding whatever
;; moved, in one go, on an idle timer -- is how a background feature becomes
;; the reason someone disables it.

;;; Code:

(require 'ordo)
(require 'ordo-index)

(defcustom ordo-watch-after-save t
  "Whether saving a file re-indexes it when ordo already knows it."
  :type 'boolean :group 'ordo)

(defcustom ordo-watch-idle-seconds 300
  "Idle seconds before the drift sweep runs.  nil disables the sweep."
  :type '(choice (const nil) number) :group 'ordo)

(defcustom ordo-watch-sweep-batch 500
  "Paths examined per idle tick.
Bounded so a tick never becomes a stall, but large enough that a pass
over the mutable half is measured in hours rather than days.  That half
is roughly 11,000 paths of the corpus's ~272,000 chunks, and 25 per
tick -- the default before the corpus widened -- meant about 440 idle
periods, over 36 hours at the 300-second `ordo-watch-idle-seconds'
default.  500 brings a full pass to about 22 periods, under two hours
if Emacs reaches idle on every interval.  Each path costs one
`file-readable-p' and, only when it is readable, one read and one SHA-1
in `ordo-file-changed-p'; a tick is hundreds of cheap I/O operations,
not an embedding run (a changed source is reindexed asynchronously;
see `ordo-watch-async').  It resumes where it left off, so the whole
mutable corpus is covered across several ticks."
  :type 'integer :group 'ordo)

(defcustom ordo-watch-async t
  "Whether the watcher embeds without blocking Emacs.
When non-nil (the default), a save or idle sweep hands each changed
source to `ordo--reindex-async-collection', the same bounded machinery
`M-x ordo-reindex-all' uses: every chunk's embedding goes through
`llm-embedding-async' -- a subprocess request with a callback, never a
blocking wait -- so `after-save-hook' returns before any HTTP
round-trip to the embedding provider.  nil restores the old
synchronous `ordo-index-source' path, where `llm-embedding' blocks
Emacs for one provider round-trip per chunk; that is the path a
non-interactive script, or a test that wants completion before the next
form, should bind."
  :type 'boolean :group 'ordo)

(defvar ordo-watch--sweep-offset 0
  "Where the next idle sweep resumes.")

(defvar ordo-watch--timer nil)

(defun ordo-watch--collection-for (path)
  "Return the collection PATH belongs to, or nil.
A file is ordo's business only if it is inside a directory ordo indexes
AND `ordo-index-plan' actually builds that collection.

Two rules, and this took the first-matching entry of
`ordo-collection-directory-alist' instead of either.

LONGEST match, not first.  `home' is $HOME itself, so its directory is
a string prefix of every other collection's, and a first-match lookup
answered `home' for everything.  The walk, meanwhile, attributes
~/.config/emacs to `emacs', and `ordo--replace-source-chunks' deletes
and reinserts a source's rows under whatever collection it is handed
-- so a file MIGRATED between collections depending on whether the
watcher or the walk wrote last, and a scope on `emacs' intermittently
lost it.  The longest matching root is the one that actually owns the
file, and it is the one the walk uses.

PLANNED collections only, and an unplanned root SHADOWS rather than
falls through.  `ordo-collection-directory-alist' deliberately
configures directories the plan does not build -- `mail' is
$HOME/.mail, and its own docstring says indexing mail must be
something the operator turns on, never something that happens because
a default changed.  Under a first-match lookup every mail file
resolved to `home' and was indexed with the `file' chunker, which is
exactly the thing that was not supposed to happen; under longest-match
alone it still would, because $HOME encloses ~/.mail.  So the longest
matching root is picked FIRST, from every CONFIGURED collection, and
only then asked whether the plan builds it.  Configuring a directory
and leaving it out of the plan therefore means \"never index this\",
which is what it reads as.

`ordo-watch--chunker-for' has the same exposure and is what answers the
planned question here, so the two cannot disagree."
  (let ((path (expand-file-name path))
        (best nil)
        (best-length -1))
    (dolist (cell ordo-collection-directory-alist)
      (let* ((dir (file-name-as-directory (expand-file-name (ordo-collection-resolve-directory (cdr cell)))))
             (len (length dir)))
        (when (and (> len best-length) (string-prefix-p dir path))
          (setq best (car cell) best-length len))))
    (and best (ordo-watch--chunker-for best) best)))

(defun ordo-watch--chunker-for (collection)
  "Return the chunker COLLECTION is built with, or nil.
Nil for a collection `ordo-index-plan' does not build, which is also how
`ordo-watch--collection-for' refuses to resolve one."
  (alist-get collection ordo-index-plan nil nil #'equal))

(defun ordo-watch--sources-for (path collection chunker)
  "Return the source plists PATH contributes to COLLECTION, or nil.
Shared by the single-path save path and the sweep's batched reindex, so
the two cannot disagree about what a path produces."
  (pcase chunker
    ('file (and (ordo-indexable-file-p path (ordo-collection-directory collection))
                (list (ordo-file-source path))))
    ('org (and (string-suffix-p ".org" path)
               (ordo-org-nodes-in-file path)))))

(defun ordo-watch--dispatch-sync (sources collection)
  "Index SOURCES into COLLECTION synchronously, one source at a time."
  (dolist (s sources) (ordo-index-source s collection)))

(defun ordo-watch--reindex-sources (sources collection)
  "Index SOURCES into COLLECTION without blocking on the embedding.
Drives `ordo--reindex-async-collection', the same bounded queue `M-x
ordo-reindex-all' uses: at most `ordo-index-max-in-flight' embedding
requests are outstanding for THIS run, and a save or idle tick returns
before any provider round-trip.  The bound is per run, which is why a
collection's changed paths are dispatched together (see
`ordo-watch--reindex-paths') rather than one run each.

SOURCES must all belong to COLLECTION -- `ordo--reindex-async-collection'
resolves one collection id for the batch."
  (when (< ordo-index-max-in-flight 1)
    (user-error "ordo: `ordo-index-max-in-flight' is %s; the watcher would \
never embed (it must be at least 1)" ordo-index-max-in-flight))
  (ordo--reindex-async-collection
   (list :cancelled nil)
   collection (ordo--collection-id collection)
   sources (length sources)
   (lambda (&rest _) nil)))

(defun ordo-watch--reindex-paths (paths)
  "Re-index PATHS, one async run per collection.
Grouping by collection is the point.  `ordo-watch--reindex-sources'
bounds the in-flight embedding requests of one run, so dispatching a
run per changed path would put up to `ordo-index-max-in-flight' times as
many requests in flight as there are changed files -- a branch switch
or a sync touching two hundred watched files would spawn hundreds of
concurrent embedding subprocesses, the exact thing the bound exists to
prevent.  One run per collection per tick keeps it real.

Returns how many paths produced sources, matching the sweep's own count
(an org file is one path however many nodes it yields)."
  (let ((by-collection (make-hash-table :test 'equal))
        (order nil)
        (handled 0))
    (dolist (path paths)
      (when-let* ((path (and (file-readable-p path) (expand-file-name path)))
                  (collection (ordo-watch--collection-for path))
                  (chunker (ordo-watch--chunker-for collection))
                  ((memq chunker '(file org)))
                  (sources (ordo-watch--sources-for path collection chunker)))
        (unless (gethash collection by-collection) (push collection order))
        (puthash collection (append (gethash collection by-collection) sources)
                 by-collection)
        (setq handled (1+ handled))))
    (dolist (collection (nreverse order))
      (let ((sources (gethash collection by-collection)))
        (if ordo-watch-async
            (ordo-watch--reindex-sources sources collection)
          (ordo-watch--dispatch-sync sources collection))))
    handled))

(defun ordo-watch-reindex-path (path &optional quiet)
  "Re-index PATH if ordo indexes the directory it lives in.
Returns the collection it was indexed into, or nil.  Only `file' and
`org' collections are touched: those are the mutable kinds.

Whether the embedding blocks Emacs is `ordo-watch-async''s decision:
non-nil (the default) routes through `ordo-watch--reindex-sources' so
the save hook can return immediately, nil uses the synchronous
`ordo-index-source' so a scripted caller sees the write complete before
this function returns."
  (when-let* ((path (and path (expand-file-name path)))
              ((file-readable-p path))
              (collection (ordo-watch--collection-for path))
              (chunker (ordo-watch--chunker-for collection))
              ((memq chunker '(file org)))
              (sources (ordo-watch--sources-for path collection chunker)))
    (if ordo-watch-async
        (ordo-watch--reindex-sources sources collection)
      (ordo-watch--dispatch-sync sources collection))
    (unless quiet
      (message "ordo: reindexing %s (%d source%s)"
               (file-name-nondirectory path) (length sources)
               (if (= 1 (length sources)) "" "s")))
    collection))

(defun ordo-watch--after-save ()
  "Re-index this buffer's file when ordo knows it."
  (when (and ordo-watch-after-save buffer-file-name)
    (condition-case err
        (ordo-watch-reindex-path buffer-file-name)
      ;; A save must never fail because indexing did.
      (error (message "ordo: could not reindex %s (%s)"
                      (file-name-nondirectory buffer-file-name)
                      (error-message-string err))))))

(defun ordo-watch--mutable-paths ()
  "Return every indexed path belonging to a mutable collection."
  (mapcar #'car
          (sqlite-select
           (ordo-db)
           (format "SELECT DISTINCT path FROM sources
                    WHERE path IS NOT NULL AND kind IN %s ORDER BY path;"
                   (ordo-sqlite-format-string-list ordo-freshness-per-source-kinds)))))

(defun ordo-watch-sweep ()
  "Examine the next `ordo-watch-sweep-batch' mutable sources and refresh drift.
Bounded and resumable: this runs on an idle timer, and a sweep that
rehashed the whole ~11,000-path mutable half in one tick would be felt.

Does nothing at all while a minibuffer is active.  An idle timer FIRES
during a prompt -- that is what idle means -- so without this the sweep
runs underneath someone else's question and collides with it.  Observed
live: a save prompt raised by another tool, the sweep starting under it,
and the abort landing in this function's handler, which reported it as
`ordo: sweep failed (Save aborted)'.  That is an ordo failure message for
something that was not ordo's failure, and it is why a background prompt
read as ordo asking a question.  The timer repeats, so returning here
simply means the next idle period retries."
  (interactive)
  (unless (active-minibuffer-window)
    (condition-case err
        (let* ((paths (ordo-watch--mutable-paths))
               (n (length paths)))
          (when (> n 0)
            (when (>= ordo-watch--sweep-offset n) (setq ordo-watch--sweep-offset 0))
            (let* ((batch (seq-take (nthcdr ordo-watch--sweep-offset paths)
                                    ordo-watch-sweep-batch))
                   ;; The changed paths go to `ordo-watch--reindex-paths' as a
                   ;; set, not one call each: it dispatches one async run per
                   ;; collection, so the embedding fan-out stays bounded by
                   ;; `ordo-index-max-in-flight' however many files moved.
                   (changed (seq-filter
                             (lambda (p)
                               (and (file-readable-p p) (ordo-file-changed-p p)))
                             batch))
                   (refreshed (if changed (ordo-watch--reindex-paths changed) 0)))
              (setq ordo-watch--sweep-offset (+ ordo-watch--sweep-offset (length batch)))
              (when (> refreshed 0)
                (message "ordo: refreshed %d changed source%s" refreshed
                         (if (= 1 refreshed) "" "s")))
              refreshed)))
      (error (message "ordo: sweep failed (%s)" (error-message-string err)) nil))))

;;;###autoload
(define-minor-mode ordo-watch-mode
  "Keep ordo's mutable corpus current as files change.

Re-indexes a saved file ordo already knows, and sweeps for drift on an
idle timer.  The sweep is what catches changes made outside this Emacs
-- a git pull, a Syncthing update, an edit on another machine -- but
only for files ordo has ALREADY indexed: `ordo-watch--mutable-paths'
selects `DISTINCT path FROM sources', so a file newly added by a pull
or a sync is invisible to it until a reindex, which is what adds new
files to the corpus.

Derived collections are deliberately untouched; see this file's
commentary."
  :global t :group 'ordo
  (if ordo-watch-mode
      (progn
        (add-hook 'after-save-hook #'ordo-watch--after-save)
        (when ordo-watch-idle-seconds
          (setq ordo-watch--timer
                (run-with-idle-timer ordo-watch-idle-seconds t #'ordo-watch-sweep))))
    (remove-hook 'after-save-hook #'ordo-watch--after-save)
    (when ordo-watch--timer (cancel-timer ordo-watch--timer))
    (setq ordo-watch--timer nil)))

;;; Re-chunking what an older chunker left oversized

(defun ordo-oversized-paths (&optional ceiling)
  "Return the paths of indexed sources holding a chunk over CEILING.
CEILING defaults to `ordo-chunk-size-ceiling'.  Only the mutable kinds
are asked -- `file' and `org-node' -- since only they have a path to
re-read; an org file counts once however many of its nodes are
oversized.  Reads the database only; nothing is written."
  (mapcar #'car
          (sqlite-select
           (ordo-db)
           (format "SELECT DISTINCT s.path FROM data d
  JOIN sources s ON s.id = d.source_id
  WHERE s.kind IN ('file', 'org-node') AND s.path IS NOT NULL
    AND length(d.chunk) > %d
  ORDER BY s.path;" (or ceiling ordo-chunk-size-ceiling)))))

;;;###autoload
(defun ordo-reindex-oversized (&optional async)
  "Re-index only the sources that hold a chunk over `ordo-chunk-size-ceiling'.
A chunk that long was written before the ceiling applied to the `file'
chunker, or to a single paragraph of an org node, and its embedding
saw only the head of it.  Re-chunking those sources is a few hundred
files' work; a full `ordo-reindex-all' is every file's.

The paths come from `ordo-oversized-paths' and go through
`ordo-watch--reindex-paths', the watcher's own route, so each lands in
the collection the walk assigns it, a path no longer indexable is
skipped, and an org file is re-read whole.  With ASYNC non-nil (always,
interactively) the embedding goes through the bounded asynchronous
queue; nil indexes synchronously, so a script sees every write before
this returns.  Return the number of paths that produced sources.

Refuses while an asynchronous `ordo-reindex-all' is running: that run
is rewriting the same sources, and the two would race."
  (interactive (list t))
  (when ordo--reindex-async-active
    (user-error "ordo: a reindex is running; run this once it finishes"))
  (let* ((paths (ordo-oversized-paths))
         (handled (let ((ordo-watch-async async))
                    (ordo-watch--reindex-paths paths))))
    (message "ordo: re-chunking %d of %d source path(s) with an oversized chunk"
             handled (length paths))
    handled))

(provide 'ordo-watch)
;;; ordo-watch.el ends here
