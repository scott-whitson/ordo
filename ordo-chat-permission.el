;;; ordo-chat-permission.el --- Answer permission requests from a menu -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; ordo's own replacement for agent-shell-permission-transient, written
;; from its documented behaviour.  Its code is not used here.
;;
;; With `ordo-chat-permission-mode' on, the permission requests of every
;; session join one queue, oldest first, and a chat buffer draws its
;; permission card without buttons.  A request whose options are all the
;; same allow-once kind is a question with choices, not a permission:
;; pi's `select' arrives this way, and `ordo-chat-elicit-mode' asks
;; those in its numbered prompt.  They never reach this queue, because
;; the menu's answer -- by kind -- could only ever pick the first choice.
;; When the selected window shows a
;; requesting session's chat buffer, `ordo-chat-permission-menu' opens for
;; that request: y allows once, ! always, n rejects and cancels the turn,
;; v shows the diff and q defers.  The menu never opens for, nor selects,
;; a window that is not selected: it is checked again whenever the
;; selected window changes and whenever a Transient exits.
;;
;; A deferred request, or one whose menu was quit, leaves a one-line
;; reminder under its card naming the key that reopens the menu, C-c C-p
;; (`ordo-chat-permission-menu-open').  Answering it anywhere removes the
;; request from the queue and its reminder, and a session that ends drops
;; its requests.  Answers go through the chat buffer's commands, which
;; call `ordo-session-answer'.
;;
;; A session shows one request at a time (`ordo-session-answer' shows the
;; next), so a queued request is the shown head of its session, and the
;; queue's order is the order the requests were shown in.

;;; Code:

(require 'map)
(require 'seq)
(require 'subr-x)
(require 'text-property-search)
(require 'transient)
(require 'ordo-session)
(require 'ordo-chat-elicit)

(declare-function ordo-chat-buffer "ordo-chat")
(declare-function ordo-chat-allow "ordo-chat")
(declare-function ordo-chat-always "ordo-chat")
(declare-function ordo-chat-deny "ordo-chat")
(declare-function ordo-chat-diff-view "ordo-chat")
(declare-function ordo-chat--diff-infos "ordo-chat")
(declare-function ordo-chat--raw-input-command "ordo-chat")
(declare-function ordo-chat--raw-input-file-path "ordo-chat")
(defvar ordo-chat--session)
(defvar ordo-chat-mode-map)

(defvar ordo-chat-permission--queue nil
  "The requests waiting for an answer, oldest first.
Each is an `ordo-chat-elicit--item': the queue, its reminders and its
upkeep are the ones `ordo-chat-elicit' keeps for questions.")

(defvar ordo-chat-permission--current nil
  "The request the menu was last opened for.")

(defvar ordo-chat-permission--timer nil
  "The pending check for a menu to open, or nil.")

;;;; The queue

(defun ordo-chat-permission--live-p (item)
  "Return non-nil while ITEM is its session's unanswered request."
  (when-let* ((head (car (ordo-session-permissions (ordo-chat-elicit--item-session item)))))
    (eql (plist-get head :entry-id)
         (plist-get (ordo-chat-elicit--item-entry item) :id))))

(defun ordo-chat-permission--on-event (session event entry)
  "Keep the queue in step with SESSION's EVENT on ENTRY.
A question with choices is left to `ordo-chat-elicit': answering it by
kind would pick its first option whatever the person chose."
  (ordo-chat-elicit--track
   'ordo-chat-permission--queue session event entry
   (and (eq (plist-get entry :type) 'permission)
        (not (ordo-chat-elicit--choices-p (plist-get entry :options))))
   #'ordo-chat-permission--schedule #'ordo-chat-permission--remind))

(defun ordo-chat-permission--remind (item)
  "Draw, or redraw, the reminder of deferred ITEM under its card."
  (ordo-chat-elicit--remind-with
   item 'ordo-chat-permission
   "Permission request deferred: \\<ordo-chat-mode-map>\\[ordo-chat-permission-menu-open] answers it"))

;;;; Opening the menu

(defun ordo-chat-permission--schedule (&rest _)
  "Check soon, outside any hook or process filter, for a menu to open."
  (unless ordo-chat-permission--timer
    (setq ordo-chat-permission--timer
          (run-at-time 0 nil #'ordo-chat-permission--check))))

(defun ordo-chat-permission--check ()
  "Open the menu for the oldest request the selected window's buffer shows.
A deferred request waits for \\[ordo-chat-permission-menu-open]."
  (setq ordo-chat-permission--timer nil)
  ;; `transient-prefix-object', not `transient-active-prefix': the latter is
  ;; the newer name and does not exist in Transient 0.7.2, which Emacs 30.1
  ;; and 30.2 bundle and which is this package's floor.  Both return nil
  ;; when no transient is open, which is all this asks.
  (unless (transient-prefix-object)
    (when-let* ((item (ordo-chat-elicit--next ordo-chat-permission--queue
                                              (window-buffer (selected-window)))))
      (ordo-chat-permission--open item))))

(defun ordo-chat-permission--open (item)
  "Open the menu for ITEM."
  (ordo-chat-elicit--unremind item)
  (setq ordo-chat-permission--current item)
  (transient-setup 'ordo-chat-permission-menu))

(defun ordo-chat-permission--on-exit ()
  "After a Transient exits: defer a request left unanswered, then check.
Leaving the menu without an answer, by q or by quitting, defers it, so
it does not reopen at once."
  (when-let* ((item ordo-chat-permission--current))
    (setq ordo-chat-permission--current nil)
    (when (and (memq item ordo-chat-permission--queue)
               (not (ordo-chat-elicit--item-overlay item)))
      (ordo-chat-permission--remind item)))
  (ordo-chat-permission--schedule))

(defun ordo-chat-permission-menu-open ()
  "Open the permission menu for this chat buffer's pending request."
  (interactive)
  (let ((head (car (ordo-session-permissions ordo-chat--session))))
    (unless head
      (user-error "No permission request is pending"))
    (ordo-chat-permission--open
     (or (seq-find (lambda (item) (eq (ordo-chat-elicit--item-session item) ordo-chat--session))
                   ordo-chat-permission--queue)
         (ordo-chat-elicit--item-make
          ordo-chat--session
          (seq-find (lambda (e) (eql (plist-get e :id) (plist-get head :entry-id)))
                    (ordo-session-entries ordo-chat--session)))))))

;;;; The menu

(defun ordo-chat-permission--summary (item)
  "Return ITEM's one-line summary: tool title, kind, and command or file."
  (let* ((entry (ordo-chat-elicit--item-entry item))
         (tool (plist-get entry :toolCall))
         (raw (plist-get tool :rawInput))
         (kind (plist-get tool :kind))
         (detail (or (ordo-chat--raw-input-command raw) (ordo-chat--raw-input-file-path raw))))
    (string-replace "\n" " "
                    (concat (or (plist-get tool :title) (plist-get entry :title) "Tool call")
                            (when kind (format " (%s)" kind))
                            (when detail (concat ": " detail))))))

(defun ordo-chat-permission--description ()
  "Return the menu's heading: the current request's summary."
  (if ordo-chat-permission--current
      (ordo-chat-permission--summary ordo-chat-permission--current)
    "Permission"))

(defun ordo-chat-permission--diffs-p ()
  "Return non-nil when the current request's tool call has diffs."
  (and ordo-chat-permission--current
       (ordo-chat--diff-infos
        (plist-get (ordo-chat-elicit--item-entry ordo-chat-permission--current) :toolCall))))

(defun ordo-chat-permission--in-buffer (fn)
  "Call FN in the current request's chat buffer, at its card."
  (let ((item ordo-chat-permission--current))
    (unless (and item (ordo-chat-permission--live-p item))
      (user-error "That permission request is no longer pending"))
    (with-current-buffer (or (ordo-chat-buffer (ordo-chat-elicit--item-session item))
                             (user-error "The session has no chat buffer"))
      (save-excursion
        (when-let* ((end (ordo-chat-elicit--card-end item)))
          (goto-char (1- end)))
        (funcall fn)))))

(defun ordo-chat-permission-allow ()
  "Allow the menu's request once."
  (interactive)
  (ordo-chat-permission--in-buffer #'ordo-chat-allow))

(defun ordo-chat-permission-always ()
  "Allow the menu's request from now on."
  (interactive)
  (ordo-chat-permission--in-buffer #'ordo-chat-always))

(defun ordo-chat-permission-reject ()
  "Reject the menu's request and cancel the turn."
  (interactive)
  (ordo-chat-permission--in-buffer #'ordo-chat-deny))

(defun ordo-chat-permission-view ()
  "Show the diff of the menu's request."
  (interactive)
  (ordo-chat-permission--in-buffer #'ordo-chat-diff-view))

(defun ordo-chat-permission-defer ()
  "Leave the menu's request for later, with a reminder in its buffer."
  (interactive)
  (when-let* ((item ordo-chat-permission--current)
              ((memq item ordo-chat-permission--queue)))
    (ordo-chat-permission--remind item)))

(transient-define-prefix ordo-chat-permission-menu ()
  "Answer a pending permission request."
  [:description ordo-chat-permission--description
   ("y" "Allow once" ordo-chat-permission-allow)
   ("!" "Allow always" ordo-chat-permission-always)
   ("n" "Reject" ordo-chat-permission-reject)
   ("v" "View diff" ordo-chat-permission-view :if ordo-chat-permission--diffs-p)
   ("q" "Defer" ordo-chat-permission-defer)])

;;;; The mode

;;;###autoload
(define-minor-mode ordo-chat-permission-mode
  "Answer permission requests from `ordo-chat-permission-menu'.
While on, requests from every session queue globally, permission cards
are drawn without buttons, and the menu opens for a request when the
selected window shows its session's chat buffer.  A question with
choices is not a permission request: `ordo-chat-elicit-mode' asks it in
the numbered prompt instead."
  :global t
  :group 'ordo
  (ordo-chat-elicit--drop-from 'ordo-chat-permission--queue #'always)
  (setq ordo-chat-permission--current nil)
  (if ordo-chat-permission-mode
      (progn
        ;; After the chat buffers' own subscribers, so a card is drawn
        ;; before its reminder looks for it.
        (add-hook 'ordo-session-events-functions #'ordo-chat-permission--on-event 90)
        (add-hook 'window-selection-change-functions #'ordo-chat-permission--schedule)
        (add-hook 'transient-exit-hook #'ordo-chat-permission--on-exit))
    (remove-hook 'ordo-session-events-functions #'ordo-chat-permission--on-event)
    (remove-hook 'window-selection-change-functions #'ordo-chat-permission--schedule)
    (remove-hook 'transient-exit-hook #'ordo-chat-permission--on-exit)))

(provide 'ordo-chat-permission)
;;; ordo-chat-permission.el ends here
