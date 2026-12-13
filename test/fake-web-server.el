;;; fake-web-server.el --- an in-process HTTP server for the web tool tests -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; A small server on 127.0.0.1, run inside the test's own Emacs, in the
;; shape of fake-openai-server.el.  Pages are an alist of path to plist:
;;
;;   ("/here" . (:type "text/html" :body "<p>hi</p>"))
;;   ("/gone" . (:type "text/plain" :status 404 :body "gone"))
;;   ("/moved" . (:type "text/plain" :location "/here"))
;;
;; A page with `:location' answers 302.  Every request is logged, so a test
;; can ask what the client actually asked for: that is how the image test
;; proves `shr' did not go looking for a page's images itself.

;;; Code:

(require 'cl-lib)

(defun fake-web-start (pages)
  "Start a server answering PAGES, and return its handle."
  (let ((server (make-network-process
                 :name "fake-web" :server t :service t
                 :host "127.0.0.1" :family 'ipv4 :coding 'binary
                 :noquery t :filter #'fake-web--filter)))
    ;; An accepted connection gets a copy of the server's plist, so
    ;; `:server' lets it reach the shared state below.
    (process-put server :server server)
    (process-put server :pages pages)
    (process-put server :log nil)
    server))

(defun fake-web-stop (server)
  "Stop SERVER."
  (when (process-live-p server) (delete-process server)))

(defun fake-web-url (server &optional path)
  "Return SERVER's base URL, with PATH after it."
  (format "http://127.0.0.1:%d%s" (process-contact server :service) (or path "/")))

(defun fake-web-log (server)
  "Return every request SERVER received, oldest first.
Each is (:method METHOD :path PATH :headers ((NAME . VALUE) ...) :body
BODY), with header names in lower case."
  (reverse (process-get server :log)))

(defun fake-web-paths (server)
  "Return the path of each request SERVER received, oldest first."
  (mapcar (lambda (req) (car (split-string (plist-get req :path) "?")))
          (fake-web-log server)))

;;; Reading

(defun fake-web--filter (conn in)
  "Read what CONN has sent, and answer it once a whole request has arrived."
  (let ((pending (concat (or (process-get conn :in) "") in)))
    (if (not (string-match "\r\n\r\n" pending))
        (process-put conn :in pending)
      (let* ((head (substring pending 0 (match-beginning 0)))
             (rest (substring pending (match-end 0)))
             (lines (split-string head "\r\n"))
             (request (split-string (car lines) " "))
             (headers (mapcar (lambda (line)
                                (let ((colon (string-search ":" line)))
                                  (cons (downcase (substring line 0 colon))
                                        (string-trim (substring line (1+ colon))))))
                              (cdr lines)))
             (length (string-to-number (or (cdr (assoc "content-length" headers)) "0"))))
        (when (>= (length rest) length)
          (process-put conn :in nil)
          (let ((server (process-get conn :server))
                (req (list :method (nth 0 request)
                           :path (nth 1 request)
                           :headers headers
                           :body (substring rest 0 length))))
            (process-put server :log (cons req (process-get server :log)))
            (fake-web--answer server conn req)))))))

;;; Answering

(defun fake-web--send (conn string)
  "Write STRING to CONN as UTF-8, when CONN is still open."
  (when (process-live-p conn)
    (process-send-string conn (encode-coding-string string 'utf-8))))

(defun fake-web--respond (conn status type body &optional headers)
  "Answer CONN with STATUS, TYPE and BODY, then close it."
  (let ((body (or body "")))
    (fake-web--send
     conn (concat (format "HTTP/1.1 %d Answer\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n"
                          status type (length (encode-coding-string body 'utf-8)))
                  (mapconcat (lambda (header) (format "%s: %s\r\n" (car header) (cdr header)))
                             headers "")
                  "\r\n" body))
    (delete-process conn)))

(defun fake-web--answer (server conn req)
  "Answer REQ, read by SERVER on CONN."
  (let* ((path (car (split-string (plist-get req :path) "?")))
         (page (cdr (assoc path (process-get server :pages)))))
    (cond
     ((null page)
      (fake-web--respond conn 404 "text/plain" "no such page"))
     ((plist-get page :location)
      (fake-web--respond conn 302 "text/plain" ""
                         (list (cons "Location" (plist-get page :location)))))
     (t (fake-web--respond conn (or (plist-get page :status) 200)
                           (or (plist-get page :type) "text/plain")
                           (plist-get page :body))))))

(provide 'fake-web-server)
;;; fake-web-server.el ends here
