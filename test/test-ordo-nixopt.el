;;; test-ordo-nixopt.el --- NixOS option ingestion -*- lexical-binding: t; -*-
(require 'ert)
(defvar an-root (expand-file-name ".." (file-name-directory
                                        (or load-file-name buffer-file-name))))
(add-to-list 'load-path an-root)
(require 'ordo-source-nixopt)

(defvar an-fixture (expand-file-name "test/fixtures/options-sample.json" an-root))

(ert-deftest an-parses-every-option ()
  (should (= (length (ordo-nixopt-parse-json an-fixture "nix-option")) 2)))

(ert-deftest an-option-name-is-the-key ()
  (let ((names (mapcar (lambda (o) (plist-get o :option-name))
                       (ordo-nixopt-parse-json an-fixture "nix-option"))))
    (should (member "services.syncthing.enable" names))
    (should (member "services.syncthing.guiAddress" names))))

(ert-deftest an-text-carries-type-default-and-description ()
  (let* ((opts (ordo-nixopt-parse-json an-fixture "nix-option"))
         (o (cl-find "services.syncthing.guiAddress" opts
                     :key (lambda (x) (plist-get x :option-name)) :test #'equal))
         (text (plist-get o :text)))
    (should (string-match-p "Type: string" text))
    (should (string-match-p "127.0.0.1:8384" text))
    (should (string-match-p "serve the web interface" text))))

(ert-deftest an-declaration-becomes-the-path ()
  (let* ((opts (ordo-nixopt-parse-json an-fixture "nix-option"))
         (o (car opts)))
    (should (equal (plist-get o :path)
                   "nixos/modules/services/networking/syncthing.nix"))))

(ert-deftest an-missing-example-is-tolerated ()
  ;; guiAddress has no "example" key; parsing must not signal
  (should (ordo-nixopt-parse-json an-fixture "nix-option")))

(ert-deftest an-kind-is-passed-through ()
  (should (equal (plist-get (car (ordo-nixopt-parse-json an-fixture "hm-option")) :kind)
                 "hm-option")))

(ert-deftest an-hm-path-is-a-function ()
  (should (fboundp (quote ordo-hm-options-json-path))))

(ert-deftest an-hm-path-returns-nil-on-bogus-attr ()
  ;; a bogus flake attribute must fail the nix build without signalling
  (let ((ordo-hm-options-attr "definitely-not-a-real-attribute"))
    (should (null (ordo-hm-options-json-path)))))

(ert-deftest an-hm-parses-the-shared-fixture ()
  ;; the HM schema matches the NixOS one, so the same fixture exercises it
  (let ((opts (ordo-nixopt-parse-json an-fixture "hm-option")))
    (should (cl-every (lambda (o) (equal (plist-get o :kind) "hm-option")) opts))
    (should (string-match-p "Type: boolean"
                            (plist-get (cl-find "services.syncthing.enable" opts
                                                :key (lambda (x) (plist-get x :option-name))
                                                :test (quote equal))
                                       :text)))))

(ert-deftest an-sources-carry-chunks ()
  "Every source `ordo-nixopt-parse-json' returns must carry :chunks, not
just :text -- `ordo-index-source' reads only :chunks."
  (dolist (o (ordo-nixopt-parse-json an-fixture "nix-option"))
    (should (= (length (plist-get o :chunks)) 1))
    (should (equal (plist-get (car (plist-get o :chunks)) :text) (plist-get o :text)))))

(ert-deftest an-hm-declaration-objects-become-path-strings ()
  "Home-Manager's options.json lists a declaration as an object, not a
string.  The parser must hand back the object's name as :path -- a hash
table there stopped the whole async reindex at the first hm option."
  (let* ((fixture (expand-file-name "test/fixtures/hm-options-sample.json" an-root))
         (opts (ordo-nixopt-parse-json fixture "hm-option"))
         (by-name (lambda (n) (seq-find (lambda (o) (equal (plist-get o :option-name) n))
                                        opts))))
    (should (= (length opts) 2))
    (should (equal (plist-get (funcall by-name "programs.example.enable") :path)
                   "<home-manager/modules/programs/example.nix>"))
    (should (null (plist-get (funcall by-name "programs.example.package") :path)))
    (dolist (o opts) (should (or (null (plist-get o :path))
                                 (stringp (plist-get o :path)))))))

(ert-deftest an-the-async-build-does-not-block-and-reads-stdout-only ()
  "`nix build' ran through `call-process' on the main thread; a binary
cache miss held the command loop for minutes.  A stub `nix' stands in:
no real build runs here."
  (let* ((dir (make-temp-file "an-nix" t))
         (out (expand-file-name "out" dir))
         (nix (expand-file-name "nix" dir))
         (exec-path (cons dir exec-path))
         (ordo-nixopt-flake dir)
         (ordo-nixopt-host "h")
         (result 'pending))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "share/doc/nixos" out) t)
          (with-temp-file (expand-file-name "share/doc/nixos/options.json" out)
            (insert "{}"))
          (with-temp-file nix
            (insert "#!/bin/sh\nsleep 0.3\necho 'warning: noise' >&2\necho '" out "'\n"))
          (set-file-modes nix #o755)
          (ordo-nixopt-options-json-path-async
           'nixopt (lambda (path) (setq result path)))
          (should (eq result 'pending))
          (with-timeout (10 (ert-fail "the build never reported"))
            (while (eq result 'pending) (accept-process-output nil 0.05)))
          (should (equal result (expand-file-name "share/doc/nixos/options.json" out))))
      (delete-directory dir t))))

(ert-deftest an-the-async-build-reports-a-failure-as-nil ()
  (let* ((dir (make-temp-file "an-nix" t))
         (nix (expand-file-name "nix" dir))
         (exec-path (cons dir exec-path))
         (ordo-nixopt-flake dir)
         (result 'pending))
    (unwind-protect
        (progn
          (with-temp-file nix (insert "#!/bin/sh\necho /nonexistent/out\nexit 1\n"))
          (set-file-modes nix #o755)
          (ordo-nixopt-options-json-path-async
           'nixopt (lambda (path) (setq result path)))
          (with-timeout (10 (ert-fail "the build never reported"))
            (while (eq result 'pending) (accept-process-output nil 0.05)))
          (should (null result)))
      (delete-directory dir t))))

(ert-deftest an-a-missing-nix-leaks-no-buffers ()
  "With no `nix' on PATH `make-process' signals; the two buffers made for
it used to stay behind, one pair per attempt."
  (let* ((dir (make-temp-file "an-nonix" t))
         (exec-path (list dir))
         (ordo-nixopt-flake dir)
         (before (length (buffer-list))))
    (unwind-protect
        (progn
          (should-error (ordo-nixopt-options-json-path-async 'nixopt #'ignore))
          (should (= before (length (buffer-list)))))
      (delete-directory dir t))))

