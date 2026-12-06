# ordo Phase 4 — Answer UI Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace ellama's generic chat buffer with `ordo-answer-mode` — an org-derived answer buffer whose citations are real org links you can jump to, driven by a transient.

**Architecture:** ordo owns its answer surface end to end. Retrieval starts returning the line numbers and titles already sitting in the schema; a new `ordo-answer.el` assembles the prompt and streams the reply through `llm-chat-streaming`; `ordo-ui.el` renders the question, the streamed answer and a `*** Sources` subtree of org links into `*ordo*`. Because ordo no longer borrows ellama's buffer or its context functions, the `ellama` dependency is removed.

**Tech Stack:** Emacs Lisp (ERT), `org-mode` (major-mode parent and link engine), `llm` / `llm-ollama` (streaming), `transient` (command menu), sqlite + sqlite-vec.

**Spec:** `docs/design/2026-08-29-design.md` — see its **Interface** section.

## Global Constraints

- **Emacs 29.2 minimum.** Do not raise `Package-Requires` without evidence.
- **GPL-3.0-or-later.** New files carry `Copyright (C) 2026 Scott Whitson` and an SPDX line. Any file carrying code moved out of `ordo.el` also keeps upstream's FSF copyright line and the Sergey Kostyaev author line, plus a `;;; Changes:` note. `ordo.el`'s own header stays untouched.
- **Every symbol is prefixed `ordo-`.**
- **NEVER create a file named `arc-mode.el`, and NEVER write `(provide 'arc-mode)`.** `arc-mode` is a **built-in Emacs library** (archive support); shadowing its feature symbol makes `(require 'arc-mode)` load the wrong library silently. The major mode here is **`ordo-answer-mode`**, defined in **`ordo-ui.el`**.
- **Never hardcode a home directory.** Derive from `$HOME`.
- **Do not modify the live index** at `~/.config/emacs/ordo/ordo.sqlite`. Use throwaway databases. `~/dotfiles` and `~/docs/org` are live user data — read only.
- **Test command:** `ARC_VEC0_PATH=<vec0.so> ./test/run.sh` from the repo root. Baseline entering this plan: **16 suites, 164 tests, exit 0.** It must not drop.
- **Never background a job or write a polling loop.** Bounded foreground `timeout` runs; `emacs -Q -batch` only, never the user's live Emacs daemon. Leave nothing running.
- **Commits:** conventional-commit subject. **No `Co-Authored-By` trailer.** Not negotiable.

## Out of scope — phase 5 owns these

Corpus **freshness** tracking (`after-save-hook`, the idle sweep, `flake.lock` watching) and the **eval harness**. Task 5's header line reports corpus *size*, not staleness; staleness is wired in phase 5.

Also deferred, because they need scoped retrieval that does not exist yet: the
spec's in-buffer **`s`** key (change scope and re-ask) and the global **`n`** /
**`o`** entry points (vault only, options only). Phase 3 builds the scope filter;
binding those keys before it exists would mean shipping keys that cannot work.
Everything else in the spec's Interface section is covered here.

## File Structure

| File | Responsibility |
|---|---|
| `ordo.el` (modify) | Retrieval returns citable records; the ellama answer path is removed. |
| `ordo-answer.el` (new) | Prompt assembly and streaming via `llm`. Knows nothing about buffers. |
| `ordo-ui.el` (new) | `ordo-answer-mode`, rendering, keymap, transient, header line. |
| `test/test-ordo-retrieve-source.el`, `test/test-ordo-answer.el`, `test/test-ordo-ui.el` (new) | ERT suites. |

---

### Task 1: Retrieval returns citable source records

**Files:**
- Modify: `ordo.el` (`ordo--retrieve-rows`)
- Test: `test/test-ordo-retrieve-source.el`

**Interfaces:**
- Consumes: `ordo-source-link`, `ordo-source-label` from `ordo-source.el`.
- Produces: `(ordo-row-to-source ROW)` → plist `(:kind :path :info-node :org-id :option-name :title :line-start :line-end :chunk)`. Every later task consumes this shape.

`ordo--retrieve-rows` currently selects six columns and drops `line_start`, `line_end` and `title` — the values that make a citation jumpable, already in the schema.

- [ ] **Step 1: Write the failing test**

Create `test/test-ordo-retrieve-source.el`:

```elisp
;;; test-ordo-retrieve-source.el --- rows convert to citable sources -*- lexical-binding: t; -*-
(require 'ert)
(defvar ars-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path ars-root)
(require 'ordo-source)
(require 'ordo)

(ert-deftest ars-row-to-source-file ()
  (let ((s (ordo-row-to-source '("file" "/tmp/x.nix" nil nil nil "body" 12 20 nil))))
    (should (equal (plist-get s :kind) "file"))
    (should (equal (plist-get s :path) "/tmp/x.nix"))
    (should (= (plist-get s :line-start) 12))
    (should (equal (plist-get s :chunk) "body"))))

(ert-deftest ars-row-renders-a-file-link-at-its-line ()
  (let ((s (ordo-row-to-source '("file" "/tmp/x.nix" nil nil nil "body" 12 20 nil))))
    (should (equal (ordo-source-link s (plist-get s :line-start))
                   "[[file:/tmp/x.nix::12]]"))))

(ert-deftest ars-row-org-node-keeps-title ()
  (let ((s (ordo-row-to-source '("org-node" nil nil "abc123" nil "body" 1 1 "My Note"))))
    (should (equal (plist-get s :title) "My Note"))
    (should (equal (ordo-source-link s) "[[id:abc123][My Note]]"))))

(ert-deftest ars-row-nix-option ()
  (let ((s (ordo-row-to-source '("nix-option" "nixos/modules/x.nix" nil nil
                                "services.foo.enable" "body" 1 1 nil))))
    (should (equal (ordo-source-link s) "[[nixopt:services.foo.enable]]"))))

(ert-deftest ars-retrieve-rows-selects-the-citation-columns ()
  (with-temp-buffer
    (insert-file-contents (expand-file-name "ordo.el" ars-root))
    (dolist (col '("d.line_start" "d.line_end" "d.title"))
      (goto-char (point-min))
      (should (search-forward col nil t)))))
```

- [ ] **Step 2: Run it and confirm it fails**

Run: `emacs -Q -batch -L . -l test/test-ordo-retrieve-source.el -f ert-run-tests-batch-and-exit`
Expected: FAIL — `void-function ordo-row-to-source`.

- [ ] **Step 3: Extend the query and add the converter**

In `ordo.el`, change `ordo--retrieve-rows`'s SQL to select nine columns:

```
SELECT s.kind, s.path, s.info_node, s.org_id, s.option_name, d.chunk,
       d.line_start, d.line_end, d.title
FROM data AS d
JOIN sources AS s ON s.id = d.source_id
WHERE d.id IN %s;
```

Update its docstring to name all nine, then add:

```elisp
(defun ordo-row-to-source (row)
  "Convert an `ordo--retrieve-rows' ROW into a source plist.
The plist is the shape `ordo-source-link' and `ordo-source-label'
consume, carrying the chunk text and its line range alongside so a
citation can name the line it actually came from."
  (pcase-let ((`(,kind ,path ,info-node ,org-id ,option-name ,chunk ,ls ,le ,title) row))
    (list :kind kind :path path :info-node info-node :org-id org-id
          :option-name option-name :title title
          :line-start ls :line-end le :chunk chunk)))
```

- [ ] **Step 4: Run the suite**

Run: `ARC_VEC0_PATH=<vec0.so> ./test/run.sh`
Expected: PASS, count up by 5.

- [ ] **Step 5: Commit**

```bash
git add ordo.el test/test-ordo-retrieve-source.el
git commit -m "feat(ordo): retrieval returns line numbers and titles for citations"
```

---

### Task 2: Prompt assembly and streaming, without ellama

**Files:**
- Create: `ordo-answer.el`
- Test: `test/test-ordo-answer.el`

**Interfaces:**
- Consumes: `ordo-row-to-source` (Task 1), `ordo-source-label`, and `ordo-chat-provider` / `ordo-chat-prompt-template` (both defined in `ordo.el`).
- Produces:
  - `(ordo-answer-context-block SOURCES)` → string
  - `(ordo-answer-build-prompt QUESTION SOURCES)` → string
  - `(ordo-answer-request QUESTION SOURCES ON-PARTIAL ON-DONE ON-ERROR)` → starts a streaming request

`llm-chat-streaming` is available, which is what lets ordo render into its own buffer instead of ellama's.

- [ ] **Step 1: Write the failing test**

Create `test/test-ordo-answer.el`:

```elisp
;;; test-ordo-answer.el --- prompt assembly and streaming -*- lexical-binding: t; -*-
(require 'ert)
(require 'cl-lib)
(defvar aa-root (expand-file-name ".." (file-name-directory
                                        (or load-file-name buffer-file-name))))
(add-to-list 'load-path aa-root)
(require 'ordo-answer)

(defvar aa-file-src
  '(:kind "file" :path "/tmp/x.nix" :line-start 12 :line-end 20 :chunk "alpha body"))
(defvar aa-opt-src
  '(:kind "nix-option" :option-name "services.foo.enable" :chunk "beta body"))

(ert-deftest aa-context-block-labels-and-includes-every-chunk ()
  (let ((b (ordo-answer-context-block (list aa-file-src aa-opt-src))))
    (should (string-match-p "alpha body" b))
    (should (string-match-p "beta body" b))
    (should (string-match-p "x\\.nix" b))
    (should (string-match-p "services\\.foo\\.enable" b))))

(ert-deftest aa-build-prompt-puts-context-before-the-question ()
  (let ((p (ordo-answer-build-prompt "why is it 8385?" (list aa-file-src))))
    (should (string-match-p "alpha body" p))
    (should (string-match-p "why is it 8385?" p))
    (should (< (string-match "alpha body" p)
               (string-match "why is it 8385?" p)))))

(ert-deftest aa-build-prompt-with-no-sources-still-asks ()
  (should (string-match-p "why?" (ordo-answer-build-prompt "why?" nil))))

(ert-deftest aa-request-streams-partials-then-done ()
  (let ((partials nil) (done nil))
    (cl-letf (((symbol-function 'llm-chat-streaming)
               (lambda (_provider _prompt on-partial on-done _on-error)
                 (funcall on-partial "Hel")
                 (funcall on-partial "Hello")
                 (funcall on-done "Hello"))))
      (ordo-answer-request "q" (list aa-file-src)
                          (lambda (txt) (push txt partials))
                          (lambda (txt) (setq done txt))
                          #'ignore))
    (should (equal (nreverse partials) '("Hel" "Hello")))
    (should (equal done "Hello"))))

(ert-deftest aa-request-surfaces-errors ()
  (let ((err nil))
    (cl-letf (((symbol-function 'llm-chat-streaming)
               (lambda (_p _pr _op _od on-error) (funcall on-error 'error "boom"))))
      (ordo-answer-request "q" nil #'ignore #'ignore
                          (lambda (_sym msg) (setq err msg))))
    (should (equal err "boom"))))
```

- [ ] **Step 2: Run it and confirm it fails**

Run: `emacs -Q -batch -L . -l test/test-ordo-answer.el -f ert-run-tests-batch-and-exit`
Expected: FAIL — `Cannot open load file: ordo-answer`.

- [ ] **Step 3: Write `ordo-answer.el`**

```elisp
;;; ordo-answer.el --- prompt assembly and streaming for ordo -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; ordo renders its own answer buffer, so it assembles its own prompt and
;; streams the reply itself rather than handing both to ellama.  This file
;; knows nothing about buffers; `ordo-ui.el' owns presentation.

;;; Code:

(require 'llm)
(require 'ordo-source)

(defvar ordo-chat-provider)
(defvar ordo-chat-prompt-template)

(defun ordo-answer-context-block (sources)
  "Render SOURCES as the context block placed above the question.
Each chunk is labelled so the model can refer to it, and so a reader
checking the answer against the citations can follow along."
  (mapconcat (lambda (s)
               (format "%s\n%s" (ordo-source-label s) (or (plist-get s :chunk) "")))
             sources "\n\n"))

(defun ordo-answer-build-prompt (question sources)
  "Build the full prompt for QUESTION grounded in SOURCES."
  (concat (ordo-answer-context-block sources)
          "\n\n"
          (format ordo-chat-prompt-template question)))

(defun ordo-answer-request (question sources on-partial on-done on-error)
  "Ask the model QUESTION grounded in SOURCES, streaming the reply.
ON-PARTIAL receives the accumulated text so far, ON-DONE the final
text, ON-ERROR a symbol and a message."
  (llm-chat-streaming ordo-chat-provider
                      (llm-make-chat-prompt (ordo-answer-build-prompt question sources))
                      on-partial on-done on-error))

(provide 'ordo-answer)
;;; ordo-answer.el ends here
```

The two `defvar` forms without values declare `ordo.el`'s variables as special so byte-compilation is clean without a circular `require`.

- [ ] **Step 4: Run the suite and byte-compile**

Run: `ARC_VEC0_PATH=<vec0.so> ./test/run.sh`
Then: `emacs -Q -batch -L . -f batch-byte-compile ordo-answer.el 2>&1 | grep -i "not known\|undefined\|free variable"; rm -f *.elc`
Expected: suite PASS; byte-compile prints nothing.

- [ ] **Step 5: Commit**

```bash
git add ordo-answer.el test/test-ordo-answer.el
git commit -m "feat(ordo-answer): assemble prompts and stream replies without ellama"
```

---

### Task 3: `ordo-answer-mode` and the answer buffer

**Files:**
- Create: `ordo-ui.el`
- Test: `test/test-ordo-ui.el`

**Interfaces:**
- Consumes: `ordo-source-link`, `ordo-source-label`, `ordo-row-to-source` (Task 1).
- Produces:
  - `ordo-answer-mode` — major mode derived from `org-mode`
  - `ordo-ui-buffer` — the `*ordo*` buffer (creating it if needed)
  - `(ordo-ui-begin-answer QUESTION)` → inserts the question heading, returns the marker where answer text accumulates
  - `(ordo-ui-stream-answer MARKER TEXT)` → replaces the answer body with TEXT
  - `(ordo-ui-render-sources SOURCES)` → appends the `*** Sources` subtree

**The mode is `ordo-answer-mode` in `ordo-ui.el`.** Do not name either the file or the mode `arc-mode` — that is a built-in Emacs library.

- [ ] **Step 1: Write the failing test**

Create `test/test-ordo-ui.el`:

```elisp
;;; test-ordo-ui.el --- the answer buffer -*- lexical-binding: t; -*-
(require 'ert)
(defvar aui-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path aui-root)
(require 'ordo-ui)

(defmacro aui-with-fresh-buffer (&rest body)
  "Run BODY in a freshly emptied *ordo* buffer."
  `(let ((buf (ordo-ui-buffer)))
     (unwind-protect
         (with-current-buffer buf
           (let ((inhibit-read-only t)) (erase-buffer))
           ,@body)
       (kill-buffer buf))))

(ert-deftest aui-mode-derives-from-org ()
  (aui-with-fresh-buffer
   (should (eq major-mode 'ordo-answer-mode))
   (should (provided-mode-derived-p major-mode 'org-mode))))

(ert-deftest aui-never-defines-a-mode-called-arc-mode ()
  (should-not (fboundp 'arc-mode))
  (should-not (featurep 'arc-mode-shadow)))

(ert-deftest aui-question-is-a-second-level-heading ()
  (aui-with-fresh-buffer
   (ordo-ui-begin-answer "how do I enable syncthing?")
   (goto-char (point-min))
   (should (re-search-forward "^\\*\\* how do I enable syncthing\\?$" nil t))))

(ert-deftest aui-streaming-replaces-rather-than-appends ()
  (aui-with-fresh-buffer
   (let ((m (ordo-ui-begin-answer "q")))
     (ordo-ui-stream-answer m "Hel")
     (ordo-ui-stream-answer m "Hello")
     (goto-char (point-min))
     (should (re-search-forward "Hello" nil t))
     (goto-char (point-min))
     (should-not (re-search-forward "HelHello" nil t)))))

(ert-deftest aui-sources-render-as-org-links ()
  (aui-with-fresh-buffer
   (ordo-ui-begin-answer "q")
   (ordo-ui-render-sources
    (list '(:kind "file" :path "/tmp/x.nix" :line-start 12 :chunk "b")
          '(:kind "nix-option" :option-name "services.foo.enable" :chunk "b")))
   (goto-char (point-min))
   (should (re-search-forward "^\\*\\*\\* Sources" nil t))
   (goto-char (point-min))
   (should (search-forward "[[file:/tmp/x.nix::12]]" nil t))
   (goto-char (point-min))
   (should (search-forward "[[nixopt:services.foo.enable]]" nil t))))

(ert-deftest aui-rendered-links-are-parseable-by-org ()
  (aui-with-fresh-buffer
   (ordo-ui-begin-answer "q")
   (ordo-ui-render-sources
    (list '(:kind "file" :path "/tmp/x.nix" :line-start 12 :chunk "b")))
   (goto-char (point-min))
   (should (re-search-forward org-link-bracket-re nil t))))

(ert-deftest aui-no-sources-says-so-rather-than-rendering-an-empty-subtree ()
  (aui-with-fresh-buffer
   (ordo-ui-begin-answer "q")
   (ordo-ui-render-sources nil)
   (goto-char (point-min))
   (should (re-search-forward "no sources" nil t))))
```

- [ ] **Step 2: Run it and confirm it fails**

Run: `emacs -Q -batch -L . -l test/test-ordo-ui.el -f ert-run-tests-batch-and-exit`
Expected: FAIL — `Cannot open load file: ordo-ui`.

- [ ] **Step 3: Write `ordo-ui.el`**

```elisp
;;; ordo-ui.el --- the ordo answer buffer -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; The answer buffer derives from `org-mode', which is the whole trick: a
;; citation is a real org link, so jumping to it needs no navigation code of
;; ordo's own.  file, info and id links are org's; nixopt: and hmopt: are
;; registered by `ordo-source.el'.
;;
;; The major mode is `ordo-answer-mode'.  It is deliberately NOT called
;; `arc-mode': that is a built-in Emacs library (archive support), and
;; shadowing its feature symbol would make `(require 'arc-mode)' load the
;; wrong thing silently.

;;; Code:

(require 'org)
(require 'ordo-source)

(defconst ordo-ui-buffer-name "*ordo*"
  "Name of the buffer ordo renders answers into.")

(define-derived-mode ordo-answer-mode org-mode "ordo"
  "Major mode for ordo's answers.
Derived from `org-mode' so that citations are ordinary org links."
  (setq-local org-startup-folded nil)
  (setq-local org-hide-leading-stars t))

(defun ordo-ui-buffer ()
  "Return the ordo answer buffer, creating it in `ordo-answer-mode' if needed."
  (let ((buf (get-buffer-create ordo-ui-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'ordo-answer-mode)
        (ordo-answer-mode)))
    buf))

(defun ordo-ui-begin-answer (question)
  "Insert QUESTION as a heading and return a marker for the answer body.
The marker is where `ordo-ui-stream-answer' replaces text as it arrives."
  (with-current-buffer (ordo-ui-buffer)
    (goto-char (point-max))
    (unless (bolp) (insert "\n"))
    (insert (format "** %s\n\n" question))
    (let ((m (point-marker)))
      (set-marker-insertion-type m nil)
      m)))

(defun ordo-ui-stream-answer (marker text)
  "Replace the answer body at MARKER with TEXT.
Streaming providers hand back the whole accumulated string each time,
so this replaces rather than appends -- appending would repeat every
prefix."
  (with-current-buffer (marker-buffer marker)
    (save-excursion
      (goto-char marker)
      (delete-region marker (point-max))
      (insert text))))

(defun ordo-ui-render-sources (sources)
  "Append a `*** Sources' subtree listing SOURCES as org links."
  (with-current-buffer (ordo-ui-buffer)
    (goto-char (point-max))
    (unless (bolp) (insert "\n"))
    (insert (format "\n*** Sources                              [%d retrieved]\n"
                    (length sources)))
    (if (null sources)
        (insert "    (no sources retrieved)\n")
      (let ((n 0))
        (dolist (s sources)
          (setq n (1+ n))
          (insert (format "    %d. %s\n" n
                          (ordo-source-link s (plist-get s :line-start)))))))))

(provide 'ordo-ui)
;;; ordo-ui.el ends here
```

- [ ] **Step 4: Run the suite and byte-compile**

Run: `ARC_VEC0_PATH=<vec0.so> ./test/run.sh`
Then byte-compile `ordo-ui.el` and confirm no warnings.
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add ordo-ui.el test/test-ordo-ui.el
git commit -m "feat(ordo-ui): ordo-answer-mode with org-link citations"
```

---

### Task 4: Keymap and transient

**Files:**
- Modify: `ordo-ui.el`, `test/test-ordo-ui.el`

**Interfaces:**
- Consumes: `ordo-answer-mode` (Task 3).
- Produces: `ordo-answer-mode-map`; `ordo-transient` (a `transient-define-prefix` command); commands `ordo-ui-follow-citation`, `ordo-ui-quit`.

The spec's two keymaps: a global `C-c i` prefix for entry points, and in-buffer keys acting on the answer at point. This task builds the in-buffer map and the transient; Task 6 wires the global prefix once `ordo-ask` exists.

- [ ] **Step 1: Write the failing test**

Append to `test/test-ordo-ui.el`:

```elisp
(ert-deftest aui-mode-map-binds-the-documented-keys ()
  (dolist (cell '(("q" . ordo-ui-quit)
                  ("TAB" . org-cycle)))
    (should (eq (lookup-key ordo-answer-mode-map (kbd (car cell))) (cdr cell)))))

(ert-deftest aui-mode-map-keys-are-all-real-commands ()
  (map-keymap
   (lambda (_key def)
     (when (symbolp def)
       (should (commandp def))))
   ordo-answer-mode-map))

(ert-deftest aui-transient-is-defined-and-is-a-command ()
  (should (fboundp 'ordo-transient))
  (should (commandp 'ordo-transient)))

(ert-deftest aui-follow-citation-is-org-open-at-point ()
  (aui-with-fresh-buffer
   (ordo-ui-begin-answer "q")
   (ordo-ui-render-sources
    (list '(:kind "file" :path "/tmp/x.nix" :line-start 12 :chunk "b")))
   (goto-char (point-min))
   (should (re-search-forward org-link-bracket-re nil t))
   (goto-char (match-beginning 0))
   (let ((called nil))
     (cl-letf (((symbol-function 'org-open-at-point)
                (lambda (&rest _) (setq called t))))
       (ordo-ui-follow-citation))
     (should called))))
```

`test/test-ordo-ui.el` needs `(require 'cl-lib)` at the top for `cl-letf`.

- [ ] **Step 2: Run it and confirm it fails**

Run: `emacs -Q -batch -L . -l test/test-ordo-ui.el -f ert-run-tests-batch-and-exit`
Expected: FAIL — `ordo-answer-mode-map` has no `q` binding; `ordo-transient` is void.

- [ ] **Step 3: Add the keymap, the commands and the transient**

In `ordo-ui.el`, before `define-derived-mode`:

```elisp
(defvar ordo-answer-mode-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "RET") #'ordo-ui-follow-citation)
    (define-key m (kbd "TAB") #'org-cycle)
    (define-key m (kbd "q")   #'ordo-ui-quit)
    m)
  "Keymap for `ordo-answer-mode'.
Acts on the answer at point.  Entry points live on the global `C-c i'
prefix instead.")
```

and after it:

```elisp
(defun ordo-ui-follow-citation ()
  "Follow the citation at point.
A thin wrapper over `org-open-at-point': citations are org links, so
org already knows how to open every kind ordo renders."
  (interactive)
  (org-open-at-point))

(defun ordo-ui-quit ()
  "Bury the ordo answer buffer."
  (interactive)
  (quit-window))

(require 'transient)

(transient-define-prefix ordo-transient ()
  "ordo."
  ["ordo"
   ("i" "ask" ordo-ask)
   ("r" "reindex" ordo-reindex-all)
   ("c" "cancel reindex" ordo-reindex-cancel)])
```

`ordo-ask` arrives in Task 6. Until then the transient entry is defined but its command is void, which `transient` tolerates; Task 6's tests confirm it resolves.

- [ ] **Step 4: Run the suite**

Run: `ARC_VEC0_PATH=<vec0.so> ./test/run.sh`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add ordo-ui.el test/test-ordo-ui.el
git commit -m "feat(ordo-ui): in-buffer keymap and transient"
```

---

### Task 5: Header line reporting corpus size

**Files:**
- Modify: `ordo-ui.el`, `test/test-ordo-ui.el`

**Interfaces:**
- Consumes: `ordo-index-stats` from `ordo-index.el` → alist of `(KIND . CHUNK-COUNT)`.
- Produces: `(ordo-ui-header-line)` → string.

The spec's header line also shows staleness. Staleness tracking is **phase 5**; this task reports only what the index can answer today — total chunks and per-kind counts.

- [ ] **Step 1: Write the failing test**

Append to `test/test-ordo-ui.el`:

```elisp
(ert-deftest aui-header-line-summarises-the-corpus ()
  (cl-letf (((symbol-function 'ordo-index-stats)
             (lambda () '(("file" . 6427) ("org-node" . 428)))))
    (let ((h (ordo-ui-header-line)))
      (should (string-match-p "6855" h))
      (should (string-match-p "file" h))
      (should (string-match-p "org-node" h)))))

(ert-deftest aui-header-line-survives-an-empty-corpus ()
  (cl-letf (((symbol-function 'ordo-index-stats) (lambda () nil)))
    (should (stringp (ordo-ui-header-line)))))

(ert-deftest aui-header-line-survives-an-unreadable-index ()
  (cl-letf (((symbol-function 'ordo-index-stats)
             (lambda () (error "no database"))))
    (should (stringp (ordo-ui-header-line)))))
```

- [ ] **Step 2: Run it and confirm it fails**

Expected: FAIL — `void-function ordo-ui-header-line`.

- [ ] **Step 3: Implement it**

```elisp
(declare-function ordo-index-stats "ordo-index")

(defun ordo-ui-header-line ()
  "Return a one-line corpus summary for the answer buffer's header.
Reports size only.  Staleness needs the freshness tracking that phase 5
adds; until then this must not imply the corpus is current.  An index
that cannot be read reports that rather than signalling, because a
header line must never break the buffer it heads."
  (condition-case err
      (let* ((stats (ordo-index-stats))
             (total (apply #'+ (mapcar #'cdr stats))))
        (if (null stats)
            "ordo · corpus empty — run M-x ordo-reindex-all"
          (format "ordo · %d chunks · %s"
                  total
                  (mapconcat (lambda (c) (format "%s %d" (car c) (cdr c)))
                             stats " · "))))
    (error (format "ordo · corpus unavailable (%s)"
                   (error-message-string err)))))
```

Set it in the mode body:

```elisp
(setq-local header-line-format '(:eval (ordo-ui-header-line)))
```

- [ ] **Step 4: Run the suite** — expected PASS.

- [ ] **Step 5: Commit**

```bash
git add ordo-ui.el test/test-ordo-ui.el
git commit -m "feat(ordo-ui): header line reporting corpus size"
```

---

### Task 6: Wire it together as `ordo-ask`, and remove ellama

**Files:**
- Modify: `ordo.el`, `ordo-ui.el`, `README.org`, `test/test-ordo-ui.el`
- Test: `test/test-ordo-offline.el` (extend the banned-identifier list)

**Interfaces:**
- Consumes: everything above.
- Produces: `(ordo-ask QUESTION &optional COLLECTIONS)` — the entry point `C-c i i` invokes.

This is where the ellama path dies. `ordo-retrieve-ask` and `ordo--add-context-row` exist only to feed ellama's buffer and context; both go.

- [ ] **Step 1: Write the failing test**

Append to `test/test-ordo-ui.el`:

```elisp
(ert-deftest aui-ordo-ask-is-an-interactive-command ()
  (require 'ordo)
  (should (commandp 'ordo-ask)))

(ert-deftest aui-ordo-ask-renders-question-answer-and-sources ()
  (require 'ordo)
  (aui-with-fresh-buffer
   (cl-letf (((symbol-function 'ordo-find-similar)
              (lambda (_text _cols on-done) (funcall on-done 'QUERY)))
             ((symbol-function 'ordo--retrieve-ids)
              (lambda (_query _prompt) '(1)))
             ((symbol-function 'ordo--retrieve-rows)
              (lambda (_ids)
                '(("file" "/tmp/x.nix" nil nil nil "chunk body" 12 20 nil))))
             ((symbol-function 'ordo-answer-request)
              (lambda (_q _s on-partial on-done _on-error)
                (funcall on-partial "Because")
                (funcall on-done "Because 8385."))))
     (ordo-ask "why 8385?"))
   (goto-char (point-min))
   (should (re-search-forward "^\\*\\* why 8385\\?$" nil t))
   (goto-char (point-min))
   (should (search-forward "Because 8385." nil t))
   (goto-char (point-min))
   (should (search-forward "[[file:/tmp/x.nix::12]]" nil t))))
```

Add to `ordo-ban-list` in `test/test-ordo-offline.el` (whatever the banned-identifier constant is named there): `"ellama"`, `"ordo-retrieve-ask"`, `"ordo--add-context-row"`.

- [ ] **Step 2: Run and confirm it fails**

Expected: FAIL — `void-function ordo-ask`, and the offline suite fails on surviving `ellama` identifiers.

- [ ] **Step 3: Implement `ordo-ask` and delete the ellama path**

In `ordo.el`, split the id-selection out of the old `ordo-retrieve-ask` so it is testable, then add the entry point:

```elisp
(defun ordo--retrieve-ids (query prompt)
  "Return the data ids QUERY selects, reranked against PROMPT if enabled."
  (let ((raw (flatten-tree (sqlite-select (ordo-db) query))))
    (if ordo-reranker-enabled
        (ordo-rerank prompt raw)
      (take ordo-limit raw))))

;;;###autoload
(defun ordo-ask (question &optional collections)
  "Ask ordo QUESTION, grounded in COLLECTIONS, rendering into the ordo buffer."
  (interactive "sAsk ordo: ")
  (let ((cols (or collections ordo-enabled-collections)))
    (ordo-find-similar
     question cols
     (lambda (query)
       (let* ((ids (ordo--retrieve-ids query question))
              (sources (mapcar #'ordo-row-to-source (ordo--retrieve-rows ids)))
              (marker (ordo-ui-begin-answer question)))
         (pop-to-buffer (ordo-ui-buffer))
         (ordo-answer-request
          question sources
          (lambda (text) (ordo-ui-stream-answer marker text))
          (lambda (text)
            (ordo-ui-stream-answer marker text)
            (ordo-ui-render-sources sources))
          (lambda (_sym msg)
            (ordo-ui-stream-answer marker (format "ordo: request failed: %s" msg)))))))))
```

Then delete `ordo-retrieve-ask` and `ordo--add-context-row` entirely, remove every `ellama` require, remove `ellama` from `Package-Requires` in `ordo.el`, and add `(require 'ordo-ui)` and `(require 'ordo-answer)` where `ordo.el` sets up.

Bind the global prefix:

```elisp
;;;###autoload
(defvar ordo-command-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "i") #'ordo-ask)
    (define-key m (kbd "R") #'ordo-reindex-all)
    (define-key m (kbd "c") #'ordo-reindex-cancel)
    m)
  "Prefix map for ordo's entry points; bind it where you like.")
```

Do **not** bind `C-c i` globally from the package — say in the README that a user binds `ordo-command-map` themselves. ordo is a library; claiming a global key is the consumer's decision.

- [ ] **Step 4: Verify the suite and that ellama is gone**

Run: `ARC_VEC0_PATH=<vec0.so> ./test/run.sh`, then
`grep -rn "ellama" *.el` — expected: no hits outside a `;;; Changes:` note recording the removal.
Also byte-compile every changed file.

- [ ] **Step 5: End-to-end against the real model**

Run a real question in batch against the live Ollama and a **copy** of the index, and confirm the buffer contains a question heading, answer text, and at least one citation whose file and line you then open and check. Report the question, the answer and the citation verbatim. Do not use the live index in place.

- [ ] **Step 6: Update `README.org`**

Replace the `ordo-chat` usage with `ordo-ask`, document `ordo-command-map` and how to bind it, and state that answers render in `*ordo*` with citations you follow using `RET`. Remove ellama from the dependency list.

- [ ] **Step 7: Commit**

```bash
git add -A
git commit -m "feat(ordo): ordo-ask renders into the ordo buffer; drop ellama"
```

---

### Task 7: Capture an answer to the vault

**Files:**
- Modify: `ordo-ui.el`, `test/test-ordo-ui.el`, `README.org`

**Interfaces:**
- Consumes: `ordo-answer-mode` and its buffer.
- Produces: `(ordo-ui-capture)` bound to `w`; `ordo-ui-capture-function` defcustom.

The spec's `w` key. ordo must not assume a capture target — a library that writes into someone's vault by guessing is exactly what phase 2's path bug taught us to avoid.

- [ ] **Step 1: Write the failing test**

```elisp
(ert-deftest aui-capture-is-bound-and-a-command ()
  (should (eq (lookup-key ordo-answer-mode-map (kbd "w")) 'ordo-ui-capture))
  (should (commandp 'ordo-ui-capture)))

(ert-deftest aui-capture-passes-the-answer-subtree-to-the-configured-function ()
  (aui-with-fresh-buffer
   (ordo-ui-begin-answer "why 8385?")
   (let ((m (point-marker)))
     (ordo-ui-stream-answer m "Because 8385."))
   (ordo-ui-render-sources
    (list '(:kind "file" :path "/tmp/x.nix" :line-start 12 :chunk "b")))
   (let ((got nil))
     (let ((ordo-ui-capture-function (lambda (text) (setq got text))))
       (goto-char (point-min))
       (ordo-ui-capture))
     (should (string-match-p "why 8385\\?" got))
     (should (string-match-p "Because 8385\\." got))
     (should (string-match-p "\\[\\[file:/tmp/x\\.nix::12\\]\\]" got)))))

(ert-deftest aui-capture-without-a-configured-function-says-so ()
  (aui-with-fresh-buffer
   (ordo-ui-begin-answer "q")
   (let ((ordo-ui-capture-function nil))
     (goto-char (point-min))
     (should-error (ordo-ui-capture) :type 'user-error))))
```

- [ ] **Step 2: Run and confirm it fails** — `void-function ordo-ui-capture`.

- [ ] **Step 3: Implement**

```elisp
(defcustom ordo-ui-capture-function nil
  "Function called with the answer subtree as a string, or nil.
ordo does not guess where your notes live.  Set this to something like
a wrapper around `org-capture' to file an answer.  While nil, the `w'
key reports that it is unconfigured rather than writing anywhere."
  :type '(choice (const :tag "Not configured" nil) function)
  :group 'ordo)

(defun ordo-ui-answer-at-point ()
  "Return the current answer subtree as a string, including its sources."
  (save-excursion
    (save-restriction
      (widen)
      (org-back-to-heading t)
      (while (and (> (org-current-level) 2) (org-up-heading-safe)))
      (org-narrow-to-subtree)
      (buffer-substring-no-properties (point-min) (point-max)))))

(defun ordo-ui-capture ()
  "Send the answer at point to `ordo-ui-capture-function'."
  (interactive)
  (unless ordo-ui-capture-function
    (user-error "ordo: set `ordo-ui-capture-function' to capture answers"))
  (funcall ordo-ui-capture-function (ordo-ui-answer-at-point)))
```

Bind `w` to `ordo-ui-capture` in `ordo-answer-mode-map`.

- [ ] **Step 4: Run the suite** — expected PASS.

- [ ] **Step 5: Document it** in `README.org`'s usage section, with a worked `org-capture` example.

- [ ] **Step 6: Commit**

```bash
git add ordo-ui.el test/test-ordo-ui.el README.org
git commit -m "feat(ordo-ui): capture an answer to a configured target"
```

---

### Task 8: Follow-up and re-ask

**Files:**
- Modify: `ordo-ui.el`, `ordo.el`, `test/test-ordo-ui.el`

**Interfaces:**
- Consumes: `ordo-ask` (Task 6), `ordo-answer-request` (Task 2).
- Produces: `(ordo-ui-follow-up)` bound to `f`; `(ordo-ui-reask)` bound to `r`; the buffer-local `ordo-ui--last-question` and `ordo-ui--last-sources`.

The spec's remaining two in-buffer keys. `f` asks a new question carrying the
current answer forward as context; `r` re-runs the same question, which is how
you recover from a bad sampling or a model swap without retyping.

- [ ] **Step 1: Write the failing test**

Append to `test/test-ordo-ui.el`:

```elisp
(ert-deftest aui-follow-up-and-reask-are-bound-commands ()
  (should (eq (lookup-key ordo-answer-mode-map (kbd "f")) 'ordo-ui-follow-up))
  (should (eq (lookup-key ordo-answer-mode-map (kbd "r")) 'ordo-ui-reask))
  (should (commandp 'ordo-ui-follow-up))
  (should (commandp 'ordo-ui-reask)))

(ert-deftest aui-reask-reuses-the-last-question ()
  (require 'ordo)
  (aui-with-fresh-buffer
   (setq ordo-ui--last-question "why 8385?")
   (let ((asked nil))
     (cl-letf (((symbol-function 'ordo-ask)
                (lambda (q &rest _) (setq asked q))))
       (ordo-ui-reask))
     (should (equal asked "why 8385?")))))

(ert-deftest aui-reask-without-a-previous-question-says-so ()
  (aui-with-fresh-buffer
   (setq ordo-ui--last-question nil)
   (should-error (ordo-ui-reask) :type 'user-error)))

(ert-deftest aui-follow-up-carries-the-previous-answer-as-context ()
  (require 'ordo)
  (aui-with-fresh-buffer
   (setq ordo-ui--last-question "why 8385?")
   (ordo-ui-begin-answer "why 8385?")
   (let ((m (point-marker))) (ordo-ui-stream-answer m "Because the WSL profile sets it."))
   (let ((prompt nil))
     (cl-letf (((symbol-function 'ordo-ask)
                (lambda (q &rest _) (setq prompt q))))
       (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "and the listen port?")))
         (ordo-ui-follow-up)))
     (should (string-match-p "and the listen port\\?" prompt))
     (should (string-match-p "why 8385\\?" prompt)))))
```

- [ ] **Step 2: Run it and confirm it fails**

Run: `emacs -Q -batch -L . -l test/test-ordo-ui.el -f ert-run-tests-batch-and-exit`
Expected: FAIL — `void-function ordo-ui-follow-up`.

- [ ] **Step 3: Implement**

In `ordo-ui.el`:

```elisp
(defvar-local ordo-ui--last-question nil
  "The question the current answer answers, for `ordo-ui-reask'.")

(defvar-local ordo-ui--last-sources nil
  "Sources retrieved for the current answer.")

(defun ordo-ui-reask ()
  "Ask the last question again, retrieving afresh."
  (interactive)
  (unless ordo-ui--last-question
    (user-error "ordo: no previous question to re-ask"))
  (ordo-ask ordo-ui--last-question))

(defun ordo-ui-follow-up ()
  "Ask a follow-up, carrying the current question and answer as context."
  (interactive)
  (unless ordo-ui--last-question
    (user-error "ordo: no answer to follow up on"))
  (let ((next (read-string "Follow up: "))
        (previous (ordo-ui-answer-at-point)))
    (ordo-ask (format "Earlier question: %s\n\nEarlier answer:\n%s\n\nFollow-up: %s"
                     ordo-ui--last-question previous next))))
```

Bind both in `ordo-answer-mode-map`, and have `ordo-ask` (Task 6) set
`ordo-ui--last-question` and `ordo-ui--last-sources` in the answer buffer as it
renders, so these commands have something to work from.

- [ ] **Step 4: Run the suite** — expected PASS.

- [ ] **Step 5: Commit**

```bash
git add ordo-ui.el ordo.el test/test-ordo-ui.el
git commit -m "feat(ordo-ui): follow-up and re-ask"
```

---

## Phase 4 exit criteria

1. `./test/run.sh` green, count up from 164.
2. `grep -rn "ellama" *.el` returns nothing outside a `;;; Changes:` note.
3. No file named `arc-mode.el`; no `(provide 'arc-mode)`; the mode is `ordo-answer-mode`.
4. `M-x ordo-ask` on a real question renders a question heading, streamed answer, and a `*** Sources` subtree; `RET` on a `file` citation opens the right file at the right line; `RET` on a `nixopt:` citation opens its declaration.
5. Every in-buffer key the spec names except `s` is bound and works: `f`, `r`, `w`, `TAB`, `q`, plus `RET`. `s` and the `n` / `o` entry points are deferred to phase 3 with scoped retrieval, and that deferral is stated in the README.
6. The header line reports corpus size and does not claim freshness.
7. `README.org` documents `ordo-ask`, `ordo-command-map`, `RET`, and `ordo-ui-capture-function`, and no longer lists ellama.
