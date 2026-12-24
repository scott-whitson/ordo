;;; fake-openai-server.el --- an in-process OpenAI-compatible server for tests -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; A scripted chat-completions server on 127.0.0.1, run inside the test's
;; own Emacs.  It answers `POST /v1/chat/completions' with a server-sent
;; event stream built from a scenario's steps, `GET /v1/models' from
;; `:models' and `GET /props' from `:props'.  Every step runs on a timer, so
;; the test never blocks while the client reads.
;;
;; A scenario is a plist:
;;
;;   (:replies ((STEP ...) ...)  ; one step list per chat request, in order
;;    :models (ID ...)
;;    :props (:n_ctx N)
;;    :props-delay SECONDS)     ; answer /props that much later
;;
;; A STEP is one of (:reasoning S), (:text S), (:tool-call INDEX ID NAME
;; ARGS), (:usage PLIST), (:split JSON), (:event JSON), (:pause SECONDS),
;; (:http STATUS BODY [HEADERS]), (:drop) or (:finish REASON).  `:event' writes JSON
;; as one data line, unwrapped.  `:split' writes one data line in two
;; writes, cut inside its first multibyte character.  Chat requests beyond
;; the scripted replies answer (:text "ok") (:finish "stop").

;;; Code:

(require 'cl-lib)
(require 'ordo-test-helpers)

(defvar fake-openai-project nil
  "The temporary project directory bound by `fake-openai-with'.")

(defun fake-openai-start (scenario)
  "Start a fake OpenAI server that plays SCENARIO, and return its handle."
  (let ((server (make-network-process
                 :name "fake-openai" :server t :service t
                 :host "127.0.0.1" :family 'ipv4 :coding 'binary
                 :noquery t :filter #'fake-openai--filter)))
    ;; An accepted connection gets a copy of the server's plist, so
    ;; `:server' lets it reach the shared state below.
    (process-put server :server server)
    (process-put server :scenario scenario)
    (process-put server :replies (plist-get scenario :replies))
    (process-put server :log nil)
    server))

(defun fake-openai-url (server)
  "Return the base URL of SERVER, ending in \"/v1\"."
  (format "http://127.0.0.1:%d/v1" (process-contact server :service)))

(defun fake-openai-log (server)
  "Return every request SERVER received, oldest first.
Each is (:method METHOD :path PATH :headers ((NAME . VALUE) ...) :body
BODY), with header names in lower case."
  (reverse (process-get server :log)))

(defun fake-openai-requests (server)
  "Return the body of each chat request SERVER received, as a plist, oldest first."
  (cl-loop for req in (fake-openai-log server)
           when (equal (plist-get req :path) "/v1/chat/completions")
           collect (json-parse-string (plist-get req :body)
                                      :object-type 'plist :array-type 'list)))

(defun fake-openai-stop (server)
  "Stop SERVER."
  (delete-process server))

(defmacro fake-openai-with (spec &rest body)
  "Run BODY with a fake server playing a scenario, as SPEC (SERVER SCENARIO) says.
SERVER is bound to the handle.  `ordo-session-providers' holds one
provider, \"fake\", at its URL.  `ordo-session-directory' and
`fake-openai-project' are fresh temporary directories, and
`ordo-session-events-functions' is nil, all inside
`ordo-test-with-temp-db'."
  (declare (indent 1))
  (let ((server (car spec)) (scenario (cadr spec)))
    `(ordo-test-with-temp-db
      (let* ((,server (fake-openai-start ,scenario))
             (ordo-session-providers
              (list (list "fake" :url (fake-openai-url ,server))))
             (ordo-session-directory (make-temp-file "ordo-sessions" t))
             (fake-openai-project (make-temp-file "ordo-project" t))
             (ordo-session-events-functions nil))
        (unwind-protect (progn ,@body)
          (fake-openai-stop ,server)
          (delete-directory ordo-session-directory t)
          (delete-directory fake-openai-project t))))))

;;; Reading requests

(defun fake-openai--filter (conn chunk)
  "Collect CHUNK on CONN, and answer once a whole request has arrived."
  (process-put conn :in (concat (process-get conn :in) chunk))
  (let ((in (process-get conn :in)))
    (when-let* ((end (string-search "\r\n\r\n" in)))
      (let* ((lines (split-string (substring in 0 end) "\r\n"))
             (request-line (split-string (car lines) " "))
             (headers (mapcar (lambda (line)
                                (let ((colon (string-search ":" line)))
                                  (cons (downcase (substring line 0 colon))
                                        (string-trim (substring line (1+ colon))))))
                              (cdr lines)))
             (length (string-to-number
                      (or (cdr (assoc "content-length" headers)) "0")))
             (start (+ end 4)))
        (when (>= (- (length in) start) length)
          (process-put conn :in nil)
          (let ((server (process-get conn :server))
                (req (list :method (nth 0 request-line)
                           :path (nth 1 request-line)
                           :headers headers
                           :body (decode-coding-string
                                  (substring in start (+ start length)) 'utf-8))))
            (process-put server :log (cons req (process-get server :log)))
            (fake-openai--answer server conn req)))))))

;;; Answering

(defun fake-openai--bytes (string)
  "Return STRING as UTF-8 bytes.
`json-serialize' already returns a unibyte UTF-8 string."
  (if (multibyte-string-p string) (encode-coding-string string 'utf-8) string))

(defun fake-openai--send (conn string)
  "Write STRING to CONN as UTF-8, when CONN is still open."
  (when (process-live-p conn)
    (process-send-string conn (fake-openai--bytes string))))

(defun fake-openai--respond (conn status json &optional headers)
  "Answer CONN with STATUS and the JSON body, then close it.
HEADERS, a string of header lines each ending in CRLF, go first."
  (let ((body (fake-openai--bytes json)))
    (fake-openai--send
     conn (format "HTTP/1.1 %d %s\r\n%sContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
                  status (if (= status 200) "OK" "Error") (or headers "") (length body) body))
    (delete-process conn)))

(defun fake-openai--answer (server conn req)
  "Answer REQ, read by SERVER on CONN."
  (let ((scenario (process-get server :scenario))
        (path (plist-get req :path)))
    (pcase (list (plist-get req :method) path)
      (`("POST" "/v1/chat/completions")
       (let ((steps (or (pop (process-get server :replies))
                        '((:text "ok") (:finish "stop")))))
         (run-at-time 0 nil #'fake-openai--step conn steps)))
      ((and `("GET" "/v1/models") (guard (plist-get scenario :models)))
       (fake-openai--respond
        conn 200 (json-serialize
                  (list :object "list"
                        :data (vconcat (mapcar (lambda (id) (list :id id :object "model"))
                                               (plist-get scenario :models)))))))
      ((and `("GET" "/props") (guard (plist-get scenario :props)))
       (run-at-time (or (plist-get scenario :props-delay) 0) nil
                    #'fake-openai--respond
                    conn 200 (json-serialize
                              (list :default_generation_settings (plist-get scenario :props)))))
      (_ (fake-openai--respond
          conn 404 "{\"error\":{\"message\":\"not found\"}}")))))

(defun fake-openai--event (delta &optional finish)
  "Return one data line for a chunk with DELTA and FINISH."
  (format "data: %s\n\n"
          (json-serialize
           (list :choices (vector (list :index 0 :delta delta
                                        :finish_reason (or finish :null)))))))

(defun fake-openai--start-stream (conn)
  "Write the 200 header block to CONN once."
  (unless (process-get conn :streaming)
    (process-put conn :streaming t)
    (fake-openai--send
     conn "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")))

(defun fake-openai--step (conn steps)
  "Play the first of STEPS on CONN, and schedule the rest."
  (when (process-live-p conn)
    (let ((step (car steps)) (rest (cdr steps)) (delay 0))
      (unless (eq (car step) :http) (fake-openai--start-stream conn))
      (pcase step
        (`(:reasoning ,s) (fake-openai--send conn (fake-openai--event (list :reasoning s))))
        (`(:text ,s) (fake-openai--send conn (fake-openai--event (list :content s))))
        (`(:tool-call ,index ,id ,name ,args)
         (fake-openai--send
          conn (fake-openai--event
                (list :tool_calls
                      (vector `(:index ,index
                                ,@(and id (list :id id :type "function"))
                                :function (,@(and name (list :name name))
                                           :arguments ,args)))))))
        (`(:usage ,usage)
         (fake-openai--send
          conn (format "data: %s\n\n" (json-serialize (list :choices [] :usage usage)))))
        (`(:split ,json)
         (let* ((line (fake-openai--bytes (format "data: %s\n\n" json)))
                (cut (1+ (cl-position-if (lambda (b) (>= b #x80)) line))))
           (process-send-string conn (substring line 0 cut))
           (setq rest (cons (list :raw (substring line cut)) rest)
                 delay 0.05)))
        (`(:raw ,bytes) (process-send-string conn bytes))
        (`(:event ,json) (fake-openai--send conn (format "data: %s\n\n" json)))
        (`(:pause ,seconds) (setq delay seconds))
        (`(:http ,status ,body) (fake-openai--respond conn status body))
        (`(:http ,status ,body ,headers) (fake-openai--respond conn status body headers))
        (`(:drop) (delete-process conn))
        (`(:finish ,reason)
         (fake-openai--send conn (fake-openai--event nil reason))
         (fake-openai--send conn "data: [DONE]\n\n")
         (delete-process conn)))
      (cond ((not (process-live-p conn)))
            (rest (run-at-time delay nil #'fake-openai--step conn rest))
            (t (delete-process conn))))))

(provide 'fake-openai-server)
;;; fake-openai-server.el ends here
