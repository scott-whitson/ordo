;;; test-ordo-native-web.el --- tests for the native web tools -*- lexical-binding: t; -*-
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(add-to-list 'load-path (expand-file-name ".." (file-name-directory
                                                (or load-file-name buffer-file-name))))
(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'ordo-native-tools)
(require 'ordo-native-web)
(require 'ordo-test-helpers)
(require 'fake-web-server)

;;;; The server, and what a test is allowed to reach
;;
;; A fetch refuses to connect to this machine, and the only server a test
;; can run is on this machine.  So the check is narrowed rather than turned
;; off: loopback alone is let through, and everything else is still refused.
;; That is what makes the redirect test below worth anything.

(defvar aweb-loopback (car (network-lookup-address-info "127.0.0.1"))
  "The address vector of 127.0.0.1, the one a test's server listens on.")

(defvar aweb-server nil
  "The fake web server the test in progress is using.")

(defconst aweb-search-text
  (concat "Title: One\nURL: https://one.example/\nPublished: N/A\nAuthor: N/A\n"
          "Highlights:\nFirst passage.\n\n---\n"
          "Title: Two\nURL: https://two.example/\nPublished: N/A\nAuthor: N/A\n"
          "Highlights:\nSecond passage.")
  "Two results in the block format Exa's endpoint answers with.")

(defconst aweb-search-body
  (concat "event: message\ndata: "
          (json-serialize
           (list :result (list :content
                               (vector (list :type "text" :text aweb-search-text)))))
          "\n\n")
  "The server-sent event that endpoint answers a search with, byte for byte.")

(defconst aweb-pages
  `(("/" . (:type "text/html"
            :body ,(concat "<!doctype html><html><head><title>A Page</title></head><body>"
                           "<h1>Heading</h1><p>Body text here.</p>"
                           "<img src=\"/image.png\"><script src=\"/s.js\"></script>"
                           "</body></html>")))
    ("/image.png" . (:type "image/png" :body "not really a png"))
    ("/s.js" . (:type "text/javascript" :body "var x = 1;"))
    ("/text" . (:type "text/plain" :body "plain text body"))
    ("/pdf" . (:type "application/pdf" :body "%PDF-1.4 not text"))
    ("/gone" . (:type "text/plain" :status 404 :body "gone"))
    ("/here" . (:type "text/plain" :body "arrived"))
    ("/moved" . (:type "text/plain" :location "/here"))
    ("/loop" . (:type "text/plain" :location "/loop"))
    ("/out" . (:type "text/plain" :location "http://169.254.169.254/latest/meta-data/"))
    ("/search" . (:type "text/event-stream" :body ,aweb-search-body))
    ("/throttled" . (:type "text/plain" :status 429 :body "rate limited"))
    ("/junk" . (:type "text/event-stream" :body "this is not json")))
  "The pages a test's server serves.")

(defmacro aweb-with-server (&rest body)
  "Run BODY with a fake web server, reachable from the tools.
Every page of `aweb-pages' is served, and the address check lets through
the server's own address and nothing else."
  (declare (indent 0))
  `(let ((aweb-server (fake-web-start aweb-pages)))
     (unwind-protect
         (cl-letf (((symbol-function 'ordo-native-web--refused-address-p)
                    (lambda (address) (not (equal address aweb-loopback)))))
           ,@body)
       (fake-web-stop aweb-server))))

(defun aweb-fetch (url &optional seconds)
  "Fetch URL and return (TEXT . FAILED), waiting for the answer."
  (let ((answer nil))
    (ordo-native-web-fetch url (lambda (result) (setq answer result)) nil)
    (ordo-test-wait-until (lambda () answer) (or seconds 10))
    answer))

(defun aweb-search (url &optional count)
  "Search through URL, and return (TEXT . FAILED), waiting for the answer."
  (let ((answer nil)
        (ordo-native-web--search-url url))
    (ordo-native-web-search "anything" (or count 3)
                            (lambda (result) (setq answer result)) nil)
    (ordo-test-wait-until (lambda () answer) 10)
    answer))

(defun aweb-page (&optional path)
  "Return the URL of PATH on the test's server."
  (fake-web-url aweb-server path))

;;;; The address check
;;
;; The check is over an address, so it is tested over addresses rather than
;; over a name: a name is what the connection resolves again.

(ert-deftest aweb-the-check-refuses-this-machine-and-the-local-networks ()
  (dolist (address '([127 0 0 1 0]            ; loopback
                     [0 0 0 0 0]              ; this network
                     [10 1 2 3 0]             ; private
                     [172 16 0 1 0]           ; private
                     [192 168 0 1 0]          ; private
                     [169 254 169 254 0]      ; link-local, metadata
                     [100 64 0 1 0]           ; carrier-grade NAT
                     [192 0 0 1 0]            ; protocol assignments
                     [198 18 0 1 0]           ; benchmarking
                     [203 0 113 1 0]          ; documentation
                     [224 0 0 1 0]            ; multicast
                     [239 255 255 255 0]
                     [0 0 0 0 0 0 0 0 0]              ; IPv6 unspecified
                     [0 0 0 0 0 0 0 1 0]              ; IPv6 loopback
                     [64512 0 0 0 0 0 0 0 0]          ; fc00::/7, unique-local
                     [65152 0 0 0 0 0 0 0 0]          ; fe80::/10, link-local
                     [65280 0 0 0 0 0 0 0 1 0]))      ; ff00::/8, multicast
    (should (ordo-native-web--refused-address-p address))))

(ert-deftest aweb-the-check-lets-a-global-address-through ()
  (dolist (address '([1 1 1 1 0]
                     [8 8 8 8 0]
                     [172 32 0 1 0]           ; the address after the private block
                     [100 128 0 1 0]          ; the address after the carrier-grade block
                     [223 255 255 255 0]      ; the last unicast address
                     [2606 4700 4700 0 0 0 0 1 0]))
    (should-not (ordo-native-web--refused-address-p address))))

(ert-deftest aweb-an-ipv4-mapped-address-is-checked-as-the-ipv4-address ()
  ;; The resolver answers both spellings of ::ffff:127.0.0.1 as the same
  ;; vector, so this is the only place the mapping can be seen.
  (should (ordo-native-web--refused-address-p [0 0 0 0 0 65535 32512 1 0]))
  (should (ordo-native-web--refused-address-p [0 0 0 0 0 65535 16777215 0 0]))
  (should-not (ordo-native-web--refused-address-p [0 0 0 0 0 65535 2056 2056 0])))

(ert-deftest aweb-resolving-refuses-a-name-that-reaches-this-machine ()
  (should-error (ordo-native-web--resolve "localhost")
                :type 'ordo-native-web-error)
  (should-error (ordo-native-web--resolve "127.0.0.1")
                :type 'ordo-native-web-error))

(ert-deftest aweb-resolving-returns-an-address-a-global-name-resolves-to ()
  ;; Stubbed, so that the suite needs no name server.
  (cl-letf (((symbol-function 'network-lookup-address-info)
             (lambda (&rest _) (list [93 184 216 34 0]))))
    (should (equal (ordo-native-web--resolve "example.invalid") [93 184 216 34 0]))))

;;;; Fetching

(ert-deftest aweb-a-fetch-returns-the-page-with-its-title-first ()
  (aweb-with-server
    (let ((answer (aweb-fetch (aweb-page "/"))))
      (should-not (cdr answer))
      (should (string-prefix-p "A Page\n\n" (car answer)))
      (should (string-match-p "Body text here\\." (car answer)))
      (should (string-match-p "Heading" (car answer))))))

(ert-deftest aweb-a-fetch-returns-a-plain-text-page-as-it-stands ()
  (aweb-with-server
    (should (equal (aweb-fetch (aweb-page "/text")) (cons "plain text body" nil)))))

(ert-deftest aweb-a-fetch-names-a-body-that-is-not-text ()
  (aweb-with-server
    (let ((answer (aweb-fetch (aweb-page "/pdf"))))
      (should-not (cdr answer))
      (should (string-match-p "\\`Not text: application/pdf, " (car answer))))))

(ert-deftest aweb-a-fetch-reports-a-status-it-cannot-use ()
  (aweb-with-server
    (let ((answer (aweb-fetch (aweb-page "/gone"))))
      (should (cdr answer))
      (should (equal (car answer) "HTTP 404 gone")))))

(ert-deftest aweb-a-fetch-follows-a-redirect ()
  (aweb-with-server
    (should (equal (aweb-fetch (aweb-page "/moved")) (cons "arrived" nil)))
    ;; Two requests, not one: the hop was followed here rather than inside
    ;; curl, which is what lets it be checked.
    (should (equal (fake-web-paths aweb-server) '("/moved" "/here")))))

(ert-deftest aweb-a-fetch-refuses-a-redirect-that-leaves-for-a-private-address ()
  (aweb-with-server
    (let ((answer (aweb-fetch (aweb-page "/out"))))
      (should (cdr answer))
      (should (string-match-p "must not reach" (car answer))))))

(ert-deftest aweb-a-fetch-gives-up-after-its-hop-limit ()
  (aweb-with-server
    (let ((answer (aweb-fetch (aweb-page "/loop"))))
      (should (cdr answer))
      (should (string-match-p "Too many redirects" (car answer)))
      ;; One request per hop allowed, and none after the last.
      (should (length= (fake-web-paths aweb-server) ordo-native-web-max-hops)))))

(ert-deftest aweb-a-fetch-does-not-fetch-the-images-a-page-names ()
  (aweb-with-server
    (aweb-fetch (aweb-page "/"))
    ;; `shr' fetches every image a page names unless it is told not to, with
    ;; Emacs's own cookie jar and none of the checks this file makes.
    (should-not (member "/image.png" (fake-web-paths aweb-server)))))

(ert-deftest aweb-a-fetch-refuses-a-body-over-its-size-cap ()
  (aweb-with-server
    (let ((ordo-native-web-max-bytes 10))
      (let ((answer (aweb-fetch (aweb-page "/text"))))
        (should (cdr answer))
        (should (string-match-p "over 10 bytes" (car answer)))))))

(ert-deftest aweb-a-fetch-refuses-what-is-not-a-web-address ()
  (dolist (url '("file:///etc/passwd" "ftp://example.com/x" "not a url"))
    (let ((answer (aweb-fetch url)))
      (should (cdr answer))
      (should (string-match-p "Not a web address" (car answer))))))

(ert-deftest aweb-a-fetch-pins-the-connection-to-the-address-it-checked ()
  ;; The name resolves nowhere, so the request can only arrive if curl was
  ;; told the address with `--resolve'.  That is the pin, and it is what
  ;; stops a name that answers differently the second time from being
  ;; reached by curl after the check was made over its first answer.
  (aweb-with-server
    (cl-letf (((symbol-function 'network-lookup-address-info)
               (lambda (name &optional family hints)
                 (if (equal name "ordo-test.invalid")
                     (list aweb-loopback)
                   (network-lookup-address-info name family hints)))))
      (let* ((port (process-contact aweb-server :service))
             (answer (aweb-fetch (format "http://ordo-test.invalid:%d/here" port))))
        (should (equal answer (cons "arrived" nil)))
        (should (equal (cdr (assoc "host" (plist-get (car (fake-web-log aweb-server))
                                                     :headers)))
                       (format "ordo-test.invalid:%d" port)))))))

;;;; Searching

(ert-deftest aweb-a-search-returns-numbered-results ()
  (aweb-with-server
    (let ((answer (aweb-search (aweb-page "/search"))))
      (should-not (cdr answer))
      (should (equal (car answer)
                     (concat "1. One\nhttps://one.example/\nFirst passage.\n\n"
                             "2. Two\nhttps://two.example/\nSecond passage."))))))

(ert-deftest aweb-a-search-asks-for-what-it-was-told-to ()
  (aweb-with-server
    (aweb-search (aweb-page "/search") 7)
    (let* ((request (car (fake-web-log aweb-server)))
           (body (json-parse-string (plist-get request :body) :object-type 'plist)))
      (should (equal (plist-get request :method) "POST"))
      (should (equal (plist-get body :method) "tools/call"))
      (should (equal (plist-get (plist-get (plist-get body :params) :arguments) :numResults)
                     7)))))

(ert-deftest aweb-a-search-reports-a-rate-limit ()
  (aweb-with-server
    (let ((answer (aweb-search (aweb-page "/throttled"))))
      (should (cdr answer))
      (should (string-match-p "rate limit" (car answer))))))

(ert-deftest aweb-a-search-reports-an-answer-it-cannot-read ()
  (aweb-with-server
    (let ((answer (aweb-search (aweb-page "/junk"))))
      (should (cdr answer))
      (should (string-match-p "could not read" (car answer))))))

;;;; The permission rule

(ert-deftest aweb-the-web-tools-are-asked-for-outside-auto-mode ()
  (dolist (tool '("web_fetch" "web_search"))
    (should (ordo-native-tools-asks-p tool "ask" nil))
    (should (ordo-native-tools-asks-p tool "edit" nil))
    (should-not (ordo-native-tools-asks-p tool "auto" nil))))

(provide 'test-ordo-native-web)
;;; test-ordo-native-web.el ends here
