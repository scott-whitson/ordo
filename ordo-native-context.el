;;; ordo-native-context.el --- native loop: window arithmetic -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; How much of a model's context window a native session's messages
;; take, and how a history too large for it is split for compaction.
;; Nothing here knows a session; ordo-native.el asks.

;;; Code:

(require 'cl-lib)
(require 'ordo-native-tools)

(defun ordo-native-context-estimate (x)
  "Return an estimate in tokens of X, a message or any JSON-serializable value.
It is the length of X as JSON at three characters a token, which
overestimates English prose a little and suits a check that must not
overrun the window."
  (ceiling (length (json-serialize x)) 3))

(defun ordo-native-context-split (history)
  "Return (OLDER . NEWEST) for HISTORY, the messages after the system message.
NEWEST is what compaction keeps whole: the newest reply with its tool
results and any steering after them, or, when the newest reply asked for
no tool, the user messages after it.  History with no reply is all
NEWEST."
  (let ((at (cl-position "assistant" history
                         :key (lambda (m) (plist-get m :role)) :test #'equal :from-end t)))
    (cond
     ((null at) (cons nil history))
     ((or (plist-get (nth at history) :tool_calls)
          (= at (1- (length history))))
      (cons (cl-subseq history 0 at) (nthcdr at history)))
     (t (cons (cl-subseq history 0 (1+ at)) (nthcdr (1+ at) history))))))

(defun ordo-native-context-pieces (messages limit)
  "Return MESSAGES split in order into lists each estimated at most LIMIT tokens.
A message over LIMIT on its own has its content cut with
`ordo-native-tools-cut' and gets a piece of its own."
  (let (pieces piece (size 0))
    (dolist (m messages)
      (let ((n (ordo-native-context-estimate m)))
        (if (> n limit)
            (progn
              (when piece (push (nreverse piece) pieces))
              (setq piece nil size 0)
              ;; ponytail: only a string content is cut, to 2 characters a
              ;; token of LIMIT, which leaves room for escapes and the
              ;; message's keys.  A huge tool call's arguments are not
              ;; cut, so a piece they dominate fails its summary at the
              ;; length or window limit on every later prompt: the
              ;; session can never compact again and has to be started
              ;; anew.  Cut the serialized message if one ever shows up.
              (push (list (if (stringp (plist-get m :content))
                              (plist-put (copy-sequence m) :content
                                         (ordo-native-tools-cut (plist-get m :content)
                                                                (* 2 limit)))
                            m))
                    pieces))
          (when (and piece (> (+ size n) limit))
            (push (nreverse piece) pieces)
            (setq piece nil size 0))
          (push m piece)
          (cl-incf size n))))
    (when piece (push (nreverse piece) pieces))
    (nreverse pieces)))

;;;; Trimming
;;
;; Before older history is summarized, it is trimmed, which needs no
;; model: old tool results become stubs, then whole exchanges after the
;; first message collapse into one marker.  What a trim did is two facts,
;; the call ids stubbed and the count collapsed, so the message log can
;; record it and a resume can do it again with `ordo-native-context-apply-trim'.
;; The first message of the history (the session's first prompt, or the
;; summary of an earlier compaction) and the newest exchange, as
;; `ordo-native-context-split' defines it, are never touched, and the
;; collapse stops before the newest user message, so the request the
;; agent is working on stays in context; only stubs reach past it.

(defconst ordo-native-context--stub-prefix "[tool result removed from context"
  "The start of a stubbed tool result.")

(defun ordo-native-context--stub (message name)
  "Return the stub for MESSAGE, a tool result of the tool NAME."
  (let ((id (plist-get message :tool_call_id)))
    (format "%s: %s, call_id %S, %d characters; history with call_id %S returns it]"
            ordo-native-context--stub-prefix (or name "a tool") id
            (length (format "%s" (plist-get message :content))) id)))

(defun ordo-native-context--marker (n)
  "Return the user message that stands for N collapsed messages."
  (list :role "user"
        :content (format "[%d earlier messages removed from context; history with messages true returns them]" n)))

(defun ordo-native-context--marked (message)
  "Return how many messages MESSAGE, a marker, stands for, or nil."
  (let ((content (plist-get message :content)))
    (and (equal (plist-get message :role) "user") (stringp content)
         (string-match "\\`\\[\\([0-9]+\\) earlier messages removed from context;" content)
         (string-to-number (match-string 1 content)))))

(defun ordo-native-context--represented (messages)
  "Return how many original messages MESSAGES stand for.
A marker counts for the messages it stands for."
  (cl-loop for m in messages sum (or (ordo-native-context--marked m) 1)))

(defun ordo-native-context--names (history)
  "Return an alist of each tool call id in HISTORY to its tool's name."
  (cl-loop for m in history
           append (cl-loop for c across (or (plist-get m :tool_calls) [])
                           collect (cons (plist-get c :id)
                                         (plist-get (plist-get c :function) :name)))))

(defun ordo-native-context-apply-trim (history stubbed collapsed)
  "Return HISTORY with the results of the call ids STUBBED replaced by stubs.
Then the COLLAPSED messages after the first are replaced by one marker,
which counts an earlier marker among them as the messages it stood for."
  (let* ((names (ordo-native-context--names history))
         (out (mapcar (lambda (m)
                        (if (and (equal (plist-get m :role) "tool")
                                 (member (plist-get m :tool_call_id) stubbed))
                            (plist-put (copy-sequence m) :content
                                       (ordo-native-context--stub
                                        m (cdr (assoc (plist-get m :tool_call_id) names))))
                          m))
                      history)))
    (if (and collapsed (> collapsed 0) out)
        (append (list (car out)
                      (ordo-native-context--marker
                       (ordo-native-context--represented
                        (cl-subseq out 1 (1+ collapsed)))))
                (nthcdr (1+ collapsed) out))
      out)))

(defun ordo-native-context-trim (history excess &optional all)
  "Return (STUBBED COLLAPSED SAVED) for a trim of HISTORY by EXCESS tokens.
HISTORY is the messages after the system message.  Old tool results are
stubbed, oldest first, until SAVED, the estimated tokens saved, reaches
EXCESS; then whole exchanges after the first message and before the
newest user message collapse, oldest first, until it does.  ALL non-nil
stubs and collapses all it may.
Return nil when there is nothing to trim."
  (let* ((older (car (ordo-native-context-split history)))
         (body (cdr older))
         (names (ordo-native-context--names history))
         (saved 0) stubbed (collapsed 0))
    (dolist (m body)
      (when (and (or all (< saved excess))
                 (equal (plist-get m :role) "tool")
                 (not (string-prefix-p ordo-native-context--stub-prefix
                                       (format "%s" (plist-get m :content)))))
        (let ((stub (ordo-native-context--stub
                     m (cdr (assoc (plist-get m :tool_call_id) names)))))
          (when (< (length stub) (length (format "%s" (plist-get m :content))))
            (cl-incf saved (- (ordo-native-context-estimate m)
                              (ordo-native-context-estimate
                               (plist-put (copy-sequence m) :content stub))))
            (push (plist-get m :tool_call_id) stubbed)))))
    (setq stubbed (nreverse stubbed))
    (when (or all (< saved excess))
      ;; Collapse whole units, a message and the tool results after it,
      ;; so no result is left without its call.  The estimates are of
      ;; the stubbed messages, since the stubs apply first.
      (let* ((stubs (cdr (ordo-native-context-apply-trim older stubbed 0)))
             ;; A marker is a user message too, but no prompt.
             (prompt (cl-position-if (lambda (m) (and (equal (plist-get m :role) "user")
                                                      (not (ordo-native-context--marked m))))
                                     stubs :from-end t))
             (rest (if prompt (cl-subseq stubs 0 prompt) stubs))
             (gone 0) (n 0))
        (while (and rest (or all (< (+ saved (- gone (ordo-native-context-estimate
                                                       (ordo-native-context--marker 0))))
                                    excess)))
          (cl-incf gone (ordo-native-context-estimate (car rest)))
          (cl-incf n)
          (setq rest (cdr rest))
          (while (and rest (equal (plist-get (car rest) :role) "tool"))
            (cl-incf gone (ordo-native-context-estimate (car rest)))
            (cl-incf n)
            (setq rest (cdr rest))))
        (when (> n 1)
          (setq collapsed n)
          (cl-incf saved (- gone (ordo-native-context-estimate
                                  (ordo-native-context--marker
                                   (ordo-native-context--represented
                                    (cl-subseq stubs 0 n)))))))))
    (when (or stubbed (> collapsed 0))
      (list stubbed collapsed saved))))

(provide 'ordo-native-context)
;;; ordo-native-context.el ends here
