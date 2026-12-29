;;; test-ordo-config.el --- the data configuration file -*- lexical-binding: t; -*-
;;
;; The file exists so a process that loads no init still configures ordo
;; the way the operator did, and the init must still win where it says
;; something.  Both halves are asserted here; the ordering half runs in a
;; separate batch Emacs, because in this process ordo is already loaded and
;; every variable the file sets is already bound.
(require 'ert)
(require 'cl-lib)
(defvar acf-root (expand-file-name ".." (file-name-directory
                                         (or load-file-name buffer-file-name))))
(add-to-list 'load-path acf-root)
(require 'ordo-config)
(require 'ordo-db)
(require 'ordo-scope)
(require 'ordo-index)

(defconst acf-full-config
  "(:index-plan ((\"notes\" . org) (\"src\" . file))
 :enabled-collections (\"notes\")
 :scopes ((\"all\" . (:all t)) (\"notes\" . (:collections (\"notes\"))))
 :embedding (:provider openai-compatible :model \"mxbai-embed-large\"
             :url \"http://gonk:8081/v1/\" :size 1024))
;; a trailing comment is not a second form
"
  "A configuration file that sets every key.")

(defmacro acf-with-file (contents &rest body)
  "Run BODY with `file' bound to a temporary file holding CONTENTS."
  (declare (indent 1))
  `(let ((file (make-temp-file "ordo-config-" nil ".eld" ,contents)))
     (unwind-protect (progn ,@body)
       (delete-file file))))

(ert-deftest acf-an-absent-file-changes-nothing ()
  (let ((plan ordo-index-plan)
        (collections ordo-enabled-collections))
    (should-not (ordo-config-load "/nonexistent/ordo-config.eld"))
    (should (eq ordo-index-plan plan))
    (should (eq ordo-enabled-collections collections))))

(ert-deftest acf-a-full-file-reads-every-setting ()
  (acf-with-file acf-full-config
    (let ((settings (ordo-config-read file)))
      (should (equal (alist-get 'ordo-index-plan settings)
                     '(("notes" . org) ("src" . file))))
      (should (equal (alist-get 'ordo-enabled-collections settings) '("notes")))
      (should (equal (alist-get 'ordo-scope-presets settings)
                     '(("all" :all t) ("notes" :collections ("notes")))))
      (should (= (alist-get 'ordo-embedding-size settings) 1024))
      (let ((provider (alist-get 'ordo-embeddings-provider settings)))
        (should (llm-openai-compatible-p provider))
        (should (equal (llm-openai-compatible-embedding-model provider)
                       "mxbai-embed-large"))
        (should (equal (llm-openai-compatible-url provider) "http://gonk:8081/v1/"))))))

(ert-deftest acf-an-omitted-size-is-nil ()
  (should-not (cdr (ordo-config--provider
                    '(:provider openai-compatible :url "http://x/v1/" :model "m")))))

(ert-deftest acf-ollama-is-not-a-provider ()
  "No host runs Ollama, so ordo neither loads its backend nor accepts it
in a file, and its default embedder is the llama-server every host runs."
  (should-not (featurep 'llm-ollama))
  (should-error (ordo-config--provider '(:provider ollama :model "x")))
  (let ((default (eval (car (get 'ordo-embeddings-provider 'standard-value)) t)))
    (should (llm-openai-compatible-p default))
    (should (equal (llm-openai-compatible-url default) "http://127.0.0.1:8081/v1/"))
    (should (equal (llm-openai-compatible-embedding-model default) "nomic-embed-text"))))

(ert-deftest acf-an-unknown-key-is-an-error-naming-it ()
  (acf-with-file "(:index-plan ((\"a\" . file)) :enabeld-collections (\"a\"))"
    (let ((err (should-error (ordo-config-read file))))
      (should (string-match-p ":enabeld-collections" (error-message-string err))))))

(ert-deftest acf-bad-embedding-specs-are-errors ()
  (dolist (spec '((:provider openai :model "x")
                  (:provider openai-compatible :url "http://x/v1/")
                  (:provider openai-compatible :url "http://x/v1/" :model "x" :size 0)
                  (:provider openai-compatible :url "http://x/v1/" :model "x" :dims 768)))
    (should-error (ordo-config--provider spec))))

(ert-deftest acf-an-openai-compatible-provider-is-a-llama-server ()
  "This machine serves its embedder with llama-server and has no Ollama, so
the config has to be able to say so.  The endpoint is named by `:url', which
is the shape `llm-openai' speaks."
  (let ((built (ordo-config--provider
                '(:provider openai-compatible
                  :url "http://127.0.0.1:8081/v1/"
                  :model "nomic-embed-text" :size 768))))
    (should (= 768 (cdr built)))
    (should (llm-openai-compatible-p (car built)))
    (should (equal "http://127.0.0.1:8081/v1/"
                   (llm-openai-compatible-url (car built))))
    (should (equal "nomic-embed-text"
                   (llm-openai-compatible-embedding-model (car built))))))

(ert-deftest acf-naming-a-llama-server-in-a-file-reads-back ()
  (acf-with-file
   "(:embedding (:provider openai-compatible :url \"http://127.0.0.1:8081/v1/\"
                :model \"nomic-embed-text\" :size 768))"
   (let ((settings (ordo-config-read file)))
     (should (= 768 (alist-get 'ordo-embedding-size settings)))
     (should (llm-openai-compatible-p
              (alist-get 'ordo-embeddings-provider settings))))))

(ert-deftest acf-the-provider-refuses-keys-it-does-not-take ()
  "A `:host' handed to an HTTP endpoint names something the endpoint does not
have; refusing it keeps the file honest about what the process will do."
  (should-error (ordo-config--provider
                 '(:provider openai-compatible :url "http://x/v1/" :model "m" :host "localhost")))
  ;; the endpoint is required, and named as a URL
  (should-error (ordo-config--provider '(:provider openai-compatible :model "m")))
  (should-error (ordo-config--provider
                 '(:provider openai-compatible :url "127.0.0.1:8081" :model "m")))
  ;; an unknown provider names the ones there are
  (let ((err (should-error (ordo-config--provider '(:provider openai :model "m")))))
    (should (string-match-p "openai-compatible" (error-message-string err))))
  ;; and a repeated key is still refused
  (should-error (ordo-config--provider
                 '(:provider openai-compatible :url "http://x/v1/" :model "m" :model "n"))))

(ert-deftest acf-malformed-files-are-errors ()
  (dolist (contents '(""
                      "(:enabled-collections (\"a\")) (:index-plan nil)"
                      "(:enabled-collections)"
                      "(:enabled-collections (\"a\") :enabled-collections (\"b\"))"
                      "(:enabled-collections \"a\")"
                      "(:index-plan ((\"a\" . \"file\")))"
                      "(:scopes ((\"a\" . (\"vault\"))))"))
    (acf-with-file contents
      (should-error (ordo-config-read file)))))

(ert-deftest acf-a-circular-file-is-rejected-not-hung-on ()
  "With `read-circle' on, `#1=' would build a cycle the shape checks
walk forever, while `ordo-db' is loading."
  (dolist (contents '("(:enabled-collections #1=(\"a\" . #1#))"
                      "#1=(:enabled-collections (\"a\") . #1#)"))
    (acf-with-file contents
      (should-error (ordo-config-read file)))))

(ert-deftest acf-the-file-is-read-never-evaluated ()
  (acf-with-file "(:enabled-collections ((progn (setq acf--evaluated t) \"a\")))"
    (defvar acf--evaluated nil)
    (should-error (ordo-config-read file))
    (should-not acf--evaluated)))

(ert-deftest acf-a-value-set-after-load-is-not-replaced ()
  "In this process ordo is loaded, so every variable is bound: the file,
loaded again, must leave the operator's values alone."
  (acf-with-file acf-full-config
    (let ((ordo-enabled-collections '("operator")))
      (ordo-config-load file)
      (should (equal ordo-enabled-collections '("operator"))))))

(ert-deftest acf-load-order-file-is-a-default-init-wins ()
  "A batch Emacs loading ordo with the file set: unset variables take the
file's values, a variable set before ordo loads keeps its value, and a
variable set after ordo loads replaces the file's."
  (acf-with-file acf-full-config
    (let* ((emacs (expand-file-name invocation-name invocation-directory))
           (process-environment (cons (concat "ORDO_CONFIG=" file)
                                      process-environment))
           (probe
            (concat
             "(progn"
             " (setq ordo-embedding-size 768)"
             " (require 'ordo-index)"
             " (setq ordo-enabled-collections '(\"after\"))"
             " (prin1 (list ordo-index-plan ordo-enabled-collections"
             "              (mapcar #'car ordo-scope-presets) ordo-embedding-size"
             "              (llm-openai-compatible-embedding-model ordo-embeddings-provider))))")))
      (with-temp-buffer
        (should (= 0 (call-process emacs nil (list t nil) nil
                                   "-Q" "-batch" "-L" acf-root
                                   "--eval" "(progn (require 'package) (package-initialize))"
                                   "--eval" probe)))
        (should (equal (car (read-from-string
                             (buffer-substring
                              (save-excursion (goto-char (point-max))
                                              (re-search-backward "^((")
                                              (point))
                              (point-max))))
                       '((("notes" . org) ("src" . file))
                         ("after")
                         ("all" "notes")
                         768
                         "mxbai-embed-large")))))))

(ert-deftest acf-session-keys-set-their-variables ()
  (acf-with-file "(:session-backends ((\"claude\" \"claude-agent-acp\") (\"x\" \"x-agent\"))
 :session-default-backend \"x\"
 :session-project-backends ((\"/p/\" . \"x\"))
 :session-mcp-servers ((:name \"ordo\" :command \"ordo\" :args (\"mcp\"))
                      (:name \"unidex\" :command \"unidex\" :args (\"mcp\") :trust t))
 :session-fold-backends (\"x\")
 :session-default-modes ((\"claude\" . \"auto\")))"
    (let ((settings (ordo-config-read file)))
      (should (equal (alist-get 'ordo-sessions-fold-backends settings) '("x")))
      (should (equal (alist-get 'ordo-session-default-modes settings) '(("claude" . "auto"))))
      (should (equal (alist-get 'ordo-session-backends settings)
                     '(("claude" "claude-agent-acp") ("x" "x-agent"))))
      (should (equal (alist-get 'ordo-session-default-backend settings) "x"))
      (should (equal (alist-get 'ordo-session-project-backends settings)
                     '(("/p/" . "x"))))
      (should (equal (plist-get (car (alist-get 'ordo-session-mcp-servers settings))
                                :name)
                     "ordo"))
      ;; `:trust' is accepted, and survives the read: it is what lets a
      ;; server's tools skip the permission question.
      (should (eq (plist-get (cadr (alist-get 'ordo-session-mcp-servers settings))
                             :trust)
                  t)))))

(ert-deftest acf-a-trust-that-is-not-a-boolean-is-refused ()
  (acf-with-file "(:session-mcp-servers ((:name \"unidex\" :command \"unidex\" :trust \"yes\")))"
    (let ((err (should-error (ordo-config-read file))))
      (should (string-match-p ":session-mcp-servers" (error-message-string err))))))

(ert-deftest acf-a-bad-backend-command-is-named ()
  (acf-with-file "(:session-backends ((\"claude\")))"
    (let ((err (should-error (ordo-config-read file))))
      (should (string-match-p ":session-backends" (error-message-string err))))))

(ert-deftest acf-providers-set-their-variable ()
  (let ((providers '(("gonk" :url "http://127.0.0.1:8080/v1")
                     ("or" :url "https://x/api/v1"
                      :key (:file "/k.json" :path ("or" "key"))
                      :models ("a/b") :context 32000))))
    (acf-with-file (format "(:providers %S)" providers)
      (should (equal (alist-get 'ordo-session-providers (ordo-config-read file))
                     providers)))))

(ert-deftest acf-global-instructions-set-their-variable ()
  (acf-with-file "(:global-instructions \"/rules.md\")"
    (should (equal (alist-get 'ordo-native-global-instructions (ordo-config-read file))
                   "/rules.md")))
  (dolist (bad '("\"\"" "rules"))
    (acf-with-file (format "(:global-instructions %s)" bad)
      (should-error (ordo-config-read file)))))

(ert-deftest acf-a-literal-provider-key-is-refused ()
  (acf-with-file "(:providers ((\"or\" :url \"https://x/v1\" :key \"sk-123\")))"
    (let ((msg (error-message-string (should-error (ordo-config-read file)))))
      (should (string-match-p ":providers" msg))
      (should (string-match-p ":file" msg))
      (should-not (string-match-p "sk-123" msg)))))

(ert-deftest acf-a-literal-key-with-another-fault-is-not-echoed ()
  (acf-with-file "(:providers ((\"or\" :models (\"a\") :key \"sk-123\")))"
    (let ((msg (error-message-string (should-error (ordo-config-read file)))))
      (should (string-match-p ":providers" msg))
      (should-not (string-match-p "sk-123" msg)))))

(ert-deftest acf-a-provider-without-url-is-refused ()
  (acf-with-file "(:providers ((\"or\" :models (\"a\"))))"
    (should-error (ordo-config-read file))))

(ert-deftest acf-an-unknown-provider-key-is-refused ()
  (acf-with-file "(:providers ((\"or\" :urll \"https://x/v1\")))"
    (should-error (ordo-config-read file))))

(ert-deftest acf-a-duplicate-provider-name-is-refused ()
  (acf-with-file "(:providers ((\"g\" :url \"http://a/v1\") (\"g\" :url \"http://b/v1\")))"
    (let ((msg (error-message-string (should-error (ordo-config-read file)))))
      (should (string-match-p ":providers" msg))
      (should (string-match-p "\"g\"" msg)))))

(ert-deftest acf-a-provider-named-like-a-backend-is-refused ()
  ;; The provider would shadow the ACP agent of the same name, whichever
  ;; of the two keys comes first in the file.
  (acf-with-file "(:providers ((\"x\" :url \"http://a/v1\")) :session-backends ((\"x\" \"x-acp\")))"
    (let ((msg (error-message-string (should-error (ordo-config-read file)))))
      (should (string-match-p ":session-backends" msg))
      (should (string-match-p "\"x\"" msg)))))

(ert-deftest acf-a-provider-named-like-a-default-backend-is-refused ()
  (let ((name (car (car ordo-config-default-session-backends))))
    (acf-with-file (format "(:providers ((%S :url \"http://a/v1\")))" name)
      (should-error (ordo-config-read file)))))

(ert-deftest acf-the-session-backends-default-is-the-config-constant ()
  (require 'ordo-session)
  (should (equal (eval (car (get 'ordo-session-backends 'standard-value)))
                 ordo-config-default-session-backends)))

(provide 'test-ordo-config)
;;; test-ordo-config.el ends here
