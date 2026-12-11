;; A native session reads a file, then answers.
(:native t
 :prompt "Read the file."
 :files (("src/main.el" . "(provide 'main)\n"))
 :replies
 (((:tool-call 0 "call-read" "read" "{\"path\":\"src/main.el\"}") (:finish "tool_calls"))
  ((:text "It provides main.") (:finish "stop"))))
