;;; ordo-config.el --- ordo's settings as a data file -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; One file holds the settings that decide WHAT ordo indexes and searches
;; and HOW it embeds: the index plan, the enabled collections, the named
;; scopes and the embedding provider.  Before it, those lived only in the
;; operator's init, so any Emacs that did not load that init -- the
;; loop's batch gate, an `async-start' child, a dedicated serving daemon
;; -- ran with the compiled-in defaults and searched a different corpus
;; from the one the operator meant.  The gate once measured the wrong
;; corpus for exactly that reason.
;;
;; The file is data.  It is read with `read', never `load'ed or
;; `eval'ed, so it cannot run code in whatever process reads it.  Its
;; shape is one plist:
;;
;;   (:index-plan (("vault" . org) ("home" . file))
;;    :enabled-collections ("vault" "home")
;;    :scopes (("everything" . (:all t))
;;             ("vault" . (:collections ("vault"))))
;;    :providers (("gonk" :url "http://127.0.0.1:8080/v1")
;;                ("or" :url "https://openrouter.ai/api/v1"
;;                 :key (:file "/path/to/auth.json" :path ("openrouter" "key"))
;;                 :models ("vendor/name") :context 32000))
;;    :embedding (:provider ollama :model "nomic-embed-text"
;;                :host "localhost" :port 11434 :size 768)
;;    :embedding (:provider openai-compatible :model "nomic-embed-text"
;;                :url "http://127.0.0.1:8081/v1/" :size 768))
;;
;; The second shape is a `llama-server': `openai-compatible' is what it speaks,
;; and it is the one to use on a host that serves its embedder with llama.cpp
;; and has no Ollama to point at.  Both are the same model here on purpose --
;; the stored vectors decide which model may query them, and
;; `ordo-check-embedder' refuses a mismatch rather than answering with
;; confident nonsense.
;;
;; Every key is optional.  An absent file changes nothing.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'xdg)
(require 'llm-ollama)

(defcustom ordo-config-file
  (or (let ((env (getenv "ORDO_CONFIG")))
        (and env (not (string-empty-p env)) env))
      (expand-file-name "ordo/config.eld" (xdg-config-home)))
  "The ordo configuration file, read by `ordo-config-load'.
Defaults to the ORDO_CONFIG environment variable when it is set and not
empty, otherwise to ordo/config.eld under the XDG config directory
\(~/.config unless XDG_CONFIG_HOME says otherwise).  The file is read
once, when ordo loads, so setting this variable only has an effect
before that; ORDO_CONFIG is the way to point a process that loads no
init file, such as a batch Emacs or a serving daemon, at a file."
  :type 'file :group 'ordo)

(defconst ordo-config--keys
  '((:index-plan . ordo-index-plan)
    (:enabled-collections . ordo-enabled-collections)
    (:scopes . ordo-scope-presets)
    (:session-backends . ordo-session-backends)
    (:session-default-backend . ordo-session-default-backend)
    (:session-project-backends . ordo-session-project-backends)
    (:session-mcp-servers . ordo-session-mcp-servers)
    (:session-default-modes . ordo-session-default-modes)
    (:providers . ordo-session-providers)
    (:global-instructions . ordo-native-global-instructions))
  "Configuration keys that set one variable each, verbatim.
`:embedding' is not here: it is a description of a provider, which
`ordo-config--provider' turns into the struct `ordo-embeddings-provider'
holds, and its `:size' sets `ordo-embedding-size' as well.")

(defun ordo-config--string-list-p (value)
  "Return non-nil when VALUE is a list of non-empty strings."
  (and (listp value)
       (cl-every (lambda (s) (and (stringp s) (not (string-empty-p s)))) value)))

(defconst ordo-config--provider-keys '(:url :key :models :context)
  "The keys a `:providers' entry may carry.")

(defun ordo-config--provider-p (cell)
  "Return non-nil when CELL is a valid `:providers' entry.
A string `:key' is refused before this runs, by
`ordo-config--check-providers', so a secret pasted into the file is
never echoed back."
  (and (consp cell) (stringp (car cell)) (not (string-empty-p (car cell)))
       (proper-list-p (cdr cell))
       (cl-evenp (length (cdr cell)))
       (let ((plist (cdr cell)) (ok t))
         (while plist
           (unless (memq (car plist) ordo-config--provider-keys) (setq ok nil))
           (setq plist (cddr plist)))
         ok)
       (let ((url (plist-get (cdr cell) :url)))
         (and (stringp url) (string-prefix-p "http" url)))
       (let ((key (plist-get (cdr cell) :key)))
         (or (null key)
             (and (proper-list-p key)
                  (stringp (plist-get key :file))
                  (let ((path (plist-get key :path)))
                    (and path (ordo-config--string-list-p path))))))
       (let ((models (plist-get (cdr cell) :models)))
         (or (null models) (ordo-config--string-list-p models)))
       (let ((context (plist-get (cdr cell) :context)))
         (or (null context) (and (integerp context) (> context 0))))))

(defun ordo-config--check-providers (value)
  "Return t when VALUE is a valid `:providers' list, else signal.
The error names the offending entry and never prints VALUE, which may
hold a secret pasted as a literal `:key'."
  (unless (proper-list-p value)
    (error "ordo config: :providers must be a list"))
  (dolist (cell value t)
    (let ((name (and (consp cell) (stringp (car cell)) (car cell))))
      (when (and name (proper-list-p (cdr cell)) (stringp (plist-get (cdr cell) :key)))
        (error "ordo config: :providers %S: keep the secret out of config.eld; use :key (:file FILE :path (KEY ...))"
               name))
      (unless (ordo-config--provider-p cell)
        (error "ordo config: :providers entry %S has the wrong shape; it needs a name, :url, and optionally :key (:file FILE :path (KEY ...)), :models, :context"
               (or name "?")))
      (when (> (cl-count name value :key #'car-safe :test #'equal) 1)
        (error "ordo config: :providers names %S twice" name)))))

(defconst ordo-config-default-session-backends
  '(("pi" "pi-bolt" "--acp") ("claude" "claude-agent-acp"))
  "The default of `ordo-session-backends'.
It is here so that `ordo-config-read' can check provider names against
it before ordo-session.el, which defines that variable, has loaded.")

(defun ordo-config--check-provider-names (providers backends)
  "Signal when a name in PROVIDERS is also an agent name in BACKENDS.
A provider is looked up first, so it would hide the ACP agent."
  (dolist (cell providers)
    (when (assoc (car cell) backends)
      (error "ordo config: :providers %S has the name of an agent in :session-backends; rename one of them"
             (car cell)))))

(defun ordo-config--check (key value)
  "Signal unless VALUE has the shape configuration KEY requires.
The checks are on shape only, so a mistake names the key at read time
instead of surfacing later as a query that matches nothing or a
`wrong-type-argument' deep inside indexing."
  (unless
      (pcase key
        (:index-plan
         (and (consp value)
              (cl-every (lambda (cell)
                          (and (consp cell) (stringp (car cell))
                               (symbolp (cdr cell)) (cdr cell)))
                        value)))
        (:enabled-collections (ordo-config--string-list-p value))
        (:scopes
         (and (listp value)
              (cl-every (lambda (cell)
                          (and (consp cell) (stringp (car cell))
                               (listp (cdr cell)) (keywordp (cadr cell))))
                        value)))
        (:session-backends
         (and (listp value)
              (cl-every (lambda (cell)
                          (and (consp cell) (stringp (car cell))
                               (proper-list-p (cdr cell))
                               (cdr cell)
                               (ordo-config--string-list-p (cdr cell))))
                        value)))
        (:session-default-backend (stringp value))
        (:providers (ordo-config--check-providers value))
        (:global-instructions (and (stringp value) (not (string-empty-p value))))
        ((or :session-project-backends :session-default-modes)
         (and (listp value)
              (cl-every (lambda (cell)
                          (and (consp cell) (stringp (car cell))
                               (stringp (cdr cell))))
                        value)))
        (:session-mcp-servers
         (and (listp value)
              (cl-every (lambda (server)
                          (and (proper-list-p server)
                               (stringp (plist-get server :name))
                               (stringp (plist-get server :command))
                               ;; `:trust' is the one key that decides
                               ;; whether a tool asks; a value that is not
                               ;; a boolean is a mistake, not a yes.
                               (memq (plist-get server :trust) '(nil t))))
                        value))))
    (error "ordo config: %S has the wrong shape: %S" key value)))

;; Declared rather than required at load time: `llm-openai' prints a licence
;; warning when it is loaded, and only an `openai-compatible' provider needs
;; it, so the require stays inside that branch.
(declare-function make-llm-openai-compatible "llm-openai" (&rest args))

(defconst ordo-config--embeddings-keys
  '((ollama :model :host :port :size)
    (openai-compatible :url :model :size))
  "Keys each `:embedding' `:provider' accepts, `:provider' itself aside.
A key belonging to the other provider is refused rather than ignored: a
`:host' handed to an HTTP endpoint names something the endpoint does not
have, and dropping it quietly would leave a file that says one thing and a
process doing another.")

(defun ordo-config--provider (spec)
  "Return (PROVIDER . SIZE) for the embedding SPEC plist.
SPEC is (:provider PROVIDER ...) with the keys `ordo-config--embeddings-keys'
allows for that provider:

  (:provider ollama :model NAME [:host HOST] [:port PORT] [:size DIM])
  (:provider openai-compatible :url URL :model NAME [:size DIM])

`openai-compatible' is how a llama.cpp server is named -- it is what
`llm-openai' speaks -- which matters because a machine that serves its
embedder with `llama-server' has no Ollama to point at.  A provider whose
model does not match the stored vectors is refused at query time by
`ordo-check-embedder', not here: this file says what to run, and only the
database knows what the vectors were made with.  SIZE is nil when SPEC has
no `:size', and the provider's own defaults fill in the rest."
  (let* ((provider (plist-get spec :provider))
         (allowed (cdr (assq provider ordo-config--embeddings-keys)))
         (rest spec) seen)
    (unless allowed
      (error "ordo config: :embedding :provider must be one of %s, got %S"
             (mapconcat (lambda (cell) (symbol-name (car cell)))
                        ordo-config--embeddings-keys ", ")
             provider))
    (while rest
      (let ((key (car rest)))
        (unless (and (memq key (cons :provider allowed)) (cdr rest))
          (error "ordo config: :embedding for %s takes %s, not %S"
                 provider (mapconcat #'symbol-name allowed ", ") key))
        (when (memq key seen)
          (error "ordo config: duplicate :embedding key %S" key))
        (push key seen)
        (setq rest (cddr rest))))
    (let ((model (plist-get spec :model))
          (host (plist-get spec :host))
          (port (plist-get spec :port))
          (url (plist-get spec :url))
          (size (plist-get spec :size)))
      (unless (and (stringp model) (not (string-empty-p model)))
        (error "ordo config: :embedding :model must be a non-empty string"))
      (unless (or (null size) (and (natnump size) (> size 0)))
        (error "ordo config: :embedding :size must be a positive integer"))
      (pcase provider
        ('ollama
         (unless (or (null host) (and (stringp host) (not (string-empty-p host))))
           (error "ordo config: :embedding :host must be a non-empty string"))
         (unless (or (null port) (and (natnump port) (< 0 port 65536)))
           (error "ordo config: :embedding :port must be an integer from 1 to 65535"))
         (cons (apply #'make-llm-ollama
                      :embedding-model model
                      (append (and host (list :host host))
                              (and port (list :port port))))
               size))
        ('openai-compatible
         (unless (and (stringp url) (string-prefix-p "http" url))
           (error "ordo config: :embedding :url must be an http(s) URL, got %S" url))
         ;; `llm-openai' is not free software, which is why ordo does not
         ;; require it for the default provider; a llama-server endpoint is the
         ;; reason to load it at all, and the model is local either way.
         (require 'llm-openai)
         (cons (make-llm-openai-compatible :url url :embedding-model model)
               size))))))

(defun ordo-config-read (file)
  "Return the settings in FILE as an alist of (VARIABLE . VALUE).
FILE must hold exactly one plist (see the commentary of ordo-config.el).
It is read with `read', so it is data and nothing in it is evaluated,
and with `read-circle' off, so it cannot describe a circular structure.
Signals, naming FILE, when it holds no form or more than one, when a
key is unknown or repeated, or when a value has the wrong shape: a
typo here would otherwise be silently ignored and the process would
run on defaults the operator thought were replaced."
  (let ((form (with-temp-buffer
                (insert-file-contents file)
                ;; No `#1=' / `#1#' syntax: a circular value would hang the
                ;; shape checks below, and they run while `ordo-db' loads.
                (let* ((read-circle nil)
                       (form (condition-case nil (read (current-buffer))
                              (end-of-file (error "ordo config: %s is empty" file)))))
                  (when (condition-case nil (progn (read (current-buffer)) t)
                          (end-of-file nil))
                    (error "ordo config: %s holds more than one form" file))
                  form)))
        settings seen)
    (unless (and (proper-list-p form) (cl-evenp (length form)))
      (error "ordo config: %s must hold one plist" file))
    (while form
      (let ((key (pop form))
            (value (pop form)))
        (unless (or (eq key :embedding) (assq key ordo-config--keys))
          (error "ordo config: unknown key %S in %s (known: %s)" key file
                 (mapconcat #'symbol-name
                            (append (mapcar #'car ordo-config--keys) '(:embedding))
                            ", ")))
        (when (memq key seen)
          (error "ordo config: duplicate key %S in %s" key file))
        (push key seen)
        (if (eq key :embedding)
            (let ((provider (ordo-config--provider value)))
              (push (cons 'ordo-embeddings-provider (car provider)) settings)
              (when (cdr provider)
                (push (cons 'ordo-embedding-size (cdr provider)) settings)))
          (ordo-config--check key value)
          (push (cons (alist-get key ordo-config--keys) value) settings))))
    ;; After the loop, so the order of the two keys in the file does not
    ;; matter.  Without `:session-backends' in the file, the agents are
    ;; whatever the variable holds, or its default before it is defined.
    (when-let* ((providers (alist-get 'ordo-session-providers settings)))
      (ordo-config--check-provider-names
       providers
       (if-let* ((cell (assq 'ordo-session-backends settings)))
           (cdr cell)
         (if (boundp 'ordo-session-backends)
             (symbol-value 'ordo-session-backends)
           ordo-config-default-session-backends))))
    (nreverse settings)))

(defun ordo-config-load (&optional file)
  "Apply the settings in FILE, default `ordo-config-file', and return them.
Does nothing when FILE does not exist: the defcustoms keep their
compiled-in defaults, as they did before this file existed.

This runs once, when `ordo-db' loads (it requires this file first),
which is before any of the variables the file sets is defined.  It
binds a variable only when it is still unbound and the operator has no
saved or themed value for it; the variable's `defcustom' then finds it
bound and keeps it.  The file therefore behaves as a default the
operator's init overrides in either order:

- a `setq' AFTER ordo loads replaces the file's value, as it would
  replace the compiled default;
- a `setq' BEFORE ordo loads, a `custom-set-variables' entry and a
  `use-package' `:custom' value are all present when this runs, so the
  file leaves those variables alone.  `ordo--async-do' and the loop's
  batch driver rely on this: each sets the operator's provider before
  loading ordo, and the file must not replace it.

The rule also makes a second call a no-op for every variable ordo has
already defined, so this is a load-time default, not a way to reload
a changed file into a running Emacs; `setopt' is that."
  (let ((file (or file ordo-config-file)))
    (when (and file (file-exists-p file))
      (let ((settings (ordo-config-read file)))
        (pcase-dolist (`(,var . ,value) settings)
          (unless (or (boundp var)
                      (get var 'saved-value)
                      (get var 'theme-value))
            (set-default var value)))
        settings))))

(ordo-config-load)

(provide 'ordo-config)
;;; ordo-config.el ends here
