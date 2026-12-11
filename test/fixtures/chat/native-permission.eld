;; A native session asks to run shell in ask mode; the test answers allow.
(:native t
 :prompt "Run it."
 :replies
 (((:tool-call 0 "call-shell" "shell" "{\"command\":\"echo hi\"}") (:finish "tool_calls"))
  ((:text "Ran it.") (:finish "stop"))))
