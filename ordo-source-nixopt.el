;;; ordo-source-nixopt.el --- NixOS and Home-Manager option ingestion -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:
;; options.json is 11 MB and holds 24,661 options, and it comes from
;; cache.nixos.org with no local evaluation.  Every option is already a
;; self-contained chunk, so this file does no splitting at all -- one option
;; is one chunk, and its `declarations' entry is the navigation target.
;;; Code:

(require 'json)
(require 'subr-x)

(defcustom ordo-nixopt-flake (expand-file-name "dotfiles" (getenv "HOME"))
  "Flake whose nixosConfigurations provide the options manual."
  :type 'directory :group 'ordo)

(defcustom ordo-nixopt-host (system-name)
  "Host attribute in `ordo-nixopt-flake' to read options from."
  :type 'string :group 'ordo)

(defun ordo-nixopt-options-json-path (&optional flake host)
  "Build and return the path to options.json for HOST in FLAKE.
Returns nil if the build fails.  This is a cache fetch, not an
evaluation, on any host whose configuration is already in the binary
cache.  It blocks until `nix build' returns; the asynchronous reindex
uses `ordo-nixopt-options-json-path-async' instead."
  (let ((ordo-nixopt-flake (or flake ordo-nixopt-flake))
        (ordo-nixopt-host (or host ordo-nixopt-host)))
    (ordo-nixopt--options-file
     'nixopt (ordo-nixopt--build (ordo-nixopt--installable 'nixopt)))))

(defcustom ordo-hm-flake ordo-nixopt-flake
  "Flake whose home-manager input provides Home-Manager's options.json."
  :type 'directory :group 'ordo)

(defcustom ordo-hm-options-attr "docs-json"
  "Attribute (within the Home-Manager flake) that builds options.json.
The attribute name moves between Home-Manager releases; confirm it
with `nix flake show home-manager' if the build fails."
  :type 'string :group 'ordo)

(defun ordo-hm--locked-flake-ref (flake)
  "Return a pinned flake reference for FLAKE's home-manager input, or nil.
Reads FLAKE's flake.lock directly, so the reference matches the exact
Home-Manager revision this machine actually deploys rather than
whatever the (mutable, unpinned) nix flake registry entry named
\"home-manager\" currently resolves to -- those two can and do
disagree.  Returns nil on any missing file, unexpected shape, or
non-github input type rather than signalling."
  (condition-case nil
      (let* ((lock (with-temp-buffer
                     (insert-file-contents (expand-file-name "flake.lock" flake))
                     (goto-char (point-min))
                     (json-parse-buffer :object-type 'hash-table
                                        :array-type 'array
                                        :null-object nil
                                        :false-object nil)))
             (nodes (gethash "nodes" lock))
             (root (gethash (or (gethash "root" lock) "root") nodes))
             (hm-name (gethash "home-manager" (gethash "inputs" root)))
             (hm-node (and (stringp hm-name) (gethash hm-name nodes)))
             (locked (and hm-node (gethash "locked" hm-node))))
        (when (and locked (equal (gethash "type" locked) "github"))
          (format "github:%s/%s/%s"
                  (gethash "owner" locked) (gethash "repo" locked) (gethash "rev" locked))))
    (error nil)))

(defun ordo-nixopt--installable (kind)
  "Return the flake installable that builds KIND's options.json, or nil.
KIND is `nixopt' or `hmopt'.  For `hmopt' it names Home-Manager's exact
pinned revision, read from `ordo-hm-flake''s flake.lock -- see
`ordo-hm--locked-flake-ref' -- and is nil when that cannot be read."
  (pcase kind
    ('nixopt (format "%s#nixosConfigurations.%s.config.system.build.manual.optionsJSON"
                     (expand-file-name ordo-nixopt-flake) ordo-nixopt-host))
    ('hmopt (when-let* ((ref (ordo-hm--locked-flake-ref (expand-file-name ordo-hm-flake))))
              (format "%s#%s" ref ordo-hm-options-attr)))))

(defun ordo-nixopt--options-file (kind out)
  "Return KIND's options.json inside the build output OUT, or nil."
  (when out
    (pcase kind
      ('nixopt (let ((f (expand-file-name "share/doc/nixos/options.json" out)))
                 (and (file-exists-p f) f)))
      ('hmopt (car (directory-files-recursively out "\\`options\\.json\\'"))))))

(defun ordo-nixopt--build-args (installable)
  "Return the `nix' arguments that build INSTALLABLE and print its path."
  (list "build" "--no-link" "--print-out-paths" installable))

(defun ordo-nixopt--build (installable)
  "Build INSTALLABLE, blocking, and return its output path, or nil.
Reads stdout only, so a build failure on stderr never becomes a
spurious path."
  (when installable
    (with-temp-buffer
      (when (zerop (apply #'call-process "nix" nil (list t nil) nil
                          (ordo-nixopt--build-args installable)))
        (string-trim (buffer-string))))))

(defun ordo-nixopt-options-json-path-async (kind callback)
  "Build KIND's options.json without blocking; call CALLBACK with its path.
KIND is `nixopt' or `hmopt'.  CALLBACK gets nil when the build fails or
cannot be named.  Return the process, or nil when none was started.
`nix build' runs as a subprocess and CALLBACK from its sentinel, the
way an embedding request's callback runs: a binary-cache
miss means evaluating and building the options manual, minutes during
which the synchronous `call-process' held the whole command loop."
  (let ((installable (ordo-nixopt--installable kind)))
    (if (null installable)
        (progn (funcall callback nil) nil)
      (let ((out (generate-new-buffer " *ordo-nix-build*"))
            (err (generate-new-buffer " *ordo-nix-build-stderr*")))
        (condition-case signal
            (make-process
             :name "ordo-nix-build" :buffer out :stderr err :noquery t
         :connection-type 'pipe
         :command (cons "nix" (ordo-nixopt--build-args installable))
         :sentinel
         (lambda (process _event)
           (when (memq (process-status process) '(exit signal))
             (let ((path (and (eq (process-status process) 'exit)
                              (zerop (process-exit-status process))
                              (with-current-buffer out (string-trim (buffer-string))))))
               (kill-buffer out)
               (kill-buffer err)
               (funcall callback (ordo-nixopt--options-file kind path))))))
          ;; No `nix' on PATH: nothing started, so no sentinel will ever
          ;; kill the two buffers.
          (error (kill-buffer out)
                 (kill-buffer err)
                 (signal (car signal) (cdr signal))))))))

(defun ordo-hm-options-json-path (&optional flake)
  "Build and return the path to Home-Manager's options.json, or nil.
FLAKE defaults to `ordo-hm-flake'.  Blocks, like
`ordo-nixopt-options-json-path'."
  (let ((ordo-hm-flake (or flake ordo-hm-flake)))
    (ordo-nixopt--options-file
     'hmopt (ordo-nixopt--build (ordo-nixopt--installable 'hmopt)))))

(defun ordo--nixopt-text (name spec)
  "Render option NAME with SPEC (a hash-table) as chunk text."
  (let ((type (gethash "type" spec))
        (desc (gethash "description" spec))
        (default (let ((d (gethash "default" spec))) (and d (gethash "text" d))))
        (example (let ((e (gethash "example" spec))) (and e (gethash "text" e)))))
    (string-join
     (delq nil
           (list (format "Option: %s" name)
                 (and type (format "Type: %s" type))
                 (and default (format "Default: %s" default))
                 (and example (format "Example: %s" example))
                 (and desc (concat "\n" desc))))
     "\n")))

(defun ordo--nixopt-declaration-path (decls)
  "Return the first entry of DECLS as a path string, or nil.
NixOS's options.json lists each declaration as a plain store-path
string; Home-Manager's lists an object with a \"name\" (such as
\"<nixpkgs/lib/modules.nix>\") and a \"url\".  Taking the object
whole put a hash table where every consumer expects a string, and the
first one to touch it stopped the async run before any hm option, or
any collection after it, was indexed."
  (let ((first (and decls (> (length decls) 0) (aref decls 0))))
    (cond ((stringp first) first)
          ((hash-table-p first)
           (let ((name (gethash "name" first)))
             (and (stringp name) name))))))

(defun ordo-nixopt-parse-json (path kind)
  "Parse the options.json at PATH into source plists of KIND.
Each plist has :kind, :option-name, :path (the first declaration),
:text and :chunks (a single chunk wrapping :text -- an option's
rendered text is already one self-contained unit, never large enough
to need splitting the way an org-roam node can be)."
  (let ((json (with-temp-buffer
                (insert-file-contents path)
                (goto-char (point-min))
                (json-parse-buffer :object-type 'hash-table
                                   :array-type 'array
                                   :null-object nil
                                   :false-object nil)))
        (out nil))
    (maphash
     (lambda (name spec)
       (let* ((decls (gethash "declarations" spec))
              (text (ordo--nixopt-text name spec)))
         (push (list :kind kind
                     :option-name name
                     :path (ordo--nixopt-declaration-path decls)
                     :text text
                     :chunks (list (list :text text :line-start 1 :line-end 1)))
               out)))
     json)
    (nreverse out)))

(provide 'ordo-source-nixopt)
;;; ordo-source-nixopt.el ends here
