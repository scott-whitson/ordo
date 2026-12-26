;;; test-ordo-watch.el --- keeping the corpus current -*- lexical-binding: t; -*-
(require 'ert)
(require 'cl-lib)
(defvar awa-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path awa-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-test-vec0)
(ordo-test-ensure-vec0-or-skip!)
(require 'ordo)
(require 'ordo-watch)
(require 'ordo-test-helpers)

(defmacro awa-with-corpus (&rest body)
  "A temp db plus a real directory ordo indexes, bound to `dir' and `f'.
Binds `ordo-watch-async' to nil: these tests assert on the database
immediately after a reindex call, so they are exactly the scripted
callers the synchronous path exists for.  The non-blocking behaviour has
its own test below."
  (declare (indent 0))
  `(let* ((ordo-embedding-size 3)
          (dir (make-temp-file "awa" t))
          (f (expand-file-name "note.txt" dir)))
     (unwind-protect
         (ordo-test-with-temp-db
          (let ((ordo-collection-directory-alist (list (cons "docs" dir)))
                (ordo-index-plan '(("docs" . file)))
                (ordo-watch-async nil))
            (with-temp-file f (insert "first version"))
            (cl-letf (((symbol-function 'llm-embedding) (lambda (_p _t) [0.1 0.2 0.3])))
              ,@body)))
       (delete-directory dir t))))

(ert-deftest awa-a-saved-file-inside-the-corpus-is-reindexed ()
  (awa-with-corpus
    (should (equal "docs" (ordo-watch-reindex-path f)))
    (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;"))))))

(ert-deftest awa-a-file-outside-every-indexed-directory-is-ignored ()
  "ordo must not start indexing whatever the user happens to save."
  (awa-with-corpus
    (let ((outside (make-temp-file "awa-outside" nil ".txt")))
      (unwind-protect
          (progn
            (with-temp-file outside (insert "not ordo's business"))
            (should (null (ordo-watch-reindex-path outside)))
            (should (= 0 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;")))))
        (delete-file outside)))))

(ert-deftest awa-reindexing-picks-up-the-new-content ()
  (awa-with-corpus
    (ordo-watch-reindex-path f)
    (should (string-match-p "first" (caar (sqlite-select (ordo-db) "SELECT chunk FROM data;"))))
    (with-temp-file f (insert "second version"))
    (ordo-watch-reindex-path f)
    (should (string-match-p "second" (caar (sqlite-select (ordo-db) "SELECT chunk FROM data;"))))
    ;; and not both: the source's old chunks are replaced, not appended
    (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data;"))))))

(ert-deftest awa-reindexing-clears-the-staleness-it-was-reporting ()
  "The point of the whole thing."
  (awa-with-corpus
    (ordo-watch-reindex-path f)
    (should (eq 'fresh (nth 2 (car (ordo-freshness-report)))))
    (with-temp-file f (insert "edited outside ordo"))
    (should (eq 'stale (nth 2 (car (ordo-freshness-report)))))
    (ordo-watch-reindex-path f)
    (should (eq 'fresh (nth 2 (car (ordo-freshness-report)))))))

(ert-deftest awa-derived-collections-are-never-auto-reindexed ()
  "Deliberate non-goal: rebuilding the option collections is ~40 minutes
of embedding, and a NixOS rebuild changes flake.lock routinely. A switch
must not silently start that."
  (awa-with-corpus
    (let ((ordo-index-plan '(("docs" . nixopt)))
          (ordo-collection-directory-alist (list (cons "docs" dir))))
      (should (null (ordo-watch-reindex-path f))))))

(ert-deftest awa-a-secret-is-not-indexed-just-because-it-was-saved ()
  "The watcher must inherit the walk's denylist, not reimplement it."
  (awa-with-corpus
    (let ((key (expand-file-name "id_rsa" dir)))
      (with-temp-file key (insert "-----BEGIN OPENSSH PRIVATE KEY-----\nplain text\n"))
      (should (null (ordo-watch-reindex-path key)))
      (should (= 0 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources WHERE path LIKE '%id_rsa';")))))))

(ert-deftest awa-after-save-hook-survives-an-indexing-failure ()
  "A save must never fail because ordo could not index."
  (awa-with-corpus
    (cl-letf (((symbol-function 'ordo-watch-reindex-path)
               (lambda (&rest _) (error "induced"))))
      (let ((buffer-file-name f)
            (ordo-watch-after-save t))
        (should (ordo-watch--after-save))))))

(ert-deftest awa-saving-does-not-embed-inline ()
  "A save must return before the blocking embedding round-trip.
`llm-embedding' is a synchronous HTTP call; the watcher routes the
embed through `llm-embedding-async' instead, exactly as `M-x
ordo-reindex-all' does, so saving a long note does not freeze Emacs for
one provider round-trip per chunk.  The async stub settles immediately,
so the write still lands -- what is asserted is which call made it."
  (awa-with-corpus
    (let ((ordo-watch-async t)
          (blocked nil)
          (async-called nil))
      (cl-letf (((symbol-function 'llm-embedding)
                 (lambda (&rest _) (setq blocked t) [0.1 0.2 0.3]))
                ((symbol-function 'llm-embedding-async)
                 (lambda (_provider _text on-ok &optional _on-error)
                   (setq async-called t)
                   (funcall on-ok [0.1 0.2 0.3]))))
        (let ((buffer-file-name f)
              (ordo-watch-after-save t))
          (ordo-watch--after-save))
        (should-not blocked)
        (should async-called)
        (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;"))))))))

(ert-deftest awa-the-sweep-dispatches-one-async-run-per-collection ()
  "Two changed files in one collection must be ONE async run, not two.
A run bounds its own in-flight requests, so a run per file would put
`ordo-index-max-in-flight' times as many requests in flight as there are
changed files -- hundreds of concurrent subprocesses on a branch switch."
  (awa-with-corpus
    (let ((g (expand-file-name "g.txt" dir)))
      ;; index both under the macro's synchronous binding
      (ordo-watch-reindex-path f :quiet)
      (with-temp-file g (insert "second"))
      (ordo-watch-reindex-path g :quiet)
      ;; then change both, so the sweep sees two changed paths
      (with-temp-file f (insert "f changed"))
      (with-temp-file g (insert "g changed"))
      (let ((ordo-watch-async t)
            (ordo-watch--sweep-offset 0)
            (ordo-watch-sweep-batch 10)
            (runs 0)
            (sources-seen 0))
        (cl-letf (((symbol-function 'ordo--reindex-async-collection)
                   (lambda (_run _name _cid sources _total _done)
                     (setq runs (1+ runs))
                     (setq sources-seen (+ sources-seen (length sources))))))
          (ordo-watch-sweep))
        (should (= 1 runs))
        (should (= 2 sources-seen))))))

(ert-deftest awa-sweep-is-bounded-and-resumes ()
  (awa-with-corpus
    (dotimes (i 7)
      (let ((p (expand-file-name (format "f%d.txt" i) dir)))
        (with-temp-file p (insert (format "content %d" i)))
        (ordo-watch-reindex-path p :quiet)))
    (let ((ordo-watch-sweep-batch 3)
          (ordo-watch--sweep-offset 0))
      (ordo-watch-sweep)
      (should (= 3 ordo-watch--sweep-offset))
      (ordo-watch-sweep)
      (should (= 6 ordo-watch--sweep-offset)))))

(ert-deftest awa-sweep-wraps-rather-than-running-off-the-end ()
  (awa-with-corpus
    (ordo-watch-reindex-path f :quiet)
    (let ((ordo-watch-sweep-batch 10)
          (ordo-watch--sweep-offset 999))
      (ordo-watch-sweep)
      (should (<= ordo-watch--sweep-offset 10)))))

(ert-deftest awa-sweep-refreshes-a-file-changed-outside-emacs ()
  "This is the sweep's whole reason: a git pull or a Syncthing update
never fires `after-save-hook'."
  (awa-with-corpus
    (ordo-watch-reindex-path f :quiet)
    (with-temp-file f (insert "changed by something else entirely"))
    (let ((ordo-watch-sweep-batch 10) (ordo-watch--sweep-offset 0))
      (should (= 1 (ordo-watch-sweep))))
    (should (eq 'fresh (nth 2 (car (ordo-freshness-report)))))))

(ert-deftest awa-a-node-that-lost-its-id-is-removed-by-the-watcher ()
  "Removing an `:ID:' used to leave that node's source behind: still
searchable, and holding the old hash, so `ordo-file-changed-p' called the
file changed on every sweep and the rest of it was re-embedded each time."
  (let* ((ordo-embedding-size 3)
         (dir (make-temp-file "awa-org" t))
         (f (expand-file-name "n.org" dir))
         (node (lambda (id) (format "* %s\n:PROPERTIES:\n:ID: %s\n:END:\nbody of %s\n" id id id))))
    (unwind-protect
        (ordo-test-with-temp-db
         (let ((ordo-collection-directory-alist (list (cons "vault" dir)))
               (ordo-index-plan '(("vault" . org)))
               (ordo-watch-async nil))
           (cl-letf (((symbol-function 'llm-embedding) (lambda (_p _t) [0.1 0.2 0.3])))
             (with-temp-file f (insert (funcall node "aaa") (funcall node "bbb")))
             (ordo-watch-reindex-path f :quiet)
             (should (= 2 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;"))))
             (with-temp-file f (insert (funcall node "aaa") "* bbb\nno id now\n"))
             (ordo-watch-reindex-path f :quiet)
             (should (equal '(("aaa"))
                            (sqlite-select (ordo-db) "SELECT org_id FROM sources;")))
             (should-not (ordo-file-changed-p f)))))
      (delete-directory dir t))))

(ert-deftest awa-a-second-change-waits-for-the-first-run ()
  "Two async runs over one file finish in whichever order their
embeddings do.  A path with a run outstanding is marked instead, and
re-indexed when that run finishes."
  (awa-with-corpus
    (let ((ordo-watch-async t)
          (ordo-watch--pending (make-hash-table :test 'equal))
          (dones nil))
      (cl-letf (((symbol-function 'ordo--reindex-async-collection)
                 (lambda (_run _name _cid _sources _total done) (push done dones))))
        (ordo-watch-reindex-path f :quiet)
        (ordo-watch-reindex-path f :quiet)
        (should (= 1 (length dones)))
        (funcall (car dones) 1 0 nil)
        (should (= 2 (length dones)))
        (funcall (car dones) 1 0 nil)
        (should (= 2 (length dones)))
        (should (zerop (hash-table-count ordo-watch--pending)))))))

(defmacro awa-with-nested-collections (&rest body)
  "A temp db, `home' (file) over `dir' and `vault' (org) over dir/vault.
The default layout: one collection's directory inside another's.  `f' is
an org file in the vault holding one id-carrying heading."
  (declare (indent 0))
  `(let* ((ordo-embedding-size 3)
          (dir (make-temp-file "awa-nest" t))
          (vault (expand-file-name "vault" dir))
          (f (expand-file-name "n.org" vault)))
     (unwind-protect
         (ordo-test-with-temp-db
          (let ((ordo-collection-directory-alist
                 (list (cons "home" dir) (cons "vault" vault)))
                (ordo-index-plan '(("home" . file) ("vault" . org)))
                (ordo-watch-async nil))
            (make-directory vault)
            (with-temp-file f
              (insert "* aaa\n:PROPERTIES:\n:ID: aaa\n:END:\nbody\n"))
            (cl-letf (((symbol-function 'llm-embedding) (lambda (_p _t) [0.1 0.2 0.3])))
              ,@body)))
       (delete-directory dir t))))

(ert-deftest awa-dropping-departed-sources-stays-inside-the-collection ()
  "`vault' sits inside `home', so one path can hold a `file' source in
one and `org-node' sources in the other.  Re-indexing the org file used
to delete every source at the path, `home''s included."
  (awa-with-nested-collections
    (ordo-index-source (ordo-file-source f) "home")
    (ordo-watch-reindex-path f :quiet)
    (should (equal '(("file") ("org-node"))
                   (sqlite-select (ordo-db) "SELECT kind FROM sources ORDER BY kind;")))
    (should (= 2 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data_embeddings;"))))))

(ert-deftest awa-an-empty-yield-from-a-live-file-deletes-nothing ()
  "A file caught mid-write, or an `:ID:' drawer broken mid-edit, yields
nothing for a moment.  Its sources stay; an emptied file's do go."
  (awa-with-nested-collections
    (ordo-watch-reindex-path f :quiet)
    (with-temp-file f (insert "* aaa\n:PROPERTIES:\n:I"))
    (ordo-watch-reindex-path f :quiet)
    (should (equal '(("aaa")) (sqlite-select (ordo-db) "SELECT org_id FROM sources;")))
    (with-temp-file f)
    (ordo-watch-reindex-path f :quiet)
    (should (null (sqlite-select (ordo-db) "SELECT org_id FROM sources;")))
    (should (zerop (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data_embeddings;"))))))

(ert-deftest awa-a-sweep-during-a-run-does-not-re-embed-an-unchanged-file ()
  "While a run is outstanding the recorded hash is still the old one, so
a sweep tick sees the path as changed and marks it.  When the run lands
the file matches what it wrote, and nothing is dispatched again."
  (awa-with-corpus
    (let ((ordo-watch-async t)
          (ordo-watch--pending (make-hash-table :test 'equal))
          (dones nil) (written nil))
      (cl-letf (((symbol-function 'ordo--reindex-async-collection)
                 (lambda (_run name _cid sources _total done)
                   (setq written (cons name sources))
                   (push done dones))))
        (ordo-watch-reindex-path f :quiet)
        (ordo-watch-reindex-path f :quiet)   ; the sweep's second look
        (dolist (s (cdr written)) (ordo-index-source s (car written)))
        (funcall (car dones) 1 0 nil)
        (should (= 1 (length dones)))
        (should (zerop (hash-table-count ordo-watch--pending)))))))

(ert-deftest awa-a-deleted-file-is-removed-when-the-watcher-is-told ()
  "A file deleted from disk stayed indexed until a full reindex.
`ordo-watch-reindex-path' on a path that no longer exists removes it."
  (awa-with-corpus
    (with-temp-file (expand-file-name "other.txt" dir) (insert "stays"))
    (ordo-watch-reindex-path f :quiet)
    (delete-file f)
    (should (null (ordo-watch-reindex-path f :quiet)))
    (should (zerop (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;"))))
    (should (zerop (caar (sqlite-select (ordo-db) "SELECT count(*) FROM data_embeddings;"))))))

(ert-deftest awa-the-sweep-removes-a-file-deleted-outside-emacs ()
  (awa-with-corpus
    (let ((g (expand-file-name "g.txt" dir)))
      (with-temp-file g (insert "second"))
      (ordo-watch-reindex-path f :quiet)
      (ordo-watch-reindex-path g :quiet)
      (delete-file g)
      (let ((ordo-watch-sweep-batch 10) (ordo-watch--sweep-offset 0))
        (ordo-watch-sweep))
      (should (equal (list (list f))
                     (sqlite-select (ordo-db) "SELECT path FROM sources;"))))))

(ert-deftest awa-a-vanished-collection-root-deletes-nothing ()
  "An unmounted disk or a sync that has not caught up makes every path
read as deleted.  With the collection's directory missing or empty the
watcher removes nothing, as `ordo--prune-departed' refuses an empty walk."
  (awa-with-corpus
    (ordo-watch-reindex-path f :quiet)
    (delete-file f)
    (let ((ordo-watch-sweep-batch 10) (ordo-watch--sweep-offset 0))
      (ordo-watch-sweep))
    (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;"))))))

(ert-deftest awa-an-unmounted-subdirectory-deletes-nothing ()
  "The collection root is $HOME for `home', and never empty.  A mount or
sync folder below it that comes up empty makes every indexed path under
it fail `file-exists-p'; the guard is the path's own directory."
  (awa-with-corpus
    (let* ((mnt (expand-file-name "mnt" dir))
           (g (expand-file-name "g.txt" mnt)))
      (make-directory mnt)
      (with-temp-file g (insert "on the share"))
      (ordo-watch-reindex-path f :quiet)
      (ordo-watch-reindex-path g :quiet)
      (delete-file g)                   ; the mount point is now empty
      (let ((ordo-watch-sweep-batch 10) (ordo-watch--sweep-offset 0))
        (ordo-watch-sweep))
      (delete-directory mnt)            ; and now not there at all
      (let ((ordo-watch-sweep-batch 10) (ordo-watch--sweep-offset 0))
        (ordo-watch-sweep))
      (should (= 2 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;")))))))

(ert-deftest awa-a-settled-file-with-no-ids-left-loses-its-nodes ()
  "An empty yield is doubted only while the file is fresh.  The last
`:ID:' removed on purpose used to stay searchable, and the file was
reparsed on every sweep."
  (awa-with-nested-collections
    (ordo-watch-reindex-path f :quiet)
    (with-temp-file f (insert "* aaa\nthe id is gone on purpose\n"))
    (set-file-times f (time-subtract (current-time) 60))
    (ordo-watch-reindex-path f :quiet)
    (should (null (sqlite-select (ordo-db) "SELECT org_id FROM sources;")))))

(ert-deftest awa-a-change-during-a-full-reindex-is-deferred-not-raced ()
  (awa-with-corpus
    (let ((ordo-watch--deferred nil))
      (let ((ordo--reindex-async-active (list :cancelled nil)))
        (should (null (ordo-watch-reindex-path f :quiet)))
        (should (zerop (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;")))))
      (should (= 1 (ordo-watch--reindex-paths nil)))
      (should (null ordo-watch--deferred))
      (should (= 1 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;")))))))

(ert-deftest awa-mode-installs-and-removes-its-hook-and-timer ()
  (let ((ordo-watch-idle-seconds 300))
    (ordo-watch-mode 1)
    (should (memq #'ordo-watch--after-save after-save-hook))
    (should ordo-watch--timer)
    (ordo-watch-mode -1)
    (should-not (memq #'ordo-watch--after-save after-save-hook))
    (should-not ordo-watch--timer)))

(ert-deftest awa-enabling-the-mode-twice-keeps-one-timer ()
  (let ((ordo-watch-idle-seconds 300)
        (sweeps (lambda ()
                  (seq-count (lambda (timer)
                               (eq (timer--function timer) #'ordo-watch-sweep))
                             timer-idle-list))))
    (unwind-protect
        (progn
          (ordo-watch-mode 1)
          (ordo-watch-mode 1)
          (should (= (funcall sweeps) 1))
          (should (memq ordo-watch--timer timer-idle-list)))
      (ordo-watch-mode -1)
      ;; A timer the mode lost track of would outlive it.
      (dolist (timer (copy-sequence timer-idle-list))
        (when (eq (timer--function timer) #'ordo-watch-sweep) (cancel-timer timer))))
    (should (= (funcall sweeps) 0))))

;;; --- Final review C1: which collection a saved path belongs to -------
;; `home' is $HOME, so its directory is a string prefix of every other
;; collection's.  A first-match lookup over `ordo-collection-directory-alist'
;; therefore answered `home' for everything -- including ~/.mail, which
;; `ordo-index-plan' deliberately does not build.

(defmacro awa-with-home-shaped-plan (&rest body)
  "Bind `home' to a $HOME-shaped tree with three collection roots under it:
`home' at the top, `emacs' at .config/emacs, and `mail' at .mail --
configured but, like the real plan, not built."
  (declare (indent 0))
  `(let* ((home (make-temp-file "awa-home" t))
          (ordo-collection-directory-alist
           (list (cons "home" home)
                 (cons "emacs" (expand-file-name ".config/emacs" home))
                 (cons "mail" (expand-file-name ".mail" home))))
          (ordo-index-plan '(("home" . file) ("emacs" . file))))
     (unwind-protect (progn ,@body)
       (delete-directory home t))))

(ert-deftest awa-a-mail-path-resolves-to-no-collection ()
  "`mail' is configured and deliberately unplanned.  Resolving a mail
path to `home' indexes the operator's mail -- precisely what
`ordo-collection-directory-alist''s docstring says must only happen when
the operator turns it on."
  (awa-with-home-shaped-plan
    (should (null (ordo-watch--collection-for
                   (expand-file-name ".mail/inbox/1" home))))))

(ert-deftest awa-a-dotted-collection-root-wins-over-home ()
  "The walk files ~/.config/emacs under `emacs'.  The watcher must agree:
`ordo--replace-source-chunks' reinserts a source's rows under whatever
collection it is handed, so disagreeing makes files migrate between
collections depending on which wrote last."
  (awa-with-home-shaped-plan
    (should (equal "emacs" (ordo-watch--collection-for
                            (expand-file-name ".config/emacs/init.el" home))))))

(ert-deftest awa-collection-lookup-does-not-depend-on-alist-order ()
  "Longest match, not first -- so reordering the alist cannot change the
answer."
  (awa-with-home-shaped-plan
    (let ((ordo-collection-directory-alist (reverse ordo-collection-directory-alist)))
      (should (equal "emacs" (ordo-watch--collection-for
                              (expand-file-name ".config/emacs/init.el" home))))
      (should (null (ordo-watch--collection-for
                     (expand-file-name ".mail/inbox/1" home)))))))

(ert-deftest awa-an-ordinary-home-file-still-resolves-to-home ()
  "The narrowing must not cost `home' its own files."
  (awa-with-home-shaped-plan
    (should (equal "home" (ordo-watch--collection-for
                           (expand-file-name "notes/todo.txt" home))))))

(ert-deftest awa-saving-a-mail-file-indexes-nothing ()
  "End to end: the whole point of the lookup.
`ordo-ignore-invisible-files' is bound off here on purpose.  It happens
to exclude ~/.mail as well, being a dotted directory, and leaving it on
would let that rule pass this test while the collection lookup was
still wrong -- which is exactly the state the corpus was in."
  (let* ((ordo-embedding-size 3)
         (ordo-ignore-invisible-files nil)
         (home (make-temp-file "awa-home" t))
         (mail (expand-file-name ".mail/inbox/1" home)))
    (unwind-protect
        (ordo-test-with-temp-db
         (let ((ordo-collection-directory-alist
                (list (cons "home" home)
                      (cons "mail" (expand-file-name ".mail" home))))
               (ordo-index-plan '(("home" . file))))
           (make-directory (file-name-directory mail) t)
           (with-temp-file mail (insert "Subject: private\n\nbody\n"))
           (cl-letf (((symbol-function 'llm-embedding) (lambda (_p _t) [0.1 0.2 0.3])))
             (should (null (ordo-watch-reindex-path mail)))
             (should (= 0 (caar (sqlite-select
                                 (ordo-db) "SELECT count(*) FROM sources;")))))))
      (delete-directory home t))))

;;; --- A sweep must not run inside someone else's prompt --------------

(ert-deftest awa-sweep-does-nothing-while-a-minibuffer-is-active ()
  "An idle timer fires DURING a prompt -- that is what idle means -- so the
sweep has to refuse to start while one is up.  Observed live: the sweep
fired under a save prompt raised by another tool, the abort that followed
landed in the sweep's own handler, and it was reported as `ordo: sweep
failed (Save aborted)'.  An ordo failure message for a failure that was not
ordo's is exactly what made a background prompt read as ordo asking a
question."
  (awa-with-corpus
    (let ((reached nil))
      (cl-letf (((symbol-function 'active-minibuffer-window) (lambda () t))
                ((symbol-function 'ordo-watch--mutable-paths)
                 (lambda () (setq reached t) nil)))
        (should (null (ordo-watch-sweep)))
        (should (null reached))))))

(ert-deftest awa-an-unchanged-org-file-is-not-changed ()
  "An org file's sources are org nodes, not `file' sources.  Asking for a
`file' source by path found none, so every vault file read as changed
and the idle sweep re-embedded unchanged notes on every tick."
  (let* ((ordo-embedding-size 3)
         (dir (file-name-as-directory (make-temp-file "awa-org" t)))
         (f (expand-file-name "note.org" dir)))
    (unwind-protect
        (ordo-test-with-temp-db
         (cl-letf (((symbol-function 'llm-embedding) (lambda (&rest _) [0.1 0.2 0.3])))
           (with-temp-file f
             (insert ":PROPERTIES:\n:ID: n-1\n:END:\n#+title: N\n* H\n:PROPERTIES:\n:ID: n-2\n:END:\nbody\n"))
           (dolist (n (ordo-org-nodes-in-file f)) (ordo-index-source n "notes"))
           (should (= 2 (caar (sqlite-select (ordo-db) "SELECT count(*) FROM sources;"))))
           (should-not (ordo-file-changed-p f))
           (with-temp-file f (insert ":PROPERTIES:\n:ID: n-1\n:END:\n#+title: N\nedited\n"))
           (should (ordo-file-changed-p f))))
      (delete-directory dir t))))

;;; --- ordo-reindex-oversized: redo only what an old chunker left too long

(ert-deftest awa-oversized-reindex-rechunks-only-the-oversized-source ()
  (awa-with-corpus
    (let ((big (expand-file-name "big.txt" dir)))
      (with-temp-file big
        (insert (mapconcat (lambda (i) (format "line %02d with no paragraph break" i))
                           (number-sequence 1 30) "\n")))
      ;; indexed as the old chunker would have: no ceiling to speak of
      (let ((ordo-chunk-size-ceiling 100000))
        (ordo-watch-reindex-path f t)
        (ordo-watch-reindex-path big t))
      (let ((small-row (sqlite-select (ordo-db) "SELECT d.id FROM data d JOIN sources s
                                                ON s.id = d.source_id WHERE s.path = ?;"
                                      (list f)))
            (ordo-chunk-size-ceiling 200))
        (should (equal (ordo-oversized-paths) (list big)))
        (should (= 1 (ordo-reindex-oversized nil)))
        (should (null (ordo-oversized-paths)))
        (let ((lens (mapcar #'car (sqlite-select (ordo-db) "SELECT length(d.chunk) FROM data d
                                    JOIN sources s ON s.id = d.source_id WHERE s.path = ?;"
                                                 (list big)))))
          (should (> (length lens) 1))
          (should (cl-every (lambda (n) (<= n 200)) lens)))
        ;; the small file was not touched: same row, not a rewrite of it
        (should (equal small-row
                       (sqlite-select (ordo-db) "SELECT d.id FROM data d JOIN sources s
                                                ON s.id = d.source_id WHERE s.path = ?;"
                                      (list f))))))))

(ert-deftest awa-oversized-paths-counts-an-org-file-once-and-skips-derived-kinds ()
  (let ((ordo-embedding-size 3)
        (ordo-chunk-size-ceiling 10))
    (ordo-test-with-temp-db
     (cl-letf (((symbol-function 'llm-embedding) (lambda (_p _t) [0.1 0.2 0.3])))
       (dolist (id '("n1" "n2"))
         (ordo-index-source (list :kind "org-node" :org-id id :path "/tmp/awa-notes.org"
                                 :chunks (list (list :text (make-string 50 ?o)
                                                     :line-start 1 :line-end 1)))
                           "vault"))
       (ordo-index-source (list :kind "info" :info-node "(awa)Top"
                               :chunks (list (list :text (make-string 50 ?i)
                                                   :line-start 1 :line-end 1)))
                         "manuals")
       (should (equal (ordo-oversized-paths) '("/tmp/awa-notes.org")))))))

(ert-deftest awa-oversized-reindex-refuses-during-a-running-reindex ()
  (let ((ordo--reindex-async-active (list :cancelled nil)))
    (should-error (ordo-reindex-oversized nil) :type 'user-error)))

(provide 'test-ordo-watch)
;;; test-ordo-watch.el ends here
