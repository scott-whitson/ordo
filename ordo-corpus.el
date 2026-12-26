;;; ordo-corpus.el --- point ordo at this machine's corpus -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; The configuration that makes ordo index and search the operator's own
;; machine: the embedder, every planned collection enabled, the watcher
;; that keeps the index current, and the `C-c i' search map.  ordo does not
;; load this file itself, because it sets global state and a key; a
;; consumer requires `ordo-corpus' when it wants that.
;;
;; Every path is derived from $HOME.  The assistant ordo replaced
;; hardcoded a home directory that existed on no machine here, so its
;; configuration corpus indexed nothing for six weeks while it kept
;; answering from the Emacs manuals and looked healthy.
;;
;; ordo opens its database lazily on the first query, and constructing
;; the embedding provider contacts nothing, so loading this file at
;; daemon start does not block on the embedder being up.

;;; Code:

(require 'ordo)
(require 'ordo-index)
(require 'ordo-scope)
(require 'ordo-search-ui)
(require 'ordo-watch)
(require 'llm)
(require 'llm-openai)

;;; Embedder

;; Embeddings come from the model server's `llama-server' on port 8081.
;;
;; `make-llm-openai-compatible', not `make-llm-openai': the latter is the
;; Responses API and takes no URL, so it would send every chunk and every
;; query to api.openai.com.  The trailing slash in the URL is required:
;; `llm' treats the URL as the prefix that `embeddings' is appended to.
;;
;; The model name is not a label.  "nomic-embed-text" is what the database
;; recorded when the vectors were made, and `ordo-check-embedder' refuses a
;; query whose model or width differs, so renaming it here would refuse
;; every search until a full re-embed recorded the new name.
;;
;; `ordo-embedding-size' must match the stored table's width.  A wider
;; model is not a settings change: it needs `ordo-recalculate-embeddings'
;; to re-embed every chunk first.
(setq ordo-embeddings-provider
      (make-llm-openai-compatible
       :url "http://127.0.0.1:8081/v1/"
       :embedding-model "nomic-embed-text"))
(setq ordo-embedding-size 768)

;; `llm' warns on every call, not once per load, when a provider reports
;; non-free terms, and `llm-openai-compatible' always reports OpenAI's
;; whatever its URL points at.  Every query and every indexed chunk would
;; log a licence notice for a vendor this never contacts.
(setq llm-warn-on-nonfree nil)

;;; Corpus

;; ordo enables only the builtin manuals by default, which would leave the
;; search knowing nothing about this machine.  Enable every collection the
;; plan builds, derived from the plan so the two cannot disagree.  The plan
;; and the directories are ordo's own defaults; `home' overlaps `vault',
;; and ~/.ordoignore, which belongs to the operator, excludes the overlap.
(setq ordo-enabled-collections (mapcar #'car ordo-index-plan))

;; Keep the mutable half of the corpus current.  Files here change through
;; git pulls and Syncthing as much as through editing, and neither runs
;; `after-save-hook', so the idle sweep is the part that matters.
(ordo-watch-mode 1)

;;; Commands and keys

;;;###autoload
(defun ordo-corpus-search (prompt)
  "Search the whole corpus for PROMPT."
  (interactive "sordo search> ")
  (ordo-search-show prompt))

(defun ordo-corpus--scoped-search (prompt preset)
  "Search PROMPT in the scope preset named PRESET.
A missing preset signals rather than searching the whole corpus, because
a scoped request must never broaden silently."
  (if-let* ((scope (alist-get preset ordo-scope-presets nil nil #'equal)))
      (ordo-search-show prompt scope)
    (user-error "ordo: No scope preset named %S" preset)))

;;;###autoload
(defun ordo-corpus-search-vault (prompt)
  "Search the org-roam vault for PROMPT."
  (interactive "sordo vault> ")
  (ordo-corpus--scoped-search prompt "vault"))

;;;###autoload
(defun ordo-corpus-search-options (prompt)
  "Search NixOS and Home Manager options for PROMPT."
  (interactive "sordo options> ")
  (ordo-corpus--scoped-search prompt "options"))

(defvar ordo-corpus-command-map
  (let ((map (make-sparse-keymap)))
    (keymap-set map "i" #'ordo-corpus-search)
    (keymap-set map "n" #'ordo-corpus-search-vault)
    (keymap-set map "o" #'ordo-corpus-search-options)
    (keymap-set map "R" #'ordo-reindex-all)
    (keymap-set map "c" #'ordo-reindex-cancel)
    map)
  "Keymap for ordo's search and index commands, bound to `C-c i'.")

(keymap-set global-map "C-c i" ordo-corpus-command-map)

(provide 'ordo-corpus)
;;; ordo-corpus.el ends here
