;;; test-ordo-offline.el --- ordo makes no outbound requests -*- lexical-binding: t; -*-
(require 'ert)
(defvar ao-root (expand-file-name ".." (file-name-directory
                                        (or load-file-name buffer-file-name))))
(add-to-list 'load-path ao-root)

(defconst ao-forbidden
  '("ordo-tika-url" "ordo-searxng-url" "ordo-pandoc-executable"
    "ordo-web-search-function" "ordo-webpage-extraction-function"
    "ordo-complex-file-extraction-function" "ordo-web-pages-limit"
    "ordo-supported-complex-document" "duckduckgo" "searxng"
    "ellama" "ordo-retrieve-ask" "ordo--add-context-row")
  "Identifiers that must not survive in ordo's code.

Scanned only from `;;; Code:' onward: the `;;; Changes:' block above it
is a GPL-3 statement of changes and accurately says Apache Tika,
pandoc and web search were removed -- that is prose naming what was
deleted, not a reintroduction of the deleted machinery, so it is out
of scope for this scan on purpose.

Loopback HTTP to a locally-running service is not \"network\" in the
sense this test polices: \"no network at query time\" means no
outbound internet access, not no localhost. Ollama on
localhost:11434 and the optional reranker's POST to 127.0.0.1 are
both loopback-only and are intentionally left alone -- do not add
them here.")

(defconst ao-policed-files '("ordo.el")
  "Files scanned for `ao-forbidden' identifiers.
The deleted answer and UI modules no longer need listing here; all live
ordo code is covered by scanning `ordo.el' and the dedicated no-back-glue
absence tests.")

(ert-deftest ao-no-network-identifiers ()
  (dolist (file ao-policed-files)
    (with-temp-buffer
      (insert-file-contents (expand-file-name file ao-root))
      (goto-char (point-min))
      (search-forward ";;; Code:")
      (let ((code-start (point)))
        (dolist (needle ao-forbidden)
          (goto-char code-start)
          (should-not (search-forward needle nil t)))))))

(ert-deftest ao-kinds-are-local-only ()
  (require 'ordo)
  (should (equal (ordo-kinds) '("file" "info" "org-node" "nix-option" "hm-option"))))
