;;; ordo-native.el --- native loop: the session backend -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; A session backend that runs the model loop in Emacs: it keeps the
;; conversation as API messages, sends it to a provider of
;; `ordo-session-providers' with `ordo-native-api-chat', and streams the
;; reply into the session's entries.  The backend's name is the
;; provider's name, and the model is a session setting.
;;
;; There is no agent to ask, so modes, the model and the thinking level
;; apply at once.  A turn holds a token, `:turn' in the backend state.
;; Every callback of a request checks that its turn is still the
;; session's, so nothing from an ended or aborted turn touches the
;; session.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ordo-session)
(require 'ordo-native-api)

(cl-defstruct ordo-native-backend
  "A native session backend.  NAME is the provider's name."
  name)

(cl-defstruct (ordo-native--turn (:constructor ordo-native--turn-make))
  "A running turn.  PARTS is an alist of entry type, `agent' or
`thought', to (ENTRY-ID . TEXT) for the request streaming now."
  parts)

(defconst ordo-native--system-prompt
  "You are a coding agent working in a software project."
  "The system message.  A placeholder until instructions are loaded.")

(defconst ordo-native--default-window 8192
  "The context window in tokens when the provider reports none.")

;;;; State

(defun ordo-native--state (s key)
  "Return KEY of session S's native backend state."
  (plist-get (ordo-session-state s) key))

(defun ordo-native--put (s key value)
  "Set KEY of session S's native backend state to VALUE."
  (setf (ordo-session-state s) (plist-put (ordo-session-state s) key value)))

(defun ordo-native--append (s message)
  "Append MESSAGE to session S's API messages."
  (ordo-native--put s :messages (append (ordo-native--state s :messages) (list message))))

(defun ordo-native--option (s id)
  "Return session S's config option ID, or nil."
  (cl-find id (ordo-session-config-options s)
           :key (lambda (o) (plist-get o :id)) :test #'equal))

;;;; Starting

(defun ordo-native--modes (current)
  "Return the modes object with CURRENT as the current mode id."
  (list :currentModeId current
        :availableModes
        (vector (list :id "ask" :name "Ask"
                      :description "Ask before writing, editing or running a command")
                (list :id "edit" :name "Edit"
                      :description "Write and edit project files freely; ask before a command")
                (list :id "auto" :name "Auto"
                      :description "Write, edit and run commands in the project without asking"))))

(defun ordo-native--config-options (model models)
  "Return the config options for MODEL, offering MODELS, and the thinking level."
  (list (list :id "model" :name "Model" :category "model" :type "select"
              :currentValue model
              :options (vconcat (mapcar (lambda (id) (list :value id :name id)) models)))
        (list :id "thinking" :name "Thinking" :category "thought_level" :type "select"
              :currentValue "medium"
              :options (vconcat
                        (mapcar (lambda (level)
                                  (list :value level :name (capitalize level)))
                                '("off" "low" "medium" "high"))))))

(cl-defmethod ordo-backend-name ((backend ordo-native-backend))
  (ordo-native-backend-name backend))

(defun ordo-native--offer-models (s models)
  "Offer MODELS in session S's model option, and announce the change.
A session without a model takes the first, and so does one whose model
MODELS no longer holds, with a notice that says so.
`ordo-session--note-agent' hears the `info-changed' and caches the list
for the picker."
  (let ((option (ordo-native--option s "model"))
        (model (ordo-session-model s)))
    (unless (member model models)
      (when model
        (ordo-session-add-entry
         s (list :type 'notice
                 :text (format "Model %s is not served any more; using %s."
                               model (car models)))))
      (setf (ordo-session-model s) (car models)))
    (plist-put option :currentValue (ordo-session-model s))
    (plist-put option :options
               (vconcat (mapcar (lambda (id) (list :value id :name id)) models)))
    (ordo-session-info-changed s)))

(cl-defmethod ordo-backend-start ((backend ordo-native-backend) s)
  (let* ((name (ordo-native-backend-name backend))
         (provider (ordo-native-api-provider name))
         (known (or (plist-get provider :models)
                    (cdr (assoc name (plist-get (ordo-session--agents) :models)))))
         (model (or (ordo-session-model s) (car known))))
    (setf (ordo-session-backend-id s) (ordo-session-id s))
    (if (not provider)
        (progn
          (ordo-session-add-entry
           s (list :type 'notice
                   :text (format "No provider named %s (see `ordo-session-providers')." name)))
          (ordo-session-set-status s 'failed))
      (setf (ordo-session-model s) model
            (ordo-session-modes s)
            (ordo-native--modes (or (cdr (assoc name ordo-session-default-modes)) "ask"))
            (ordo-session-config-options s) (ordo-native--config-options model known))
      (ordo-native--put s :messages (list (list :role "system" :content ordo-native--system-prompt)))
      (ordo-native--put s :window ordo-native--default-window)
      ;; A bad key file signals here; the first prompt reports it.
      (ignore-errors
        (ordo-native-api-context
         provider (lambda (n) (when n (ordo-native--put s :window n)))))
      (cl-flet ((ready ()
                  (ordo-session-startup-step s '(:ready t))
                  (ordo-session-turn-ended s nil)))
        ;; The model list is fetched at every start, never on a timer.  A
        ;; session that has its model is ready at once and gets the list
        ;; when it comes; one without waits for the list and takes its
        ;; first model.
        (let ((waiting (not model)))
          (unless waiting (ready))
          (ordo-native--fetch-models
           provider
           (lambda (models)
             (cond ((not (ordo-session-running-p s)))
                   (models
                    (ordo-native--offer-models s models)
                    (when (and waiting (eq (ordo-session-status s) 'starting))
                      (ready)))
                   ((and waiting (eq (ordo-session-status s) 'starting))
                    (ordo-session-add-entry
                     s (list :type 'notice
                             :text (format "Provider %s has no model: its model list could not be loaded." name)))
                    (ordo-session-set-status s 'failed))))))))))

(defun ordo-native--fetch-models (provider callback)
  "Call CALLBACK with PROVIDER's model ids, or nil when they cannot be had.
A key file that cannot be read counts as a failed fetch."
  (condition-case nil
      (ordo-native-api-models provider callback)
    (error (funcall callback nil))))

;;;; Modes and options

(cl-defmethod ordo-backend-mode ((_backend ordo-native-backend) s)
  (plist-get (ordo-session-modes s) :currentModeId))

(cl-defmethod ordo-backend-set-mode ((_backend ordo-native-backend) s mode-id &optional then)
  (unless (member mode-id '("ask" "edit" "auto"))
    (user-error "No mode %s: the modes are ask, edit and auto" mode-id))
  (setf (ordo-session-modes s) (ordo-native--modes mode-id))
  (ordo-session-info-changed s 'mode)
  (when then (funcall then)))

(cl-defmethod ordo-backend-set-config-option ((_backend ordo-native-backend) s id value
                                             &optional then)
  (let ((option (ordo-native--option s id)))
    (unless option
      (user-error "No config option %s" id))
    ;; An empty list is a model list not loaded yet, which refuses nothing.
    (let ((values (mapcar (lambda (o) (plist-get o :value)) (plist-get option :options))))
      (when (and values (not (member value values)))
        (user-error "No value %s for %s: the values are %s"
                    value id (string-join values ", "))))
    (plist-put option :currentValue value)
    (when (equal id "model")
      (setf (ordo-session-model s) value))
    (ordo-session-info-changed s)
    (when then (funcall then))))

(cl-defmethod ordo-backend-set-model ((backend ordo-native-backend) s model-id &optional then)
  (ordo-backend-set-config-option backend s "model" model-id then))

;;;; A turn

(defun ordo-native--request-body (s messages tools &optional thinking)
  "Return the chat request body for session S with MESSAGES and TOOLS.
THINKING, a level, overrides the session's thinking option.  Both
thinking dialects are sent: OpenRouter's `reasoning' and llama.cpp's
`chat_template_kwargs'.  `ordo-native-api-chat' adds the streaming and
usage fields."
  (let ((level (or thinking (plist-get (ordo-native--option s "thinking") :currentValue))))
    `(:model ,(ordo-session-model s)
      :messages ,(vconcat messages)
      ,@(and tools (list :tools (vconcat tools)))
      ,@(if (equal level "off")
            '(:chat_template_kwargs (:enable_thinking :false)
              :reasoning (:enabled :false))
          `(:chat_template_kwargs (:enable_thinking t)
            :reasoning (:effort ,level))))))

(cl-defmethod ordo-backend-prompt ((_backend ordo-native-backend) s text)
  (ordo-native--append s (list :role "user" :content text))
  (ordo-native--put s :turn (ordo-native--turn-make))
  (ordo-native--send s))

(defun ordo-native--delta (s turn type string)
  "Add STRING to TURN's entry of TYPE in session S, starting it if need be."
  (if-let* ((part (alist-get type (ordo-native--turn-parts turn))))
      (progn (setcdr part (concat (cdr part) string))
             (ordo-session-update-entry s (car part) (list :text (cdr part))))
    (let ((entry (ordo-session-add-entry s (list :type type :text string))))
      (push (cons type (cons (plist-get entry :id) string))
            (ordo-native--turn-parts turn)))))

(defun ordo-native--usage (s usage)
  "Merge USAGE, a reply's usage object, into session S's `usage'.
`:used' is this reply's tokens, `:size' the window, and `:cost' the sum
of every reply's cost."
  (when usage
    (let* ((old (ordo-session-usage s))
           (cost (plist-get usage :cost))
           (new (copy-sequence old)))
      (setq new (plist-put new :used (+ (or (plist-get usage :prompt_tokens) 0)
                                        (or (plist-get usage :completion_tokens) 0))))
      (setq new (plist-put new :size (ordo-native--state s :window)))
      (when (numberp cost)
        (setq new (plist-put new :cost
                             (list :amount (+ cost (or (plist-get (plist-get old :cost) :amount) 0))
                                   :currency "USD"))))
      (setf (ordo-session-usage s) new)
      (ordo-session-info-changed s))))

(defun ordo-native--close-turn (s text)
  "End session S's turn, keeping TEXT, when not empty, as the assistant's reply.
A request still running is cancelled."
  (when-let* ((proc (ordo-native--state s :request)))
    (when (process-live-p proc)
      (ordo-native-api-cancel proc)))
  (ordo-native--put s :request nil)
  (unless (string-empty-p (or text ""))
    (ordo-native--append s (list :role "assistant" :content text)))
  (ordo-native--put s :turn nil))

(defun ordo-native--failed (s err)
  "End session S's turn on ERR, a (:code :message :partial) plist."
  (let ((message (plist-get err :message)))
    (ordo-native--close-turn s (plist-get (plist-get err :partial) :content))
    (ordo-native--usage s (plist-get (plist-get err :partial) :usage))
    (ordo-session-add-entry
     s (list :type 'notice
             :text (format "The model request failed: %s" message)
             :error (list :code (plist-get err :code) :message message)))
    (ordo-session-turn-ended s "error")))

(defun ordo-native--send (s)
  "Run one model request for session S's current turn."
  (let ((turn (ordo-native--state s :turn)))
    (setf (ordo-native--turn-parts turn) nil)
    (cl-flet ((live (fn)
                ;; FN runs only while TURN is still the session's turn.
                (lambda (arg)
                  (when (eq turn (ordo-native--state s :turn))
                    (funcall fn arg)))))
      (condition-case err
          (ordo-native--put
           s :request
           (ordo-native-api-chat
            (ordo-native-api-provider (ordo-native-backend-name (ordo-session-backend s)))
            (ordo-native--request-body s (ordo-native--state s :messages) nil)
            :on-text (live (lambda (d) (ordo-native--delta s turn 'agent d)))
            :on-reasoning (live (lambda (d) (ordo-native--delta s turn 'thought d)))
            :on-done (live (lambda (reply)
                             (ordo-native--close-turn s (plist-get reply :content))
                             (ordo-native--usage s (plist-get reply :usage))
                             (ordo-session-turn-ended s "end_turn")))
            :on-error (live (lambda (e) (ordo-native--failed s e)))))
        ;; A request that cannot start, such as one whose key file is
        ;; missing, fails the turn as a failed request does.
        (error (ordo-native--failed
                s (list :code 'error :message (error-message-string err))))))))

(defun ordo-native--abort (s)
  "Abort session S's turn: cancel its request and keep the partial reply."
  (let ((turn (ordo-native--state s :turn)))
    (ordo-native--close-turn
     s (and turn (cdr (alist-get 'agent (ordo-native--turn-parts turn)))))))

(cl-defmethod ordo-backend-cancel ((_backend ordo-native-backend) s)
  (when (ordo-native--state s :turn)
    (ordo-native--abort s)
    (ordo-session-turn-ended s "cancelled")))

(cl-defmethod ordo-backend-stop ((_backend ordo-native-backend) s)
  ;; `ordo-session-end' sets `done' itself.
  (ordo-native--abort s))

(cl-defmethod ordo-backend-answer ((_backend ordo-native-backend) _s _request _choice)
  ;; Nothing asks for permission until the tools arrive.
  nil)

(cl-defmethod ordo-backend-answer-elicitation ((_backend ordo-native-backend) _s _request
                                              _action _content)
  ;; A native session never asks the person a structured question, so
  ;; there is no request to answer.  The generic has no default method,
  ;; and `ordo-session-answer-elicitation' calls it for any backend.
  nil)

(provide 'ordo-native)
;;; ordo-native.el ends here
