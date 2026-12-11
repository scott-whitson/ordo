;;; ordo-native-api.el --- native loop: providers, keys and HTTP -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; The provider list and the key source for ordo's native agent loop.  A
;; provider is an entry of `ordo-session-providers'.  Its key is read from a
;; JSON file at each request, never cached and never put in a message.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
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

(provide 'ordo-native-api)
;;; ordo-native-api.el ends here
