;;; ordo-native-context.el --- native loop: window arithmetic -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; How much of a model's context window a native session's messages
;; take.  Nothing here knows a session; ordo-native.el asks.

;;; Code:

(defun ordo-native-context-estimate (x)
  "Return an estimate in tokens of X, a message or any JSON-serializable value.
It is the length of X as JSON at three characters a token, which
overestimates English prose a little and suits a check that must not
overrun the window."
  (ceiling (length (json-serialize x)) 3))

(provide 'ordo-native-context)
;;; ordo-native-context.el ends here
