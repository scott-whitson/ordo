;;; ordo-native-api.el --- native loop: providers, keys and HTTP -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; The provider list, the key source and the HTTP client for ordo's native
;; agent loop.  A provider is an entry of `ordo-session-providers'.  Its key
;; is read from a JSON file at each request, never cached and never put in
;; a message.
;;
;; `ordo-native-api-chat' streams an OpenAI-compatible chat completion over
;; `plz'.  ordo parses the server-sent events itself, in a `plz' `:filter',
;; because the packages that parse them for `plz' (`plz-event-source' and
;; `plz-media-type') are not among ordo's dependencies.  The stream needs
;; only `data:' lines, so the parser is a few lines: the filter keeps every
;; chunk in the process buffer, as `plz' requires, and handles each
;; complete line after the header block.  A line is decoded as UTF-8 only
;; when it is complete, so a character split across two chunks survives.
;;
;; `plz' is in `ordo.el''s Package-Requires for this file.  Through it, curl
;; reads the request headers from its standard input, so a key never
;; appears in curl's argument list or in `ps'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'plz)
(require 'ordo-session)

(defun ordo-native-api-provider (name)
  "Return the provider NAME as a plist, or nil when none has that name.
The plist is (:name NAME :url URL :key KEY :models MODELS :context N)."
  (when-let* ((cell (assoc name ordo-session-providers)))
    (let ((plist (cdr cell)))
      (list :name (car cell)
            :url (plist-get plist :url)
            :key (plist-get plist :key)
            :models (plist-get plist :models)
            :context (plist-get plist :context)))))

(defun ordo-native-api-key (provider)
  "Return PROVIDER's secret string, or nil when it has no `:key'.
Signal a `user-error' naming the file and the path, never the value, when
the file is missing, is not JSON, or lacks the path."
  (when-let* ((key (plist-get provider :key)))
    (let* ((file (expand-file-name (plist-get key :file)))
           (path (plist-get key :path))
           (value (condition-case nil
                      (with-temp-buffer
                        (insert-file-contents file)
                        (goto-char (point-min))
                        (let ((node (json-parse-buffer :object-type 'plist)))
                          (dolist (k path node)
                            (setq node (and (listp node)
                                            (plist-get node (intern (concat ":" k))))))))
                    (error nil))))
      (unless (and (stringp value) (not (string-empty-p value)))
        (user-error "Provider %s: no key at %S in %s"
                    (plist-get provider :name) path file))
      value)))

(defun ordo-native-api--root-url (provider)
  "Return PROVIDER's URL without a trailing \"/v1\" or \"/v1/\"."
  (replace-regexp-in-string "/v1/?\\'" "" (plist-get provider :url)))

;;; HTTP

(defun ordo-native-api--url (provider path)
  "Return PROVIDER's URL joined to PATH."
  (concat (string-remove-suffix "/" (plist-get provider :url)) "/" path))

(defun ordo-native-api--headers (provider)
  "Return the request headers for PROVIDER, with its key when it has one."
  (let ((key (ordo-native-api-key provider)))
    `(("Content-Type" . "application/json")
      ,@(and key `(("Authorization" . ,(concat "Bearer " key)))))))

(defun ordo-native-api--json (string)
  "Parse STRING as JSON to a plist, or return nil when it is not JSON."
  (condition-case nil
      (json-parse-string string :object-type 'plist :array-type 'list
                         :null-object nil :false-object :false)
    (json-error nil)))

(defun ordo-native-api--get (provider url callback)
  "GET URL for PROVIDER, and call CALLBACK with the parsed body or nil."
  (plz 'get url
    :headers (ordo-native-api--headers provider)
    :as 'string :noquery t
    :then (lambda (body) (funcall callback (ordo-native-api--json body)))
    :else (lambda (_err) (funcall callback nil))))

(defvar-local ordo-native-api--parsed nil
  "Marker after the last handled line of a chat stream, in its process buffer.
Nil until the header block has ended.")

(cl-defun ordo-native-api-chat (provider body &key on-text on-reasoning on-done on-error)
  "Stream a chat completion of BODY from PROVIDER, and return the curl process.
BODY is a plist for `json-serialize'; it is sent with `stream' on and
usage asked for.  ON-TEXT and ON-REASONING get each delta string.
ON-DONE gets the reply, (:content TEXT :reasoning TEXT :tool-calls
\((:id ID :name NAME :arguments STRING) ...) :finish REASON :usage
PLIST-OR-NIL).  ON-ERROR gets (:code CODE :message MESSAGE :partial
REPLY :retry-after SECONDS), where CODE is the HTTP status, `curl' for a
transport failure, or `stream' for an error chunk without a numeric
code, PARTIAL is what arrived before the failure, and SECONDS is the
response's `Retry-After' in seconds, or nil.  Exactly one of ON-DONE
and ON-ERROR is called, and neither once `ordo-native-api-cancel' has
cancelled the process."
  (let ((content nil) (reasoning nil) (tools nil) (finish nil) (usage nil)
        (done nil) (ended nil) (proc nil)
        (body (copy-sequence body)))
    (setq body (plist-put body :stream t))
    (setq body (plist-put body :stream_options '(:include_usage t)))
    (setq body (plist-put body :usage '(:include t)))
    (cl-labels
        ((reply ()
           (list :content (apply #'concat (reverse content))
                 :reasoning (apply #'concat (reverse reasoning))
                 :tool-calls
                 (mapcar (lambda (cell)
                           (let ((call (cdr cell)))
                             (list :id (or (plist-get call :id) (format "call_%d" (car cell)))
                                   :name (apply #'concat (reverse (plist-get call :name)))
                                   :arguments (apply #'concat (reverse (plist-get call :arguments))))))
                         (sort (copy-sequence tools) :key #'car))
                 :finish finish
                 :usage usage))
         (end (fn arg)
           ;; Once only, and never for a process `ordo-native-api-cancel'
           ;; marked.  Any other death of curl is an error.
           (unless (or ended (process-get proc 'ordo-native-api-cancelled))
             (setq ended t)
             (when fn (funcall fn arg))))
         (fail (code message &optional retry-after)
           (end on-error (list :code code :message message :partial (reply)
                               :retry-after retry-after)))
         (delta (d)
           (when-let* ((s (plist-get d :content)) ((not (string-empty-p s))))
             (push s content)
             (when on-text (funcall on-text s)))
           (when-let* ((s (or (plist-get d :reasoning) (plist-get d :reasoning_content)))
                       ((not (string-empty-p s))))
             (push s reasoning)
             (when on-reasoning (funcall on-reasoning s)))
           (dolist (tc (plist-get d :tool_calls))
             (let* ((index (or (plist-get tc :index) 0))
                    (cell (or (assq index tools)
                              (car (push (list index) tools))))
                    (fn (plist-get tc :function)))
               (when-let* ((id (plist-get tc :id)))
                 (setf (plist-get (cdr cell) :id) id))
               (when-let* ((name (plist-get fn :name)))
                 (push name (plist-get (cdr cell) :name)))
               (when-let* ((args (plist-get fn :arguments)))
                 (push args (plist-get (cdr cell) :arguments))))))
         (line (text)
           ;; Nothing more is handled once the request has ended or was
           ;; cancelled, even later lines of the same chunk.
           (when (and (not ended)
                      (not (process-get proc 'ordo-native-api-cancelled))
                      (string-prefix-p "data:" text))
             (let ((data (string-trim (substring text 5))))
               (if (equal data "[DONE]")
                   (setq done t)
                 (when-let* ((chunk (ordo-native-api--json data)))
                   ;; OpenRouter reports a failure after the 200 header
                   ;; as an `error' chunk.
                   (when-let* ((err (plist-get chunk :error)))
                     (let ((code (plist-get err :code)))
                       ;; A code that is not an HTTP status is still the
                       ;; server's error, never a transport one.
                       (fail (if (integerp code) code 'stream)
                             (or (plist-get err :message) "error in the stream"))))
                   (when-let* ((u (plist-get chunk :usage))) (setq usage u))
                   (when-let* ((choice (car (plist-get chunk :choices))))
                     (delta (plist-get choice :delta))
                     (when-let* ((r (plist-get choice :finish_reason)))
                       (setq finish r))))))))
         (filter (process chunk)
           (when (buffer-live-p (process-buffer process))
             (with-current-buffer (process-buffer process)
               (save-excursion
                 (goto-char (process-mark process))
                 (insert chunk)
                 (set-marker (process-mark process) (point))
                 (unless ordo-native-api--parsed
                   (goto-char (point-min))
                   (when (search-forward "\r\n\r\n" nil t)
                     (setq ordo-native-api--parsed (point-marker))))
                 (when ordo-native-api--parsed
                   (goto-char ordo-native-api--parsed)
                   (while (search-forward "\n" nil t)
                     (let ((text (decode-coding-string
                                  (buffer-substring-no-properties
                                   ordo-native-api--parsed (point))
                                  'utf-8)))
                       (set-marker ordo-native-api--parsed (point))
                       (line (string-trim-right text))))))))))
      (setq proc
            ;; Without --no-buffer curl holds its stdout to a pipe in a
            ;; block buffer, and the deltas arrive only at the end.
            (let ((plz-curl-default-args (cons "--no-buffer" plz-curl-default-args)))
              (plz 'post (ordo-native-api--url provider "chat/completions")
              :headers (ordo-native-api--headers provider)
              :body (json-serialize body) :body-type 'binary
              :as 'string :noquery t :filter #'filter
              :then (lambda (_)
                      (if done
                          (end on-done (reply))
                        (fail 'curl "the stream ended before [DONE]")))
              :else (lambda (err)
                      (let ((response (plz-error-response err)))
                        (cond
                         (response
                          (let* ((text (plz-response-body response))
                                 (msg (plist-get (plist-get (ordo-native-api--json text) :error)
                                                 :message)))
                            (fail (plz-response-status response)
                                  (or msg (format "HTTP %d" (plz-response-status response)))
                                  (ordo-native-api--retry-after response))))
                         ((plz-error-curl-error err)
                          (fail 'curl (cdr (plz-error-curl-error err))))
                         (t (fail 'curl (plz-error-message err))))))))))))

(defun ordo-native-api--retry-after (response)
  "Return RESPONSE's `Retry-After' header in whole seconds, or nil.
An HTTP date, the header's other form, reads as nil."
  (when-let* ((value (alist-get 'retry-after (plz-response-headers response)))
              ((string-match-p "\\`[ \t]*[0-9]+[ \t]*\\'" value)))
    (string-to-number value)))

(defun ordo-native-api-cancel (process)
  "Cancel the chat request PROCESS, so that none of its callbacks run.
Use this, never a bare `delete-process', to end a request on purpose: a
curl that dies any other way calls ON-ERROR."
  (process-put process 'ordo-native-api-cancelled t)
  (delete-process process))

(defun ordo-native-api-models (provider callback)
  "Call CALLBACK with PROVIDER's model ids, or nil on failure.
A provider with `:models' answers with them, without a request.  An id
that is an absolute file path, as llama.cpp reports it, becomes its file
base name."
  (if-let* ((models (plist-get provider :models)))
      (funcall callback models)
    (ordo-native-api--get
     provider (ordo-native-api--url provider "models")
     (lambda (json)
       (funcall callback
                (cl-loop for m in (plist-get json :data)
                         for id = (plist-get m :id)
                         when (stringp id)
                         collect (if (file-name-absolute-p id) (file-name-base id) id)))))))

(defun ordo-native-api-context (provider callback)
  "Call CALLBACK with PROVIDER's context window in tokens, or nil.
It is `:context' when set, else what llama.cpp's `GET /props' reports."
  (if-let* ((context (plist-get provider :context)))
      (funcall callback context)
    (ordo-native-api--get
     provider (concat (ordo-native-api--root-url provider) "/props")
     (lambda (json)
       (let ((n (or (plist-get (plist-get json :default_generation_settings) :n_ctx)
                    (plist-get json :n_ctx))))
         (funcall callback (and (natnump n) (> n 0) n)))))))

(provide 'ordo-native-api)
;;; ordo-native-api.el ends here
