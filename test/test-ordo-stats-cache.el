;;; test-ordo-stats-cache.el --- the header line must not query on every redisplay -*- lexical-binding: t; -*-
(require 'ert)
(require 'cl-lib)
(defvar asc-root (expand-file-name ".." (file-name-directory
                                        (or load-file-name buffer-file-name))))
(add-to-list 'load-path asc-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-test-vec0)
(ordo-test-ensure-vec0-or-skip!)
(require 'ordo)
(require 'ordo-index)
(require 'ordo-tool)
(require 'ordo-test-helpers)

(defmacro asc-with-counted-stats (var &rest body)
  "Run BODY with `ordo-index-stats' counted into VAR and the cache cleared.
The real query is replaced, so these tests never touch a database --
what is under test is the caching, not the SQL."
  (declare (indent 1))
  `(let ((,var 0)
         (ordo-index--stats-cache nil)
         (ordo-index--write-generation 0))
     (cl-letf (((symbol-function 'ordo-index-stats)
                (lambda () (setq ,var (1+ ,var)) '(("file" . 7)))))
       ,@body)))

(ert-deftest asc-cached-agrees-with-uncached ()
  (asc-with-counted-stats calls
    (should (equal (ordo-index-stats-cached) (ordo-index-stats)))))

(ert-deftest asc-second-call-inside-ttl-does-not-query ()
  "The whole point: `:eval' in `header-line-format' runs on every
redisplay, and the underlying GROUP BY costs ~30 ms warm / ~810 ms cold
on a real corpus."
  (asc-with-counted-stats calls
    (let ((ordo-index-stats-cache-ttl 60))
      (ordo-index-stats-cached)
      (ordo-index-stats-cached)
      (ordo-index-stats-cached)
      (should (= calls 1)))))

(ert-deftest asc-write-generation-bump-invalidates ()
  (asc-with-counted-stats calls
    (let ((ordo-index-stats-cache-ttl 60))
      (ordo-index-stats-cached)
      (should (= calls 1))
      (ordo-index--bump-write-generation)
      (ordo-index-stats-cached)
      (should (= calls 2)))))

(ert-deftest asc-ttl-expiry-invalidates ()
  "Covers writes this Emacs cannot see -- a reindex from a second Emacs,
or a batch job -- which the generation counter alone would miss."
  (asc-with-counted-stats calls
    (let ((ordo-index-stats-cache-ttl 60))
      (ordo-index-stats-cached)
      (should (= calls 1))
      ;; Backdate the cache rather than sleeping.
      (setf (nth 1 ordo-index--stats-cache) (time-subtract (current-time) 3600))
      (ordo-index-stats-cached)
      (should (= calls 2)))))

(ert-deftest asc-zero-ttl-disables-caching ()
  (asc-with-counted-stats calls
    (let ((ordo-index-stats-cache-ttl 0))
      (ordo-index-stats-cached)
      (ordo-index-stats-cached)
      (should (= calls 2)))))

(ert-deftest asc-indexing-a-source-bumps-the-generation ()
  "Integration: the counter is only useful if the real write path moves it."
  (let ((ordo-embedding-size 3))
    (ordo-test-with-temp-db
     (let ((before ordo-index--write-generation))
       (cl-letf (((symbol-function 'llm-embedding)
                  (lambda (_p _t) [0.1 0.2 0.3])))
         (ordo-index-source
          (list :kind "file" :path "/tmp/asc.txt"
                :chunks (list (list :text "hello" :line-start 1 :line-end 1)))
          "asc-coll"))
       (should (> ordo-index--write-generation before))))))

(ert-deftest asc-tool-stats-never-reads-the-corpus ()
  "`ordo-tool-stats' is what an MCP client polls, on the daemon's one
thread.  The GROUP BY behind `:kinds' may not re-run inside the TTL, and
the content-hashing `ordo-freshness-report' -- every mutable source read,
every collection directory walked -- may not run at all: `:freshness'
comes from the metadata-only report."
  (let ((ordo-index--stats-cache nil)
        (ordo-index-stats-cache-ttl 60)
        (stats-calls 0))
    (cl-letf (((symbol-function 'ordo-index-stats)
               (lambda () (setq stats-calls (1+ stats-calls))
                 '(("file" . 7))))
              ((symbol-function 'ordo-freshness-report)
               (lambda () (error "ordo-tool-stats hashed the corpus"))))
      (ordo-test-with-temp-db
       (let ((first (ordo-tool-stats))
             (second (ordo-tool-stats)))
         (should (= stats-calls 1))
         (should (equal first second))
         (should (string-match-p "kinds" first))
         (should (string-match-p "freshness" first)))))))

(ert-deftest asc-a-reopened-database-does-not-serve-the-old-stats ()
  "The write generation does not move across a close and reopen, so the
cache is keyed on the connection as well."
  (let ((ordo-index--stats-cache nil)
        (ordo-index-stats-cache-ttl 60)
        (calls 0))
    (cl-letf (((symbol-function 'ordo-index-stats)
               (lambda () (setq calls (1+ calls)) nil)))
      (ordo-test-with-temp-db
       (ordo-db)
       (ordo-index-stats-cached)
       (ordo-index-stats-cached)
       (should (= calls 1))
       (ordo-close-db)
       (ordo-db)
       (ordo-index-stats-cached)
       (should (= calls 2))))))
