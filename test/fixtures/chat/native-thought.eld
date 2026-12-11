;; A native session: the reasoning chunks of `thought', then the answer.
(:native t
 :prompt "Think first."
 :replies
 (((:reasoning "The user wants me to **think**.\n")
   (:reasoning "So I will think, then answer.")
   (:text "Done thinking.")
   (:finish "stop"))))
