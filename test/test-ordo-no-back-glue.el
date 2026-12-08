;;; test-ordo-no-back-glue.el --- ordo answers nothing, it retrieves -*- lexical-binding: t; -*-
;;
;; ordo used to assemble a prompt, stream a reply and render it in its own
;; buffer.  That layer is gone: ordo returns ranked chunks through `ordo-tool.el'
;; and `bin/ordo', and whatever agent drives it writes the prose.  A single-shot
;; tool-calling model cannot take ten retrieved chunks and write a paragraph,
;; so there is nothing to replace it WITH -- which is the point, not a gap.
;;
;; This suite pins the absence.  Deletions rot back in through a stray require
;; or a docstring example far more easily than features rot out.
(require 'ert)
(defvar anb-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path anb-root)
(require 'ordo)
;; `ordo-search-show' is the unconditional results-buffer entry point in the
;; separate search UI file.  Load that file explicitly here so this test
;; checks the search surface itself, not whether `ordo' happens to require it.
(require 'ordo-search-ui)
(require 'ordo-tool)

(ert-deftest anb-the-answer-buffer-is-gone ()
  "ordo-ui.el owned every part of the prose-answer surface."
  ;; ordo-ui.el is back as a copy of agent-shell's fragment UI; the answer
  ;; buffer's symbols below stay gone.
  (dolist (symbol '(ordo-answer-mode ordo-answer-mode-map ordo-ui-buffer
                    ordo-ui-begin-answer ordo-ui-stream-answer
                    ordo-ui-render-sources ordo-ui-follow-citation
                    ordo-ui-reask ordo-ui-follow-up ordo-ui-change-scope))
    (should-not (fboundp symbol))
    (should-not (boundp symbol))))

(ert-deftest anb-the-search-surface-survives ()
  "ordo-search-ui.el is a different file and is NOT part of this deletion.
`ordo-search' itself is deliberately nested inside `(when (require
'consult nil t) ...)' (ordo-search-ui.el:376), so it does NOT exist on a
machine without consult -- assert the file and its unconditional entry
point, never `ordo-search' itself."
  (should (file-exists-p (expand-file-name "ordo-search-ui.el" anb-root)))
  (should (fboundp 'ordo-search-show)))

(ert-deftest anb-the-prompt-layer-is-gone ()
  "ordo-answer.el assembled the prompt and streamed the reply."
  (should-not (featurep 'ordo-answer))
  (should-not (file-exists-p (expand-file-name "ordo-answer.el" anb-root)))
  (dolist (symbol '(ordo-answer-context-block ordo-answer-build-prompt
                    ordo-answer-request ordo-chat-prompt-template))
    (should-not (fboundp symbol))
    (should-not (boundp symbol))))

(ert-deftest anb-the-ask-commands-are-gone ()
  "Nothing in ordo takes a question and returns prose."
  (dolist (symbol '(ordo-ask ordo-ask-vault ordo-ask-options))
    (should-not (fboundp symbol))
    (should-not (commandp symbol))))

(ert-deftest anb-retrieval-still-answers-to-its-callers ()
  "The whole point of the deletion: retrieval is untouched."
  (should (fboundp 'ordo--find-similar))
  (should (fboundp 'ordo-scope-normalize))
  (should (fboundp 'ordo-tool-search-filtered)))

(ert-deftest anb-nothing-can-reach-a-chat-model ()
  "The provider, its model list, and the command that cycled them."
  (dolist (symbol '(ordo-chat-provider ordo-chat-models))
    (should-not (boundp symbol)))
  (should-not (fboundp 'ordo-toggle-chat-model)))

(ert-deftest anb-the-chat-model-reranker-is-gone ()
  "It existed to rerank with the chat model already installed.
There is no chat model installed."
  (should-not (featurep 'ordo-rerank-llm))
  (should-not (file-exists-p (expand-file-name "ordo-rerank-llm.el" anb-root)))
  (should-not (fboundp 'ordo-rerank-llm)))

(ert-deftest anb-the-http-reranker-is-gone-too ()
  "No service was packaged and nothing set it; it went with its seam."
  (dolist (symbol '(ordo-reranker-function ordo-reranker-enabled
                    ordo-reranker-limit ordo-reranker-url))
    (should-not (boundp symbol)))
  (should-not (fboundp 'ordo-rerank)))

(ert-deftest anb-no-source-file-mentions-a-chat-provider ()
  "A deletion rots back in through a docstring long before it does
through code."
  (let ((offenders '()))
    (dolist (file (directory-files anb-root t "\\`ordo.*\\.el\\'"))
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (when (re-search-forward "ordo-chat-provider\\|ordo-chat-models" nil t)
          (push (file-relative-name file anb-root) offenders))))
    (should (equal offenders '()))))

(ert-deftest anb-no-live-doc-promises-an-answer ()
  "Live code and docs do not resurrect the deleted answer surface.
Historical design records are intentionally outside this scan.  The README's
explicit migration note is the one scoped place allowed to name removed public
commands, and `ordo-scope.el' is the one scoped place allowed to name the
obsolete compatibility alias.  Everything else must describe retrieval, not
the old answer buffer or its status header."
  (let ((stale '("ordo-ask" "ordo-chat-provider" "ordo-chat-models"
                 "ordo-answer-mode" "ordo-rerank-llm"
                 "ordo-answer.el" "answer buffer" "answer-buffer"
                 "header line" "header-line" "ordo-ui-header-line"))
        (files (append (directory-files anb-root t "\\`ordo.*\\.el\\'")
                       (list (expand-file-name "README.org" anb-root))))
        offenders)
    (dolist (file files)
      (with-temp-buffer
        (insert-file-contents file)
        (let ((text (buffer-string)))
          ;; The migration note is intentionally allowed to name the removed
          ;; commands, but only between its two explicit markers.
          (when (equal (file-name-nondirectory file) "README.org")
            (let ((start (string-match "^#\\+BEGIN: ordo-migration-note$" text))
                  (end nil))
              (when start
                (setq end (and (string-match "^#\\+END: ordo-migration-note$" text start)
                               (match-end 0)))
                (when end
                  (setq text (concat (substring text 0 start)
                                     (substring text end)))))))
          ;; This alias remains executable API during migration; exempt only
          ;; its defining source file, and only the old name itself.
          (when (equal (file-name-nondirectory file) "ordo-scope.el")
            (setq text (replace-regexp-in-string
                        "ordo-ask-normalize-scope" "" text t t)))
          ;; The session buffer's own header line (and the copied display
          ;; libraries') has nothing to do with the
          ;; deleted answer buffer's status header.
          (when (member (file-name-nondirectory file)
                        '("ordo-chat.el" "ordo-ui.el" "ordo-markdown.el"
                          "ordo-faces.el" "ordo-styles.el" "ordo-shell.el"
                          "ordo-chat-diff.el"))
            (setq text (replace-regexp-in-string
                        "header[- ]line" "" text t t)))
          (dolist (name stale)
            (when (string-match-p (regexp-quote name) text)
              (push (format "%s: %s" (file-relative-name file anb-root) name)
                    offenders))))))
    (should (equal offenders nil))))

(provide 'test-ordo-no-back-glue)
;;; test-ordo-no-back-glue.el ends here
