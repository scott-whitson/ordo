;;; test-ordo-native-api.el --- native loop: providers and keys -*- lexical-binding: t; -*-
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(add-to-list 'load-path (expand-file-name ".." (file-name-directory
                                                (or load-file-name buffer-file-name))))
(require 'ert)
(require 'ordo-native-api)

(defmacro ana-with-key-file (contents &rest body)
  "Run BODY with `file' bound to a temporary JSON file holding CONTENTS."
  (declare (indent 1))
  `(let ((file (make-temp-file "ordo-key-" nil ".json" ,contents)))
     (unwind-protect (progn ,@body)
       (delete-file file))))

(ert-deftest ana-a-key-is-read-from-its-json-file ()
  (ana-with-key-file "{\"or\":{\"type\":\"api\",\"key\":\"SECRET\"}}"
    (should (equal (ordo-native-api-key
                    `(:name "or" :url "https://x/v1"
                      :key (:file ,file :path ("or" "key"))))
                   "SECRET"))))

(ert-deftest ana-a-missing-key-names-the-file-not-the-secret ()
  (ana-with-key-file "{\"or\":{\"type\":\"api\",\"key\":\"SECRET\"}}"
    (let ((msg (error-message-string
                (should-error
                 (ordo-native-api-key
                  `(:name "or" :url "https://x/v1"
                    :key (:file ,file :path ("or" "nokey"))))
                 :type 'user-error))))
      (should (string-match-p (regexp-quote file) msg))
      (should (string-match-p "nokey" msg))
      (should-not (string-match-p "SECRET" msg)))))

(ert-deftest ana-a-provider-without-a-key-has-none ()
  (should-not (ordo-native-api-key '(:name "gonk" :url "http://h/v1"))))

(ert-deftest ana-a-provider-is-found-by-name ()
  (let ((ordo-session-providers '(("g" :url "http://h/v1" :models ("m") :context 9))))
    (should (equal (ordo-native-api-provider "g")
                   '(:name "g" :url "http://h/v1" :key nil :models ("m") :context 9)))
    (should-not (ordo-native-api-provider "nope"))))

(ert-deftest ana-the-root-url-drops-v1 ()
  (should (equal (ordo-native-api--root-url '(:url "http://h:8080/v1")) "http://h:8080"))
  (should (equal (ordo-native-api--root-url '(:url "http://h:8080/v1/")) "http://h:8080")))

(provide 'test-ordo-native-api)
;;; test-ordo-native-api.el ends here
