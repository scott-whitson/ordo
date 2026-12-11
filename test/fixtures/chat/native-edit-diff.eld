;; A native session edits a file in auto mode; the result is a diff.
(:native t
 :prompt "Edit the file."
 :default-mode "auto"
 :files (("src/main.el" . ";;; main.el\n(provide 'main)\n"))
 :replies
 (((:tool-call 0 "call-edit" "edit"
               "{\"path\":\"src/main.el\",\"old_string\":\"(provide 'main)\",\"new_string\":\"(provide 'core)\"}")
   (:finish "tool_calls"))
  ((:text "Edited.") (:finish "stop"))))
