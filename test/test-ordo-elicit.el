;;; test-ordo-elicit.el --- ordo's elicitation prompts -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; The schema reading, answer folding and prompt outcomes of
;; `ordo-chat-elicit'.  The minibuffer readers are stubbed, so no prompt
;; really opens; `ordo-session-answer-elicitation' is stubbed too, so the
;; tests assert the reply each outcome would send without a backend.

;;; Code:

(require 'ert)
(add-to-list 'load-path (expand-file-name ".." (file-name-directory
                                                (or load-file-name buffer-file-name))))
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'ordo-chat)
(require 'ordo-chat-elicit)
(require 'ordo-chat-permission)
(require 'ordo-test-helpers)

(defconst ael--single
  '(:type "object"
    :properties
    (:question_0 (:type "string" :title "Colour"
                         :oneOf [(:const "red" :title "Red" :description "Warm")
                                 (:const "blue" :title "Blue")])
     :question_0_custom (:type "string" :title "Other")))
  "A one-question schema with a titled single-select.")

(defconst ael--bare
  '(:type "object"
    :properties
    (:question_0 (:type "string" :enum ["a" "b"])
     :question_0_custom (:type "string" :title "Other")))
  "A one-question schema with an untitled single-select.")

(defconst ael--multi
  '(:type "object"
    :properties
    (:question_0 (:type "array" :title "Colours"
                         :items (:anyOf [(:const "red" :title "Red")
                                         (:const "blue" :title "Blue")]))
     :question_0_custom (:type "string" :title "Other")))
  "A one-question schema with a titled multi-select.")

(defconst ael--multi-enum
  '(:type "object"
    :properties
    (:question_0 (:type "array" :items (:enum ["x" "y"]))
     :question_0_custom (:type "string" :title "Other")))
  "A one-question schema with an untitled multi-select.")

(defconst ael--plain
  '(:type "object"
    :properties
    (:question_0 (:type "string" :title "Name")
     :question_1 (:type "integer" :title "Count")
     :question_2 (:type "boolean" :title "Flag")
     :question_3 (:type "object" :title "Unsupported")))
  "A schema of a string, an integer, a boolean and an unsupported type.")

(defconst ael--numeric
  '(:type "object"
    :properties
    (:question_0 (:type "string" :title "Pick"
                         :oneOf [(:const "two" :title "2")])
     :question_0_custom (:type "string" :title "Other")))
  "A one-question schema whose only option is titled \"2\".")

(defun ael--question (schema)
  "Return SCHEMA's first question."
  (car (ordo-chat-elicit--questions schema)))

(defun ael--item (schema &optional message)
  "Return an elicitation item holding SCHEMA and MESSAGE."
  ;; Asked as a backend asks, so the question is the session's head: an
  ;; answer goes only to the question its prompt was opened for.
  (let ((session (ordo-session-create (make-ordo-test-backend) "/proj" "t")))
    (ordo-session-request-elicitation
     session (list :request 'r :message (or message "Which colour?") :schema schema))
    (ordo-chat-elicit--item-make session (ordo-session-last-entry session 'elicitation))))

(defun ael--reader (value)
  "Return a reader stub returning VALUE, ignoring its prompt."
  (lambda (&rest _) value))

(defun ael--answer-entry (schema answer content)
  "Return an elicitation ENTRY of SCHEMA with ANSWER and CONTENT."
  (list :type 'elicitation :id 1 :message "Q" :schema schema
        :answer answer :content content))

;;;; Reading a schema

(ert-deftest ael-questions-single-select ()
  (let ((question (ael--question ael--single)))
    (should (equal (plist-get question :name) "question_0"))
    (should (equal (plist-get question :custom) "question_0_custom"))
    (should (equal (plist-get question :type) "string"))
    (should-not (plist-get question :multi))
    (should (equal (mapcar (lambda (option) (plist-get option :value))
                           (plist-get question :options))
                   '("red" "blue")))
    (should (equal (plist-get (car (plist-get question :options)) :title) "Red"))
    (should (equal (plist-get (car (plist-get question :options)) :description) "Warm")))
  ;; The `_custom' companion is folded into its question, not prompted.
  (should (= 1 (length (ordo-chat-elicit--questions ael--single)))))

(ert-deftest ael-questions-bare-enum ()
  (let ((question (ael--question ael--bare)))
    (should (equal (mapcar (lambda (option) (plist-get option :value))
                           (plist-get question :options))
                   '("a" "b")))
    (should (equal (plist-get (car (plist-get question :options)) :title) "a"))))

(ert-deftest ael-questions-array ()
  (let ((question (ael--question ael--multi)))
    (should (plist-get question :multi))
    (should (equal (mapcar (lambda (option) (plist-get option :value))
                           (plist-get question :options))
                   '("red" "blue"))))
  (let ((question (ael--question ael--multi-enum)))
    (should (plist-get question :multi))
    (should (equal (mapcar (lambda (option) (plist-get option :value))
                           (plist-get question :options))
                   '("x" "y")))))

(ert-deftest ael-questions-plain-fields ()
  (let ((questions (ordo-chat-elicit--questions ael--plain)))
    (should (equal (mapcar (lambda (question) (plist-get question :type)) questions)
                   '("string" "integer" "boolean" "object")))
    (should-not (plist-get (car questions) :options))))

;;;; Folding an answer

(ert-deftest ael-fold-a-pick ()
  (let ((question (ael--question ael--single)))
    (should (equal (ordo-chat-elicit--fold question "1") '(("question_0" . "red"))))
    (should (equal (ordo-chat-elicit--fold question "2") '(("question_0" . "blue"))))))

(ert-deftest ael-fold-a-typed-answer ()
  (let ((question (ael--question ael--single)))
    (should (equal (ordo-chat-elicit--fold question "teal")
                   '(("question_0_custom" . "teal"))))))

(ert-deftest ael-fold-an-option-titled-a-number ()
  ;; Precedence: an exact rendered candidate wins, so an option titled
  ;; "2" is picked by its title; then a bare in-range integer is the
  ;; index; then the input is the person's own answer.
  (let ((question (ael--question ael--numeric)))
    (should (equal (ordo-chat-elicit--fold question "1  2")
                   '(("question_0" . "two"))))
    (should (equal (ordo-chat-elicit--fold question "1")
                   '(("question_0" . "two"))))
    (should (equal (ordo-chat-elicit--fold question "2")
                   '(("question_0_custom" . "2"))))))

(ert-deftest ael-fold-a-multi-select ()
  (let ((question (ael--question ael--multi)))
    (should (equal (ordo-chat-elicit--fold question '("1" "2"))
                   '(("question_0" . ["red" "blue"]))))
    ;; The typed text joins the picks under the `_custom' companion.
    (should (equal (ordo-chat-elicit--fold question '("1" "teal"))
                   '(("question_0" . ["red"]) ("question_0_custom" . "teal"))))
    (should (equal (ordo-chat-elicit--fold question '("teal"))
                   '(("question_0_custom" . "teal"))))))

(ert-deftest ael-fold-plain-types ()
  (let ((questions (ordo-chat-elicit--questions ael--plain)))
    (should (equal (ordo-chat-elicit--fold (nth 0 questions) "hello")
                   '(("question_0" . "hello"))))
    (should (equal (ordo-chat-elicit--fold (nth 1 questions) "42")
                   '(("question_1" . 42))))
    (should (equal (ordo-chat-elicit--fold (nth 2 questions) "yes")
                   '(("question_2" . t))))
    (should (equal (ordo-chat-elicit--fold (nth 2 questions) "no")
                   '(("question_2" . :json-false))))
    ;; An unsupported property type is omitted, not guessed.
    (should-not (ordo-chat-elicit--fold (nth 3 questions) "x"))))

(ert-deftest ael-fold-empty-answers-nothing ()
  (let ((question (ael--question ael--single)))
    (should-not (ordo-chat-elicit--fold question ""))))

(ert-deftest ael-content-is-a-keyword-plist ()
  (should (equal (ordo-chat-elicit--plist '(("question_0" . "red")
                                            ("question_0_custom" . "teal")))
                 '(:question_0 "red" :question_0_custom "teal"))))

;;;; Prompt outcomes

(ert-deftest ael-prompt-pick-replies-accept ()
  (let ((calls nil))
    (cl-letf (((symbol-function 'completing-read) (ael--reader "1"))
              ((symbol-function 'ordo-session-answer-elicitation)
               (lambda (_s a c) (push (list a c) calls))))
      (ordo-chat-elicit--prompt (ael--item ael--single)))
    (should (equal (car calls) '("accept" (:question_0 "red"))))))

(ert-deftest ael-prompt-typed-replies-accept ()
  (let ((calls nil))
    (cl-letf (((symbol-function 'completing-read) (ael--reader "teal"))
              ((symbol-function 'ordo-session-answer-elicitation)
               (lambda (_s a c) (push (list a c) calls))))
      (ordo-chat-elicit--prompt (ael--item ael--single)))
    (should (equal (car calls) '("accept" (:question_0_custom "teal"))))))

(ert-deftest ael-prompt-multi-replies-array-and-custom ()
  (let ((calls nil))
    (cl-letf (((symbol-function 'completing-read-multiple)
               (ael--reader '("1" "2" "teal")))
              ((symbol-function 'ordo-session-answer-elicitation)
               (lambda (_s a c) (push (list a c) calls))))
      (ordo-chat-elicit--prompt (ael--item ael--multi)))
    (should (equal (car calls) '("accept" (:question_0 ["red" "blue"]
                                           :question_0_custom "teal"))))))

(ert-deftest ael-prompt-empty-replies-decline ()
  (let ((calls nil))
    (cl-letf (((symbol-function 'completing-read) (ael--reader ""))
              ((symbol-function 'ordo-session-answer-elicitation)
               (lambda (_s a c) (push (list a c) calls))))
      (ordo-chat-elicit--prompt (ael--item ael--single)))
    (should (equal (car calls) '("decline" nil)))))

(ert-deftest ael-prompt-quit-replies-cancel ()
  (let ((calls nil))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) (signal 'quit nil)))
              ((symbol-function 'ordo-session-answer-elicitation)
               (lambda (_s a c) (push (list a c) calls))))
      (ordo-chat-elicit--prompt (ael--item ael--single)))
    (should (equal (car calls) '("cancel" nil)))))

(ert-deftest ael-prompt-defer-answers-nothing ()
  (let ((calls nil))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) (throw ordo-chat-elicit--prompt-tag t)))
              ((symbol-function 'ordo-session-answer-elicitation)
               (lambda (_s a c) (push (list a c) calls))))
      (should (ordo-chat-elicit--prompt (ael--item ael--single))))
    (should-not calls)))

(ert-deftest ael-prompt-reads-a-plain-field ()
  (let ((calls nil))
    (cl-letf (((symbol-function 'read-string) (ael--reader "hello"))
              ((symbol-function 'read-number) (ael--reader 42))
              ((symbol-function 'ordo-session-answer-elicitation)
               (lambda (_s a c) (push (list a c) calls))))
      (ordo-chat-elicit--prompt (ael--item ael--plain)))
    (should (equal (car calls) '("accept" (:question_0 "hello" :question_1 42))))))

;;;; Holding the question

(ert-deftest ael-a-question-is-held-and-dropped ()
  (let* ((backend (make-ordo-test-backend))
         (session (ordo-session-create backend "/proj" "t"))
         (ordo-session-events-functions (list #'ordo-chat-elicit--on-event))
         (ordo-chat-elicit--queue nil)
         (ordo-chat-elicit--timer t))
    (setf (ordo-session-status session) 'working)
    (ordo-session-request-elicitation session
                                      (list :request 'r1 :message "Q" :schema ael--single))
    (should (= 1 (length ordo-chat-elicit--queue)))
    (should (eq (ordo-session-status session) 'needs-you))
    (should (eq (ordo-chat-elicit--item-entry (car ordo-chat-elicit--queue))
                (car (last (ordo-session-entries session)))))
    (ordo-session-answer-elicitation session "decline" nil)
    (should-not ordo-chat-elicit--queue)
    (should (eq (ordo-session-status session) 'working))
    (should (equal (mapcar (lambda (args) (nth 2 args))
                           (ordo-test-backend-methods backend 'answer-elicitation))
                   '("decline")))))

(ert-deftest ael-ending-the-session-drops-the-question ()
  (let* ((backend (make-ordo-test-backend))
         (session (ordo-session-create backend "/proj" "t"))
         (ordo-session-events-functions (list #'ordo-chat-elicit--on-event))
         (ordo-chat-elicit--queue nil)
         (ordo-chat-elicit--timer t))
    (ordo-session-request-elicitation session
                                      (list :request 'r1 :message "Q" :schema ael--single))
    (should (= 1 (length ordo-chat-elicit--queue)))
    (ordo-session-end session)
    (should-not (ordo-session-elicitations session))
    (should-not ordo-chat-elicit--queue)))

(ert-deftest ael-a-deferred-question-leaves-a-reminder ()
  (let ((item (ael--item ael--single))
        (reminded nil)
        (ordo-chat-elicit--timer t))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) (throw ordo-chat-elicit--prompt-tag t)))
              ((symbol-function 'ordo-chat-elicit--remind)
               (lambda (question) (setq reminded question))))
      (ordo-chat-elicit--open item))
    (should (eq reminded item))))

(ert-deftest ael-open-resets-current-on-error ()
  (let ((item (ael--item ael--single))
        (ordo-chat-elicit--timer t))
    (cl-letf (((symbol-function 'ordo-chat-elicit--prompt)
               (lambda (_item) (error "reader blew up"))))
      (should-error (ordo-chat-elicit--open item)))
    (should-not ordo-chat-elicit--current)))

;;;; The card's answer text

(ert-deftest ael-card-text-a-pick ()
  (should (equal (ordo-chat--elicitation-answer-text
                  (ael--answer-entry ael--single "accept" '(:question_0 "red")))
                 "Answer: Colour: red")))

(ert-deftest ael-card-text-a-typed-answer ()
  (should (equal (ordo-chat--elicitation-answer-text
                  (ael--answer-entry ael--single "accept"
                                     '(:question_0_custom "teal")))
                 "Answer: Colour: teal")))

(ert-deftest ael-card-text-a-pick-and-typed-text ()
  (should (equal (ordo-chat--elicitation-answer-text
                  (ael--answer-entry ael--single "accept"
                                     '(:question_0 "red" :question_0_custom "note")))
                 "Answer: Colour: red, note")))

(ert-deftest ael-card-text-a-multi-select-array ()
  (should (equal (ordo-chat--elicitation-answer-text
                  (ael--answer-entry ael--multi "accept"
                                     '(:question_0 ["red" "blue"])))
                 "Answer: Colours: red, blue"))
  (should (equal (ordo-chat--elicitation-answer-text
                  (ael--answer-entry ael--multi "accept"
                                     '(:question_0 ["red"] :question_0_custom "teal")))
                 "Answer: Colours: red, teal")))

(ert-deftest ael-card-text-a-boolean ()
  (should (equal (ordo-chat--elicitation-answer-text
                  (ael--answer-entry ael--plain "accept" '(:question_2 t)))
                 "Answer: Flag: yes"))
  (should (equal (ordo-chat--elicitation-answer-text
                  (ael--answer-entry ael--plain "accept" '(:question_2 :json-false)))
                 "Answer: Flag: no")))

(ert-deftest ael-card-text-declined-and-cancelled ()
  (should (equal (ordo-chat--elicitation-answer-text
                  (ael--answer-entry ael--single "decline" nil))
                 "Question declined."))
  (should (equal (ordo-chat--elicitation-answer-text
                  (ael--answer-entry ael--single 'cancel nil))
                 "Question cancelled."))
  (should-not (ordo-chat--elicitation-answer-text
               (ael--answer-entry ael--single nil nil))))

(ert-deftest ael-each-mode-ignores-the-other ()
  (let* ((backend (make-ordo-test-backend))
         (session (ordo-session-create backend "/proj" "t"))
         (ordo-session-events-functions nil)
         (ordo-chat-elicit--queue nil)
         (ordo-chat-permission--queue nil)
         (ordo-chat-elicit--timer t)
         (ordo-chat-permission--timer t))
    (ordo-session-request-elicitation session
                                      (list :request 'r1 :message "Q" :schema ael--single))
    (let ((question (car (last (ordo-session-entries session)))))
      (ordo-chat-elicit--on-event session 'entry-added question)
      (ordo-chat-permission--on-event session 'entry-added question))
    (should (= 1 (length ordo-chat-elicit--queue)))
    (should-not ordo-chat-permission--queue)
    (ordo-session-request-permission session
                                     (list :request 'r2 :title "Run" :options [] :toolCall '()))
    (let ((permission (car (last (ordo-session-entries session)))))
      (ordo-chat-elicit--on-event session 'entry-added permission)
      (ordo-chat-permission--on-event session 'entry-added permission))
    (should (= 1 (length ordo-chat-elicit--queue)))
    (should (= 1 (length ordo-chat-permission--queue)))))

;;;; A question that travels as a permission request

(defconst ael--choices
  [(:optionId "0" :name "1. Fast -- quickest" :kind "allow_once")
   (:optionId "1" :name "2. Balanced" :kind "allow_once")
   (:optionId "2" :name "3. Thorough" :kind "allow_once")
   (:optionId "3" :name "4. Type something." :kind "allow_once")]
  "pi's `select' as it reaches ordo: one allow-once option per choice.")

(defun ael--permission (session options)
  "Request a permission on SESSION with OPTIONS and return its entry.
Its request is a plist holding the options, as the ACP layer builds it."
  (ordo-session-request-permission
   session (list :request (list :id 1 :options options)
                 :title "[Approach] Which approach?"
                 :options options
                 :toolCall '(:toolCallId "t1" :title "[Approach] Which approach?")))
  (car (last (ordo-session-entries session))))

(defmacro ael--with-question (&rest body)
  "Run BODY with a session and a question-shaped permission on it."
  (declare (indent 0))
  `(let* ((backend (make-ordo-test-backend))
          (session (ordo-session-create backend "/proj" "t"))
          (ordo-session-events-functions (list #'ordo-chat-elicit--on-event))
          (ordo-chat-elicit--queue nil)
          (ordo-chat-elicit--timer t)
          (entry (ael--permission session ael--choices)))
     ,@body))

(ert-deftest ael-a-question-with-choices-is-a-question ()
  ;; Every option one allow-once kind, and nothing to reject: pi's select.
  (should (ordo-chat-elicit--choices-p ael--choices))
  ;; A permission offers a reject variant, because there is something to
  ;; refuse; it keeps its own decisions.
  (should-not (ordo-chat-elicit--choices-p
               [(:optionId "ok" :name "Allow" :kind "allow_once")
                (:optionId "no" :name "Deny" :kind "reject_once")]))
  (should-not (ordo-chat-elicit--choices-p [])))

(ert-deftest ael-a-question-shaped-permission-is-held-and-asked ()
  (ael--with-question
    (should (eq (plist-get entry :type) 'permission))
    (should (= 1 (length ordo-chat-elicit--queue)))
    (should (eq (ordo-session-status session) 'needs-you))
    (let* ((question (ordo-chat-elicit--permission-question entry))
           (rows (ordo-chat-elicit--render-question question)))
      (should (equal (plist-get question :title) "[Approach] Which approach?"))
      ;; pi's own option names, which pi already numbers.
      (should (string-match-p "1. Fast -- quickest" rows))
      (should (string-match-p "4. Type something." rows))
      (should (= 4 (length (plist-get question :options)))))))

(ert-deftest ael-a-question-shaped-permission-answers-the-picked-row ()
  (ael--with-question
    (let ((answers nil))
      (cl-letf (((symbol-function 'completing-read) (ael--reader "2"))
                ((symbol-function 'ordo-backend-answer)
                 (lambda (_b _s request choice) (push (list request choice) answers))))
        (ordo-chat-elicit--prompt (car ordo-chat-elicit--queue)))
      ;; Row 2 is optionId "1", and the reply names it, not the first of
      ;; the kind: the request handed to the answer path holds that one.
      (should (equal (mapcar (lambda (o) (plist-get o :optionId))
                             (append (plist-get (car (car answers)) :options) nil))
                     '("1")))
      (should (equal (plist-get (car (car answers)) :id) 1))
      (should (eq (cadr (car answers)) 'allow))
      (should-not ordo-chat-elicit--queue)
      (should-not (ordo-session-permissions session))
      (should (eq (ordo-session-status session) 'working)))))

(ert-deftest ael-a-question-shaped-permission-with-no-pick-cancels ()
  ;; pi's own dismissal is `cancelled': the request the answer path gets
  ;; holds no option at all, which is what it sends that for.
  (ael--with-question
    (let ((answers nil))
      (cl-letf (((symbol-function 'completing-read) (ael--reader ""))
                ((symbol-function 'ordo-backend-answer)
                 (lambda (_b _s request choice) (push (list request choice) answers))))
        (ordo-chat-elicit--prompt (car ordo-chat-elicit--queue)))
      (should-not (plist-get (car (car answers)) :options))
      (should-not (ordo-session-permissions session)))))

(ert-deftest ael-a-permission-with-a-reject-keeps-its-decisions ()
  (let* ((backend (make-ordo-test-backend))
         (session (ordo-session-create backend "/proj" "t"))
         (options [(:optionId "ok" :name "Allow" :kind "allow_once")
                   (:optionId "no" :name "Deny" :kind "reject_once")])
         (ordo-session-events-functions (list #'ordo-chat-elicit--on-event))
         (ordo-chat-elicit--queue nil)
         (ordo-chat-elicit--timer t))
    (ael--permission session options)
    ;; The question prompt leaves it alone, and the card keeps its own
    ;; decisions: allow once and reject.
    (should-not ordo-chat-elicit--queue)
    (should (equal (mapcar (lambda (a) (map-elt a :kind))
                           (ordo-chat--permission-actions options))
                   '("allow_once" "reject_once")))))

(ert-deftest ael-the-same-question-twice-asks-once ()
  (ael--with-question
    (let ((ordo-session-events-functions (list #'ordo-chat-elicit--on-event))
          (ordo-chat-elicit--queue nil)
          (ordo-chat-elicit--timer t))
      ;; A redraw, or a second `entry-added' for the same entry.
      (ordo-chat-elicit--on-event session 'entry-added entry)
      (should (= 1 (length ordo-chat-elicit--queue)))
      ;; A second question waits its turn in the session, so only the one
      ;; the session shows is queued.
      (ael--permission session ael--choices)
      (should (= 1 (length ordo-chat-elicit--queue))))))

(ert-deftest ael-an-answer-does-not-reach-a-later-question ()
  ;; The turn ends while the prompt is open, and another question is
  ;; asked.  What is typed then answers the first, which is gone.
  (let* ((ordo-session-events-functions nil)
         (item (ael--item ael--single))
         (session (ordo-chat-elicit--item-session item)))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _)
                 (ordo-session-turn-ended session "end_turn")
                 (ordo-session-request-elicitation
                  session (list :request 'later :message "Next?" :schema ael--single))
                 "1")))
      (ordo-chat-elicit--prompt item))
    (should-not (ordo-test-backend-methods (ordo-session-backend session)
                                           'answer-elicitation))
    (should (= 1 (length (ordo-session-elicitations session))))))

(provide 'test-ordo-elicit)
;;; test-ordo-elicit.el ends here
