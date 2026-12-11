;; A native session: the three text chunks of `message' as one reply.
(:native t
 :prompt "Show me some markdown."
 :replies
 (((:text "Here is **bold** text and a [link](https://example.com).\n\n")
   (:text "```elisp\n(message \"hi\")\n```\n")
   (:text "| Name | Value |\n|------|-------|\n| a    | 1     |\n| b    | 2     |\n")
   (:finish "stop"))))
