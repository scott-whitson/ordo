;;; test-ordo-native-context.el --- native loop: window arithmetic -*- lexical-binding: t; -*-
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(add-to-list 'load-path (expand-file-name ".." (file-name-directory
                                                (or load-file-name buffer-file-name))))
(require 'ert)
(require 'ordo-native-context)
(require 'cl-lib)

(ert-deftest anx-the-estimate-grows-with-the-text ()
  (let ((short (ordo-native-context-estimate '(:role "user" :content "hi")))
        (long (ordo-native-context-estimate
               (list :role "user" :content (make-string 300 ?x)))))
    (should (>= long 100))
    (should (< short long))))

(defun anx-u (text) (list :role "user" :content text))
(defun anx-a (text) (list :role "assistant" :content text))
(defun anx-a-calls (&rest ids)
  (list :role "assistant" :content :null
        :tool_calls (vconcat (mapcar (lambda (id) (list :id id :type "function"
                                                        :function '(:name "read" :arguments "{}")))
                                     ids))))
(defun anx-t (id) (list :role "tool" :tool_call_id id :content "r"))

(ert-deftest anx-split-keeps-the-newest-reply-with-its-results ()
  (let* ((a2 (anx-a-calls "c1" "c2"))
         (history (list (anx-u "u1") (anx-a "a1") (anx-u "u2") a2 (anx-t "c1") (anx-t "c2"))))
    (should (equal (ordo-native-context-split history)
                   (cons (list (anx-u "u1") (anx-a "a1") (anx-u "u2"))
                         (list a2 (anx-t "c1") (anx-t "c2")))))))

(ert-deftest anx-split-at-turn-start-keeps-the-user-message ()
  (should (equal (ordo-native-context-split (list (anx-u "u1") (anx-a "a1") (anx-u "u2")))
                 (cons (list (anx-u "u1") (anx-a "a1")) (list (anx-u "u2"))))))

(ert-deftest anx-split-keeps-a-steer-with-its-reply ()
  (let ((a1 (anx-a-calls "c1")))
    (should (equal (ordo-native-context-split (list (anx-u "u1") a1 (anx-t "c1") (anx-u "s1")))
                   (cons (list (anx-u "u1")) (list a1 (anx-t "c1") (anx-u "s1")))))))

(ert-deftest anx-split-with-no-reply-keeps-everything ()
  (should (equal (ordo-native-context-split (list (anx-u "u1") (anx-u "s1")))
                 (cons nil (list (anx-u "u1") (anx-u "s1"))))))

(ert-deftest anx-pieces-each-fit ()
  (let* ((messages (cl-loop for i below 10
                            collect (anx-u (format "%d %s" i (make-string 280 ?x)))))
         (pieces (ordo-native-context-pieces messages 250)))
    (should (> (length pieces) 1))
    (dolist (piece pieces)
      (should (<= (ordo-native-context-estimate (vconcat piece)) 250)))
    (should (equal (apply #'append pieces) messages))))

(ert-deftest anx-an-oversized-message-is-cut-into-its-own-piece ()
  (let* ((big (anx-u (concat (make-string 3000 ?x) "END")))
         (pieces (ordo-native-context-pieces (list (anx-u "a") big (anx-u "b")) 250)))
    (should (= 3 (length pieces)))
    (should (equal (car pieces) (list (anx-u "a"))))
    (should (= 1 (length (nth 1 pieces))))
    (should (<= (ordo-native-context-estimate (vconcat (nth 1 pieces))) 250))
    (should (string-match-p "characters cut" (plist-get (car (nth 1 pieces)) :content)))
    (should (equal (nth 2 pieces) (list (anx-u "b"))))))

(provide 'test-ordo-native-context)
;;; test-ordo-native-context.el ends here
