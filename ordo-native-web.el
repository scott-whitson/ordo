;;; ordo-native-web.el --- native loop: the web tools -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; Two tools for a native session, `web_fetch' and `web_search', beside the
;; six in ordo-native-tools.el.  ordo owns them rather than naming an MCP
;; server for the web, because the native loop exists so that pi can go away
;; and the package that serves pi's web tools is built for pi's ecosystem.
;; The design is docs/design/2026-12-13-native-loop-part-3-web.md.
;;
;; `web_fetch' is a GET through curl, with `plz' as the transport and `shr'
;; rendering the page.  Three things about it are load-bearing, and each
;; reads like a detail in an edit:
;;
;;   - curl is told `--no-location' and the hops are followed here.  `plz'
;;     passes `--location' by default, so without that flag curl follows a
;;     redirect itself and no hop is ever checked.
;;   - the connection is pinned to the address that was checked, with
;;     `--resolve'.  A name looked up once and connected to again can answer
;;     differently the second time, which is how a rebind reaches loopback.
;;   - the render binds `shr-inhibit-images'.  Left alone, `shr' fetches
;;     every `<img src>' through Emacs's own url machinery, with Emacs's
;;     cookie jar and none of the checks above.
;;
;; `web_search' posts one JSON-RPC `tools/call' to Exa's hosted endpoint,
;; the one pi was already using, and needs no key.  The endpoint answers
;; server-sent events whose payload is a block of text rather than JSON, so
;; both are unwrapped here.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'json)
(require 'plz)
(require 'shr)
(require 'url-parse)
(require 'url-util)

;; The secret-free environment belongs to the permission rule's file, which
;; loads this one; requiring it back would be a cycle.
(declare-function ordo-native-tools--environment "ordo-native-tools" ())

(define-error 'ordo-native-web-error "Web tool refused")

(defconst ordo-native-web-max-bytes 5242880
  "The most of a response body a fetch reads, in bytes.
curl refuses a larger one, and the process filter stops one that arrives
anyway.")

(defconst ordo-native-web-timeout 30
  "Seconds a fetch or a search may take in all.")

(defconst ordo-native-web-connect-timeout 10
  "Seconds a fetch or a search may spend connecting.")

(defconst ordo-native-web-max-hops 5
  "The most redirects a fetch follows before it gives up.")

(defconst ordo-native-web-user-agent "ordo/1.0 (Emacs)"
  "The User-Agent a fetch and a search send.")

(defconst ordo-native-web--curl-args
  (list "--disable"                 ; never read ~/.curlrc
        "--no-location"             ; hops are followed here, and checked
        "--proto" "=http,https"     ; no other scheme, and none via a redirect
        "--max-filesize" (number-to-string ordo-native-web-max-bytes))
  "Arguments every fetch adds to curl's.
They come after `plz-curl-default-args' rather than before it: curl takes
the last of two opposite flags, and `plz' passes `--location' by default.")

(defconst ordo-native-web--search-url
  "https://mcp.exa.ai/mcp?tools=web_search_exa"
  "Exa's hosted MCP endpoint, the one pi's own search went through.
It needs no key and rate-limits; a 429 says so and names the upgrade.")

(defconst ordo-native-web--search-tool "web_search_exa"
  "The tool `ordo-native-web--search-url' is asked for.")

;;;; Addresses

(defun ordo-native-web--ipv4 (address)
  "Return ADDRESS's four octets, ADDRESS coming from the address lookup."
  (seq-subseq address 0 4))

(defun ordo-native-web--node-text (node)
  "Return NODE's text, its descendants' included.
`dom-texts' is obsolete as of Emacs 31 and `dom-inner-text' does not exist
before it, and this package's floor is 30.1."
  (cond ((stringp node) node)
        ((consp node) (mapconcat #'ordo-native-web--node-text (cddr node) ""))
        (t "")))

(defun ordo-native-web--ipv6 (address)
  "Return ADDRESS's eight groups, ADDRESS being one that function gives."
  (seq-subseq address 0 8))

(defun ordo-native-web--mapped-ipv4 (address)
  "Return ADDRESS's IPv4 octets when it is an IPv4-mapped IPv6 address, else nil.
`network-lookup-address-info' answers both `::ffff:127.0.0.1' and
`::ffff:7f00:1' as the same vector, so this is the only way to see that an
IPv6 literal carries an IPv4 address, and the check has to see it."
  (when (= 9 (length address))
    (let ((groups (ordo-native-web--ipv6 address)))
      (when (and (seq-every-p #'zerop (seq-subseq groups 0 5))
                 (= 65535 (seq-elt groups 5)))
        (list (ash (seq-elt groups 6) -8) (logand (seq-elt groups 6) 255)
              (ash (seq-elt groups 7) -8) (logand (seq-elt groups 7) 255))))))

(defun ordo-native-web--refused-ipv4-p (octets)
  "Return non-nil when OCTETS, four numbers, is not a global address.
These are the ranges a fetch must never reach: this machine, the local
network, and the addresses that stand for a cloud metadata service."
  (let ((a (seq-elt octets 0)) (b (seq-elt octets 1)) (c (seq-elt octets 2)))
    (or (= a 0)                          ; this network
        (= a 10)                         ; private
        (= a 127)                        ; loopback
        (>= a 224)                       ; multicast and reserved
        (and (= a 100) (<= 64 b 127))    ; carrier-grade NAT
        (and (= a 169) (= b 254))        ; link-local, metadata services
        (and (= a 172) (<= 16 b 31))     ; private
        (and (= a 192) (= b 0) (= c 0))  ; protocol assignments
        (and (= a 192) (= b 168))        ; private
        (and (= a 198) (<= 18 b 19))     ; benchmarking
        (and (= a 198) (= b 51) (= c 100))
        (and (= a 203) (= b 0) (= c 113)))))

(defun ordo-native-web--refused-ipv6-p (groups)
  "Return non-nil when GROUPS, eight numbers, is not a global address."
  (let ((first (seq-elt groups 0)))
    (or (seq-every-p #'zerop groups)                  ; unspecified
        (and (seq-every-p #'zerop (seq-subseq groups 0 7))
             (= 1 (seq-elt groups 7)))                ; loopback
        (= 65280 (logand first #xff00))               ; ff00::/8, multicast
        (= 65152 (logand first #xffc0))               ; fe80::/10, link-local
        (= 64512 (logand first #xfe00)))))            ; fc00::/7, unique-local

(defun ordo-native-web--refused-address-p (address)
  "Return non-nil when ADDRESS is one a fetch must not connect to.
ADDRESS is a vector as `network-lookup-address-info' returns it.  The
predicate is over the address, never over a name: a name is what the
connection resolves again, and the point is to check what is connected to."
  (if-let* ((mapped (ordo-native-web--mapped-ipv4 address)))
      (ordo-native-web--refused-ipv4-p mapped)
    (if (= 5 (length address))
        (ordo-native-web--refused-ipv4-p (ordo-native-web--ipv4 address))
      (ordo-native-web--refused-ipv6-p (ordo-native-web--ipv6 address)))))

(defun ordo-native-web--address-string (address)
  "Return ADDRESS, a vector, as the string curl's `--resolve' wants."
  (if (= 5 (length address))
      (mapconcat #'number-to-string (ordo-native-web--ipv4 address) ".")
    (concat "["
            (mapconcat (lambda (group) (format "%x" group))
                       (ordo-native-web--ipv6 address) ":")
            "]")))

(defun ordo-native-web--resolve (host)
  "Return an address vector for HOST, or signal `ordo-native-web-error'.
Every address HOST resolves to is checked, and one that passes is returned
for the connection to be pinned to.  The lookup is synchronous: it is the
only one Emacs has that honours `/etc/hosts' and nsswitch, and an answer
that disagreed with what curl then resolved would be worse than a stall."
  (let ((addresses (network-lookup-address-info host)))
    (cond
     ((null addresses)
      (signal 'ordo-native-web-error (list (format "no address for %s" host))))
     ((seq-some #'ordo-native-web--refused-address-p addresses)
      (signal 'ordo-native-web-error
              (list (format "%s resolves to an address a fetch must not reach" host))))
     (t (car addresses)))))

;;;; Fetching

(defun ordo-native-web--header (headers name)
  "Return HEADERS' NAME, or nil.
HEADERS is `plz''s alist, whose keys are lower-case symbols rather than
strings, so the lookup is by name and without regard to case."
  (cdr (cl-find name headers
                :key (lambda (cell) (and (symbolp (car cell)) (symbol-name (car cell))))
                :test #'string-equal-ignore-case)))

(defun ordo-native-web--content-type (headers)
  "Return the media type HEADERS name, without its parameters."
  (when-let* ((value (ordo-native-web--header headers "Content-Type")))
    (string-trim (car (split-string value ";")))))

(defun ordo-native-web--render-html (body)
  "Return BODY, HTML, as text, with its title first.
`shr-inhibit-images' is bound because `shr' otherwise fetches every image
the page names, through Emacs's own url machinery and cookie jar, which is
outside every check this file makes."
  (let* ((dom (with-temp-buffer
                (insert body)
                (libxml-parse-html-region (point-min) (point-max))))
         (title (when-let* ((node (car (dom-by-tag dom 'title))))
                  (string-trim (ordo-native-web--node-text node))))
         (text (with-temp-buffer
                 (let ((shr-inhibit-images t)
                       (shr-blocked-images ".")
                       (shr-width 80)
                       (shr-use-fonts nil))
                   (shr-insert-document dom))
                 (string-trim (buffer-string)))))
    (if (and title (not (string-empty-p title)))
        (concat title "\n\n" text)
      text)))

(defun ordo-native-web--render (body content-type)
  "Return BODY as text for CONTENT-TYPE, as (TEXT . FAILED)."
  (cond
   ((member content-type '("text/html" "application/xhtml+xml"))
    (if (fboundp 'libxml-parse-html-region)
        (cons (ordo-native-web--render-html body) nil)
      (cons "This Emacs was built without libxml2, so ordo cannot read HTML." t)))
   ((member content-type '("text/plain" "text/markdown" "application/json"
                           "application/xml" "text/xml" "text/csv"))
    (cons body nil))
   (t (cons (format "Not text: %s, %d bytes."
                    (or content-type "no content type") (length body))
            nil))))

(defun ordo-native-web--status-report (response)
  "Return a one-line report of RESPONSE's failure, for the model."
  (format "HTTP %d %s"
          (plz-response-status response)
          (string-trim (car (split-string (or (plz-response-body response) "")
                                          "\n")))))

(defun ordo-native-web--curl-report (err)
  "Return a one-line report of ERR, a `plz' failure."
  (let ((message (or (plz-error-message err) "the request failed")))
    (if (string-match-p "63\\|maximum file size\\|too large" message)
        (format "The response is over %d bytes, so ordo did not read it."
                ordo-native-web-max-bytes)
      message)))

(defun ordo-native-web--landed (response url hops done process)
  "Act on RESPONSE, the answer to URL, with HOPS redirects left.
A success is rendered and handed to DONE; a redirect is followed from
here, so that the next hop is checked like this one was."
  (let ((status (plz-response-status response)))
    (cond
     ((and (>= status 200) (< status 300))
      (let ((headers (plz-response-headers response)))
        (funcall done
                 (ordo-native-web--render (or (plz-response-body response) "")
                                          (ordo-native-web--content-type headers)))))
     ((and (>= status 300) (< status 400))
      (let ((location (ordo-native-web--header (plz-response-headers response) "Location")))
        (if (or (null location) (string-empty-p location))
            (funcall done (cons (format "HTTP %d with no Location header" status) t))
          (ordo-native-web--fetch (url-expand-file-name location url)
                                  (1- hops) done process))))
     (t (funcall done (cons (ordo-native-web--status-report response) t))))))

(defun ordo-native-web--fetch (url hops done process)
  "Fetch URL, following at most HOPS redirects, and call DONE with (TEXT . FAILED).
Return the process of the request it started, or nil.  PROCESS, when given,
is called with each request's process so that a cancel stops the one in
flight rather than the first one."
  (let ((parsed (ignore-errors (url-generic-parse-url url))))
    (cond
     ((or (null parsed) (not (member (url-type parsed) '("http" "https"))))
      (funcall done (cons (format "Not a web address: %s" url) t))
      nil)
     ((string-empty-p (or (url-host parsed) ""))
      (funcall done (cons (format "No host in %s" url) t))
      nil)
     ((<= hops 0)
      (funcall done (cons (format "Too many redirects, last %s" url) t))
      nil)
     (t
      (condition-case err
          (let* ((address (ordo-native-web--resolve (url-host parsed)))
                 (port (or (url-port parsed)
                           (if (equal "https" (url-type parsed)) 443 80)))
                 ;; The request is pinned to the address that was checked,
                 ;; and the environment is the scrubbed one, so neither a
                 ;; name that answers differently nor an http_proxy in
                 ;; Emacs's environment can move it.
                 (plz-curl-default-args
                  (append plz-curl-default-args ordo-native-web--curl-args
                          (list "--resolve"
                                (format "%s:%d:%s" (url-host parsed) port
                                        (ordo-native-web--address-string address)))))
                 (process-environment (ordo-native-tools--environment))
                 (proc (plz 'get url
                         :headers `(("User-Agent" . ,ordo-native-web-user-agent)
                                    ("Accept" . "text/html, text/plain, application/json;q=0.9, */*;q=0.1"))
                         :as 'response :noquery t
                         :timeout ordo-native-web-timeout
                         :connect-timeout ordo-native-web-connect-timeout
                         :then (lambda (response)
                                 (ordo-native-web--landed response url hops done process))
                         :else (lambda (err)
                                 (funcall done
                                          (cons (ordo-native-web--curl-report err) t))))))
            (when (and process (processp proc)) (funcall process proc))
            proc)
        (ordo-native-web-error (funcall done (cons (cadr err) t)) nil)
        (error (funcall done (cons (error-message-string err) t)) nil))))))

(defun ordo-native-web-fetch (url done process)
  "Fetch URL and call DONE with (TEXT . FAILED).
PROCESS, when given, is called with each request's process, so that a
cancelled call stops the one in flight."
  (ordo-native-web--fetch url ordo-native-web-max-hops done process))

;;;; Searching
;;
;; Exa's endpoint answers server-sent events whose payload is a block of
;; text, not JSON: one block per result, `Title:' and `URL:' lines first,
;; and the extracted passage after `Highlights:'.  Both wrappers are peeled
;; here, because neither is what a model should have to read.

(defun ordo-native-web--search-request (query count)
  "Return the JSON-RPC body asking for COUNT results for QUERY."
  (json-serialize
   `(:jsonrpc "2.0" :id 1 :method "tools/call"
     :params (:name ,ordo-native-web--search-tool
              :arguments (:query ,query :numResults ,count)))))

(defun ordo-native-web--event-payload (body)
  "Return BODY with its server-sent-event framing removed, if it has any."
  (if (string-match-p "\\`\\(?:event\\|data\\):" (string-trim-left body))
      (mapconcat (lambda (line) (string-remove-prefix "data:" line))
                 (seq-filter (lambda (line) (string-prefix-p "data:" line))
                             (split-string body "\n"))
                 "\n")
    body))

(defun ordo-native-web--result-text (body)
  "Return the tool result's text from BODY, the endpoint's answer, or nil."
  (let* ((payload (ordo-native-web--event-payload body))
         (parsed (ignore-errors
                   (json-parse-string payload :object-type 'plist :array-type 'list
                                      :null-object nil :false-object nil)))
         (content (plist-get (plist-get parsed :result) :content)))
    (when (listp content)
      (plist-get (car content) :text))))

(defun ordo-native-web--field (block name)
  "Return BLOCK's NAME line, the text after \"NAME: \", or nil."
  (when (string-match (format "^%s: *\\(.*\\)$" (regexp-quote name)) block)
    (string-trim (match-string 1 block))))

(defun ordo-native-web--snippet (block)
  "Return BLOCK's passage, the text after its Highlights heading, or nil."
  (let* ((at (string-match "Highlights:[ \t]*\n" block))
         (text (if at (substring block (match-end 0)) block))
         (snippet (string-trim (car (split-string (or text "") "\n\n")))))
    (when (not (string-empty-p snippet))
      (if (> (length snippet) 300) (concat (substring snippet 0 300) "...") snippet))))

(defun ordo-native-web--results (text)
  "Return TEXT, the endpoint's block format, as (:title :url :snippet) plists."
  (cl-loop for block in (split-string text "\n---\n")
           for title = (ordo-native-web--field block "Title")
           for url = (ordo-native-web--field block "URL")
           when (and title url)
           collect (list :title title :url url :snippet (ordo-native-web--snippet block))))

(defun ordo-native-web--format-results (results)
  "Return RESULTS as numbered lines, each with its title, URL and passage."
  (if (null results)
      "No results."
    (string-join
     (cl-loop for result in results
              for n from 1
              collect (string-join
                       (delq nil (list (format "%d. %s" n (plist-get result :title))
                                       (plist-get result :url)
                                       (plist-get result :snippet)))
                       "\n"))
     "\n\n")))

(defun ordo-native-web--search-error (err)
  "Return a one-line report of ERR, a failed search."
  (let ((response (plz-error-response err)))
    (cond
     ((null response) (or (plz-error-message err) "the search failed"))
     ((= 429 (plz-response-status response))
      "Exa's rate limit was reached. Add an exaApiKey to ordo's configuration for unthrottled search.")
     (t (format "The search failed: HTTP %d %s"
                (plz-response-status response)
                (string-trim (car (split-string (or (plz-response-body response) "")
                                                "\n"))))))))

(defun ordo-native-web-search (query count done process)
  "Search for QUERY, up to COUNT results, and call DONE with (TEXT . FAILED).
PROCESS, when given, is called with the request's process."
  (let ((plz-curl-default-args (append plz-curl-default-args ordo-native-web--curl-args))
        (process-environment (ordo-native-tools--environment))
        (proc nil))
    (setq proc
          (plz 'post ordo-native-web--search-url
            :headers `(("Content-Type" . "application/json")
                       ("Accept" . "application/json, text/event-stream")
                       ("User-Agent" . ,ordo-native-web-user-agent))
            :body (ordo-native-web--search-request query count)
            :body-type 'text
            :as 'response :noquery t
            :timeout ordo-native-web-timeout
            :connect-timeout ordo-native-web-connect-timeout
            :then (lambda (response)
                    (let ((text (ordo-native-web--result-text
                                 (or (plz-response-body response) ""))))
                      (if (null text)
                          (funcall done (cons (format "The search answered something ordo could not read: %s"
                                                      (string-trim (substring (or (plz-response-body response) "")
                                                                              0 (min 200 (length (or (plz-response-body response) ""))))))
                                              t))
                        (funcall done (cons (ordo-native-web--format-results
                                             (ordo-native-web--results text))
                                            nil)))))
            :else (lambda (err) (funcall done (cons (ordo-native-web--search-error err) t)))))
    (when (and process (processp proc)) (funcall process proc))
    proc))

(provide 'ordo-native-web)
;;; ordo-native-web.el ends here
