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

(provide 'ordo-native-context)
;;; ordo-native-context.el ends here
