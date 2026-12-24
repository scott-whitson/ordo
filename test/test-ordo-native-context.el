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

;;;; Trimming

(defun anx-call (id)
  "Return an assistant message that calls `read' as ID."
  (list :role "assistant" :content :null
        :tool_calls (vector (list :id id :type "function"
                                  :function (list :name "read" :arguments "{}")))))

(defun anx-result (id n)
  "Return the result of call ID, N characters long."
  (list :role "tool" :tool_call_id id :content (make-string n ?r)))

(defconst anx-history
  (list '(:role "user" :content "first prompt")
        (anx-call "a") (anx-result "a" 3000)
        (anx-call "b") (anx-result "b" 3000)
        '(:role "assistant" :content "between")
        '(:role "user" :content "current prompt")
        (anx-call "c") (anx-result "c" 3000)
        (anx-call "d") (anx-result "d" 3000))
  "A history whose newest exchange is call d and its result.")

(ert-deftest anx-trim-stubs-oldest-first-and-stops-when-enough ()
  (let ((trim (ordo-native-context-trim anx-history 500)))
    (should (equal (nth 0 trim) '("a")))
    (should (= (nth 1 trim) 0))
    (should (>= (nth 2 trim) 500))
    (let ((stub (plist-get (nth 2 (ordo-native-context-apply-trim anx-history '("a") 0))
                           :content)))
      (should (string-match-p "read" stub))
      (should (string-match-p "call_id \"a\"" stub))
      (should (string-match-p "3000 characters" stub)))))

(ert-deftest anx-trim-never-touches-the-first-message-or-the-newest-exchange ()
  (let* ((trim (ordo-native-context-trim anx-history 0 t))
         (out (ordo-native-context-apply-trim anx-history (nth 0 trim) (nth 1 trim))))
    (should (equal (car out) (car anx-history)))
    (should (equal (last out 2) (last anx-history 2)))
    (should-not (member "d" (nth 0 trim)))))

(ert-deftest anx-the-collapse-keeps-the-newest-prompt-and-whole-units ()
  ;; Everything before "current prompt" may collapse; the prompt and the
  ;; call c after it stay, and no result is left without its call.
  (let* ((trim (ordo-native-context-trim anx-history 100000 t))
         (out (ordo-native-context-apply-trim anx-history (nth 0 trim) (nth 1 trim))))
    (should (= (nth 1 trim) 5))
    (should (string-match-p "5 earlier messages" (plist-get (nth 1 out) :content)))
    (should (equal (plist-get (nth 2 out) :content) "current prompt"))
    (should (equal (plist-get (nth 3 out) :tool_calls) (plist-get (anx-call "c") :tool_calls)))
    (should (equal (plist-get (nth 4 out) :role) "tool"))))

(ert-deftest anx-a-marker-is-no-prompt-and-is-counted-again ()
  ;; Review: after one collapse, the marker must not stop the next, and
  ;; the new marker counts what the old one stood for.
  (let* ((history (list '(:role "user" :content "the prompt")
                        (ordo-native-context--marker 5)
                        (anx-call "a") (anx-result "a" 3000)
                        (anx-call "b") (anx-result "b" 3000)
                        (anx-call "c") (anx-result "c" 3000)))
         (trim (ordo-native-context-trim history 100000 t))
         (out (ordo-native-context-apply-trim history (nth 0 trim) (nth 1 trim))))
    (should (= (nth 1 trim) 5))
    (should (string-match-p "\\`\\[9 earlier messages" (plist-get (nth 1 out) :content)))
    (should (equal (last out 2) (last history 2)))))

(ert-deftest anx-nothing-to-trim-is-nil ()
  (should-not (ordo-native-context-trim
               '((:role "user" :content "a") (:role "assistant" :content "b")) 100)))

(provide 'test-ordo-native-context)
;;; test-ordo-native-context.el ends here
