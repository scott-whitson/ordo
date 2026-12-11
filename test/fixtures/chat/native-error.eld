;; A native session whose stream drops after some text: the partial reply
;; stays and an error notice follows.
(:native t
 :prompt "Fail please."
 :replies
 (((:text "Starting...") (:drop))))
