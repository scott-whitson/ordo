;;; ordo-crew-queue-test.el --- Queue tests -*- lexical-binding: t; -*-
;;; Commentary:
;; Hermetic: every test gets its own queue directory and project root.
;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'ordo-crew-queue)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-crew-test-git)

(ert-deftest crew-queue-create-then-get ()
  (crew-test--with-project root
    (let* ((id (ordo-crew-queue-create root "human" :title "Do the thing"
                                              :brief "Details here." :owner "owner@x"
                                              :evidence "notes/a.md" :ref "T-1"))
           (item (ordo-crew-queue-get root id)))
      (should (string-match-p "\\`c-[0-9]\\{4\\}-[0-9]\\{6\\}-[0-9a-f]\\{4\\}\\'" id))
      (should (equal (plist-get item :title) "Do the thing"))
      (should (equal (plist-get item :state) "PENDING"))
      (should (equal (plist-get item :owner) "owner@x"))
      (should (equal (plist-get item :from) "human"))
      (should (equal (plist-get item :evidence) "notes/a.md"))
      (should (equal (plist-get item :ref) "T-1"))
      (should (equal (plist-get item :brief) "Details here."))
      (should (= (length (plist-get item :log)) 1))
      (should (string-match-p "created by human for owner@x" (car (plist-get item :log)))))))

(ert-deftest crew-queue-file-header ()
  (crew-test--with-project root
    (ordo-crew-queue-create root "human" :title "T" :owner "owner@x")
    (let ((text (with-temp-buffer (insert-file-contents (ordo-crew-queue-file root))
                                  (buffer-string))))
      (should (string-match-p "^#\\+TODO: PENDING ACTIVE PARKED | DONE HANDED CANCELED$" text))
      (should (string-match-p (concat "^#\\+CREW_ROOT: " (regexp-quote root) "$") text))
      (should (string-match-p "^\\* PENDING T +:crew:$" text)))))

(ert-deftest crew-queue-list-and-filter ()
  (crew-test--with-project root
    (ordo-crew-queue-create root "human" :title "A" :owner "owner@x")
    (ordo-crew-queue-create root "human" :title "B" :owner "check@x")
    (should (equal (mapcar (lambda (i) (plist-get i :title)) (ordo-crew-queue-list root))
                   '("A" "B")))
    (should (equal (mapcar (lambda (i) (plist-get i :title))
                           (ordo-crew-queue-list root "check@x"))
                   '("B")))))

(ert-deftest crew-queue-requires-title-and-owner ()
  (crew-test--with-project root
    (should-error (ordo-crew-queue-create root "human" :title " " :owner "o@x")
                  :type 'ordo-crew-error)
    (should-error (ordo-crew-queue-create root "human" :title "T" :owner "")
                  :type 'ordo-crew-error)))

(ert-deftest crew-queue-unknown-id ()
  (crew-test--with-project root
    (should-error (ordo-crew-queue-get root "c-0000-000000-0000")
                  :type 'ordo-crew-error)))

(ert-deftest crew-queue-ids-distinct ()
  (crew-test--with-project root
    (let ((ids (cl-loop repeat 50 collect
                        (ordo-crew-queue-create root "human" :title "T" :owner "o@x"))))
      (should (= (length (delete-dups (copy-sequence ids))) 50)))))

(ert-deftest crew-queue-brief-stars-stay-inside ()
  (crew-test--with-project root
    (ordo-crew-queue-create root "human" :title "T" :owner "o@x"
                                   :brief "first\n* not a heading\n** nor this")
    (should (= (length (ordo-crew-queue-list root)) 1))))

(ert-deftest crew-queue-title-newlines-collapse ()
  (crew-test--with-project root
    (let ((id (ordo-crew-queue-create root "human" :title "one\ntwo" :owner "o@x")))
      (should (equal (plist-get (ordo-crew-queue-get root id) :title) "one two")))))

(ert-deftest crew-queue-hook-runs ()
  (crew-test--with-project root
    (let* ((seen nil)
           (ordo-crew-changed-hook (list (lambda (r i v) (push (list r i v) seen))))
           (id (ordo-crew-queue-create root "human" :title "T" :owner "o@x")))
      (should (equal seen (list (list root id 'create)))))))

(ert-deftest crew-queue-keeps-external-edits ()
  (crew-test--with-project root
    (ordo-crew-queue-create root "human" :title "A" :owner "o@x")
    (let ((file (ordo-crew-queue-file root)))
      (write-region "\n* PENDING Added elsewhere :crew:\n:PROPERTIES:\n:CREW_ID: c-9999-999999-ffff\n:OWNER: o@x\n:END:\n** Log\n"
                    nil file t)
      (set-file-times file (time-add nil 5))
      (ordo-crew-queue-create root "human" :title "B" :owner "o@x")
      (should (equal (mapcar (lambda (i) (plist-get i :title)) (ordo-crew-queue-list root))
                     '("A" "Added elsewhere" "B"))))))

(ert-deftest crew-queue-refuses-unsaved-buffer ()
  (crew-test--with-project root
    (ordo-crew-queue-create root "human" :title "A" :owner "o@x")
    (with-current-buffer (find-file-noselect (ordo-crew-queue-file root))
      (goto-char (point-max))
      (insert "hand edit, not saved\n"))
    (should-error (ordo-crew-queue-create root "human" :title "B" :owner "o@x")
                  :type 'ordo-crew-error)))

(defun crew-test--new (root &optional owner)
  "Create a PENDING item in ROOT for OWNER (default owner@x) and return its id."
  (ordo-crew-queue-create root "human" :title "T" :owner (or owner "owner@x")))

(ert-deftest crew-queue-claim ()
  (crew-test--with-project root
    (let ((id (crew-test--new root)))
      (ordo-crew-queue-claim root "owner@x" id)
      (should (equal (plist-get (ordo-crew-queue-get root id) :state) "ACTIVE"))
      (should-error (ordo-crew-queue-claim root "owner@x" id) :type 'ordo-crew-error))))

(ert-deftest crew-queue-only-owner-acts ()
  (crew-test--with-project root
    (let ((id (crew-test--new root)))
      (should-error (ordo-crew-queue-claim root "check@x" id) :type 'ordo-crew-error)
      (ordo-crew-queue-claim root "owner@x" id)
      (should-error (ordo-crew-queue-park root "check@x" id "Q?") :type 'ordo-crew-error)
      (should-error (ordo-crew-queue-done root "check@x" id "r") :type 'ordo-crew-error)
      (should-error (ordo-crew-queue-handoff root "check@x" id "human" "s")
                    :type 'ordo-crew-error))))

(ert-deftest crew-queue-note-appends ()
  (crew-test--with-project root
    (let ((id (crew-test--new root)))
      (ordo-crew-queue-note root "owner@x" id "looked at it")
      (ordo-crew-queue-note root "human" id "fine by me")
      (let ((log (plist-get (ordo-crew-queue-get root id) :log)))
        (should (= (length log) 3))
        (should (string-match-p "note by owner@x: looked at it" (nth 1 log)))
        (should (string-match-p "note by human: fine by me" (nth 2 log)))))))

(ert-deftest crew-queue-reparking-replaces-a-stale-question ()
  "Bundle 0928, 2026-10-01: rebuilt after it parked, and the prompt kept the old question."
  (crew-test--with-project root
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@x")))
      (ordo-crew-queue-claim root "owner@x" id)
      (ordo-crew-queue-park root "owner@x" id "Old: (1) you push; (2) widen the rule")
      (ordo-crew-queue-park root "owner@x" id "Rebuilt: (1) merge and push; (2) send back")
      (let ((item (ordo-crew-queue-get root id)))
        (should (equal (plist-get item :state) "PARKED"))
        (should (equal (plist-get item :question) "Rebuilt: (1) merge and push; (2) send back"))
        (should (string-match-p "re-parked on human by owner@x" (car (last (plist-get item :log)))))))))

(ert-deftest crew-queue-park-and-decide ()
  (crew-test--with-project root
    (let ((id (crew-test--new root)))
      (ordo-crew-queue-claim root "owner@x" id)
      (should-error (ordo-crew-queue-park root "owner@x" id "  ") :type 'ordo-crew-error)
      (ordo-crew-queue-park root "owner@x" id "Pick: (1) a; (2) b" "notes/q.md")
      (let ((item (ordo-crew-queue-get root id)))
        (should (equal (plist-get item :state) "PARKED"))
        (should (equal (plist-get item :question) "Pick: (1) a; (2) b"))
        (should (equal (plist-get item :evidence) "notes/q.md")))
      (should (equal (ordo-crew-queue-decide root id "1 — a") "owner@x"))
      (let ((item (ordo-crew-queue-get root id)))
        (should (equal (plist-get item :state) "ACTIVE"))
        (should (equal (plist-get item :decision) "1 — a"))
        (should (string-match-p "decided by human: 1 — a" (car (last (plist-get item :log))))))
      (should-error (ordo-crew-queue-decide root id "again") :type 'ordo-crew-error))))

(ert-deftest crew-queue-done-and-canceled ()
  (crew-test--with-project root
    (let ((a (crew-test--new root)) (b (crew-test--new root)))
      (ordo-crew-queue-claim root "owner@x" a)
      (ordo-crew-queue-done root "owner@x" a "shipped")
      (ordo-crew-queue-done root "owner@x" b "not needed" t)
      (should (equal (plist-get (ordo-crew-queue-get root a) :state) "DONE"))
      (should (equal (plist-get (ordo-crew-queue-get root b) :state) "CANCELED"))
      (should-error (ordo-crew-queue-done root "owner@x" a "twice") :type 'ordo-crew-error))))

(ert-deftest crew-queue-handoff-links ()
  (crew-test--with-project root
    (let* ((id (ordo-crew-queue-create root "human" :title "Build it" :owner "owner@x"
                                              :evidence "e.md" :ref "T-2")))
      (ordo-crew-queue-claim root "owner@x" id)
      (should-error (ordo-crew-queue-handoff root "owner@x" id "owner@x" "self")
                    :type 'ordo-crew-error)
      (let* ((new (ordo-crew-queue-handoff root "owner@x" id "check@x" "built; please verify"
                                                  "Run the tests."))
             (old (ordo-crew-queue-get root id))
             (item (ordo-crew-queue-get root new)))
        (should (equal (plist-get old :state) "HANDED"))
        (should (string-match-p "handed to check@x: built; please verify"
                                (car (last (plist-get old :log)))))
        (should (equal (plist-get item :owner) "check@x"))
        (should (equal (plist-get item :from) "owner@x"))
        (should (equal (plist-get item :parent) id))
        (should (equal (plist-get item :title) "Build it"))
        (should (equal (plist-get item :evidence) "e.md"))
        (should (equal (plist-get item :ref) "T-2"))
        (should (string-match-p "built; please verify" (plist-get item :brief)))
        (should (string-match-p "Run the tests." (plist-get item :brief)))))))

(ert-deftest crew-queue-log-only-grows ()
  (crew-test--with-project root
    (let ((id (crew-test--new root)) (counts nil))
      (push (length (plist-get (ordo-crew-queue-get root id) :log)) counts)
      (ordo-crew-queue-claim root "owner@x" id)
      (push (length (plist-get (ordo-crew-queue-get root id) :log)) counts)
      (ordo-crew-queue-park root "owner@x" id "Q?")
      (push (length (plist-get (ordo-crew-queue-get root id) :log)) counts)
      (ordo-crew-queue-decide root id "yes")
      (push (length (plist-get (ordo-crew-queue-get root id) :log)) counts)
      (should (equal (nreverse counts) '(1 2 3 4))))))

(ert-deftest crew-queue-parked-across-projects ()
  (crew-test--with-project root
    (let* ((other (let ((d (expand-file-name "other-app/" (make-temp-file "crew-root" t))))
                    (make-directory d t) d))
           (a (crew-test--new root)) (b (crew-test--new other)))
      (dolist (pair (list (cons root a) (cons other b)))
        (ordo-crew-queue-claim (car pair) "owner@x" (cdr pair))
        (ordo-crew-queue-park (car pair) "owner@x" (cdr pair) "Q?"))
      (let ((parked (ordo-crew-parked)))
        (should (= (length parked) 2))
        (should (member root (mapcar #'car parked)))
        (should (member other (mapcar #'car parked)))))))

;;; Final-review findings.

(ert-deftest crew-queue-multiline-evidence-is-cleaned ()
  "Finding 1: a newline in evidence or ref must not break the drawer."
  (crew-test--with-project root
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@x"
                                             :evidence "x.md\ny.md" :ref "A\nB")))
      (should (equal (plist-get (ordo-crew-queue-get root id) :evidence) "x.md y.md"))
      (ordo-crew-queue-claim root "owner@x" id)
      (ordo-crew-queue-park root "owner@x" id "Q?" "one\ntwo")
      (should (= (length (ordo-crew-queue-list root)) 1))
      (should (equal (plist-get (ordo-crew-queue-get root id) :evidence) "one two")))))

(ert-deftest crew-queue-failed-write-rolls-back ()
  "Finding 1: an error inside a write leaves the queue usable."
  (crew-test--with-project root
    (ordo-crew-queue-create root "human" :title "A" :owner "owner@x")
    (should-error (ordo-crew--with-queue root
                    (goto-char (point-max))
                    (insert "* half-written\n")
                    (error "Boom")))
    (ordo-crew-queue-create root "human" :title "B" :owner "owner@x")
    (should (equal (mapcar (lambda (i) (plist-get i :title)) (ordo-crew-queue-list root))
                   '("A" "B")))))

(ert-deftest crew-queue-parked-ignores-lock-and-conflict-files ()
  "Finding 2: lock symlinks and sync-conflict copies are not queues."
  (crew-test--with-project root
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@x")))
      (ordo-crew-queue-claim root "owner@x" id)
      (ordo-crew-queue-park root "owner@x" id "Q?")
      (let* ((file (ordo-crew-queue-file root))
             (dir (file-name-directory file))
             (base (file-name-nondirectory file)))
        (make-symbolic-link "nobody@host.1234:0" (expand-file-name (concat ".#" base) dir))
        (copy-file file (expand-file-name (concat (file-name-sans-extension base)
                                                  ".sync-conflict-20260930-ABCDEF.org")
                                          dir)))
      (should (= (length (ordo-crew-parked)) 1)))))

(ert-deftest crew-queue-parked-survives-unsaved-queue-buffer ()
  "Finding 2: a hand edit in one queue must not break reads of all queues."
  (crew-test--with-project root
    (let* ((other (let ((d (expand-file-name "other-app/" (make-temp-file "crew-root" t))))
                    (make-directory d t) d))
           (id (ordo-crew-queue-create root "human" :title "T" :owner "owner@x")))
      (ordo-crew-queue-create other "human" :title "O" :owner "owner@x")
      (with-current-buffer (find-file-noselect (ordo-crew-queue-file other))
        (goto-char (point-max)) (insert "unsaved\n"))
      (ordo-crew-queue-claim root "owner@x" id)
      (ordo-crew-queue-park root "owner@x" id "Q?")
      (should (= (length (ordo-crew-parked)) 1)))))

(ert-deftest crew-queue-hook-error-does-not-fail-write ()
  "Finding 2: a failing changed-hook must not turn a saved write into an error."
  (crew-test--with-project root
    (let* ((ordo-crew-changed-hook (list (lambda (&rest _) (error "Hook broke"))))
           (id (ordo-crew-queue-create root "human" :title "T" :owner "owner@x")))
      (should (stringp id))
      (should (= (length (ordo-crew-queue-list root)) 1)))))

(ert-deftest crew-queue-same-folder-name-separate-queues ()
  "Finding 6: two projects named app must not share a queue."
  (let* ((ordo-crew-directory (file-name-as-directory (make-temp-file "crew-q" t)))
         (a (let ((d (expand-file-name "app/" (make-temp-file "crew-a" t)))) (make-directory d t) d))
         (b (let ((d (expand-file-name "app/" (make-temp-file "crew-b" t)))) (make-directory d t) d)))
    (unwind-protect
        (progn
          (ordo-crew-queue-create a "human" :title "in A" :owner "owner@app")
          (ordo-crew-queue-create b "human" :title "in B" :owner "owner@app")
          (should-not (equal (ordo-crew-queue-file a) (ordo-crew-queue-file b)))
          (should (equal (mapcar (lambda (i) (plist-get i :title)) (ordo-crew-queue-list a))
                         '("in A"))))
      (dolist (buf (buffer-list))
        (when (and (buffer-file-name buf)
                   (string-prefix-p ordo-crew-directory (buffer-file-name buf)))
          (kill-buffer buf))))))

(ert-deftest crew-queue-active-region-changes-one-item ()
  "Finding 7: an active region must not widen a state change."
  (crew-test--with-project root
    (let ((a (ordo-crew-queue-create root "human" :title "A" :owner "owner@x"))
          (b (ordo-crew-queue-create root "human" :title "B" :owner "owner@x")))
      (with-current-buffer (find-file-noselect (ordo-crew-queue-file root))
        (setq-local org-loop-over-headlines-in-active-region t)
        (transient-mark-mode 1)
        (push-mark (point-min) t t)
        (goto-char (point-max))
        (should (region-active-p))
        (ordo-crew-queue-claim root "owner@x" a))
      (should (equal (plist-get (ordo-crew-queue-get root b) :state) "PENDING")))))

;;; Reading a long queue

(ert-deftest crew-queue-list-parses-only-the-items-that-changed ()
  "The watch tick lists the queue six times; each parse of a long one froze Emacs."
  (crew-test--with-project root
    (let* ((a (ordo-crew-queue-create root "human" :title "A" :owner "owner@x"))
           (_b (ordo-crew-queue-create root "human" :title "B" :owner "owner@x"))
           (parsed 0)
           (read (symbol-function 'ordo-crew--read-item)))
      (cl-letf (((symbol-function 'ordo-crew--read-item)
                 (lambda () (cl-incf parsed) (funcall read))))
        (ordo-crew-queue-list root)
        (setq parsed 0)
        (ordo-crew-queue-list root)
        (should (= parsed 0))
        (ordo-crew-queue-set-status root "owner@x" a "Half done.")
        (setq parsed 0)
        (let ((items (ordo-crew-queue-list root)))
          (should (= parsed 1))
          (should (equal (mapcar (lambda (i) (plist-get i :title)) items) '("A" "B")))
          (should (equal (plist-get (car items) :status) "Half done.")))))))

(ert-deftest crew-queue-list-sees-a-write-from-outside-emacs ()
  "Syncthing and other hosts change the file under the buffer."
  (crew-test--with-project root
    (ordo-crew-queue-create root "human" :title "Before" :owner "owner@x")
    (ordo-crew-queue-list root)
    (let ((file (ordo-crew-queue-file root)))
      (with-temp-buffer
        (insert-file-contents file)
        (while (search-forward "Before" nil t) (replace-match "After it" t t))
        (let ((inhibit-message t)) (write-region nil nil file nil 'silent)))
      (set-file-times file (time-add nil 5)))
    (should (equal (plist-get (car (ordo-crew-queue-list root)) :title) "After it"))))

(ert-deftest crew-queue-list-hands-out-its-own-copy ()
  "A caller that changes an item must not change what the next caller reads."
  (crew-test--with-project root
    (ordo-crew-queue-create root "human" :title "T" :owner "owner@x")
    (plist-put (car (ordo-crew-queue-list root)) :title "Changed")
    (should (equal (plist-get (car (ordo-crew-queue-list root)) :title) "T"))))

(provide 'ordo-crew-queue-test)
;;; Archive

(defun crew-test--closed (root title &optional ref days)
  "A DONE item TITLE in ROOT's queue, closed DAYS ago; return its id."
  (let ((id (ordo-crew-queue-create root "human" :title title :owner "owner@x" :ref ref)))
    (ordo-crew-queue-claim root "owner@x" id)
    (ordo-crew-queue-done root "owner@x" id "done")
    (when days (crew-test--age root id days))
    id))

(ert-deftest crew-queue-archive-moves-long-closed-items-and-keeps-them ()
  (crew-test--with-project root
    (let ((old (crew-test--closed root "Old" nil 10))
          (new (crew-test--closed root "New" nil 1))
          (open (ordo-crew-queue-create root "human" :title "Open" :owner "owner@x")))
      (should (= (ordo-crew-queue-archive root 7) 1))
      (should (equal (mapcar (lambda (i) (plist-get i :id)) (ordo-crew-queue-list root))
                     (list new open)))
      (let ((archived (ordo-crew-archive-list root)))
        (should (equal (mapcar (lambda (i) (plist-get i :id)) archived) (list old)))
        (should (equal (plist-get (car archived) :state) "DONE"))
        (should (plist-get (car archived) :log)))
      (should (= (ordo-crew-queue-archive root 7) 0) ))))

(ert-deftest crew-queue-archive-keeps-a-chain-with-open-work ()
  "A hand-off chain still in progress keeps its earlier items in the queue."
  (crew-test--with-project root
    (let* ((first (ordo-crew-queue-create root "human" :title "Build" :owner "owner@x" :ref "37")))
      (ordo-crew-queue-claim root "owner@x" first)
      (ordo-crew-queue-handoff root "owner@x" first "check@x" "built")
      (crew-test--age root first 30)
      (should (= (ordo-crew-queue-archive root 7) 0))
      (should (ordo-crew-queue-get root first)))))

(ert-deftest crew-queue-archive-is-not-a-queue-file ()
  "Nothing that scans the directory for queues may read the archive as one."
  (crew-test--with-project root
    (crew-test--closed root "Old" nil 10)
    (ordo-crew-queue-archive root 7)
    (should (file-exists-p (ordo-crew-archive-file root)))
    (should-not (ordo-crew--queue-file-root (ordo-crew-archive-file root)))))

(ert-deftest crew-queue-archive-nil-days-never-archives ()
  (crew-test--with-project root
    (crew-test--closed root "Old" nil 400)
    (let ((ordo-crew-archive-days nil))
      (should (= (ordo-crew-queue-archive root) 0)))))

;;; Org's element cache

(ert-deftest crew-queue-buffers-run-without-the-element-cache ()
  "Programmatic inserts and deletes desynchronise it, and the human sees warnings."
  (crew-test--with-project root
    (let ((org-element-use-cache t))
      (crew-test--closed root "Old" nil 10)
      (with-current-buffer (find-file-noselect (ordo-crew-queue-file root))
        (should-not org-element-use-cache))
      (ordo-crew-queue-archive root 7)
      (with-current-buffer (find-file-noselect (ordo-crew-archive-file root))
        (should-not org-element-use-cache)))))

;;; The exact base

(ert-deftest crew-queue-records-the-base-at-creation ()
  (crew-test--with-project root
    (let ((sha (crew-test--repo root)))
      (let* ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@x"))
             (item (ordo-crew-queue-get root id)))
        (should (equal (plist-get item :base) sha))
        (should (equal (plist-get item :base-branch) "main"))))))

(ert-deftest crew-queue-claim-refused-when-the-tree-is-dirty ()
  (crew-test--with-project root
    (crew-test--repo root)
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@x")))
      (write-region "scratch\n" nil (expand-file-name "scratch.txt" root))
      (should-error (ordo-crew-queue-claim root "owner@x" id) :type 'ordo-crew-error)
      (should (equal (plist-get (ordo-crew-queue-get root id) :state) "PENDING"))
      (delete-file (expand-file-name "scratch.txt" root))
      (ordo-crew-queue-claim root "owner@x" id)
      (should (equal (plist-get (ordo-crew-queue-get root id) :state) "ACTIVE")))))

(ert-deftest crew-queue-claim-refused-when-head-diverged-from-the-base ()
  (crew-test--with-project root
    (crew-test--repo root)
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@x")))
      (crew-test--git root "switch" "-q" "--orphan" "side")
      (crew-test--git root "commit" "-q" "--allow-empty" "-m" "unrelated")
      (should-error (ordo-crew-queue-claim root "owner@x" id) :type 'ordo-crew-error)
      (should (equal (plist-get (ordo-crew-queue-get root id) :state) "PENDING")))))

(defun crew-test--child (root parent &optional owner)
  "Create a PENDING item in ROOT under PARENT for OWNER, and return its id."
  (ordo-crew-queue-create root "human" :title "Child" :owner (or owner "owner@x")
                                 :parent parent))

(defun crew-test--finish (root id)
  "Claim and close ID in ROOT as its owner."
  (ordo-crew-queue-claim root "owner@x" id)
  (ordo-crew-queue-done root "owner@x" id "shipped"))

(defun crew-test--state (root id)
  "Return the TODO state of item ID in ROOT's queue."
  (plist-get (ordo-crew-queue-get root id) :state))

(defun crew-test--open-ids (root owner)
  "The ids of OWNER's open items in ROOT.
`ordo-crew-queue-list' returns closed items too, so this is the scan a
member makes for work it could take."
  (delq nil
        (mapcar (lambda (item)
                  (when (member (plist-get item :state) ordo-crew--open-states)
                    (plist-get item :id)))
                (ordo-crew-queue-list root owner))))

(ert-deftest crew-queue-a-close-closes-an-ancestor-with-nothing-left ()
  ;; Two steps: once the only child is done the parent has no work of its
  ;; own, and it must not stay claimable for an owner to redo.
  (crew-test--with-project root
    (let* ((parent (crew-test--new root))
           (child (crew-test--child root parent)))
      (crew-test--finish root child)
      (should (equal (crew-test--state root child) "DONE"))
      (should (equal (crew-test--state root parent) "HANDED"))
      (should (string-match-p
               "closed with its descendants by owner@x"
               (car (last (plist-get (ordo-crew-queue-get root parent) :log)))))
      ;; And the queue no longer offers it.
      (should (null (crew-test--open-ids root "owner@x"))))))

(ert-deftest crew-queue-an-ancestor-with-an-open-child-stays-open ()
  (crew-test--with-project root
    (let* ((parent (crew-test--new root))
           (first (crew-test--child root parent))
           (second (crew-test--child root parent)))
      (crew-test--finish root first)
      (should (equal (crew-test--state root parent) "PENDING"))
      (should (member parent (crew-test--open-ids root "owner@x")))
      ;; The last child closes it.
      (crew-test--finish root second)
      (should (equal (crew-test--state root parent) "HANDED")))))

(ert-deftest crew-queue-a-chain-closes-when-its-last-child-closes ()
  ;; Three steps, each with one child: the whole chain is finished at once.
  (crew-test--with-project root
    (let* ((top (crew-test--new root))
           (middle (crew-test--child root top))
           (bottom (crew-test--child root middle)))
      (crew-test--finish root bottom)
      (should (equal (crew-test--state root bottom) "DONE"))
      (should (equal (crew-test--state root middle) "HANDED"))
      (should (equal (crew-test--state root top) "HANDED"))
      (should (null (crew-test--open-ids root "owner@x"))))))

(ert-deftest crew-queue-a-chain-closes-one-step-at-a-time ()
  ;; The top holds a second child, so it waits: each close moves the
  ;; closure one step up, as far as the open children allow.
  (crew-test--with-project root
    (let* ((top (crew-test--new root))
           (middle (crew-test--child root top))
           (bottom (crew-test--child root middle))
           (other (crew-test--child root top)))
      (crew-test--finish root bottom)
      (should (equal (crew-test--state root middle) "HANDED"))
      (should (equal (crew-test--state root top) "PENDING"))
      (crew-test--finish root other)
      (should (equal (crew-test--state root top) "HANDED")))))

(ert-deftest crew-queue-an-already-closed-ancestor-is-untouched ()
  (crew-test--with-project root
    (let* ((top (crew-test--new root))
           (middle (crew-test--child root top))
           (bottom (crew-test--child root middle)))
      (crew-test--finish root middle)
      (let ((before (ordo-crew-queue-get root middle)))
        (crew-test--finish root bottom)
        (let ((after (ordo-crew-queue-get root middle)))
          (should (equal (plist-get after :state) "DONE"))
          (should (equal (plist-get after :log) (plist-get before :log))))))))

(ert-deftest crew-queue-cancelling-a-child-keeps-an-open-sibling ()
  (crew-test--with-project root
    (let* ((parent (crew-test--new root))
           (first (crew-test--child root parent))
           (second (crew-test--child root parent)))
      ;; Cancelling is the creator's or the human's; it cascades down, and
      ;; an ancestor that still holds open work stays exactly where it is.
      (ordo-crew-queue-done root "human" first "not needed" t)
      (should (equal (crew-test--state root first) "CANCELED"))
      (should (equal (crew-test--state root parent) "PENDING"))
      (crew-test--finish root second)
      (should (equal (crew-test--state root parent) "HANDED")))))

(defun crew-test--refusal (root actor id)
  "Return the message a claim of ID by ACTOR was refused with, or nil.
The error's own data, which is what the crew MCP tool result carries to
the member, not `error-message-string', which adds a prefix and quotes
it."
  (condition-case err
      (progn (ordo-crew-queue-claim root actor id) nil)
    (ordo-crew-error (cadr err))))

(defun crew-test--should-stop-and-park (why)
  "Assert WHY, a refused claim's message, says what to do about it.
A member reads the refusal as a tool result with nothing beside it, so
it has to carry the whole instruction."
  (should (string-match-p "\\`Claim refused: " why))
  (should (string-match-p "is still PENDING, not ACTIVE" why))
  (should (string-match-p "Stop here" why))
  (should (string-match-p "Do not work in this tree" why))
  (should (string-match-p "crew_park" why))
  (should (string-match-p (regexp-quote ordo-crew--claim-question-options) why))
  (should (string-match-p "Put this refusal in `evidence'" why)))

(ert-deftest crew-queue-a-refused-claim-says-stop-and-park ()
  (crew-test--with-project root
    (crew-test--repo root)
    (let ((id (crew-test--new root)))
      (write-region "scratch\n" nil (expand-file-name "scratch.txt" root))
      (let ((why (crew-test--refusal root "owner@x" id)))
        (should (string-match-p "the working tree has uncommitted changes" why))
        ;; The question it tells the member to park, ready to pass on.
        (should (string-match-p
                 (regexp-quote (ordo-crew--claim-question
                                id "the working tree has uncommitted changes"))
                 why))
        (crew-test--should-stop-and-park why))
      (delete-file (expand-file-name "scratch.txt" root))
      (ordo-crew-queue-claim root "owner@x" id)
      (should (equal (plist-get (ordo-crew-queue-get root id) :state) "ACTIVE")))))

(ert-deftest crew-queue-every-disagreement-reads-the-same-way ()
  ;; What this changes is the refusal, never when a claim is refused.
  (crew-test--with-project root
    (crew-test--repo root)
    (let ((id (crew-test--new root)))
      (crew-test--git root "switch" "-q" "--orphan" "side")
      (crew-test--git root "commit" "-q" "--allow-empty" "-m" "unrelated")
      (let ((why (crew-test--refusal root "owner@x" id)))
        (should (string-match-p "does not descend from the recorded base" why))
        (crew-test--should-stop-and-park why))))
  (crew-test--with-project root
    (crew-test--repo root)
    (let ((id (crew-test--new root)))
      (crew-test--git root "switch" "-q" "-c" "elsewhere")
      (crew-test--git root "branch" "-q" "-D" "main")
      (let ((why (crew-test--refusal root "owner@x" id)))
        (should (string-match-p "the recorded branch main is gone" why))
        (crew-test--should-stop-and-park why)))))

(ert-deftest crew-queue-a-refused-claim-parks-the-question-it-gave ()
  ;; The loop the refusal prescribes: park with its question and its own
  ;; text as the evidence, and the human's answer returns the item to
  ;; PENDING, so "then re-claim" is true and the claim's check runs again.
  (crew-test--with-project root
    (crew-test--repo root)
    (let* ((id (crew-test--new root))
           (why nil))
      (write-region "scratch\n" nil (expand-file-name "scratch.txt" root))
      (setq why (crew-test--refusal root "owner@x" id))
      (should why)
      (ordo-crew-queue-park root "owner@x" id
                            (ordo-crew--claim-question
                             id "the working tree has uncommitted changes")
                            why)
      (let ((item (ordo-crew-queue-get root id)))
        (should (equal (plist-get item :state) "PARKED"))
        ;; The queue collapses runs of spaces onto one, so the stored
        ;; question is the question, cleaned.
        (should (equal (plist-get item :question)
                       (ordo-crew--clean-line
                        (ordo-crew--claim-question
                         id "the working tree has uncommitted changes"))))
        (should (string-match-p "Stop here" (plist-get item :evidence))))
      (should (equal (ordo-crew-queue-decide root id "1 — put back, then re-claim")
                     "owner@x"))
      (let ((item (ordo-crew-queue-get root id)))
        (should (equal (plist-get item :state) "PENDING"))
        (should (equal (plist-get item :decision) "1 — put back, then re-claim"))
        (should (string-match-p "decided by human: 1 — put back"
                                (car (last (plist-get item :log))))))
      ;; The answer is no way round the check: still dirty, still refused.
      (should (crew-test--refusal root "owner@x" id))
      (delete-file (expand-file-name "scratch.txt" root))
      (ordo-crew-queue-claim root "owner@x" id)
      (should (equal (crew-test--state root id) "ACTIVE")))))

(ert-deftest crew-queue-claim-accepts-a-head-descending-from-the-base ()
  (crew-test--with-project root
    (crew-test--repo root)
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@x")))
      ;; Another item's work landing moves HEAD forward; that is ordinary
      ;; flow, and the claim must still go through.
      (crew-test--git root "commit" "-q" "--allow-empty" "-m" "another landed")
      (ordo-crew-queue-claim root "owner@x" id)
      (should (equal (plist-get (ordo-crew-queue-get root id) :state) "ACTIVE")))))

(ert-deftest crew-queue-claim-refused-when-the-base-branch-is-gone ()
  (crew-test--with-project root
    (crew-test--repo root)
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@x")))
      (crew-test--git root "switch" "-q" "-c" "elsewhere")
      (crew-test--git root "branch" "-q" "-D" "main")
      (should-error (ordo-crew-queue-claim root "owner@x" id) :type 'ordo-crew-error))))

(ert-deftest crew-queue-a-non-git-root-still-works ()
  (crew-test--with-project root
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@x")))
      (should-not (plist-get (ordo-crew-queue-get root id) :base))
      (ordo-crew-queue-claim root "owner@x" id)
      (ordo-crew-queue-done root "owner@x" id
                                   "ITEM x | DONE | branch main | sha 1234567 | tests 0p/0f")
      (should (equal (plist-get (ordo-crew-queue-get root id) :state) "DONE")))))

(ert-deftest crew-queue-done-refused-when-the-sha-does-not-descend-from-the-base ()
  (crew-test--with-project root
    (crew-test--repo root)
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@x")))
      (ordo-crew-queue-claim root "owner@x" id)
      (crew-test--git root "switch" "-q" "--orphan" "side")
      (crew-test--git root "commit" "-q" "--allow-empty" "-m" "unrelated")
      (let ((sha (crew-test--git-out root "rev-parse" "HEAD")))
        (should-error (ordo-crew-queue-done
                       root "owner@x" id
                       (format "ITEM %s | DONE | branch side | sha %s | tests 1p/0f" id sha))
                      :type 'ordo-crew-error)
        (should (equal (plist-get (ordo-crew-queue-get root id) :state) "ACTIVE"))))))

(ert-deftest crew-queue-done-accepts-a-sha-descending-from-the-base ()
  (crew-test--with-project root
    (crew-test--repo root)
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@x")))
      (ordo-crew-queue-claim root "owner@x" id)
      (crew-test--git root "commit" "-q" "--allow-empty" "-m" "work")
      (let ((sha (crew-test--git-out root "rev-parse" "HEAD")))
        (ordo-crew-queue-done root "owner@x" id
                                     (format "ITEM %s | DONE | branch main | sha %s | tests 1p/0f"
                                             id sha))
        (should (equal (plist-get (ordo-crew-queue-get root id) :state) "DONE"))))))

(ert-deftest crew-queue-done-refused-when-the-named-branch-is-not-on-the-base ()
  (crew-test--with-project root
    (crew-test--repo root)
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@x")))
      (ordo-crew-queue-claim root "owner@x" id)
      (crew-test--git root "switch" "-q" "--orphan" "side")
      (crew-test--git root "commit" "-q" "--allow-empty" "-m" "unrelated")
      (should-error (ordo-crew-queue-done root "owner@x" id
                                                 "ITEM x | DONE | branch side | next: check"
                                                 nil nil "side")
                    :type 'ordo-crew-error)
      (should (equal (plist-get (ordo-crew-queue-get root id) :state) "ACTIVE")))))

;;; Inherited base, and the check-role carve-out

(ert-deftest crew-queue-handoff-child-inherits-the-base ()
  (crew-test--with-project root
    (let* ((base (crew-test--repo root))
           (id (ordo-crew-queue-create root "human" :title "T" :owner "owner@x")))
      (ordo-crew-queue-claim root "owner@x" id)
      (crew-test--git root "commit" "-q" "--allow-empty" "-m" "work")
      (let* ((tip (crew-test--git-out root "rev-parse" "HEAD"))
             (child (ordo-crew-queue-handoff
                     root "owner@x" id "check@x"
                     (format "ITEM %s | DONE | branch main | sha %s | tests 1p/0f" id tip)))
             (item (ordo-crew-queue-get root child)))
        (should (equal (plist-get item :base) base))
        (should (equal (plist-get item :base-branch) "main"))
        (should-not (equal (plist-get item :base) tip))))))

(ert-deftest crew-queue-a-check-claims-over-dirt-but-an-owner-does-not ()
  (crew-test--with-project root
    (crew-test--repo root)
    (let ((owner-id (ordo-crew-queue-create root "human" :title "A" :owner "owner@x"))
          (check-id (ordo-crew-queue-create root "human" :title "B" :owner "check@x")))
      (write-region "scratch\n" nil (expand-file-name "scratch.txt" root))
      (should-error (ordo-crew-queue-claim root "owner@x" owner-id)
                    :type 'ordo-crew-error)
      (ordo-crew-queue-claim root "check@x" check-id)
      (should (equal (plist-get (ordo-crew-queue-get root check-id) :state) "ACTIVE")))))

(ert-deftest crew-queue-a-check-is-still-refused-when-head-diverged ()
  (crew-test--with-project root
    (crew-test--repo root)
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "check@x")))
      (crew-test--git root "switch" "-q" "--orphan" "side")
      (crew-test--git root "commit" "-q" "--allow-empty" "-m" "unrelated")
      (should-error (ordo-crew-queue-claim root "check@x" id) :type 'ordo-crew-error)
      (should (equal (plist-get (ordo-crew-queue-get root id) :state) "PENDING")))))

(ert-deftest crew-queue-a-check-is-still-refused-when-the-branch-is-gone ()
  (crew-test--with-project root
    (crew-test--repo root)
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "check@x")))
      (crew-test--git root "switch" "-q" "-c" "elsewhere")
      (crew-test--git root "branch" "-q" "-D" "main")
      (should-error (ordo-crew-queue-claim root "check@x" id) :type 'ordo-crew-error))))

(ert-deftest crew-queue-a-check-claims-in-a-non-git-root ()
  (crew-test--with-project root
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "check@x")))
      (should-not (plist-get (ordo-crew-queue-get root id) :base))
      (ordo-crew-queue-claim root "check@x" id)
      (should (equal (plist-get (ordo-crew-queue-get root id) :state) "ACTIVE")))))

(ert-deftest crew-queue-clean-claim-roles-default-is-check ()
  (should (equal ordo-crew-clean-claim-roles '("check"))))

(ert-deftest crew-queue-clean-claim-roles-nil-exempts-nobody ()
  (crew-test--with-project root
    (crew-test--repo root)
    (let ((ordo-crew-clean-claim-roles nil)
          (id (ordo-crew-queue-create root "human" :title "T" :owner "check@x")))
      (write-region "scratch\n" nil (expand-file-name "scratch.txt" root))
      (should-error (ordo-crew-queue-claim root "check@x" id) :type 'ordo-crew-error))))

;;; Review of 2026-12-07

(ert-deftest crew-queue-a-hand-off-under-a-parent-leaves-the-parent-open ()
  ;; The walk ran before the hand-off's new item existed, so the parent
  ;; closed "with its descendants" while the checker's item was PENDING.
  (crew-test--with-project root
    (let* ((parent (crew-test--new root "lead@x"))
           (build (crew-test--child root parent)))
      (ordo-crew-queue-claim root "owner@x" build)
      (let ((check (ordo-crew-queue-handoff root "owner@x" build "check@x" "s")))
        (should (equal (crew-test--state root parent) "PENDING"))
        (ordo-crew-queue-claim root "check@x" check)
        (ordo-crew-queue-done root "check@x" check "good")
        (should (equal (crew-test--state root parent) "HANDED"))))))

(ert-deftest crew-queue-an-open-grandchild-holds-the-top-open ()
  ;; A hand-off's item hangs under the item it closed, so open work can be
  ;; two links below a parent whose direct children are all closed.
  (crew-test--with-project root
    (let* ((top (crew-test--new root "lead@x"))
           (first (crew-test--child root top))
           (second (crew-test--child root top)))
      (ordo-crew-queue-claim root "owner@x" first)
      (ordo-crew-queue-handoff root "owner@x" first "check@x" "s")
      (crew-test--finish root second)
      (should (equal (crew-test--state root top) "PENDING")))))

(ert-deftest crew-queue-an-active-ancestor-is-its-owners-to-close ()
  (crew-test--with-project root
    (let ((top (crew-test--new root "lead@x")))
      (ordo-crew-queue-claim root "lead@x" top)
      (crew-test--finish root (crew-test--child root top))
      (should (equal (crew-test--state root top) "ACTIVE"))
      (ordo-crew-queue-done root "lead@x" top "all in")
      (should (equal (crew-test--state root top) "DONE")))))

(ert-deftest crew-queue-a-parent-the-queue-lacks-cannot-strand-an-item ()
  ;; A typo is refused at the create.  A parent that was archived ends the
  ;; walk; it used to fail every close of the child, a cancel included.
  (crew-test--with-project root
    (should-error (crew-test--child root "c-typo") :type 'ordo-crew-error)
    (let ((build (crew-test--new root)))
      (ordo-crew-queue-claim root "owner@x" build)
      (let ((check (ordo-crew-queue-handoff root "owner@x" build "check@x" "s")))
        (crew-test--age root build 30)
        (should (= (ordo-crew-queue-archive root) 1))
        (ordo-crew-queue-claim root "check@x" check)
        (ordo-crew-queue-done root "check@x" check "good")
        (should (equal (crew-test--state root check) "DONE"))))))

(ert-deftest crew-queue-a-failed-hand-off-leaves-the-source-active ()
  ;; One write: the source is not left HANDED with no item after it.
  (crew-test--with-project root
    (let ((id (crew-test--new root)))
      (ordo-crew-queue-claim root "owner@x" id)
      (cl-letf (((symbol-function 'ordo-crew--put-base) (lambda (&rest _) (error "Disk full"))))
        (should-error (ordo-crew-queue-handoff root "owner@x" id "check@x" "s")))
      (should (equal (crew-test--state root id) "ACTIVE"))
      (should (= (length (ordo-crew-queue-list root)) 1)))))

(ert-deftest crew-queue-a-claim-is-checked-in-the-members-own-worktree ()
  ;; Dirt in the crew root is not the lane's, and dirt in the lane is.
  (crew-test--with-project root
    (crew-test--repo root)
    (let* ((lane (file-name-as-directory (make-temp-file "crew-lane" t)))
           (ordo-crew-queue-workdir-function
            (lambda (member _root) (and (equal member "owner@x") lane)))
           (id (crew-test--new root)))
      (delete-directory lane)
      (crew-test--git root "worktree" "add" "-q" "-b" "lane" lane)
      (write-region "x" nil (expand-file-name "root-dirt.txt" root))
      (write-region "x" nil (expand-file-name "lane-dirt.txt" lane))
      (should (string-match-p "uncommitted" (crew-test--refusal root "owner@x" id)))
      (delete-file (expand-file-name "lane-dirt.txt" lane))
      (ordo-crew-queue-claim root "owner@x" id)
      (should (equal (crew-test--state root id) "ACTIVE")))))

(ert-deftest crew-queue-a-sha-is-a-whole-hex-word ()
  (should-not (ordo-crew--reason-sha "ITEM x | DONE | sha added in the next commit"))
  (should-not (ordo-crew--reason-sha "sha deadline moved"))
  (should-not (ordo-crew--reason-sha "sha none"))
  (should (equal (ordo-crew--reason-sha "ITEM x | DONE | branch b | sha 0a1b2c3 | tests 1p/0f")
                 "0a1b2c3")))

(ert-deftest crew-queue-survives-its-file-being-removed ()
  ;; A live buffer whose file was deleted failed every call until it died.
  (crew-test--with-project root
    (crew-test--new root)
    (delete-file (ordo-crew-queue-file root))
    (should (null (ordo-crew-queue-list root)))
    (let ((id (crew-test--new root)))
      (should (equal (crew-test--state root id) "PENDING"))
      (should (= (length (ordo-crew-queue-list root)) 1)))))

(ert-deftest crew-queue-a-read-creates-no-queue-file ()
  (crew-test--with-project root
    (should (null (ordo-crew-queue-list root)))
    (should-error (ordo-crew-queue-get root "c-none") :type 'ordo-crew-error)
    (should-not (ordo-crew-queue-find-request root "owner@x" "r-1"))
    (should-not (file-exists-p (ordo-crew-queue-file root)))))

;;; Send-back of 2026-12-08

(ert-deftest crew-queue-a-note-that-quotes-a-claim-is-not-a-claim ()
  ;; The never-claimed test matched any log line, so a note was a way
  ;; round the claim's check.
  (crew-test--with-project root
    (let ((id (crew-test--new root)))
      (ordo-crew-queue-note root "owner@x" id "see [c-1] claimed by owner@x")
      (ordo-crew-queue-park root "owner@x" id "Which? (1) a; (2) b")
      (ordo-crew-queue-decide root id "1")
      (should (equal (crew-test--state root id) "PENDING")))))

(defun crew-test--clone (root)
  "Clone ROOT's repository into a fresh directory and return it."
  (let ((dir (file-name-as-directory (make-temp-file "crew-clone" t))))
    (crew-test--git root "clone" "-q" root dir)
    dir))

(ert-deftest crew-queue-a-done-is-checked-in-the-members-own-directory ()
  ;; The commit exists only where the member works; the root lacks it.
  (crew-test--with-project root
    (crew-test--repo root)
    (let* ((lane (crew-test--clone root))
           (ordo-crew-queue-workdir-function (lambda (_member _root) lane))
           (id (crew-test--new root)))
      (ordo-crew-queue-claim root "owner@x" id)
      (crew-test--git lane "commit" "-q" "--allow-empty" "-m" "work")
      (ordo-crew-queue-done root "owner@x" id
                            (format "ITEM %s | DONE | branch main | sha %s | tests 1p/0f"
                                    id (crew-test--git-out lane "rev-parse" "HEAD")))
      (should (equal (crew-test--state root id) "DONE")))))

(ert-deftest crew-queue-a-relative-member-directory-is-relative-to-the-root ()
  ;; It was expanded in the queue buffer, against the crew directory.
  (crew-test--with-project root
    (let ((ordo-crew-queue-workdir-function (lambda (_member _root) "lane")))
      (crew-test--new root)
      (with-current-buffer (find-buffer-visiting (ordo-crew-queue-file root))
        (should (equal (ordo-crew--workdir root "owner@x")
                       (file-name-as-directory (expand-file-name "lane" root))))))))

(ert-deftest crew-queue-an-unresolved-member-directory-refuses-the-claim ()
  ;; Falling back to the root checked the wrong tree and said nothing.
  (crew-test--with-project root
    (crew-test--repo root)
    (let ((id (crew-test--new root))
          (ordo-crew-queue-workdir-function (lambda (&rest _) (error "No such member"))))
      (should (string-match-p "Cannot tell which directory owner@x works in"
                              (crew-test--refusal root "owner@x" id)))
      (should (equal (crew-test--state root id) "PENDING")))))

(ert-deftest crew-queue-a-directory-outside-the-repository-is-named-as-one ()
  (crew-test--with-project root
    (crew-test--repo root)
    (let* ((id (crew-test--new root))
           (other (file-name-as-directory (make-temp-file "crew-other" t)))
           (ordo-crew-queue-workdir-function (lambda (&rest _) other)))
      ;; Its own history: `crew-test--repo' would make the same commit.
      (crew-test--git other "init" "-q" "-b" "main")
      (crew-test--git other "commit" "-q" "--allow-empty" "-m" "another project")
      (should (string-match-p "not a checkout of the crew's repository"
                              (crew-test--refusal root "owner@x" id))))))

;;; Owner decision of 2026-12-08: who may name a parent

(ert-deftest crew-queue-a-parent-is-an-item-you-own-or-created ()
  ;; A child that closes can close its parent, so a stranger naming one
  ;; could close another member's unclaimed item.
  (crew-test--with-project root
    (let ((top (ordo-crew-queue-create root "lead@x" :title "Top" :owner "owner@x")))
      (dolist (actor '("owner@x" "lead@x" "human"))
        (should (ordo-crew-queue-create root actor :title "Part" :owner "check@x" :parent top)))
      (let ((err (should-error (ordo-crew-queue-create root "check@x" :title "Mine"
                                                        :owner "check@x" :parent top)
                               :type 'ordo-crew-error)))
        (should (string-match-p "a parent must be an item you own or created" (cadr err))))
      (should (= (length (ordo-crew-queue-list root)) 4))
      ;; A hand-off's new item hangs under the item its owner handed off.
      (ordo-crew-queue-claim root "owner@x" top)
      (should (ordo-crew-queue-handoff root "owner@x" top "check@x" "s")))))

(ert-deftest crew-queue-a-claim-in-a-spaced-project-name-counts ()
  ;; Member names are role@<basename of root>, and a basename may hold a space.
  (let* ((ordo-crew-directory (file-name-as-directory (make-temp-file "crew-q" t)))
         (root (let ((d (expand-file-name "my app/" (make-temp-file "crew-root" t))))
                 (make-directory d t) d))
         (owner "owner@my app")
         (ordo-crew-changed-hook nil)
         (id (ordo-crew-queue-create root "human" :title "T" :owner owner)))
    (ordo-crew-queue-claim root owner id)
    (ordo-crew-queue-park root owner id "Which? (1) a; (2) b")
    (ordo-crew-queue-decide root id "1")
    (should (equal (plist-get (ordo-crew-queue-get root id) :state) "ACTIVE"))))

(defun crew-test--file-text (file)
  "Return the contents of FILE."
  (with-temp-buffer (insert-file-contents file) (buffer-string)))

(ert-deftest crew-queue-save-replaces-the-file ()
  "A save writes a new file and renames it over the queue, so a kill
part-way through leaves the old queue whole."
  (crew-test--with-project root
    (ordo-crew-queue-create root "human" :title "A" :owner "o@x")
    (let* ((file (ordo-crew-queue-file root))
           (inode (file-attribute-inode-number (file-attributes file))))
      (ordo-crew-queue-create root "human" :title "B" :owner "o@x")
      (should-not (equal inode (file-attribute-inode-number (file-attributes file))))
      (should (equal (mapcar (lambda (i) (plist-get i :title)) (ordo-crew-queue-list root))
                     '("A" "B")))
      (should (equal (directory-files ordo-crew-directory nil "\\`[^.]")
                     (list (file-name-nondirectory file)))))))

(ert-deftest crew-queue-failed-save-leaves-the-queue-usable ()
  "A save that fails reaches the caller, and the next write still works."
  (crew-test--with-project root
    (ordo-crew-queue-create root "human" :title "A" :owner "o@x")
    (let* ((file (ordo-crew-queue-file root))
           (before (crew-test--file-text file)))
      (cl-letf (((symbol-function 'save-buffer)
                 (lambda (&rest _) (signal 'file-error '("Writing" "No space left on device")))))
        (should-error (ordo-crew-queue-create root "human" :title "Lost" :owner "o@x")
                      :type 'file-error))
      (should (equal (crew-test--file-text file) before))
      (ordo-crew-queue-create root "human" :title "B" :owner "o@x")
      (should (equal (mapcar (lambda (i) (plist-get i :title)) (ordo-crew-queue-list root))
                     '("A" "B"))))))

(ert-deftest crew-queue-quit-leaves-the-queue-usable ()
  "A quit during the save reaches the caller, and the next write still works."
  (crew-test--with-project root
    (ordo-crew-queue-create root "human" :title "A" :owner "o@x")
    (let* ((file (ordo-crew-queue-file root))
           (before (crew-test--file-text file)))
      (cl-letf (((symbol-function 'save-buffer) (lambda (&rest _) (signal 'quit nil))))
        (should (eq (condition-case nil
                        (progn (ordo-crew-queue-create root "human" :title "Lost" :owner "o@x")
                               'returned)
                      (quit 'quit))
                    'quit)))
      (should (equal (crew-test--file-text file) before))
      (ordo-crew-queue-create root "human" :title "B" :owner "o@x")
      (should (equal (mapcar (lambda (i) (plist-get i :title)) (ordo-crew-queue-list root))
                     '("A" "B"))))))

(ert-deftest crew-queue-failed-archive-save-leaves-the-archive-usable ()
  "The archive file is written the same way as the queue."
  (crew-test--with-project root
    (progn
      (crew-test--closed root "Old" nil 10)
      (cl-letf (((symbol-function 'save-buffer)
                 (lambda (&rest _) (signal 'file-error '("Writing" "No space left on device")))))
        (should-error (ordo-crew-queue-archive root 7) :type 'file-error))
      (should (= (ordo-crew-queue-archive root 7) 1))
      (should (= (length (ordo-crew-archive-list root)) 1)))))

(defun crew-test--parked-unfiltered ()
  "What `ordo-crew-parked' returns when every queue file is parsed."
  (cl-letf (((symbol-function 'ordo-crew--file-parked-p) #'always))
    (ordo-crew-parked)))

(defmacro crew-test--counting-parses (count &rest body)
  "Run BODY with COUNT bound to how many queue files were parsed so far."
  (declare (indent 1))
  `(let* ((,count 0)
          (parse (symbol-function 'ordo-crew--file-items)))
     (cl-letf (((symbol-function 'ordo-crew--file-items)
                (lambda (file) (cl-incf ,count) (funcall parse file))))
       ,@body)))

(ert-deftest crew-queue-parked-skips-the-parse-without-a-parked-heading ()
  "A queue with no PARKED heading is answered from its text alone."
  (crew-test--with-project root
    (let ((id (crew-test--new root)))
      (ordo-crew-queue-claim root "owner@x" id)
      (crew-test--counting-parses parses
        (should-not (ordo-crew-parked))
        (should (= parses 0))))))

(ert-deftest crew-queue-parked-matches-the-full-parse ()
  "The text check never changes which items come back, or their order."
  (crew-test--with-project root
    (let ((other (let ((d (expand-file-name "other-app/" (make-temp-file "crew-root" t))))
                   (make-directory d t) d)))
      (dolist (r (list root other))
        (dolist (title '("One" "Two" "Three"))
          (let ((id (ordo-crew-queue-create r "human" :title title :owner "owner@x")))
            (unless (equal title "Two")
              (ordo-crew-queue-claim r "owner@x" id)
              (ordo-crew-queue-park r "owner@x" id "Q?")))))
      (crew-test--counting-parses parses
        (let ((parked (ordo-crew-parked)))
          (should (= parses 2))
          (should (= (length parked) 4))
          (should (equal parked (crew-test--parked-unfiltered))))))))

(ert-deftest crew-queue-parked-ignores-the-word-outside-a-state ()
  "PARKED in a body, in a title or inside another word is not a state."
  (crew-test--with-project root
    (ordo-crew-queue-create root "human" :title "PARKED cars" :owner "owner@x"
                            :brief "PARKED\n- PARKED on human\nUNPARKED PARKED")
    (ordo-crew-queue-create root "human" :title "T" :owner "owner@x")
    (let ((file (ordo-crew-queue-file root)))
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-max))
        (insert "* PARKEDX not a state\n* parked lower case\n* PENDING PARKED later\n"
                "** UNPARKED child\n")
        (write-region nil nil file nil 'silent))
      (should-not (crew-test--parked-unfiltered))
      (crew-test--counting-parses parses
        (should-not (ordo-crew-parked))
        (should (= parses 0))))))

(ert-deftest crew-queue-parked-reads-an-oddly-spaced-heading-like-org ()
  "A hand-edited PARKED heading that Org accepts is still found."
  (crew-test--with-project root
    (let ((id (crew-test--new root)))
      (ordo-crew-queue-claim root "owner@x" id)
      (ordo-crew-queue-park root "owner@x" id "Q?")
      (let ((file (ordo-crew-queue-file root)))
        (with-temp-buffer
          (insert-file-contents file)
          (goto-char (point-min))
          (re-search-forward "^\\* PARKED ")
          (replace-match "*  PARKED\t")
          (write-region nil nil file nil 'silent)))
      (should (equal (ordo-crew-parked) (crew-test--parked-unfiltered))))))

(ert-deftest crew-queue-warns-once-about-a-sync-conflict-copy ()
  "A conflict copy holds another machine's writes, so it is reported."
  (crew-test--with-project root
    (crew-test--new root)
    (let* ((file (ordo-crew-queue-file root))
           (copy (concat (file-name-sans-extension file)
                         ".sync-conflict-20260930-101112-ABCDEF.org"))
           (ordo-crew--conflicts-warned nil)
           warnings)
      (copy-file file copy)
      (cl-letf (((symbol-function 'display-warning)
                 (lambda (_type message &rest _) (push message warnings))))
        (ordo-crew-parked)
        (ordo-crew-parked))
      (should (= (length warnings) 1))
      (should (string-match-p (regexp-quote (file-name-nondirectory copy)) (car warnings))))))

;;;; Pool items

(ert-deftest crew-queue-kind-survives-a-write-and-a-read ()
  (crew-test--with-project root
    (let* ((id (ordo-crew-queue-create root "lead" :title "Build it" :owner "pool"
                                       :kind "build" :ref "T-1"))
           (item (ordo-crew-queue-get root id))
           (plain (ordo-crew-queue-get
                   root (ordo-crew-queue-create root "human" :title "T" :owner "owner@x"))))
      (should (equal (plist-get item :kind) "build"))
      (should (equal (plist-get item :owner) "pool"))
      (should (ordo-crew-pool-item-p item))
      (should (ordo-crew-waiting-pool-item-p item))
      (should (equal (plist-get (car (ordo-crew-queue-list root "pool")) :kind) "build"))
      (should-not (plist-get plain :kind))
      (should-not (ordo-crew-pool-item-p plain))
      (should-not (ordo-crew-waiting-pool-item-p plain)))))

(ert-deftest crew-queue-kind-and-the-owner-pool-come-together ()
  (crew-test--with-project root
    (should-error (ordo-crew-queue-create root "human" :title "T" :owner "pool")
                  :type 'ordo-crew-error)
    (should-error (ordo-crew-queue-create root "human" :title "T" :owner "owner@x"
                                          :kind "build")
                  :type 'ordo-crew-error)
    (should-error (ordo-crew-queue-create root "human" :title "T" :owner "w-1@my-app"
                                          :kind "build")
                  :type 'ordo-crew-error)
    (should-not (ordo-crew-queue-list root))))

(ert-deftest crew-queue-assign-moves-a-waiting-item-to-a-slot ()
  (crew-test--with-project root
    (let* ((seen nil)
           (id (ordo-crew-queue-create root "lead" :title "T" :owner "pool" :kind "review"))
           (ordo-crew-changed-hook (list (lambda (_r i v) (push (list i v) seen)))))
      (ordo-crew-queue-assign root id "w-2@my-app")
      (let ((item (ordo-crew-queue-get root id)))
        (should (equal (plist-get item :owner) "w-2@my-app"))
        (should (equal (plist-get item :state) "PENDING"))
        (should (equal (plist-get item :kind) "review"))
        (should (ordo-crew-pool-item-p item))
        (should-not (ordo-crew-waiting-pool-item-p item))
        (should (string-match-p "assigned to w-2@my-app" (car (last (plist-get item :log))))))
      (should (equal seen (list (list id 'assign))))
      ;; A second assignment finds the item already taken.
      (should-error (ordo-crew-queue-assign root id "w-1@my-app") :type 'ordo-crew-error)
      (should (equal (plist-get (ordo-crew-queue-get root id) :owner) "w-2@my-app")))))

(ert-deftest crew-queue-assign-refuses-what-is-not-waiting ()
  (crew-test--with-project root
    (let ((active (ordo-crew-queue-create root "lead" :title "A" :owner "pool" :kind "build"))
          (plain (ordo-crew-queue-create root "human" :title "B" :owner "owner@x"))
          (waiting (ordo-crew-queue-create root "lead" :title "C" :owner "pool" :kind "build")))
      ;; An ACTIVE pool item: a slot claimed it.
      (ordo-crew-queue-assign root active "w-1@my-app")
      (ordo-crew-queue-claim root "w-1@my-app" active)
      (should-error (ordo-crew-queue-assign root active "w-2@my-app") :type 'ordo-crew-error)
      (should (equal (plist-get (ordo-crew-queue-get root active) :owner) "w-1@my-app"))
      ;; An item with no kind, owned by a member.
      (should-error (ordo-crew-queue-assign root plain "w-2@my-app") :type 'ordo-crew-error)
      (should (equal (plist-get (ordo-crew-queue-get root plain) :owner) "owner@x"))
      ;; Only a slot's name can be given a pool item: a named member and
      ;; the reserved names are refused.
      (dolist (name '("owner@my-app" "check" "pool" "human" "gate" "lead" ""))
        (should-error (ordo-crew-queue-assign root waiting name) :type 'ordo-crew-error))
      (should (ordo-crew-waiting-pool-item-p (ordo-crew-queue-get root waiting))))))

(ert-deftest crew-queue-handoff-to-pool-makes-a-waiting-item ()
  (crew-test--with-project root
    (let* ((sha (crew-test--repo root))
           (id (ordo-crew-queue-create root "lead" :title "T" :owner "pool" :kind "build"
                                       :ref "T-9"))
           (_ (ordo-crew-queue-assign root id "w-1@my-app"))
           (_ (ordo-crew-queue-claim root "w-1@my-app" id))
           ;; The branch is on the source item, and the hand-off passes none.
           (_ (ordo-crew-queue-set-branch root "w-1@my-app" id "crew/t-9"))
           (new (ordo-crew-queue-handoff root "w-1@my-app" id "pool" "built" nil nil
                                         nil nil "review"))
           (item (ordo-crew-queue-get root new)))
      (should (ordo-crew-waiting-pool-item-p item))
      (should (equal (plist-get item :kind) "review"))
      (should (equal (plist-get item :from) "w-1@my-app"))
      (should (equal (plist-get item :ref) "T-9"))
      (should (equal (plist-get item :branch) "crew/t-9"))
      (should (plist-get item :base))
      (should (equal (plist-get item :base) sha))
      (should (equal (plist-get item :base-branch) "main"))
      (should (equal (plist-get item :parent) id))
      ;; Without a kind nothing is handed off.
      (let* ((second (ordo-crew-queue-create root "lead" :title "U" :owner "pool"
                                             :kind "build")))
        (ordo-crew-queue-assign root second "w-1@my-app")
        (ordo-crew-queue-claim root "w-1@my-app" second)
        (should-error (ordo-crew-queue-handoff root "w-1@my-app" second "pool" "built")
                      :type 'ordo-crew-error)
        (should (equal (plist-get (ordo-crew-queue-get root second) :state) "ACTIVE"))))))

;;; ordo-crew-queue-test.el ends here
