;;; test-ordo-chat-parity.el --- ordo matches its chat goldens -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; Each scenario in test/fixtures/chat/ is played through ordo's chat
;; buffer in batch, against test/fake-acp-agent.el or, for a native-*
;; scenario, test/fake-openai-server.el, and the normalized buffer must
;; equal test/golden/chat/NAME.eld.  The atcp-native-draws-* tests check
;; that a native turn draws as the matching ACP turn does.  The goldens were first
;; captured from agent-shell; a deliberate change regenerates them (see
;; test/ordo-chat-parity.el).
;;
;; Two things differ from an interactive Emacs: images are not displayed
;; (the buffer text, a markdown image link, is the same), and
;; `format-mode-line' returns "" in batch, so the header is read by
;; `ordo-chat-parity--batch-mode-line'.

;;; Code:

(require 'ert)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'ordo-chat-parity)

(defmacro atcp--ordo-deftest (name)
  "Define the test that ordo draws scenario NAME as its golden says."
  `(ert-deftest ,(intern (format "atcp-ordo-matches-golden/%s" name)) ()
     ,(format "ordo draws scenario %s as its golden says." name)
     (let ((golden (ordo-chat-parity-read-golden ,name))
           (actual (ordo-chat-parity-ordo ,name)))
       ;; Ruling R9: the normalizer renames only hidden markers.
       (should-not (plist-get actual :visible-markers))
       (should (equal (plist-get actual :text) (plist-get golden :text)))
       (should (equal (plist-get actual :header) (plist-get golden :header)))
       (should (equal (plist-get actual :faces) (plist-get golden :faces)))
       (should (equal (plist-get actual :invisible) (plist-get golden :invisible))))))

(defmacro atcp--deftests ()
  `(progn ,@(mapcar (lambda (name) `(atcp--ordo-deftest ,name)) ordo-chat-parity-goldens)))

(atcp--deftests)

(ert-deftest atcp-native-draws-a-reply-as-acp-does ()
  ;; `message' sends its chunks as two messages, msg-1 and msg-2, and a new
  ;; message starts a new block.  A native reply is one message, so ACP
  ;; plays the same chunks as one message here.
  (let ((file (make-temp-file "atcp-one-message" nil ".eld")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert (string-replace "\"msg-2\"" "\"msg-1\""
                                    (with-temp-buffer
                                      (insert-file-contents (ordo-chat-parity-scenario-file "message"))
                                      (buffer-string)))))
          (should (equal (ordo-chat-parity-turn (ordo-chat-parity-ordo "native-message"))
                         (ordo-chat-parity-turn (ordo-chat-parity-ordo "message" :file file)))))
      (delete-file file))))

(ert-deftest atcp-native-draws-a-thought-as-acp-does ()
  (should (equal (ordo-chat-parity-turn (ordo-chat-parity-ordo "native-thought"))
                 (ordo-chat-parity-turn (ordo-chat-parity-read-golden "thought")))))

(defun atcp--diff-block (value)
  "Return VALUE's turn from its diff's first hunk header to the end of the diff.
The diff ends at the first face run that is not a diff face.  The box
above the hunks names the file, whose path differs by fixture: the ACP
one's is outside the capture's project, so it is drawn absolute."
  (let* ((turn (ordo-chat-parity-turn value))
         (diff-p (lambda (run) (string-match-p "diff" (format "%S" (nth 2 run)))))
         (runs (seq-drop-while (lambda (run) (not (eq (nth 2 run) 'diff-hunk-header)))
                               (plist-get turn :faces)))
         (block (seq-take-while diff-p runs))
         (start (car (car block)))
         (end (nth 1 (car (last block)))))
    (list :text (substring (plist-get turn :text) start end)
          :faces (mapcar (lambda (run) (list (- (car run) start) (- (nth 1 run) start) (nth 2 run)))
                         block))))

(ert-deftest atcp-native-draws-an-edit-diff-as-acp-does ()
  (let ((native (atcp--diff-block (ordo-chat-parity-ordo "native-edit-diff"))))
    (should (string-search "(provide 'core)" (plist-get native :text)))
    (should (equal native (atcp--diff-block (ordo-chat-parity-read-golden "edit-diff"))))))

(provide 'test-ordo-chat-parity)
;;; test-ordo-chat-parity.el ends here
