;;; test-ordo-native-context.el --- native loop: window arithmetic -*- lexical-binding: t; -*-
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(add-to-list 'load-path (expand-file-name ".." (file-name-directory
                                                (or load-file-name buffer-file-name))))
(require 'ert)
(require 'ordo-native-context)

(ert-deftest anx-the-estimate-grows-with-the-text ()
  (let ((short (ordo-native-context-estimate '(:role "user" :content "hi")))
        (long (ordo-native-context-estimate
               (list :role "user" :content (make-string 300 ?x)))))
    (should (>= long 100))
    (should (< short long))))

(provide 'test-ordo-native-context)
;;; test-ordo-native-context.el ends here
