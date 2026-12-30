;;; test-ordo-crew.el --- Crew members as ordo sessions -*- lexical-binding: t; -*-
;;; Commentary:
;; Members run on `ordo-test-backend', never a real agent.  A test drives a
;; member's status and entries through the public session functions, as
;; its ACP backend would.
;;; Code:
(require 'ert)
(defvar crew-test-root (expand-file-name ".." (file-name-directory
                                                (or load-file-name buffer-file-name))))
(add-to-list 'load-path crew-test-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'cl-lib)
(require 'ordo-test-helpers)
(require 'ordo-crew)

(defvar crew-test--backends nil
  "The test backends the running test's members were given, newest first.")

(defmacro crew-main-test--with (root &rest body)
  "Fresh queue dir, project ROOT, session store and crew table for BODY.
Every member gets an `ordo-test-backend', kept in `crew-test--backends'."
  (declare (indent 1))
  `(ordo-test-with-temp-db
     (let* ((ordo-crew-directory (file-name-as-directory (make-temp-file "crew-m" t)))
            (,root (let ((d (expand-file-name "my-app/" (make-temp-file "crew-root" t))))
                     (make-directory d t) d))
            (ordo-session-directory (make-temp-file "crew-sessions" t))
            (ordo-crew--members (make-hash-table :test #'equal))
            (ordo-crew--sleepers nil)
            (ordo-crew--pools nil)
            (ordo-crew--wake-queue nil)
            (ordo-crew--wake-expected nil)
            (ordo-crew--failed-starts nil)
            (crew-test--backends nil))
       (cl-letf (((symbol-function 'ordo-crew--server-socket) (lambda () "/tmp/test-socket"))
                 ((symbol-function 'ordo-session-make-backend)
                  (lambda (_name) (car (push (make-ordo-test-backend) crew-test--backends)))))
         (unwind-protect (progn ,@body)
           (dolist (b (buffer-list))
             (when (or (provided-mode-derived-p (buffer-local-value 'major-mode b) 'ordo-chat-mode)
                       (and (buffer-file-name b)
                            (string-prefix-p ordo-crew-directory (buffer-file-name b))))
               (kill-buffer b)))
           (delete-directory ordo-session-directory t))))))

(defun crew-test--prompts (session)
  "The texts SESSION's backend was prompted with, oldest first."
  (mapcar #'cadr (ordo-test-backend-methods (ordo-session-backend session) 'prompt)))

(defun crew-test--all-prompts ()
  "Every text any member was prompted with, oldest backend first."
  (mapcan (lambda (b) (mapcar #'cadr (ordo-test-backend-methods b 'prompt)))
          (reverse crew-test--backends)))

(defun crew-test--starts ()
  "How many member sessions were started."
  (cl-count-if (lambda (b) (ordo-test-backend-methods b 'start)) crew-test--backends))

(defun crew-test--turn (session)
  "End a turn of SESSION as its backend would: `working', then `idle'.
The first one is the end of startup, which sends the intro."
  (ordo-session-set-status session 'working)
  (ordo-session-turn-ended session "end_turn"))

(defun crew-test--ready (session)
  "Bring SESSION through startup and its intro's turn, leaving it `idle'."
  (crew-test--turn session)
  (crew-test--turn session))

(defun crew-test--env (session name)
  "The value of NAME in SESSION's crew MCP entry."
  (cdr (assoc name (plist-get (car (last (ordo-session-mcp-servers session))) :env))))

(ert-deftest crew-member-names ()
  (should (equal (ordo-crew-member-name "owner" "/x/my-app/") "owner@my-app"))
  (should (equal (ordo-crew-members "/x/my-app/")
                 '("human" "lead@my-app" "owner@my-app" "check@my-app"))))

(ert-deftest crew-session-config-attaches-mcp-with-identity ()
  (crew-main-test--with root
    (let* ((ordo-session-mcp-servers '((:name "user-server" :command "x")))
           (s (ordo-crew--start-member root "owner" :socket "/tmp/sock"))
           (servers (ordo-session-mcp-servers s)))
      (should (equal (ordo-session-title s) "owner@my-app"))
      (should (equal (plist-get (car servers) :name) "user-server"))
      (should (equal (crew-test--env s "CREW_AGENT") "owner@my-app"))
      (should (equal (crew-test--env s "CREW_PROJECT") root))
      (should (equal (crew-test--env s "CREW_EMACS_SOCKET") "/tmp/sock")))))

(ert-deftest crew-member-gets-crew-mcp-server ()
  (crew-main-test--with root
    (let* ((global '((:name "ordo" :command "ordo" :args ("mcp"))))
           (ordo-session-mcp-servers global)
           (s (car (ordo-crew-start root '("owner"))))
           (servers (ordo-session-mcp-servers s))
           (crew (car (last servers))))
      (should (= (length servers) (1+ (length global))))
      (should (equal (butlast servers) global))
      (should (string-suffix-p "bin/ordo" (plist-get crew :command)))
      (should (file-name-absolute-p (plist-get crew :command)))
      (should (equal (plist-get crew :args) '("crew-mcp")))
      (should (equal (crew-test--env s "CREW_AGENT") "owner@my-app"))
      (should (equal (crew-test--env s "CREW_PROJECT") root))
      (should (equal (crew-test--env s "CREW_EMACS_SOCKET") "/tmp/test-socket")))))

(ert-deftest crew-a-native-member-gets-no-crew-mcp-server ()
  ;; Its crew tools run inside Emacs; a crew MCP entry would offer them twice.
  (crew-main-test--with root
    (let* ((ordo-session-providers '(("fake" :url "http://127.0.0.1:1/v1")))
           (ordo-session-mcp-servers '((:name "user-server" :command "x")))
           (s (ordo-crew--start-member root "owner" :backend "fake")))
      (should (equal (ordo-session-mcp-servers s) ordo-session-mcp-servers)))))

(ert-deftest crew-an-all-native-crew-needs-no-emacs-server ()
  (crew-main-test--with root
    (let ((ordo-session-providers '(("fake" :url "http://127.0.0.1:1/v1")))
          (ordo-crew-roles '(("owner" :brief "b" :backend "fake")
                             ("check" :brief "c" :backend "fake")
                             ("lead" :brief "l")))
          (asked 0))
      (cl-letf (((symbol-function 'ordo-crew--server-socket)
                 (lambda () (cl-incf asked) "/tmp/test-socket")))
        (ordo-crew-start root '("owner" "check"))
        (should (= asked 0))
        (let ((ordo-crew-profiles `(("app" :root ,root
                                     :members ((:role "owner" :name "o2")
                                               (:role "lead" :name "l2" :backend "fake"))))))
          (ordo-crew-start-profile "app")
          (should (= asked 0)))
        (ordo-crew-start root '("lead"))
        (should (= asked 1))))))

(ert-deftest crew-role-model-reaches-session ()
  (crew-main-test--with root
    (let ((ordo-crew-roles '(("owner" :backend "claude" :model "m1")
                            ("check" :backend "claude"))))
      (let ((sessions (ordo-crew-start root '("owner" "check"))))
        (should (equal (ordo-session-model (nth 0 sessions)) "m1"))
        (should-not (ordo-session-model (nth 1 sessions)))))))

(ert-deftest crew-start-names-buffers-and-sends-brief-when-ready ()
  (crew-main-test--with root
    (ordo-crew-start root '("owner" "check"))
    (let ((owner (ordo-crew-member-session "owner@my-app"))
          (check (ordo-crew-member-session "check@my-app")))
      (should owner)
      (should check)
      (should (equal (ordo-session-title owner) "owner@my-app"))
      ;; Marked, so closing a lane never distills it.
      (should (ordo-session-crew owner))
      (should (equal (ordo-session-project check) root))
      (should (= (crew-test--starts) 2))
      ;; Nothing is sent before the session says it is ready.
      (should-not (crew-test--all-prompts))
      (ordo-session-turn-ended owner "end_turn")
      (ordo-session-set-status owner 'idle)
      (let ((prompts (crew-test--prompts owner)))
        (should (= (length prompts) 1))
        (should (string-match-p "You are owner@my-app" (car prompts)))
        (should (string-match-p "You build" (car prompts)))))))

(ert-deftest crew-intro-carries-the-protocol-once-after-the-brief ()
  (crew-main-test--with root
    (let ((intro (ordo-crew--intro "owner" "owner@my-app" root)))
      (should (string-match-p "You build" intro))
      (should (= (with-temp-buffer (insert intro) (goto-char (point-min)) (how-many "^HAND-OFFS\\."))
                 1))
      (should (< (string-match "You build" intro) (string-match "HAND-OFFS" intro))))))

(ert-deftest crew-the-protocol-sent-states-the-refused-claim-rule ()
  "The rule a member reads before it works, in the shipped file and in
what the intro sends."
  (crew-main-test--with root
    (let ((shipped (with-temp-buffer (insert-file-contents ordo-crew-protocol)
                                     (buffer-string)))
          (intro (ordo-crew--intro "owner" "owner@my-app" root)))
      (should (string-match-p "A REFUSED CLAIM\\." shipped))
      (should (string-match-p "Do not work in the tree anyway" shipped))
      (should (string-match-p "crew_park" shipped))
      ;; The intro carries the file's own text, not a copy of it.
      (should (string-match-p (regexp-quote (string-trim shipped)) intro)))))

(ert-deftest crew-intro-without-protocol ()
  (crew-main-test--with root
    (let ((ordo-crew-protocol nil))
      (should-not (string-match-p "HAND-OFFS" (ordo-crew--intro "owner" "owner@my-app" root))))
    (let ((ordo-crew-protocol "Our own rules."))
      (should (string-match-p "Our own rules\\.\\'" (ordo-crew--intro "owner" "owner@my-app" root))))))

(ert-deftest crew-shipped-briefs-leave-the-protocol-to-the-package ()
  "Seven briefs carried their own copies, and the copies drifted."
  (dolist (role '("lead" "owner" "check"))
    (with-temp-buffer
      (insert-file-contents (expand-file-name (format "crew/briefs/%s.md" role) ordo-crew--package-dir))
      (should-not (search-forward "one line of fields" nil t)))))

(ert-deftest crew-start-skips-running-member ()
  (crew-main-test--with root
    (ordo-crew-start root '("owner"))
    (ordo-crew-start root '("owner"))
    (should (= (crew-test--starts) 1))))

(ert-deftest crew-start-refuses-a-brief-it-cannot-read ()
  ;; Handed the path where its brief should be, a member either stops
  ;; and guesses or works with none, so nothing starts.
  (crew-main-test--with root
    (let ((ordo-crew-roles '(("owner" :brief "/no/such/brief.md"))))
      (let ((err (should-error (ordo-crew-start root '("owner")) :type 'user-error)))
        (should (string-match-p "\\`Crew not started" (error-message-string err)))
        (should (string-match-p "owner@my-app" (error-message-string err)))
        (should (string-match-p "brief file at /no/such/brief.md"
                                (error-message-string err))))
      (should (= 0 (crew-test--starts)))
      (should-not (ordo-crew-member-session "owner@my-app" root)))))

(ert-deftest crew-start-checks-every-role-before-starting-any ()
  ;; The bad brief is the second role: the first must not be left
  ;; running, or the refusal's "nothing started" is a lie and the human
  ;; has a half-started crew he did not ask for.
  (crew-main-test--with root
    (let ((ordo-crew-roles '(("owner" :brief "owner text here")
                            ("check" :brief "/no/such/brief.md"))))
      (let ((err (should-error (ordo-crew-start root '("owner" "check"))
                               :type 'user-error)))
        (should (string-match-p "check@my-app" (error-message-string err)))
        (should (string-match-p "brief file at /no/such/brief.md"
                                (error-message-string err))))
      (should (= 0 (crew-test--starts)))
      (should-not (ordo-crew-member-session "owner@my-app" root))
      (should-not (ordo-crew-member-session "check@my-app" root)))))

(ert-deftest crew-start-refuses-a-protocol-it-cannot-read ()
  (crew-main-test--with root
    (let ((ordo-crew-protocol "/no/such/protocol.md"))
      (let ((err (should-error (ordo-crew-start root '("owner")) :type 'user-error)))
        (should (string-match-p "protocol file at /no/such/protocol.md"
                                (error-message-string err))))
      (should (= 0 (crew-test--starts))))))

(ert-deftest crew-start-takes-a-brief-that-is-text ()
  ;; Plain text is not a path, and starts as it always did.
  (crew-main-test--with root
    (let ((ordo-crew-roles '(("owner" :brief "Do the thing, and stop."))))
      (let ((s (car (ordo-crew-start root '("owner")))))
        (should s)
        (crew-test--ready s)
        (should (string-match-p "Do the thing, and stop\\."
                                (car (crew-test--prompts s))))))))

(ert-deftest crew-end-member-forgets-the-member ()
  (crew-main-test--with root
    (let ((s (car (ordo-crew-start root '("owner")))))
      (should (gethash (ordo-session-id s) ordo-crew--members))
      (should (eq s (ordo-crew-end-member "owner@my-app" root)))
      ;; Nothing of the member is left behind to make the next start a
      ;; silent no-op.
      (should-not (gethash (ordo-session-id s) ordo-crew--members))
      (should-not (ordo-crew-member-session "owner@my-app" root))
      (should (eq (ordo-session-status s) 'done)))))

(ert-deftest crew-end-member-refuses-a-member-that-is-not-running ()
  (crew-main-test--with root
    (should-error (ordo-crew-end-member "owner@my-app" root) :type 'user-error)))

(ert-deftest crew-a-member-whose-session-ended-starts-again ()
  ;; No restart of Emacs, and the items it still owns are offered again.
  (crew-main-test--with root
    (let* ((first (car (ordo-crew-start root '("owner"))))
           (id (ordo-crew-queue-create root "human" :title "Work" :brief "b"
                                       :owner "owner@my-app")))
      (crew-test--ready first)
      (ordo-crew-end-member "owner@my-app" root)
      (let ((again (car (ordo-crew-start root '("owner")))))
        (should again)
        (should-not (eq again first))
        (should (= 2 (crew-test--starts)))
        (crew-test--ready again)
        (should (string-match-p (regexp-quote id) (car (crew-test--prompts again))))))))

(ert-deftest crew-a-dead-member-is-swept-while-another-is-live ()
  ;; The sweep is per member: a live `check' must not keep a dead
  ;; `owner' registered.
  (crew-main-test--with root
    (let* ((sessions (ordo-crew-start root '("owner" "check")))
           (owner (car sessions)))
      (should (= 2 (crew-test--starts)))
      ;; The agent died: `failed' is not `ended', so the crew still holds
      ;; the entry, and only liveness tells it from a running member.
      (ordo-session-set-status owner 'failed)
      (should (gethash (ordo-session-id owner) ordo-crew--members))
      (should (ordo-crew-member-session "check@my-app" root))
      (should (car (ordo-crew-start root '("owner"))))
      (should (= 3 (crew-test--starts)))
      (should-not (gethash (ordo-session-id owner) ordo-crew--members))
      (should (ordo-crew-member-session "owner@my-app" root)))))

(ert-deftest crew-deliver-busy-holds-until-the-turn-ends ()
  (crew-main-test--with root
    (let ((s (ordo-crew--start-member root "owner" :socket "/s")))
      (crew-test--ready s)
      (ordo-session-set-status s 'working)
      (ordo-crew--deliver s "hello")
      (should (= (length (crew-test--prompts s)) 1))
      (should (equal (ordo-crew--get s :pending) '("hello"))))))

(ert-deftest crew-held-nudges-go-as-one-prompt-when-the-turn-ends ()
  "A bundle's nudges to the gate were a turn each, most of them finding nothing."
  (crew-main-test--with root
    (let ((s (ordo-crew--start-member root "owner" :socket "/s")))
      (crew-test--ready s)
      (ordo-session-set-status s 'working)
      (dolist (tx '("New crew item a." "New crew item b." "New crew item c."))
        (ordo-crew--deliver s tx))
      (ordo-session-turn-ended s "end_turn")
      (let ((prompts (cdr (crew-test--prompts s))))
        (should (= (length prompts) 1))
        (should (string-match-p "\\`3 crew messages" (car prompts)))
        (should (string-match-p "item a.*item b.*item c" (replace-regexp-in-string "\n" " " (car prompts)))))
      (should (null (ordo-crew--get s :pending))))))

(ert-deftest crew-one-held-nudge-goes-as-it-is ()
  (should (equal (ordo-crew--combine '("only")) "only")))

(ert-deftest crew-held-nudges-still-busy-at-turn-end-stay-held ()
  (crew-main-test--with root
    (let ((s (ordo-crew--start-member root "owner" :socket "/s")))
      (crew-test--ready s)
      (ordo-session-set-status s 'working)
      (ordo-crew--put s :pending '("a" "b"))
      (ordo-crew--turn-ended s)
      (should (= (length (crew-test--prompts s)) 1))
      (should (equal (length (ordo-crew--get s :pending)) 1)))))

(ert-deftest crew-deliver-idle-empty-submits ()
  (crew-main-test--with root
    (let ((s (ordo-crew--start-member root "owner" :socket "/s")))
      (crew-test--ready s)
      (ordo-crew--deliver s "hello")
      (should (equal (car (last (crew-test--prompts s))) "hello")))))

(ert-deftest crew-deliver-never-submits-a-draft ()
  "A nudge goes to the agent beside the human's draft, which stays put."
  (crew-main-test--with root
    (let ((s (ordo-crew--start-member root "owner" :socket "/s")))
      (crew-test--ready s)
      (with-current-buffer (ordo-chat-open s)
        (goto-char (point-max))
        (insert "my draft"))
      (ordo-crew--deliver s "hello")
      (should (equal (car (last (crew-test--prompts s))) "hello"))
      (should-not (member "my draft" (crew-test--prompts s)))
      (should (ordo-chat-draft-p s)))))

(ert-deftest crew-notify-unknown-member-is-quiet ()
  (crew-main-test--with root
    (ordo-crew--notify "nobody@my-app" root "hello")
    (should (null (crew-test--all-prompts)))))

(ert-deftest crew-rpc-wired-to-members-and-notify ()
  (should (eq ordo-crew-rpc-members-function #'ordo-crew-members))
  (should (eq ordo-crew-rpc-notify-function #'ordo-crew--notify)))

(ert-deftest crew-options-parse ()
  (should (equal (ordo-crew--options "Pick: (1) numbers only - raise; (2) accept strings; (3) leave it.")
                 '("1 — numbers only - raise" "2 — accept strings" "3 — leave it")))
  (should (equal (ordo-crew--options "(1) yes (2) no") '("1 — yes" "2 — no")))
  (should (null (ordo-crew--options "Should it?"))))

(ert-deftest crew-options-only-the-last-list-counts ()
  "The lead's slate of 2026-10-01: a preamble's \"(1)\" was taken as option 1."
  (should (equal (ordo-crew--options
                  "Decision (1) is recorded, so: (1) copy the drafts; (2) add an allow rule")
                 '("1 — copy the drafts" "2 — add an allow rule")))
  (should (equal (ordo-crew--options "Steps (1), (3) done. (1) ship; (2) hold")
                 '("1 — ship" "2 — hold"))))

(ert-deftest crew-decide-prompt-is-readable ()
  "A ten-line question was one wrapped line, its options shown twice."
  (let* ((question (concat (mapconcat (lambda (_) "The owner found a thing worth asking about.")
                                      (number-sequence 1 8) " ")
                           " Pick: (1) merge it; (2) send it back"))
         (prompt (ordo-crew--decide-prompt
                  "/x/my-app/" '(:title "Fix it" :id "crew-7")
                  question (ordo-crew--options question))))
    (should (string-prefix-p "[my-app] Fix it (crew-7)\n\n" prompt))
    (should (string-match-p "Pick:\n\\'" prompt))
    (should-not (string-match-p "(1)" prompt))
    (should (> (length (split-string prompt "\n")) 4))
    (dolist (line (split-string prompt "\n"))
      (should (< (length line) (frame-width)))))
  ;; No list, nothing cut.
  (should (string-match-p "Ship (1) now\\?\n\\'"
                          (ordo-crew--decide-prompt "/x/a/" '(:title "T" :id "i")
                                                   "Ship (1) now?" nil))))

(ert-deftest crew-new-creates-and-nudges ()
  (crew-main-test--with root
    (let ((told nil))
      (cl-letf (((symbol-function 'ordo-crew--notify)
                 (lambda (m _r tx) (push (list m tx) told))))
        (let* ((id (ordo-crew-new root "owner@my-app" "Do it" "brief" "notes/e.md"))
               (item (ordo-crew-queue-get root id)))
          (should (equal (plist-get item :from) "human"))
          (should (equal (plist-get item :evidence) "notes/e.md"))
          (should (equal (car (car told)) "owner@my-app")))))))

(ert-deftest crew-decide-records-and-nudges ()
  (crew-main-test--with root
    (let* ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app"))
           (told nil))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-park root "owner@my-app" id "Pick (1) a; (2) b")
      (cl-letf (((symbol-function 'ordo-crew--notify) (lambda (m _r tx) (push (list m tx) told)))
                ((symbol-function 'completing-read)
                 (lambda (_p coll &rest _) (if (member "1 — a" coll) "1 — a" (car coll)))))
        (ordo-crew-decide))
      (let ((item (ordo-crew-queue-get root id)))
        (should (equal (plist-get item :state) "ACTIVE"))
        (should (equal (plist-get item :decision) "1 — a")))
      (should (equal (car (car told)) "owner@my-app"))
      (should (string-match-p "1 — a" (nth 1 (car told))))
      ;; The question it answers rides along, so no crew_show is needed.
      (should (string-match-p "Pick (1) a; (2) b" (nth 1 (car told))))
      (should-not (string-match-p "crew_show" (nth 1 (car told)))))))

(ert-deftest crew-decide-offers-a-typed-decision-beside-the-options ()
  "Approving an option the owner cannot carry out needs words of your own."
  (crew-main-test--with root
    (let* ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app"))
           (offered nil))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-park root "owner@my-app" id "Pick (1) merge; (2) send back")
      (cl-letf (((symbol-function 'ordo-crew--notify) #'ignore)
                ((symbol-function 'completing-read)
                 (lambda (_p coll &rest _) (setq offered coll) ordo-crew--type-own))
                ((symbol-function 'read-string)
                 (lambda (&rest _) "  1, and you may push it yourself  ")))
        (ordo-crew-decide))
      (should (equal (car (last offered)) ordo-crew--type-own))
      (should (equal (plist-get (ordo-crew-queue-get root id) :decision)
                     "1, and you may push it yourself")))))

(ert-deftest crew-decide-owner-not-running ()
  (crew-main-test--with root
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-park root "owner@my-app" id "OK?")
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "yes")))
        (ordo-crew-decide))
      (should (equal (plist-get (ordo-crew-queue-get root id) :decision) "yes"))
      (should (string-match-p (regexp-quote id)
                              (ordo-crew--intro "owner" "owner@my-app" root))))))

(ert-deftest crew-decide-nothing-waiting ()
  (crew-main-test--with root
    (ignore root)
    (should-error (ordo-crew-decide) :type 'user-error)))

(ert-deftest crew-mode-line-counts-parked ()
  (crew-main-test--with root
    (let ((global-mode-string nil))
      (ordo-crew-mode-line-mode 1)
      (unwind-protect
          (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
            (should (= ordo-crew--parked-count 0))
            (ordo-crew-queue-claim root "owner@my-app" id)
            (ordo-crew-queue-park root "owner@my-app" id "Q?")
            (should (= ordo-crew--parked-count 1))
            (should (member ordo-crew--mode-line global-mode-string)))
        (ordo-crew-mode-line-mode -1))
      (should-not (member ordo-crew--mode-line global-mode-string)))))

;;; Final-review findings.

(ert-deftest crew-nudge-before-ready-waits-for-intro ()
  "Finding 4: nudges sent during bootstrap arrive after the intro, none lost."
  (crew-main-test--with root
    (ordo-crew-start root '("owner"))
    (let ((owner (ordo-crew-member-session "owner@my-app" root)))
      (ordo-crew--notify "owner@my-app" root "first nudge")
      (ordo-crew--notify "owner@my-app" root "second nudge")
      (should-not (crew-test--all-prompts))
      (crew-test--ready owner)
      (let ((texts (crew-test--prompts owner)))
        (should (= (length texts) 2))
        (should (string-match-p "You are owner@my-app" (nth 0 texts)))
        ;; Both, in order, as one prompt.
        (should (string-match-p "\\`2 crew messages.*first nudge.*second nudge"
                                (replace-regexp-in-string "\n" " " (nth 1 texts))))))))

(ert-deftest crew-intro-lists-items-created-during-bootstrap ()
  "Finding 4: the intro's owned list is taken when the session is ready."
  (crew-main-test--with root
    (ordo-crew-start root '("owner"))
    (let ((owner (ordo-crew-member-session "owner@my-app" root))
          (id (ordo-crew-queue-create root "human" :title "Late" :owner "owner@my-app")))
      (crew-test--turn owner)
      (should (string-match-p (regexp-quote id) (car (crew-test--prompts owner)))))))

(ert-deftest crew-same-member-name-two-projects ()
  "Finding 6: owner@app in two folders named app are different sessions."
  (crew-main-test--with root
    (ignore root)
    (let ((a (let ((d (expand-file-name "app/" (make-temp-file "crew-a" t)))) (make-directory d t) d))
          (b (let ((d (expand-file-name "app/" (make-temp-file "crew-b" t)))) (make-directory d t) d)))
      (ordo-crew-start a '("owner"))
      (ordo-crew-start b '("owner"))
      (should (= (crew-test--starts) 2))
      (should-not (eq (ordo-crew-member-session "owner@app" a)
                      (ordo-crew-member-session "owner@app" b))))))

;;; Live-run findings (2026-09-30).

(ert-deftest crew-brief-waits-for-init-finished ()
  "B: the brief waits for startup to end, whatever else the session reports."
  (crew-main-test--with root
    (ordo-crew-start root '("owner"))
    (let ((owner (ordo-crew-member-session "owner@my-app" root)))
      (ordo-session-info-changed owner)
      (should-not (crew-test--prompts owner))
      (crew-test--turn owner)
      (should (crew-test--prompts owner)))))

(ert-deftest crew-owner-candidates-running-first ()
  "C: members with a running session are offered first."
  (crew-main-test--with root
    (ordo-crew-start root '("check"))
    (should (equal (car (ordo-crew--owner-candidates root)) "check@my-app"))
    (should (member "lead@my-app" (ordo-crew--owner-candidates root)))
    (should-not (member "human" (ordo-crew--owner-candidates root)))))

;;; Profiles.

(defun crew-profile-test--dir (parent name)
  "Make and return directory NAME under PARENT, without a trailing slash."
  (let ((dir (expand-file-name name parent))) (make-directory dir t) dir))

(defmacro crew-profile-test--with (vars &rest body)
  "Bind VARS (ROOT LANE GATE-BRIEF) around a profile named \"app\" and run BODY."
  (declare (indent 1))
  (let ((root (nth 0 vars)) (lane (nth 1 vars)) (brief (nth 2 vars)))
    `(crew-main-test--with ,root
       (let* ((parent (file-name-directory (directory-file-name ,root)))
              (,lane (crew-profile-test--dir parent "my-app-lane-1"))
              (,brief (let ((f (make-temp-file "gate-brief" nil ".md")))
                        (with-temp-file f (insert "You gate. Bundle and run the full check once."))
                        f))
              (ordo-crew-profiles
               `(("app" :root ,,root
                  :members ((:role "owner" :name "owner-1" :directory ,,lane)
                            (:role "check" :name "check-1" :directory ,,lane)
                            (:role "gate" :brief ,,brief))))))
         ,@body))))

(ert-deftest crew-profile-members ()
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (should (equal (ordo-crew-members root)
                   '("human" "owner-1@my-app" "check-1@my-app" "gate@my-app")))
    (let ((other (crew-profile-test--dir (make-temp-file "crew-o" t) "other")))
      (should (member "lead@other" (ordo-crew-members other))))))

(ert-deftest crew-start-profile-each-member-in-its-directory ()
  (crew-profile-test--with (root lane brief)
    (ignore brief)
    (let ((sessions (ordo-crew-start-profile "app")))
      (should (= (crew-test--starts) 3))
      (should (equal (mapcar #'ordo-session-project sessions)
                     (list (file-name-as-directory lane) (file-name-as-directory lane) root)))
      (dolist (s sessions)
        (should (equal (crew-test--env s "CREW_PROJECT") root))))
    (should (ordo-crew-member-session "owner-1@my-app" root))
    (should (ordo-crew-member-session "gate@my-app" root))
    (should (equal (ordo-session-title (ordo-crew-member-session "check-1@my-app" root))
                   "check-1@my-app"))))

(ert-deftest crew-start-profile-brief-override ()
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (ordo-crew-start-profile "app")
    (let ((gate (ordo-crew-member-session "gate@my-app" root)))
      (crew-test--turn gate)
      (let ((intro (car (crew-test--prompts gate))))
        (should (string-match-p "You are gate@my-app, the gate" intro))
        (should (string-match-p "Bundle and run the full check once" intro))))))

(ert-deftest crew-start-profile-skips-running ()
  (crew-profile-test--with (root lane brief)
    (ignore root lane brief)
    (ordo-crew-start-profile "app")
    (ordo-crew-start-profile "app")
    (should (= (crew-test--starts) 3))))

(ert-deftest crew-start-profile-refuses-before-starting ()
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (let ((ordo-crew-profiles
           `(("bad-dir" :root ,root :members ((:role "owner" :directory "/nonexistent/lane")
                                              (:role "check")))
             ("bad-role" :root ,root :members ((:role "owner")
                                               (:role "nobrief"))))))
      (should-error (ordo-crew-start-profile "bad-dir") :type 'user-error)
      (should-error (ordo-crew-start-profile "bad-role") :type 'user-error)
      (should-error (ordo-crew-start-profile "missing") :type 'user-error)
      (should (= (crew-test--starts) 0)))))

(ert-deftest crew-profile-members-union-of-profiles-sharing-a-root ()
  (crew-main-test--with root
    (let ((ordo-crew-profiles
           `(("small" :root ,root :members ((:role "lead") (:role "owner" :name "owner-1")))
             ("full" :root ,root :members ((:role "lead") (:role "owner" :name "owner-1")
                                           (:role "owner" :name "owner-2"))))))
      (should (equal (ordo-crew-members root)
                     '("human" "lead@my-app" "owner-1@my-app" "owner-2@my-app"))))))

(ert-deftest crew-start-briefless-role-still-introduced ()
  (crew-main-test--with root
    (let ((ordo-crew-roles '(("review" :backend "claude"))))
      (let ((s (car (ordo-crew-start root '("review")))))
        (crew-test--turn s)
        (should (string-match-p "You are review@my-app" (car (crew-test--prompts s))))))))

(ert-deftest crew-start-profile-refuses-bad-briefs-and-names ()
  (crew-main-test--with root
    (let ((ordo-crew-roles
           (cons '("review" :backend "claude") ordo-crew-roles))
          (ordo-crew-profiles
           `(("briefless" :root ,root :members ((:role "review")))
             ("typo-home" :root ,root :members ((:role "gate" :brief "~/no-such-crew-brief-4c1e.md")))
             ("typo-abs" :root ,root :members ((:role "gate" :brief "/no/such/crew-brief.md")))
             ("twins" :root ,root :members ((:role "owner") (:role "owner"))))))
      (dolist (name '("briefless" "typo-home" "typo-abs" "twins"))
        (should-error (ordo-crew-start-profile name) :type 'user-error))
      (should (= (crew-test--starts) 0)))))

(ert-deftest crew-read-root-uses-the-running-crew-without-asking ()
  (crew-main-test--with root
    (ordo-crew-start root '("owner"))
    (cl-letf (((symbol-function 'read-directory-name) (lambda (&rest _) (error "Asked")))
              ((symbol-function 'completing-read) (lambda (&rest _) (error "Asked"))))
      (with-temp-buffer (should (equal (ordo-crew--read-root "Crew: ") root))))))

(ert-deftest crew-read-root-inside-a-member-uses-its-crew ()
  (crew-main-test--with root
    (let* ((other (let ((d (expand-file-name "other/" (make-temp-file "crew-o" t)))) (make-directory d t) d))
           (mine (car (ordo-crew-start root '("owner")))))
      (ordo-crew-start other '("owner"))
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) (error "Asked"))))
        (with-current-buffer (ordo-chat-open mine)
          (should (equal (ordo-crew--read-root "Crew: ") root))))
      (cl-letf (((symbol-function 'completing-read) (lambda (_p coll &rest _) (car (last coll)))))
        (with-temp-buffer (should (member (ordo-crew--read-root "Crew: ") (list root other))))))))

(ert-deftest crew-read-root-no-crew-asks-for-a-directory ()
  (crew-main-test--with root
    (cl-letf (((symbol-function 'read-directory-name) (lambda (&rest _) root)))
      (with-temp-buffer (should (equal (ordo-crew--read-root "Crew: ") root))))))

;;; Stopping a crew

(ert-deftest crew-stop-stops-every-member-of-an-idle-crew ()
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (let ((sessions (ordo-crew-start-profile "app")))
      (should (= (ordo-crew-stop root) 3))
      (should-not (ordo-crew--member-sessions root))
      (dolist (s sessions)
        (should (eq (ordo-session-status s) 'done))
        (should (ordo-test-backend-methods (ordo-session-backend s) 'stop))))))

(ert-deftest crew-stop-refuses-while-a-member-works-and-names-it ()
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (dolist (s (ordo-crew-start-profile "app"))
      (ordo-session-set-status s 'working))
    (let ((err (should-error (ordo-crew-stop root) :type 'user-error)))
      (should (string-match-p "gate@my-app is working" (cadr err))))
    (should (= (length (ordo-crew--member-sessions root)) 3))
    (should (= (ordo-crew-stop root t) 3))))

(ert-deftest crew-stop-refuses-while-an-item-is-active ()
  "Stopping a member mid-item loses the session that was doing it."
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (ordo-crew-start-profile "app")
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner-1@my-app")))
      (ordo-crew-queue-claim root "owner-1@my-app" id)
      (let ((err (should-error (ordo-crew-stop root) :type 'user-error)))
        (should (string-match-p (format "%s is ACTIVE for owner-1@my-app" id) (cadr err)))))))

(ert-deftest crew-restart-profile-stops-then-starts ()
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (ordo-crew-start-profile "app")
    (let ((before (ordo-crew--member-sessions root)))
      (ordo-crew-restart-profile "app")
      (let ((after (ordo-crew--member-sessions root)))
        (should (= (length after) 3))
        (should-not (seq-intersection before after))))))

;;; Creating an item from Emacs

(ert-deftest crew-new-uses-the-running-crew-without-asking-for-a-directory ()
  (crew-profile-test--with (root lane brief)
    (ignore lane brief)
    (ordo-crew-start-profile "app")
    (let ((default-directory lane) (asked nil))
      (cl-letf (((symbol-function 'read-directory-name) (lambda (&rest _) (setq asked t) lane))
                ((symbol-function 'completing-read) (lambda (_p coll &rest _) (car coll)))
                ((symbol-function 'read-string) (lambda (p &rest _) (if (string-prefix-p "Title" p) "T" ""))))
        (call-interactively #'ordo-crew-new))
      (should-not asked)
      (should (equal (plist-get (car (ordo-crew-queue-list root)) :title) "T")))))

;;; A member stopped by a usage limit

(defconst ordo-crew-test--limit-tail
  "\n╭─\n\n  ⚠ Error (-32603) ⚠\n\n  Internal error: You've hit your session limit · resets 5:50pm (America/New_York)\n\n   Details \n\n╰─\n\nClaude> "
  "The gate's buffer as it stood on 2026-10-01 after the limit.")

(ert-deftest ordo-crew-limit-reset-reads-the-error ()
  (let* ((now (encode-time (list 0 30 18 1 10 2026 nil -1 nil)))
         (reset (ordo-crew--limit-reset ordo-crew-test--limit-tail now)))
    (should reset)
    (should (equal (format-time-string "%H:%M" reset) "17:50"))
    (should (time-less-p reset now))))

(ert-deftest ordo-crew-limit-reset-reads-a-plain-tail ()
  (let ((now (encode-time (list 0 0 9 1 10 2026 nil -1 nil))))
    (should (equal (format-time-string
                    "%H:%M" (ordo-crew--limit-reset
                             "Not done.\n\nYou've hit your session limit · resets 1pm\n\nClaude> " now))
                   "13:00"))))

(ert-deftest ordo-crew-limit-reset-ignores-a-session-that-ran-since ()
  (should-not (ordo-crew--limit-reset
               (concat ordo-crew-test--limit-tail
                       "resume\n\nChecked the queue; three items are open and I am on the first.\n\nClaude> "))))

(ert-deftest ordo-crew-limit-reset-ignores-ordinary-output ()
  (should-not (ordo-crew--limit-reset "All done; the gate passed.\n\nClaude> ")))

(ert-deftest crew-a-limited-member-is-told-to-resume ()
  "The limit's error arrives as a notice; a later answer means it ran since."
  (crew-main-test--with root
    (let ((s (ordo-crew--start-member root "owner" :socket "/s")))
      (crew-test--ready s)
      (ordo-crew--heard "owner@my-app" root nil)
      (ordo-session-add-entry
       s '(:type notice :text "The prompt failed: You've hit your session limit · resets 1am"))
      ;; The notice named a clock time still ahead of it, and that time has
      ;; since passed: the window has closed, so recovery applies.
      (ordo-crew--put s :last-activity (time-subtract nil 7200))
      (cl-letf (((symbol-function 'ordo-crew--limit-reset)
                 (lambda (tail &optional _now)
                   (and (string-match-p "hit your session limit" tail) (time-subtract nil 60)))))
        (should-not (ordo-crew--limit-waiting s))
        (should (string-match-p "usage limit" (ordo-crew--member-stuck s)))
        (should (equal (ordo-crew--recover s) "told it to resume"))
        (should (string-match-p "has reset" (car (last (crew-test--prompts s)))))
        (ordo-session-add-entry s '(:type agent :text "Carrying on."))
        (crew-test--turn s)
        (should-not (ordo-crew--member-stuck s))))))

(ert-deftest ordo-crew-limit-waiting-is-the-next-day-when-the-notice-is-newer ()
  "A weekly limit's \"resets 12pm\" read in the evening is tomorrow's."
  (crew-main-test--with root
    (let* ((s (ordo-crew--start-member root "owner" :socket "/s"))
           (now (encode-time (list 0 0 20 1 10 2026 nil -1 nil))))
      (crew-test--ready s)
      (ordo-crew--heard "owner@my-app" root nil)
      (ordo-session-add-entry
       s '(:type notice
           :text "The prompt failed: You've hit your weekly limit · resets 12pm"))
      (ordo-crew--put s :last-activity now)
      (let ((reset (ordo-crew--limit-waiting s now)))
        (should reset)
        (should (equal (format-time-string "%F %H:%M" reset) "2026-10-02 12:00"))))))

(ert-deftest crew-member-status-is-limited-inside-the-window-and-stuck-after ()
  "Inside a usage limit the member is `limited'; after the reset, `stuck'."
  (crew-main-test--with root
    (let ((s (ordo-crew--start-member root "owner" :socket "/s")))
      (crew-test--ready s)
      (ordo-crew--heard "owner@my-app" root nil)
      (ordo-session-add-entry
       s '(:type notice :text "The prompt failed: You've hit your session limit · resets 1am"))
      ;; The reset is still to come: the window is open.
      (cl-letf (((symbol-function 'ordo-crew--limit-reset)
                 (lambda (tail &optional _now)
                   (and (string-match-p "hit your session limit" tail) (time-add nil 3600)))))
        (should (eq (ordo-crew-member-status "owner@my-app" root) 'limited)))
      ;; The notice's own reset is now behind us: recovery applies.
      (ordo-crew--put s :last-activity (time-subtract nil 7200))
      (cl-letf (((symbol-function 'ordo-crew--limit-reset)
                 (lambda (tail &optional _now)
                   (and (string-match-p "hit your session limit" tail) (time-subtract nil 3600)))))
        (should (eq (ordo-crew-member-status "owner@my-app" root) 'stuck))))))

(ert-deftest crew-member-stuck-is-nil-while-the-limit-window-is-open ()
  "Waiting is not stuck: nothing to recover while the clock runs down."
  (crew-main-test--with root
    (let ((s (ordo-crew--start-member root "owner" :socket "/s")))
      (crew-test--ready s)
      (ordo-crew--heard "owner@my-app" root nil)
      (ordo-session-add-entry
       s '(:type notice :text "The prompt failed: You've hit your session limit · resets 1am"))
      (cl-letf (((symbol-function 'ordo-crew--limit-reset)
                 (lambda (tail &optional _now)
                   (and (string-match-p "hit your session limit" tail) (time-add nil 3600)))))
        (should-not (ordo-crew--member-stuck s)))
      (ordo-crew--put s :last-activity (time-subtract nil 7200))
      (cl-letf (((symbol-function 'ordo-crew--limit-reset)
                 (lambda (tail &optional _now)
                   (and (string-match-p "hit your session limit" tail) (time-subtract nil 3600)))))
        (should (string-match-p "has since reset" (ordo-crew--member-stuck s)))))))

;;; A fresh context per item (2026-10-07)

(defmacro crew-fresh-test--with (root &rest body)
  "A crew at ROOT, for BODY."
  (declare (indent 1))
  `(crew-main-test--with ,root ,@body))

(defun crew-fresh-test--starts ()
  "How many sessions the stub has started."
  (crew-test--starts))

(defun crew-fresh-test--start (root &rest keys)
  "Start owner@my-app of ROOT with KEYS, ready and idle; return its session."
  (let ((s (apply #'ordo-crew--start-member root "owner" :socket "/s" keys)))
    (crew-test--ready s)
    s))

(ert-deftest crew-start-member-leaves-windows-alone ()
  "A member starts unseen: no window changes to show it."
  (crew-fresh-test--with root
    (let ((before (window-buffer)))
      (should (ordo-crew--start-member root "owner" :socket "/s"))
      (should (eq (window-buffer) before)))))

(ert-deftest crew-fresh-member-gets-a-new-session-after-closing-an-item ()
  (crew-fresh-test--with root
    (let ((old (crew-fresh-test--start root :fresh t)))
      (ordo-crew--put old :pending '("held nudge"))
      (ordo-crew--fresh-due "owner@my-app" root)
      (let ((new (ordo-crew--maybe-refresh old)))
        (should (eq (ordo-session-status old) 'done))
        (should (memq (ordo-session-status new) '(starting idle)))
        (should (eq new (ordo-crew-member-session "owner@my-app" root)))
        (should (= (crew-fresh-test--starts) 2))
        ;; Still fresh, not due, and the held nudge moved across.
        (should (plist-get (ordo-crew--get new :spec) :fresh))
        (should-not (ordo-crew--get new :refresh))
        (should (equal (ordo-crew--get new :pending) '("held nudge")))))))

(ert-deftest crew-fresh-waits-while-busy-and-stays-due ()
  (crew-fresh-test--with root
    (let ((old (crew-fresh-test--start root :fresh t)))
      (ordo-crew--fresh-due "owner@my-app" root)
      (ordo-session-set-status old 'working)
      (should-not (ordo-crew--maybe-refresh old))
      (should (eq (ordo-session-status old) 'working))
      (should (ordo-crew--get old :refresh))
      ;; The turn's end tries again, and nothing blocks it now.
      (ordo-session-turn-ended old "end_turn")
      (should (eq (ordo-session-status old) 'done))
      (should-not (eq old (ordo-crew-member-session "owner@my-app" root))))))

(ert-deftest crew-fresh-never-at-a-permission-prompt-or-with-a-draft ()
  (crew-main-test--with root
    (let ((old (crew-fresh-test--start root :fresh t)))
      (ordo-crew--fresh-due "owner@my-app" root)
      (with-current-buffer (ordo-chat-open old)
        (goto-char (point-max))
        (insert "half a thought"))
      (should (equal (ordo-crew--refresh-blocker old) "a draft in its input"))
      (with-current-buffer (ordo-chat-buffer old) (delete-region (- (point-max) 14) (point-max)))
      (ordo-session-request-permission old '(:request r :title "git push" :options nil))
      (should (equal (ordo-crew--refresh-blocker old) "at a permission prompt"))
      (should-not (ordo-crew--maybe-refresh old))
      (should (eq (ordo-session-status old) 'needs-you)))))

(ert-deftest crew-a-due-refresh-carries-held-nudges-into-the-new-session ()
  "New work then starts in a fresh context, not at the end of the old one."
  (crew-fresh-test--with root
    (let ((old (crew-fresh-test--start root :fresh t)))
      (ordo-session-set-status old 'working)
      (ordo-crew--put old :pending '("item b"))
      (ordo-crew--fresh-due "owner@my-app" root)
      (ordo-session-turn-ended old "end_turn")
      (should (eq (ordo-session-status old) 'done))
      (should (equal (ordo-crew--get (ordo-crew-member-session "owner@my-app" root) :pending)
                     '("item b")))
      (should-not (member "item b" (crew-test--all-prompts))))))

(ert-deftest crew-a-member-without-fresh-is-never-restarted ()
  (crew-fresh-test--with root
    (let ((old (crew-fresh-test--start root)))
      (ordo-crew--fresh-due "owner@my-app" root)
      (should-not (ordo-crew--get old :refresh))
      (should-not (ordo-crew--maybe-refresh old))
      (should (= (crew-fresh-test--starts) 1)))))

(ert-deftest crew-intro-carries-each-items-checkpoint ()
  (crew-main-test--with root
    (let ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (ordo-crew-queue-checkpoint root "owner@my-app" id "phase 2 | next: tests")
      (should (string-match-p (regexp-quote (format "%s (checkpoint: phase 2 | next: tests)" id))
                              (ordo-crew--intro "owner" "owner@my-app" root))))))

(ert-deftest crew-profile-fresh-per-item-member-overrides-profile ()
  (crew-fresh-test--with root
    (let ((ordo-crew-profiles
           `(("app" :root ,root :fresh-per-item t
              :members ((:role "owner" :name "owner-1")
                        (:role "check" :name "check-1" :fresh-per-item nil))))))
      ;; An idle fresh member starts asleep; one with work starts.
      (ordo-crew-queue-create root "human" :title "Work" :owner "owner-1@my-app")
      (ordo-crew-start-profile "app")
      (should (plist-get (ordo-crew--get (ordo-crew-member-session "owner-1@my-app" root) :spec)
                         :fresh))
      (should-not (plist-get (ordo-crew--get (ordo-crew-member-session "check-1@my-app" root) :spec)
                             :fresh)))))

;;; Steering and usage per item (2026-10-07)

(defmacro crew-steer-test--with (session &rest body)
  "A member SESSION mid-turn whose backend can steer, for BODY."
  (declare (indent 1))
  `(crew-main-test--with crew-steer-test--root
     (let ((,session (crew-fresh-test--start crew-steer-test--root)))
       (ordo-session-set-status ,session 'working)
       (setf (ordo-test-backend-can-steer (ordo-session-backend ,session)) t)
       ,@body)))

(defun crew-steer-test--said (session text)
  "Non-nil when TEXT reached SESSION's agent as a prompt or an accepted steer."
  (cl-find text (ordo-session-entries session)
           :key (lambda (e) (and (eq (plist-get e :type) 'user) (plist-get e :text)))
           :test #'equal))

(ert-deftest crew-urgent-text-is-steered-into-a-running-turn ()
  (crew-steer-test--with b
    (ordo-crew--deliver b "stop" t)
    (should (equal (ordo-test-backend-methods (ordo-session-backend b) 'steer)
                   (list (list b "stop"))))
    (should (crew-steer-test--said b "stop"))
    (should-not (ordo-crew--get b :pending))))

(ert-deftest crew-backstop-resumes-a-held-queue ()
  "R17: a member's queue held after a turn that stopped short does not
stall the crew; the watch backstop sends it without a person."
  (crew-steer-test--with b
    (setf (ordo-test-backend-can-steer (ordo-session-backend b)) nil)
    ;; Without the agent's steer the text is queued first and the turn cancelled.
    (ordo-crew--deliver b "stop" t)
    (should (equal (ordo-session-queue b) '("stop")))
    ;; The agent ended the turn on its own before the cancel landed.
    (ordo-session-turn-ended b "max_tokens")
    (should (ordo-session-queue-held-p b))
    (should-not (crew-steer-test--said b "stop"))
    (ordo-crew--deliver-stranded b)
    (should (crew-steer-test--said b "stop"))
    (should-not (ordo-session-queue b))
    (should (eq (ordo-session-status b) 'working))))

(ert-deftest crew-ordinary-text-still-waits-for-the-turn ()
  (crew-steer-test--with b
    (ordo-crew--deliver b "new item")
    (should-not (ordo-test-backend-methods (ordo-session-backend b) 'steer))
    (should-not (crew-steer-test--said b "new item"))
    (should (equal (ordo-crew--get b :pending) '("new item")))))

(ert-deftest crew-urgent-cancels-and-resends-when-it-cannot-steer ()
  "Without the agent's own steer, the turn is cancelled and the text goes first."
  (crew-steer-test--with b
    (let ((backend (ordo-session-backend b)))
      (setf (ordo-test-backend-can-steer backend) nil)
      (ordo-crew--deliver b "item a")
      (ordo-crew--deliver b "stop" t)
      ;; What it held goes with the urgent text, as one prompt.
      (should (= (length (ordo-test-backend-methods backend 'cancel)) 1))
      (should (string-match-p "\\`2 crew messages.*item a.*stop"
                              (replace-regexp-in-string
                               "\n" " " (car (ordo-session-queue b)))))
      (should-not (ordo-crew--get b :pending))
      ;; At a permission prompt it is held: no steer, no cancel.
      (ordo-session-request-permission b '(:request r :title "git push" :options nil))
      (ordo-crew--deliver b "stop again" t)
      (should (equal (ordo-crew--get b :pending) '("stop again")))
      (should (= (length (ordo-test-backend-methods backend 'cancel)) 1))
      (should (= (length (ordo-test-backend-methods backend 'steer)) 1)))))

(defun crew-urgent-test--create-at-permission (b)
  "Ask B for a permission, then create an urgent item for it; return its id."
  (ordo-session-request-permission b '(:request r :title "git push" :options nil))
  (alist-get 'id (ordo-crew--rpc-dispatch
                  "human" (ordo-crew--get b :root) "create"
                  '((title . "Stop X") (brief . "b") (owner . "owner@my-app") (urgent . t)))))

(ert-deftest crew-urgent-waits-at-permission ()
  "Steering a member at a permission prompt would deny the permission."
  (crew-steer-test--with b
    (let* ((backend (ordo-session-backend b))
           (id (crew-urgent-test--create-at-permission b)))
      (should (= (length (ordo-crew--get b :pending)) 1))
      (should (string-match-p (regexp-quote id) (car (ordo-crew--get b :pending))))
      (should-not (ordo-test-backend-methods backend 'steer))
      (should-not (ordo-test-backend-methods backend 'cancel))
      (should (eq (ordo-session-status b) 'needs-you))
      (ordo-session-answer b 'allow)
      (should (equal (ordo-test-backend-methods backend 'answer) (list (list b 'r 'allow))))
      (should (string-match-p (regexp-quote id)
                              (cadr (car (ordo-test-backend-methods backend 'steer)))))
      (should-not (ordo-test-backend-methods backend 'cancel))
      (should-not (ordo-crew--get b :pending)))))

(ert-deftest crew-urgent-waits-at-permission-when-it-cannot-steer ()
  "Once the prompt is answered, the turn is cancelled and the text goes first."
  (crew-steer-test--with b
    (let ((backend (ordo-session-backend b)))
      (setf (ordo-test-backend-can-steer backend) nil)
      (let ((id (crew-urgent-test--create-at-permission b)))
        (should (string-match-p (regexp-quote id) (car (ordo-crew--get b :pending))))
        (should-not (ordo-test-backend-methods backend 'steer))
        (should-not (ordo-test-backend-methods backend 'cancel))
        (ordo-session-answer b 'allow)
        ;; Answered first, then cancelled: the permission was allowed.
        (should (equal (ordo-test-backend-methods backend 'answer) (list (list b 'r 'allow))))
        (should (= (length (ordo-test-backend-methods backend 'cancel)) 1))
        (should (string-match-p (regexp-quote id) (car (ordo-session-queue b))))
        (should-not (ordo-crew--get b :pending))
        ;; The cancelled turn ends, and the text is the next prompt.
        (ordo-session-turn-ended b "cancelled")
        (should (string-match-p (regexp-quote id) (car (last (crew-test--prompts b)))))))))

(ert-deftest crew-urgent-while-starting-waits-behind-the-intro ()
  "The intro's send must not steer or cancel a turn it has not prompted."
  (crew-main-test--with root
    (let* ((s (car (ordo-crew-start root '("owner"))))
           (backend (ordo-session-backend s)))
      (ordo-crew--notify "owner@my-app" root "URGENT" t)
      (crew-test--turn s)
      (should (string-match-p "You are owner@my-app" (car (crew-test--prompts s))))
      (should-not (ordo-test-backend-methods backend 'cancel))
      (should-not (ordo-test-backend-methods backend 'steer))
      (should (equal (ordo-crew--get s :pending) '("URGENT")))
      (should-not (ordo-crew--get s :urgent))
      (crew-test--turn s)
      (should (equal (car (last (crew-test--prompts s))) "URGENT")))))

(ert-deftest crew-urgent-held-at-permission-goes-before-a-queued-prompt ()
  "A turn that ends unanswered sends the urgent text first, then the queue."
  (crew-steer-test--with b
    (let ((backend (ordo-session-backend b)))
      (setf (ordo-test-backend-can-steer backend) nil)
      (ordo-session-request-permission b '(:request r :title "git push" :options nil))
      (ordo-crew--deliver b "URGENT" t)
      (ordo-session-send b "HUMAN")
      (should (equal (ordo-session-queue b) '("HUMAN")))
      (ordo-session-turn-ended b "cancelled")
      (should (equal (car (last (crew-test--prompts b))) "URGENT"))
      (should (equal (ordo-session-queue b) '("HUMAN")))
      (should-not (ordo-test-backend-methods backend 'cancel))
      (should-not (ordo-crew--get b :pending))
      (ordo-session-turn-ended b "end_turn")
      (should (equal (last (crew-test--prompts b) 2) '("URGENT" "HUMAN"))))))

(ert-deftest crew-a-queued-human-prompt-goes-before-held-nudges ()
  "The crew's flush must not jump ahead of the session's own queue."
  (crew-main-test--with root
    (let ((s (crew-fresh-test--start root)))
      (ordo-session-set-status s 'working)
      (ordo-crew--notify "owner@my-app" root "nudge")
      (ordo-session-send s "human prompt")
      (should (equal (ordo-session-queue s) '("human prompt")))
      (ordo-session-turn-ended s "end_turn")
      (should (equal (car (last (crew-test--prompts s))) "human prompt"))
      (should (equal (ordo-crew--get s :pending) '("nudge")))
      (ordo-session-turn-ended s "end_turn")
      (should (equal (last (crew-test--prompts s) 2) '("human prompt" "nudge")))
      (should-not (ordo-crew--get s :pending)))))

(ert-deftest crew-dead-member-keeps-pending ()
  (crew-main-test--with root
    (let ((old (crew-fresh-test--start root)))
      (ordo-session-set-status old 'working)
      (ordo-crew--notify "owner@my-app" root "do not lose me")
      (ordo-session-set-status old 'failed)
      (should (eq (ordo-crew-member-status "owner@my-app" root) 'not-running))
      (should-not (ordo-crew-member-session "owner@my-app" root))
      (let ((new (car (ordo-crew-start root '("owner")))))
        (should new)
        (should-not (eq new old))
        (crew-test--ready new)
        (should (member "do not lose me" (crew-test--prompts new)))))))

(ert-deftest crew-session-member-names-a-crew-session-only ()
  (crew-main-test--with root
    (let ((s (crew-fresh-test--start root))
          (plain (ordo-session-create (make-ordo-test-backend) root "plain")))
      (should (equal (ordo-crew-session-member s) "owner@my-app"))
      (should-not (ordo-crew-session-member plain)))))

(ert-deftest crew-member-status-reads-the-session ()
  (crew-main-test--with root
    (should (eq (ordo-crew-member-status "owner@my-app" root) 'not-running))
    (let ((s (crew-fresh-test--start root)))
      (ordo-crew--heard "owner@my-app" root nil)
      (should (eq (ordo-crew-member-status "owner@my-app" root) 'idle))
      (ordo-session-set-status s 'working)
      (should (eq (ordo-crew-member-status "owner@my-app" root) 'working))
      (ordo-session-request-permission s '(:request r :title "t" :options nil))
      (should (eq (ordo-crew-member-status "owner@my-app" root) 'needs-you))
      (ordo-session-end s)
      (should (eq (ordo-crew-member-status "owner@my-app" root) 'not-running)))))

(ert-deftest crew-closing-an-item-records-what-the-session-spent-since-last-time ()
  (crew-fresh-test--with root
    (let ((member (ordo-crew--start-member root "owner" :socket "/s"))
          (a (ordo-crew-queue-create root "human" :title "A" :owner "owner@my-app"))
          (b (ordo-crew-queue-create root "human" :title "B" :owner "owner@my-app")))
      (setf (ordo-session-usage member)
            '(:sessionUpdate "usage_update" :used 46000 :size 200000
              :cost (:amount 1.5 :currency "USD")))
      (ordo-crew--item-closed "owner@my-app" root a)
      (setf (ordo-session-usage member)
            '(:sessionUpdate "usage_update" :used 52000 :size 200000
              :cost (:amount 2.25 :currency "USD")))
      (ordo-crew--item-closed "owner@my-app" root b)
      (should (= (plist-get (ordo-crew-queue-get root a) :cost) 1.5))
      (should (= (plist-get (ordo-crew-queue-get root b) :cost) 0.75)))))

(ert-deftest crew-closing-an-item-records-the-brief-and-model-that-did-it ()
  (crew-fresh-test--with root
    (let ((member (ordo-crew--start-member root "owner" :socket "/s"))
          (a (ordo-crew-queue-create root "human" :title "A" :owner "owner@my-app"))
          (b (ordo-crew-queue-create root "human" :title "B" :owner "owner@my-app")))
      (setf (ordo-session-model member) "opus")
      (ordo-crew--item-closed "owner@my-app" root a)
      (let ((item (ordo-crew-queue-get root a)))
        (should (equal (plist-get item :model) "opus"))
        (should (string-match-p "\\`[0-9a-f]\\{8\\}\\'" (plist-get item :brief-version))))
      ;; Another brief text, another fingerprint.
      (ordo-crew--put member :spec (plist-put (copy-sequence (ordo-crew--get member :spec))
                                             :brief "Other text."))
      (ordo-crew--item-closed "owner@my-app" root b)
      (should-not (equal (plist-get (ordo-crew-queue-get root a) :brief-version)
                         (plist-get (ordo-crew-queue-get root b) :brief-version))))))

;;; Heard from, acted on, and permissions logged

(defun crew-heard-test--start (root)
  "Start owner@my-app in ROOT's crew, past its intro's turn, and return it."
  (crew-fresh-test--start root))

(defun crew-heard-test--create (root title)
  "Create TITLE for owner@my-app as the MCP program would; return its id."
  (alist-get 'id (ordo-crew--rpc-dispatch
                  "human" root "create" `((title . ,title) (brief . "b") (owner . "owner@my-app")))))

(defun crew-heard-test--submitted (session)
  "SESSION's member submits input, as a prompt it sends would."
  (ordo-session-add-entry session '(:type user :text "input")))

(ert-deftest crew-a-member-whose-crew-tools-never-answer-is-stuck ()
  (crew-fresh-test--with root
    (let ((b (ordo-crew--start-member root "owner" :socket "/s")))
      (crew-test--turn b)
      (should-not (ordo-crew--member-stuck b))
      (crew-test--turn b)
      (should (string-match-p "crew tools never answered" (ordo-crew--member-stuck b)))
      (should (eq (ordo-crew-member-status "owner@my-app" root) 'stuck))
      (ordo-crew--heard "owner@my-app" root nil)
      (should-not (ordo-crew--member-stuck b)))))

(ert-deftest crew-a-member-that-leaves-new-work-untouched-is-stuck ()
  "Delivered is not acted on: only a crew_* call naming the item is."
  (crew-fresh-test--with root
    (let* ((b (crew-heard-test--start root))
           (id (crew-heard-test--create root "T")))
      (ordo-crew--heard "owner@my-app" root nil)
      (crew-test--turn b)
      (should-not (ordo-crew--member-stuck b))
      (crew-test--turn b)
      (should (string-match-p (format "has not touched item %s in 2 turns" (regexp-quote id))
                              (ordo-crew--member-stuck b)))
      (ordo-crew--heard "owner@my-app" root id)
      (should-not (ordo-crew--member-stuck b)))))

(ert-deftest crew-a-held-nudge-is-not-counted-until-it-is-submitted ()
  (crew-fresh-test--with root
    (let ((b (crew-heard-test--start root)) id)
      (ordo-session-set-status b 'working)
      (setq id (crew-heard-test--create root "T"))
      (ordo-crew--turn-ended b)
      (ordo-crew--turn-ended b)
      (should (equal (ordo-crew--get b :expected) (list (cons id nil))))
      (crew-heard-test--submitted b)
      (ordo-crew--turn-ended b)
      (should (equal (ordo-crew--get b :expected) (list (cons id 1)))))))

(ert-deftest crew-untouched-work-is-not-stuck-while-another-item-is-active ()
  "An owner working A through several turns may leave B for later."
  (crew-fresh-test--with root
    (let* ((b (crew-heard-test--start root))
           (a (ordo-crew-queue-create root "human" :title "A" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" a)
      (crew-heard-test--create root "B")
      (ordo-crew--heard "owner@my-app" root nil)
      (crew-test--turn b)
      (crew-test--turn b)
      (should-not (ordo-crew--member-stuck b))
      (ordo-crew-queue-done root "owner@my-app" a "done")
      (should (string-match-p "has not touched" (ordo-crew--member-stuck b))))))

(ert-deftest crew-an-expected-item-that-closed-is-forgotten ()
  (crew-fresh-test--with root
    (let* ((b (crew-heard-test--start root))
           (id (crew-heard-test--create root "T")))
      (ordo-crew--heard "owner@my-app" root nil)
      (crew-test--turn b)
      (crew-test--turn b)
      (ordo-crew-queue-done root "human" id "not needed" t)
      (should-not (ordo-crew--member-stuck b))
      (should (null (ordo-crew--get b :expected))))))

(ert-deftest crew-ack-turns-nil-never-checks ()
  (crew-fresh-test--with root
    (let* ((ordo-crew-ack-turns nil)
           (b (crew-heard-test--start root)))
      (crew-heard-test--create root "T")
      (ordo-crew--heard "owner@my-app" root nil)
      (dotimes (_ 5) (crew-test--turn b))
      (should-not (ordo-crew--member-stuck b)))))

(ert-deftest crew-a-decision-is-expected-to-be-acted-on ()
  (crew-fresh-test--with root
    (let* ((b (crew-heard-test--start root))
           (id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-park root "owner@my-app" id "Which? (1) a; (2) b")
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "(1) a")))
        (ordo-crew-decide-item root id))
      (should (assoc id (ordo-crew--get b :expected))))))

(ert-deftest crew-decide-never-opens-remote-evidence ()
  "The agent wrote the evidence path; a stand-in handler plays the remote method."
  (crew-fresh-test--with root
    (let* ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app"
                                       :evidence "/crewremote:h:/etc/shadow"))
           (touched nil)
           (file-name-handler-alist
            (list (cons "\\`/crewremote:"
                        (lambda (op &rest args)
                          (if (eq op 'file-remote-p)
                              "/crewremote:h:"
                            (push op touched)
                            (let ((file-name-handler-alist nil)) (apply op args))))))))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-park root "owner@my-app" id "Which? (1) a; (2) b")
      (cl-letf* ((visit (symbol-function 'find-file-noselect))
                 ((symbol-function 'completing-read) (lambda (&rest _) "(1) a"))
                 ((symbol-function 'find-file-noselect)
                  (lambda (file &rest args)
                    (if (string-prefix-p "/crewremote:" file)
                        (ert-fail (format "opened %s" file))
                      (apply visit file args)))))
        (ordo-crew-decide-item root id))
      (should-not touched)
      (should (equal (plist-get (ordo-crew-queue-get root id) :state) "ACTIVE")))))

(ert-deftest crew-decide-never-opens-evidence-that-expands-to-a-remote-path ()
  "The remote part can sit behind `..', in an absolute path or a relative one."
  (dolist (evidence (list (concat (apply #'concat (make-list 40 "../"))
                                  "crewremote:h:/etc/shadow")
                          "/foo/../crewremote:h:/etc/shadow"))
    (crew-fresh-test--with root
      (let* ((id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app"
                                         :evidence evidence))
             (touched nil)
             (file-name-handler-alist
              (list (cons "\\`/crewremote:"
                          (lambda (op &rest args)
                            (if (eq op 'file-remote-p)
                                "/crewremote:h:"
                              (push op touched)
                              (let ((file-name-handler-alist nil)) (apply op args))))))))
        (ordo-crew-queue-claim root "owner@my-app" id)
        (ordo-crew-queue-park root "owner@my-app" id "Which? (1) a; (2) b")
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "(1) a")))
          (ordo-crew-decide-item root id))
        (should-not touched)))))

(ert-deftest crew-decide-opens-evidence-without-its-local-variables ()
  "The agent wrote the evidence file too, so nothing in it sets a variable."
  (crew-fresh-test--with root
    (let* ((evidence (expand-file-name "evidence.txt" root))
           (id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app"
                                       :evidence "evidence.txt")))
      (with-temp-file evidence (insert "-*- fill-column: 33 -*-\nThe evidence.\n"))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (ordo-crew-queue-park root "owner@my-app" id "Which? (1) a; (2) b")
      (unwind-protect
          (progn
            (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "(1) a")))
              (ordo-crew-decide-item root id))
            (let ((buffer (get-file-buffer evidence)))
              (should buffer)
              (should-not (= (buffer-local-value 'fill-column buffer) 33))))
        (when-let* ((buffer (get-file-buffer evidence))) (kill-buffer buffer))))))

(defun crew-heard-test--permission (b title answer)
  "Ask B's human for permission to run TITLE, and answer ANSWER.
ANSWER `cancelled' ends the turn with the request unanswered."
  (ordo-session-set-status b 'working)
  (ordo-session-request-permission b (list :request title :title title :options nil))
  (if (eq answer 'cancelled)
      (ordo-session-turn-ended b "cancelled")
    (ordo-session-answer b answer)))

(ert-deftest crew-an-answered-permission-is-logged-on-the-working-item ()
  (crew-fresh-test--with root
    (let* ((b (crew-heard-test--start root))
           (id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app")))
      (ordo-crew-queue-claim root "owner@my-app" id)
      (crew-heard-test--permission b "git push" 'allow)
      (crew-heard-test--permission b "execute" 'cancelled)
      (let ((log (plist-get (ordo-crew-queue-get root id) :log)))
        (should (seq-find (lambda (l) (string-match-p "permission for owner@my-app: git push -> allow" l)) log))
        (should (seq-find (lambda (l) (string-match-p "permission for owner@my-app: execute -> cancelled" l)) log))))))

(ert-deftest crew-a-permission-with-no-active-item-or-turned-off-is-not-logged ()
  (crew-fresh-test--with root
    (let* ((b (crew-heard-test--start root))
           (id (ordo-crew-queue-create root "human" :title "T" :owner "owner@my-app"))
           (before (length (plist-get (ordo-crew-queue-get root id) :log))))
      ;; Still PENDING: nothing is being worked on.
      (crew-heard-test--permission b "tc1" 'allow)
      (ordo-crew-queue-claim root "owner@my-app" id)
      (let ((ordo-crew-log-permissions nil))
        (crew-heard-test--permission b "tc1" 'allow))
      (should-not (seq-find (lambda (l) (string-match-p "permission" l))
                            (plist-get (ordo-crew-queue-get root id) :log)))
      (should (= (1+ before) (length (plist-get (ordo-crew-queue-get root id) :log)))))))

;;; Reloading, and the session's private fields

(ert-deftest crew-reload-keeps-members ()
  (let ((table ordo-crew--members))
    (load "ordo-crew" nil t)
    (should (eq table ordo-crew--members))
    (should (= 1 (cl-count #'ordo-crew--on-event ordo-session-events-functions)))))

(ert-deftest crew-never-reads-private-session-fields ()
  (with-temp-buffer
    (insert-file-contents (expand-file-name "ordo-crew.el" crew-test-root))
    (should-not (re-search-forward "ordo-\\(session\\|acp\\|chat\\)--" nil t))))

;;; Review of 2026-12-07

(ert-deftest crew-a-refusal-offers-only-what-the-queue-can-do ()
  "\"Proceed in the dirty tree\" was offered, and nothing implemented it."
  (should (equal (ordo-crew--options
                  (ordo-crew--claim-question "c-1" "the working tree has uncommitted changes"))
                 '("1 — the workspace will be put back on the item's base, then re-claim"
                   "2 — cancel this item?"))))

(ert-deftest crew-decide-prompt-shows-evidence-that-is-text ()
  "A refused claim's evidence is the refusal, not a file to open."
  (let ((prompt (ordo-crew--decide-prompt "/x/my-app/" '(:title "T" :id "c-1")
                                          "Which? (1) a; (2) b" '("1 — a" "2 — b")
                                          "Claim refused: the working tree is dirty")))
    (should (string-match-p "Evidence: Claim refused: the working tree is dirty" prompt)))
  (should-not (string-match-p "Evidence"
                              (ordo-crew--decide-prompt "/x/my-app/" '(:title "T" :id "c-1")
                                                        "Which?" nil))))

(ert-deftest crew-a-members-directory-comes-from-its-profile ()
  "The claim's git checks run where the member works, started or not."
  (let ((ordo-crew-profiles '(("p" :root "/x/my-app/"
                               :members ((:role "lead")
                                         (:role "owner" :name "owner-1"
                                          :directory "/x/lane-1/"))))))
    (should (equal (ordo-crew--member-directory "owner-1@my-app" "/x/my-app/") "/x/lane-1/"))
    (should-not (ordo-crew--member-directory "lead@my-app" "/x/my-app/"))
    (should (equal (ordo-crew--workdir "/x/my-app/" "owner-1@my-app") "/x/lane-1/"))
    (should (equal (ordo-crew--workdir "/x/my-app/" "lead@my-app") "/x/my-app/"))))

;;;; The rule ledger

(defun crew-test--brief-rule-labels (&optional briefs)
  "Every rule label in the generic briefs: all-caps words before a colon or stop.
BRIEFS, when non-nil, names the briefs to read instead, without \".md\"."
  (let ((case-fold-search nil) labels)
    (dolist (role (or briefs '("owner" "check" "check-gated" "lead" "protocol")))
      (with-temp-buffer
        (insert-file-contents
         (expand-file-name (format "crew/briefs/%s.md" role) ordo-crew--package-dir))
        (goto-char (point-min))
        (while (re-search-forward "^\\(?:- \\)?\\([A-Z][A-Z' ,/-]*[A-Z]\\)[.:]" nil t)
          (push (match-string 1) labels))))
    (delete-dups (nreverse labels))))

;; The gated checker brief

(ert-deftest crew-a-gated-checker-reads-and-does-not-re-run ()
  (let ((root (make-temp-file "crew-gated" t)))
    (let ((ordo-crew-profiles
           `(("my-app" :root ,root :check ("sh" "check.sh") :members ((:role "owner") (:role "check"))))))
      (should (string-match-p "READ, DON'T RE-RUN" (ordo-crew--intro "check" "check@my-app" root)))
      (should-not (string-match-p "READ, DON'T RE-RUN" (ordo-crew--intro "owner" "owner@my-app" root))))
    (let ((ordo-crew-profiles nil))
      (should-not (string-match-p "READ, DON'T RE-RUN" (ordo-crew--intro "check" "check@my-app" root)))
      (should (string-match-p "Run the tests yourself" (ordo-crew--intro "check" "check@my-app" root))))))

(ert-deftest crew-the-gated-brief-has-its-own-fingerprint ()
  (let ((root (make-temp-file "crew-gated" t)))
    (should-not (equal (let ((ordo-crew-profiles
                              `(("my-app" :root ,root :check ("sh" "check.sh")
                                 :members ((:role "check"))))))
                         (ordo-crew--brief-fingerprint '(:role "check") root))
                       (let ((ordo-crew-profiles nil))
                         (ordo-crew--brief-fingerprint '(:role "check") root))))))

(ert-deftest crew-every-brief-rule-has-a-ledger-row ()
  (let* ((file (expand-file-name "crew/briefs/HISTORY.md" ordo-crew--package-dir))
         (ledger (and (file-readable-p file)
                      (with-temp-buffer (insert-file-contents file) (buffer-string))))
         (missing (cl-remove-if
                   (lambda (label)
                     (and ledger
                          (string-match-p (concat "^| " (regexp-quote label) "\\b") ledger)))
                   (crew-test--brief-rule-labels))))
    (should (crew-test--brief-rule-labels))
    (should-not missing)))

(ert-deftest crew-every-kind-brief-rule-has-a-ledger-row ()
  "A kind brief's rule needs a row that names that brief, as (kinds/NAME)."
  (let* ((file (expand-file-name "crew/briefs/HISTORY.md" ordo-crew--package-dir))
         (ledger (with-temp-buffer (insert-file-contents file) (buffer-string))))
    (dolist (kind '("build" "review" "review-gated" "fix" "rules"))
      (let ((labels (crew-test--brief-rule-labels (list (concat "kinds/" kind)))))
        (should labels)
        (dolist (label labels)
          (should (string-match-p
                   (format "^| %s (\\(?:kinds/[a-z]+, \\)*kinds/%s[,)]"
                           (regexp-quote label) kind)
                   ledger)))))))

(ert-deftest crew-kind-briefs-carry-the-pool-rules ()
  (dolist (kind ordo-crew-shipped-kinds)
    (let ((brief (ordo-crew--text (plist-get (cdr kind) :brief))))
      (should (string-match-p "^- NOTES FIRST: call crew_show" brief))
      (should (string-match-p "^- COMMIT BEFORE YOU LEAVE:" brief))
      (should-not (string-match-p "git checkout" brief))
      (should (eq (and (string-match-p "^- YOUR DIRECTORY:" brief) t)
                  (not (equal (car kind) "rules"))))
      (pcase (car kind)
        ("build" (should (string-match-p "detached HEAD at the[ \n]+item's base" brief)))
        ((or "review" "fix")
         (should (string-match-p "already on the item's branch" brief))))
      ;; An item that is already ACTIVE is continued without a claim.
      (should (string-match-p "claim it (crew_claim) if it is PENDING" brief))
      (should-not (string-match-p "Claim the item (crew_claim) before" brief))
      (should-not (string-match-p "READ, DON'T RE-RUN" brief))
      (unless (equal (car kind) "rules")
        (should (string-match-p "`to: pool`[ \n]+and `kind: \\(?:review\\|fix\\)`" brief)))
      ;; A kind brief never tells a worker to name a member.
      (should-not (string-match-p "member name from the crew's profile" brief)))))

;;;; The pool in a profile

(ert-deftest crew-a-pool-of-three-yields-three-slots ()
  (crew-main-test--with root
    (let* ((base (file-name-as-directory (make-temp-file "crew-pool" t)))
           (format-string (concat base "wt-%d/"))
           (ordo-crew-profiles
            `(("p" :root ,root
               :pool (:size 3 :directory ,format-string
                            :claude-settings (:autoMemoryEnabled :false))))))
      (dotimes (n 3)
        (make-directory (format format-string (1+ n)))
        (crew-test--git (format format-string (1+ n)) "init" "-q"))
      (should (equal (mapcar (lambda (spec) (plist-get spec :name))
                             (ordo-crew--slot-specs root))
                     '("w-1" "w-2" "w-3")))
      (should (equal (mapcar (lambda (spec) (plist-get spec :directory))
                             (ordo-crew--slot-specs root))
                     (list (concat base "wt-1/") (concat base "wt-2/") (concat base "wt-3/"))))
      (should (equal (plist-get (car (ordo-crew--slot-specs root)) :claude-settings)
                     '(:autoMemoryEnabled :false)))
      (should (equal (ordo-crew-members root)
                     (list "human" (ordo-crew-member-name "w-1" root)
                           (ordo-crew-member-name "w-2" root)
                           (ordo-crew-member-name "w-3" root))))
      (should (equal (ordo-crew--member-directory (ordo-crew-member-name "w-2" root) root)
                     (concat base "wt-2/")))
      ;; Starting the profile starts no slot: assignment does that.
      (should-not (ordo-crew-start-profile "p"))
      (should (= (crew-test--starts) 0)))))

(ert-deftest crew-named-members-and-a-pool-share-a-profile ()
  (crew-main-test--with root
    (let* ((base (file-name-as-directory (make-temp-file "crew-pool" t)))
           (ordo-crew-roles '(("owner" :brief "b" :backend "claude")))
           (ordo-crew-profiles
            `(("p" :root ,root :members ((:role "owner"))
               :pool (:size 1 :directory ,(concat base "wt-%d/"))))))
      (make-directory (concat base "wt-1/"))
      (crew-test--git (concat base "wt-1/") "init" "-q")
      (should (equal (ordo-crew-members root)
                     (list "human" (ordo-crew-member-name "owner" root)
                           (ordo-crew-member-name "w-1" root))))
      (should (= (length (ordo-crew-start-profile "p")) 1)))))

(ert-deftest crew-a-pool-profile-is-checked-before-anything-starts ()
  (crew-main-test--with root
    (let* ((base (file-name-as-directory (make-temp-file "crew-pool" t)))
           (dirs (concat base "wt-%d/"))
           (ordo-crew-roles '(("owner" :brief "b" :backend "claude")))
           ;; One root per profile: a pool belongs to its root.
           (cases
            `(("slot-name" "member w-2 cannot have a slot's name"
               :members ((:role "owner" :name "w-2"))
               :pool (:size 2 :directory ,dirs))
              ("no-size" ":pool needs a :size of 1 or more"
               :members ((:role "owner"))
               :pool (:directory ,dirs))
              ("no-format" ":pool needs a :directory format string"
               :members ((:role "owner"))
               :pool (:size 2))
              ("one-directory" "must take the slot number"
               :members ((:role "owner"))
               :pool (:size 2 :directory ,base))
              ("no-directory" ,(concat "Crew slot w-3: no directory "
                                       (regexp-quote (format dirs 3)))
               :members ((:role "owner"))
               :pool (:size 3 :directory ,dirs))
              ("bad-brief" "Crew kind docs has no readable brief file at /nonexistent/docs.md"
               :members ((:role "owner"))
               :pool (:size 2 :directory ,dirs)
               :kinds (("docs" :brief "/nonexistent/docs.md")))
              ("kind-role" "Crew kind owner has the name of a member role (lead, owner)"
               :members ((:role "owner"))
               :pool (:size 2 :directory ,dirs)
               :kinds (("owner" :brief "b")))
              ("kind-lead" "Crew kind lead has the name of a member role (lead, owner)"
               :members ((:role "owner"))
               :pool (:size 2 :directory ,dirs)
               :kinds (("lead" :brief "b")))
              ;; wt-1 exists and is a plain directory.
              ("plain" ,(format "Crew slot w-1: its directory %s is not a git worktree of its own\\'"
                                (regexp-quote (format dirs 1)))
               :members ((:role "owner"))
               :pool (:size 2 :directory ,dirs))))
           (ordo-crew-profiles
            (mapcar (lambda (case)
                      `(,(car case)
                        :root ,(file-name-as-directory
                                (expand-file-name (car case) root))
                        ,@(cddr case)))
                    cases)))
      (make-directory (format dirs 1))
      (make-directory (format dirs 2))
      (dolist (case cases)
        (make-directory (expand-file-name (car case) root))
        (let ((err (should-error (ordo-crew-start-profile (car case)) :type 'user-error)))
          (should (string-match-p (cadr case) (cadr err))))
        ;; A pool that cannot be used never signals from the member list.
        (should (ordo-crew-members (expand-file-name (car case) root))))
      (should-not (ordo-crew--slot-specs (expand-file-name "no-size" root)))
      (should-not (ordo-crew--slot-specs (expand-file-name "no-format" root)))
      (should (= (crew-test--starts) 0)))))

(ert-deftest crew-a-pool-root-is-checked-across-its-profiles ()
  "The pool belongs to the root, so every profile for the root is checked."
  (crew-main-test--with root
    (let* ((base (file-name-as-directory (make-temp-file "crew-pool" t)))
           (dirs (concat base "wt-%d/"))
           (ordo-crew-roles '(("owner" :brief "b" :backend "claude")))
           (ordo-crew-profiles
            `(("pool" :root ,root :pool (:size 1 :directory ,dirs))
              ("lanes" :root ,root :members ((:role "owner" :name "w-1"))))))
      (make-directory (format dirs 1))
      (dolist (name '("pool" "lanes"))
        (let ((err (should-error (ordo-crew-start-profile name) :type 'user-error)))
          (should (string-match-p "Crew profile lanes: .* member w-1 cannot have a slot's name"
                                  (cadr err)))))
      ;; A kind brief that cannot be read in the other profile refuses both.
      (setq ordo-crew-profiles
            `(("pool" :root ,root :pool (:size 1 :directory ,dirs))
              ("lanes" :root ,root :members ((:role "owner"))
               :kinds (("docs" :brief "/nonexistent/docs.md")))))
      (dolist (name '("pool" "lanes"))
        (let ((err (should-error (ordo-crew-start-profile name) :type 'user-error)))
          (should (string-match-p "Crew kind docs has no readable brief" (cadr err)))))
      (should (= (crew-test--starts) 0)))))

(ert-deftest crew-a-gated-pool-reviewer-reads-and-does-not-re-run ()
  (crew-main-test--with root
    (let ((ordo-crew-profiles
           `(("p" :root ,root :check ("sh" "check.sh")
              :pool (:size 1 :directory "/tmp/wt-%d/")))))
      (should (string-match-p "READ, DON'T RE-RUN" (ordo-crew-kind-brief root "review")))
      (should-not (string-match-p "READ, DON'T RE-RUN" (ordo-crew-kind-brief root "build")))
      (should-not (string-match-p "READ, DON'T RE-RUN" (ordo-crew-kind-brief root "fix"))))
    (let ((ordo-crew-profiles
           `(("p" :root ,root :pool (:size 1 :directory "/tmp/wt-%d/")
              :kinds (("docs" :brief "Write the docs."))))))
      (should-not (string-match-p "READ, DON'T RE-RUN" (ordo-crew-kind-brief root "review")))
      (should (string-match-p "Run the tests yourself" (ordo-crew-kind-brief root "review")))
      ;; A brief given as text is returned as it is.
      (should (equal (ordo-crew-kind-brief root "docs") "Write the docs."))
      (should-error (ordo-crew-kind-brief root "deploy") :type 'ordo-crew-error))))

(ert-deftest crew-a-profile-kind-overrides-a-shipped-one ()
  (crew-main-test--with root
    (let ((ordo-crew-profiles
           `(("p" :root ,root :pool (:size 1 :directory "/tmp/wt-%d/")
              :kinds (("review" :model "opus")
                      ("docs" :brief "Write the docs." :backend "claude" :model "haiku"))))))
      (should (equal (ordo-crew-kind-names root) '("build" "review" "fix" "rules" "docs")))
      (should (equal (plist-get (ordo-crew-kind root "review") :model) "opus"))
      ;; The keys the entry does not set stay the shipped ones.
      (should (equal (plist-get (ordo-crew-kind root "review") :backend) "claude"))
      (should (string-suffix-p "crew/briefs/kinds/review.md"
                               (plist-get (ordo-crew-kind root "review") :brief)))
      (should (equal (plist-get (ordo-crew-kind root "docs") :model) "haiku"))
      ;; The shipped data is not changed by a profile.
      (should (equal (plist-get (cdr (assoc "review" ordo-crew-shipped-kinds)) :model)
                     "sonnet")))))

(ert-deftest crew-the-shipped-kinds-have-their-models-and-briefs ()
  (crew-main-test--with root
    (let ((ordo-crew-profiles `(("p" :root ,root :pool (:size 1 :directory "/tmp/wt-%d/")))))
      (should (equal (mapcar (lambda (kind) (list (car kind) (plist-get (cdr kind) :backend)
                                                  (plist-get (cdr kind) :model)))
                             (ordo-crew-kinds root))
                     '(("build" "claude" "opus") ("review" "claude" "sonnet")
                       ("fix" "claude" "opus") ("rules" "claude" "sonnet"))))
      (dolist (kind (ordo-crew-kinds root))
        (should (file-readable-p (plist-get (cdr kind) :brief)))))))

(ert-deftest crew-an-undeclared-kind-fails-with-the-declared-list ()
  (crew-main-test--with root
    (let ((ordo-crew-profiles `(("p" :root ,root :pool (:size 1 :directory "/tmp/wt-%d/")))))
      (let ((err (should-error (ordo-crew-kind root "deploy") :type 'ordo-crew-error)))
        (should (string-match-p "deploy is not a kind of this crew" (cadr err)))
        (should (string-match-p "kinds: build, review, fix, rules" (cadr err)))))))

(ert-deftest crew-the-tools-read-the-kinds-of-the-profile ()
  (crew-main-test--with root
    (let ((ordo-crew-profiles
           `(("p" :root ,root :pool (:size 2 :directory "/tmp/wt-%d/")
              :kinds (("docs" :brief "Write the docs."))))))
      (should (eq ordo-crew-rpc-kinds-function #'ordo-crew-kind-names))
      (let ((id (alist-get 'id (ordo-crew--rpc-dispatch
                                "lead" root "create"
                                '((title . "T") (brief . "b") (owner . "pool")
                                  (kind . "docs"))))))
        (should (ordo-crew-waiting-pool-item-p (ordo-crew-queue-get root id))))
      (let ((err (should-error (ordo-crew--rpc-dispatch
                                "lead" root "create"
                                `((title . "T") (brief . "b")
                                  (owner . ,(ordo-crew-member-name "w-2" root))))
                               :type 'ordo-crew-error)))
        (should (string-match-p "use pool with a kind" (cadr err))))
      (should (= (length (ordo-crew-queue-list root)) 1)))))

(ert-deftest crew-a-profile-without-a-pool-parses-as-it-did ()
  (crew-main-test--with root
    (let* ((ordo-crew-roles '(("owner" :brief "b" :backend "claude")
                              ("check" :brief "b" :backend "claude")))
           (ordo-crew-profiles
            `(("p" :root ,root :kinds (("review" :model "opus"))
               :members ((:role "owner" :name "w-1") (:role "check"))))))
      (should-not (ordo-crew--pool root))
      (should-not (ordo-crew--slot-specs root))
      (should-not (ordo-crew-kinds root))
      (should-not (ordo-crew--pool-refusal root))
      (should (equal (ordo-crew-members root)
                     (list "human" (ordo-crew-member-name "w-1" root)
                           (ordo-crew-member-name "check" root))))
      ;; Without a pool a member may have a name of a slot's form.
      (should (= (length (ordo-crew-start-profile "p")) 2)))))

;;;; Lean Claude settings for members

(defun crew-test--settings-file (dir)
  (expand-file-name ".claude/settings.local.json" dir))

(defun crew-test--read-json (file)
  (with-temp-buffer
    (insert-file-contents file)
    (json-parse-buffer :object-type 'plist :false-object :false :null-object :null)))

(ert-deftest crew-claude-settings-merge-keeps-permissions ()
  (let* ((dir (file-name-as-directory (make-temp-file "crew-wt" t)))
         (file (crew-test--settings-file dir)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file
      (insert "{\"permissions\":{\"allow\":[\"Bash(ls)\"]},\"autoMemoryEnabled\":true}"))
    (should (eq (ordo-crew--write-claude-settings dir "/elsewhere/" '(:autoMemoryEnabled :false))
                'written))
    (let ((json (crew-test--read-json file)))
      (should (equal (plist-get json :permissions) '(:allow ["Bash(ls)"])))
      (should (eq (plist-get json :autoMemoryEnabled) :false)))))

(ert-deftest crew-claude-settings-never-touch-the-root ()
  (let ((dir (file-name-as-directory (make-temp-file "crew-root" t))))
    (should (eq (ordo-crew--write-claude-settings dir dir '(:autoMemoryEnabled :false))
                'skipped-root))
    (should-not (file-exists-p (crew-test--settings-file dir)))))

(ert-deftest crew-claude-settings-malformed-file-is-left-alone ()
  (let* ((dir (file-name-as-directory (make-temp-file "crew-wt" t)))
         (file (crew-test--settings-file dir)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file (insert "{not json"))
    (should (eq (ordo-crew--write-claude-settings dir "/elsewhere/" '(:autoMemoryEnabled :false))
                'skipped-malformed))
    (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string)) "{not json"))))

(ert-deftest crew-claude-settings-creates-the-file ()
  (let ((dir (file-name-as-directory (make-temp-file "crew-wt" t))))
    (should (eq (ordo-crew--write-claude-settings
                 dir "/elsewhere/" '(:enabledPlugins (:superpowers@claude-plugins-official :false)))
                'written))
    (should (equal (crew-test--read-json (crew-test--settings-file dir))
                   '(:enabledPlugins (:superpowers@claude-plugins-official :false))))))

(ert-deftest crew-claude-settings-nil-writes-nothing ()
  (let ((dir (file-name-as-directory (make-temp-file "crew-wt" t))))
    (should-not (ordo-crew--write-claude-settings dir "/elsewhere/" nil))
    (should-not (file-exists-p (crew-test--settings-file dir)))))

(ert-deftest crew-a-claude-member-gets-its-settings-at-start ()
  (crew-main-test--with root
    (let* ((wt (file-name-as-directory (make-temp-file "crew-wt" t)))
           (ordo-crew-roles `(("owner" :brief "b" :backend "claude"
                               :claude-settings (:autoMemoryEnabled :false)))))
      (ordo-crew--start-member root "owner" :directory wt)
      (should (eq (plist-get (crew-test--read-json (crew-test--settings-file wt))
                             :autoMemoryEnabled)
                  :false)))))

(ert-deftest crew-a-member-setting-wins-over-the-role ()
  (crew-main-test--with root
    (let* ((wt (file-name-as-directory (make-temp-file "crew-wt" t)))
           (ordo-crew-roles `(("owner" :brief "b" :backend "claude"
                               :claude-settings (:autoMemoryEnabled :false)))))
      (ordo-crew--start-member root "owner" :directory wt
                               :claude-settings '(:autoMemoryEnabled t))
      (should (eq (plist-get (crew-test--read-json (crew-test--settings-file wt))
                             :autoMemoryEnabled)
                  t)))))

(ert-deftest crew-an-openrouter-member-gets-no-settings ()
  (crew-main-test--with root
    (let* ((wt (file-name-as-directory (make-temp-file "crew-wt" t)))
           (ordo-crew-roles `(("owner" :brief "b" :backend "openrouter"
                               :claude-settings (:autoMemoryEnabled :false)))))
      (ordo-crew--start-member root "owner" :directory wt)
      (should-not (file-exists-p (crew-test--settings-file wt))))))

(ert-deftest crew-a-member-model-overrides-its-role ()
  (crew-main-test--with root
    (let* ((ordo-crew-roles '(("check" :brief "b" :backend "claude")))
           (ordo-crew-profiles
            `(("p" :root ,root
               :members ((:role "check" :name "check-1" :model "sonnet")
                         (:role "check" :name "check-2"))))))
      (let ((sessions (ordo-crew-start-profile "p")))
        (should (equal (ordo-session-model (nth 0 sessions)) "sonnet"))
        (should-not (ordo-session-model (nth 1 sessions)))
        ;; The spec keeps the model, which is what a fresh-per-item restart reads.
        (should (equal (plist-get (ordo-crew--get (nth 0 sessions) :spec) :model)
                       "sonnet"))))))

(ert-deftest crew-a-member-backend-overrides-its-role ()
  (crew-main-test--with root
    (let* ((wt (file-name-as-directory (make-temp-file "crew-wt" t)))
           (made nil)
           (ordo-crew-roles `(("owner" :brief "b" :backend "openrouter"
                               :claude-settings (:autoMemoryEnabled :false)))))
      (cl-letf (((symbol-function 'ordo-session-make-backend)
                 (lambda (name) (push name made) (make-ordo-test-backend))))
        (ordo-crew--start-member root "owner" :directory wt :backend "claude")
        (should (equal made '("claude")))
        (should (eq (plist-get (crew-test--read-json (crew-test--settings-file wt))
                               :autoMemoryEnabled)
                    :false))))))

;;;; The weekly rule review

(defconst crew-test--week-50 (encode-time '(0 0 12 9 12 2026 nil nil t))
  "Noon UTC on 2026-12-09, inside ISO week 2026-W50.")

(ert-deftest crew-rule-review-once-a-week ()
  (crew-main-test--with root
    ;; `start-member' seeds the review for the week it starts in, and the
    ;; calls below name W50.  Pin that week so the lead cannot pick up a
    ;; second item from whatever week the test happens to run in.
    (cl-letf (((symbol-function 'format-time-string)
               (let ((clock (symbol-function 'format-time-string)))
                 (lambda (format &optional time zone)
                   (funcall clock format (or time crew-test--week-50) zone)))))
      (ordo-crew--start-member root "lead"))
    (let ((a (ordo-crew--ensure-rule-review root crew-test--week-50))
          (b (ordo-crew--ensure-rule-review root crew-test--week-50)))
      (should a)
      (should (equal a b))
      (should (equal (ordo-crew-queue-find-request root "ordo" "rule-review-2026-W50") a))
      (should (= 1 (length (ordo-crew-queue-list root "lead@my-app")))))))

(ert-deftest crew-rule-review-a-new-week-makes-a-new-item ()
  (crew-main-test--with root
    (ordo-crew--start-member root "lead")
    (let ((a (ordo-crew--ensure-rule-review root crew-test--week-50))
          (b (ordo-crew--ensure-rule-review
              root (time-add crew-test--week-50 (* 7 24 3600)))))
      (should (and a b (not (equal a b))))
      (should (ordo-crew-queue-find-request root "ordo" "rule-review-2026-W51")))))

(ert-deftest crew-rule-review-needs-a-lead ()
  (crew-main-test--with root
    (ordo-crew--start-member root "owner")
    (should-not (ordo-crew--ensure-rule-review root crew-test--week-50))
    (should-not (ordo-crew-queue-list root))))

(ert-deftest crew-watch-creates-the-rule-review ()
  (crew-main-test--with root
    (ordo-crew--start-member root "lead")
    (ordo-crew--watch)
    (should (ordo-crew-queue-find-request
             root "ordo" (format-time-string "rule-review-%G-W%V")))))

(ert-deftest crew-claude-settings-keep-non-ascii-text ()
  (let* ((dir (file-name-as-directory (make-temp-file "crew-wt" t)))
         (file (crew-test--settings-file dir)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file (insert "{\"env\":{\"A\":\"é\"}}"))
    (should (eq (ordo-crew--write-claude-settings dir "/elsewhere/" '(:autoMemoryEnabled :false))
                'written))
    (should (equal (plist-get (plist-get (crew-test--read-json file) :env) :A) "é"))
    (should (equal (directory-files (file-name-directory file) nil "\\`\\.settings-") nil))))

(ert-deftest crew-claude-settings-never-follow-a-link-into-the-root ()
  (let* ((root (file-name-as-directory (make-temp-file "crew-root" t)))
         (wt (file-name-as-directory (make-temp-file "crew-wt" t))))
    (make-directory (expand-file-name ".claude" root))
    (make-symbolic-link (expand-file-name ".claude" root) (expand-file-name ".claude" wt))
    (should (eq (ordo-crew--write-claude-settings wt root '(:autoMemoryEnabled :false))
                'skipped-root))
    (should-not (file-exists-p (expand-file-name ".claude/settings.local.json" root)))))

(ert-deftest crew-an-unwritable-settings-dir-does-not-stop-the-start ()
  (crew-main-test--with root
    (let* ((wt (file-name-as-directory (make-temp-file "crew-wt" t)))
           (claude (expand-file-name ".claude" wt))
           (ordo-crew-roles `(("owner" :brief "b" :backend "claude"
                               :claude-settings (:autoMemoryEnabled :false)))))
      (make-directory claude)
      (set-file-modes claude #o555)
      (unwind-protect
          (progn
            (should (eq (ordo-crew--write-claude-settings wt root '(:a 1)) 'failed))
            (should (ordo-crew--start-member root "owner" :directory wt)))
        (set-file-modes claude #o755)))))

(ert-deftest crew-starting-a-lead-makes-the-weeks-review-without-the-watch ()
  (crew-main-test--with root
    (let ((ordo-crew-watch-mode nil))
      (ordo-crew--start-member root "lead")
      (should (ordo-crew-queue-find-request
               root "ordo" (format-time-string "rule-review-%G-W%V"))))))

(ert-deftest crew-rule-review-goes-to-a-lead-with-its-own-name ()
  (crew-main-test--with root
    (ordo-crew--start-member root "lead" :name "boss")
    (let ((id (ordo-crew--ensure-rule-review root crew-test--week-50)))
      (should id)
      (should (equal (plist-get (ordo-crew-queue-get root id) :owner) "boss@my-app")))))

(defun crew-test--review-brief (brief &optional history)
  "Start a lead with BRIEF; return the rule-review item's brief.
HISTORY non-nil also creates HISTORY.md beside a lead.md in a temp dir,
and BRIEF is then that file."
  (crew-main-test--with root
    (let* ((dir (file-name-as-directory (make-temp-file "crew-ledger" t)))
           (file (expand-file-name "lead.md" dir)))
      (write-region "lead brief" nil file)
      (when history (write-region "ledger" nil (expand-file-name "HISTORY.md" dir)))
      (ordo-crew--start-member root "lead" :brief (if (eq brief 'file) file brief))
      (plist-get (ordo-crew-queue-get
                  root (ordo-crew--ensure-rule-review root crew-test--week-50))
                 :brief))))

(ert-deftest crew-rule-review-names-the-ledger-beside-the-leads-brief ()
  (let ((brief (crew-test--review-brief 'file t)))
    (should (string-match-p "crew-ledger[^/]*/HISTORY\\.md" brief))
    (should-not (string-match-p (regexp-quote ordo-crew--package-dir) brief))))

(ert-deftest crew-rule-review-falls-back-to-the-generic-ledger ()
  (let ((generic (expand-file-name "crew/briefs/HISTORY.md" ordo-crew--package-dir)))
    (dolist (brief (list (crew-test--review-brief "plain text brief")
                         (crew-test--review-brief 'file nil)))
      (should (string-match-p (regexp-quote generic) brief)))))

;;; A fresh session at a context threshold, and sleeping members (2026-12-09)

(defun crew-sleep-test--active (root member title)
  "Create item TITLE for MEMBER of ROOT's crew, claimed by it; return its id."
  (let ((id (ordo-crew-queue-create root "human" :title title :owner member)))
    (ordo-crew-queue-claim root member id)
    id))

(defun crew-sleep-test--usage (session used cost)
  "Give SESSION a usage payload of USED context tokens and COST so far."
  (setf (ordo-session-usage session)
        (list :sessionUpdate "usage_update" :used used :size 1000000
              :cost (list :amount cost :currency "USD"))))

(defun crew-sleep-test--asks (session)
  "The context asks SESSION's agent was prompted with."
  (seq-filter (lambda (p) (string-match-p "over the crew's limit" p))
              (crew-test--prompts session)))

(ert-deftest crew-context-over-the-threshold-asks-once-then-restarts ()
  "Done when: asked to checkpoint, then restarted at the following turn end
with its items and checkpoints; a blocked one stays due; the spend is kept."
  (crew-main-test--with root
    (let* ((old (crew-fresh-test--start root :fresh-at-context 200000))
           (id (crew-sleep-test--active root "owner@my-app" "Big job")))
      (crew-sleep-test--usage old 240000 3.5)
      (crew-test--turn old)
      (should (equal (crew-sleep-test--asks old)
                     (list (concat "Your context is 240k, over the crew's limit of 200k. "
                                   "Call crew_checkpoint on each item you are working on "
                                   "with exactly where you are and what is next, then end "
                                   "your turn. You will continue in a fresh session."))))
      (should (ordo-crew--get old :refresh))
      (ordo-crew-queue-checkpoint root "owner@my-app" id "half done | next: tests")
      ;; A draft blocks the restart: it stays due and is not asked again.
      (with-current-buffer (ordo-chat-open old)
        (goto-char (point-max))
        (insert "half a thought"))
      (crew-test--turn old)
      (should (eq (ordo-session-status old) 'idle))
      (should (ordo-crew--get old :refresh))
      (should (= (length (crew-sleep-test--asks old)) 1))
      (with-current-buffer (ordo-chat-buffer old) (delete-region (- (point-max) 14) (point-max)))
      (crew-test--turn old)
      (should (eq (ordo-session-status old) 'done))
      (let ((new (ordo-crew-member-session "owner@my-app" root)))
        (should (= (crew-test--starts) 2))
        (should (equal (plist-get (ordo-crew-queue-get root id) :cost) 3.5))
        (crew-test--turn new)
        (should (string-match-p (regexp-quote (format "%s (checkpoint: half done | next: tests)" id))
                                (car (crew-test--prompts new))))
        ;; The new session is a member with the threshold, still not fresh per item.
        (should (equal (plist-get (ordo-crew--get new :spec) :fresh-at-context) 200000))
        (should-not (plist-get (ordo-crew--get new :spec) :fresh))))))

(ert-deftest crew-context-under-the-threshold-is-untouched ()
  (crew-main-test--with root
    (let ((s (crew-fresh-test--start root :fresh-at-context 200000)))
      (crew-sleep-test--active root "owner@my-app" "Small job")
      (crew-sleep-test--usage s 150000 1.0)
      (crew-test--turn s)
      (crew-test--turn s)
      (should-not (crew-sleep-test--asks s))
      (should-not (ordo-crew--get s :refresh))
      (should (= (crew-test--starts) 1)))))

(ert-deftest crew-context-over-the-threshold-with-no-active-item-is-not-asked ()
  (crew-main-test--with root
    (let ((s (crew-fresh-test--start root :fresh-at-context 200000)))
      (ordo-crew-queue-create root "human" :title "Waiting" :owner "owner@my-app")
      (crew-sleep-test--usage s 240000 1.0)
      (crew-test--turn s)
      (should-not (crew-sleep-test--asks s))
      (should-not (ordo-crew--get s :refresh)))))

(ert-deftest crew-a-refresh-keeps-the-members-own-spec ()
  "A member with only the threshold is not turned fresh per item by a restart."
  (crew-main-test--with root
    (let ((old (crew-fresh-test--start root :fresh-at-context 5 :backend "openrouter"
                                       :model "m-1" :claude-settings '(:a 1))))
      (ordo-crew--put old :refresh t)
      (let* ((spec (ordo-crew--get old :spec))
             (new (ordo-crew--maybe-refresh old)))
        (should new)
        (should (equal (ordo-crew--get new :spec) spec))
        (should (equal (ordo-session-model new) "m-1"))))))

(defun crew-sleep-test--sleeper-p (member root)
  "Non-nil when MEMBER of ROOT's crew is recorded asleep."
  (eq (ordo-crew-member-status member root) 'asleep))

(ert-deftest crew-a-fresh-member-that-closes-its-last-item-sleeps ()
  (crew-main-test--with root
    (let* ((s (crew-fresh-test--start root :fresh t))
           (id (crew-sleep-test--active root "owner@my-app" "Only job"))
           (changed nil)
           (ordo-crew-session-changed-hook (list (lambda (r) (push r changed)))))
      (ordo-crew--heard "owner@my-app" root nil)
      (crew-sleep-test--usage s 50000 2.0)
      (ordo-session-set-status s 'working)
      (ordo-crew-queue-done root "owner@my-app" id "done")
      (ordo-crew--item-closed "owner@my-app" root id)
      (setq changed nil)
      (ordo-session-turn-ended s "end_turn")
      (should (eq (ordo-session-status s) 'done))
      (should-not (ordo-crew-member-session "owner@my-app" root))
      (should (crew-sleep-test--sleeper-p "owner@my-app" root))
      (should (member root changed))
      (should (= (crew-test--starts) 1)))))

(ert-deftest crew-a-fresh-member-with-open-items-is-refreshed-not-slept ()
  (crew-main-test--with root
    (let* ((s (crew-fresh-test--start root :fresh t))
           (a (crew-sleep-test--active root "owner@my-app" "A")))
      (ordo-crew--heard "owner@my-app" root nil)
      (ordo-crew-queue-create root "human" :title "B" :owner "owner@my-app")
      (ordo-session-set-status s 'working)
      (ordo-crew-queue-done root "owner@my-app" a "done")
      (ordo-crew--item-closed "owner@my-app" root a)
      (ordo-session-turn-ended s "end_turn")
      (should (eq (ordo-session-status s) 'done))
      (should (ordo-crew-member-session "owner@my-app" root))
      (should-not (crew-sleep-test--sleeper-p "owner@my-app" root))
      (should (= (crew-test--starts) 2)))))

(ert-deftest crew-a-parked-item-does-not-keep-a-member-awake ()
  "Nor does it sleep before its crew tools have answered: the stuck warning
for a member whose tools never load would be lost."
  (crew-main-test--with root
    (let* ((s (crew-fresh-test--start root :fresh t))
           (id (crew-sleep-test--active root "owner@my-app" "Ask")))
      (ordo-crew-queue-park root "owner@my-app" id "Which? (1) a; (2) b")
      (crew-test--turn s)
      (should (eq (ordo-crew-member-session "owner@my-app" root) s))
      (ordo-crew--heard "owner@my-app" root nil)
      (crew-test--turn s)
      (should (crew-sleep-test--sleeper-p "owner@my-app" root)))))

(ert-deftest crew-held-nudges-or-a-member-without-fresh-stay-awake ()
  (crew-main-test--with root
    (let ((s (crew-fresh-test--start root :fresh t)))
      (ordo-crew--heard "owner@my-app" root nil)
      (ordo-session-set-status s 'working)
      (ordo-crew--notify "owner@my-app" root "note")
      (ordo-session-turn-ended s "end_turn")
      (should (eq (ordo-crew-member-session "owner@my-app" root) s))
      (should (equal (car (last (crew-test--prompts s))) "note"))))
  (crew-main-test--with root
    (let ((s (crew-fresh-test--start root)))
      (crew-test--turn s)
      (should (eq (ordo-crew-member-session "owner@my-app" root) s)))))

(ert-deftest crew-a-nudge-wakes-a-sleeper-and-arrives-after-its-brief ()
  (crew-main-test--with root
    (let ((s (crew-fresh-test--start root :fresh t :model "m-1")))
      (ordo-crew--heard "owner@my-app" root nil)
      (crew-test--turn s)
      (should (crew-sleep-test--sleeper-p "owner@my-app" root))
      (ordo-crew--notify "owner@my-app" root "New item X for you.")
      (let ((new (ordo-crew-member-session "owner@my-app" root)))
        (should new)
        (should-not (eq new s))
        (should-not (crew-sleep-test--sleeper-p "owner@my-app" root))
        (should (equal (ordo-session-model new) "m-1"))
        (should (plist-get (ordo-crew--get new :spec) :fresh))
        (crew-test--ready new)
        (let ((prompts (crew-test--prompts new)))
          (should (string-match-p "You are owner@my-app" (car prompts)))
          (should (equal (cadr prompts) "New item X for you.")))))))

(defmacro crew-sleep-test--profile (root members &rest body)
  "Profile \"app\" at ROOT with MEMBERS (a backquoted list) and profile keys, for BODY."
  (declare (indent 2))
  `(let ((ordo-crew-profiles (list (cons "app" (append (list :root ,root) ,members)))))
     ,@body))

(ert-deftest crew-start-profile-records-idle-fresh-members-asleep ()
  (crew-main-test--with root
    (ordo-crew-queue-create root "human" :title "Waiting" :owner "owner-2@my-app")
    (crew-sleep-test--profile root
        `(:fresh-per-item t
          :members ((:role "owner" :name "owner-1")
                    (:role "owner" :name "owner-2")
                    (:role "check" :name "check-1" :fresh-per-item nil)))
      (let ((started (ordo-crew-start-profile "app")))
        (should (= (length started) 2))
        (should (= (crew-test--starts) 2))
        (should (crew-sleep-test--sleeper-p "owner-1@my-app" root))
        (should (ordo-crew-member-session "owner-2@my-app" root))
        (should (ordo-crew-member-session "check-1@my-app" root))))))

(ert-deftest crew-stop-clears-the-sleepers-and-the-wake-queue ()
  (crew-main-test--with root
    (crew-sleep-test--profile root
        `(:fresh-per-item t :max-awake 1
          :members ((:role "owner" :name "owner-1") (:role "owner" :name "owner-2")))
      (ordo-crew-start-profile "app")
      (ordo-crew--notify "owner-1@my-app" root "one")
      (ordo-crew--notify "owner-2@my-app" root "two")
      (should (= (crew-test--starts) 1))
      (ordo-crew-stop root t)
      (should (eq (ordo-crew-member-status "owner-2@my-app" root) 'not-running))
      (ordo-crew--notify "owner-2@my-app" root "again")
      (ordo-crew--watch)
      (should (= (crew-test--starts) 1))
      (should-not (ordo-crew--running-roots)))))

(ert-deftest crew-the-watch-tick-wakes-a-sleeper-that-owns-a-pending-item ()
  (crew-main-test--with root
    (crew-sleep-test--profile root
        `(:fresh-per-item t :members ((:role "owner" :name "owner-1")))
      (ordo-crew-start-profile "app")
      (cl-letf (((symbol-function 'ordo-crew--archive-daily) #'ignore))
        (ordo-crew--watch)
        (should (= (crew-test--starts) 0))
        ;; Written into the queue without a nudge, as a hand edit would be.
        (ordo-crew-queue-create root "human" :title "By hand" :owner "owner-1@my-app")
        (ordo-crew--watch)
        (should (= (crew-test--starts) 1))
        (should (ordo-crew-member-session "owner-1@my-app" root))))))

(ert-deftest crew-max-awake-queues-a-wake-until-a-member-sleeps-and-the-lead-starts-at-once ()
  (crew-main-test--with root
    (crew-sleep-test--profile root
        `(:fresh-per-item t :max-awake 2
          :members ((:role "lead") (:role "owner" :name "owner-1")
                    (:role "owner" :name "owner-2") (:role "owner" :name "owner-3")))
      (ordo-crew-start-profile "app")
      (should (= (crew-test--starts) 0))
      (ordo-crew--notify "owner-1@my-app" root "one")
      (ordo-crew--notify "owner-2@my-app" root "two")
      (ordo-crew--notify "owner-3@my-app" root "three")
      (ordo-crew--notify "owner-3@my-app" root "three again")
      (should (= (crew-test--starts) 2))
      (should-not (ordo-crew-member-session "owner-3@my-app" root))
      ;; owner-1 hears its nudge, then sleeps; owner-3 takes its place.
      (let ((one (ordo-crew-member-session "owner-1@my-app" root)))
        (crew-test--ready one)
        (ordo-crew--heard "owner-1@my-app" root nil)
        (crew-test--turn one)
        (should (eq (ordo-session-status one) 'done)))
      (let ((three (ordo-crew-member-session "owner-3@my-app" root)))
        (should three)
        (should (= (crew-test--starts) 3))
        (crew-test--ready three)
        (should (string-match-p "three.*three again"
                                (replace-regexp-in-string "\n" " " (cadr (crew-test--prompts three))))))
      ;; Two run; the lead starts at once anyway.
      (ordo-crew--notify "lead@my-app" root "lead")
      (should (ordo-crew-member-session "lead@my-app" root))
      (should (= (length (ordo-crew--member-sessions root)) 3)))))

(ert-deftest crew-a-member-ending-admits-the-head-of-the-wake-queue ()
  (crew-main-test--with root
    (crew-sleep-test--profile root
        `(:fresh-per-item t :max-awake 1
          :members ((:role "owner" :name "owner-1") (:role "owner" :name "owner-2")))
      (ordo-crew-start-profile "app")
      (ordo-crew--notify "owner-1@my-app" root "one")
      (ordo-crew--notify "owner-2@my-app" root "two")
      (should-not (ordo-crew-member-session "owner-2@my-app" root))
      ;; A refresh is not an end: the slot is the refreshed member's.
      (let ((one (ordo-crew-member-session "owner-1@my-app" root)))
        (ordo-crew--put one :refresh t)
        (ordo-crew--maybe-refresh one))
      (should-not (ordo-crew-member-session "owner-2@my-app" root))
      (ordo-crew-end-member "owner-1@my-app" root)
      (should (ordo-crew-member-session "owner-2@my-app" root)))))

(ert-deftest crew-sleep-and-restart-keys-off-by-default ()
  "A crew with none of the keys starts every member and never sleeps one."
  (crew-main-test--with root
    (crew-sleep-test--profile root `(:members ((:role "owner" :name "owner-1")))
      (let ((s (car (ordo-crew-start-profile "app"))))
        (should s)
        (crew-test--ready s)
        (crew-sleep-test--usage s 900000 1.0)
        (crew-sleep-test--active root "owner-1@my-app" "Job")
        (crew-test--turn s)
        (should (eq (ordo-crew-member-session "owner-1@my-app" root) s))
        (should-not (crew-sleep-test--asks s))))))

;;; Review fixes (2026-12-09)

(defmacro crew-review-test--two (root cap &rest body)
  "Profile \"app\" at ROOT: fresh owner-1..owner-3, :max-awake CAP, all asleep; BODY."
  (declare (indent 2))
  `(crew-sleep-test--profile ,root
       `(:fresh-per-item t :max-awake ,,cap
         :members ((:role "owner" :name "owner-1") (:role "owner" :name "owner-2")
                   (:role "owner" :name "owner-3")))
     (ordo-crew-start-profile "app")
     ,@body))

(ert-deftest crew-review-a-woken-member-whose-session-fails-sleeps-again ()
  "Finding 1: a failed session leaves the member asleep, its nudges kept."
  (crew-main-test--with root
    (crew-review-test--two root 3
      (ordo-crew--notify "owner-1@my-app" root "one")
      (ordo-session-set-status (ordo-crew-member-session "owner-1@my-app" root) 'failed)
      (should (eq (ordo-crew-member-status "owner-1@my-app" root) 'asleep))
      (ordo-crew--notify "owner-1@my-app" root "again")
      (let ((new (ordo-crew-member-session "owner-1@my-app" root)))
        (should new)
        (should (equal (ordo-crew--get new :pending) '("one" "again")))))))

(ert-deftest crew-review-stop-refuses-while-a-wake-waits-with-messages ()
  "Finding 2."
  (crew-main-test--with root
    (crew-review-test--two root 1
      (ordo-crew--notify "owner-1@my-app" root "one")
      (ordo-crew--notify "owner-2@my-app" root "two")
      (let ((err (should-error (ordo-crew-stop root) :type 'user-error)))
        (should (string-match-p "owner-2@my-app has 1 queued wake message" (cadr err)))))))

(ert-deftest crew-review-a-sleeping-fresh-lead-gets-its-rule-review ()
  "Finding 3: the item is made for the sleeping lead, and the tick wakes it."
  (crew-main-test--with root
    (crew-sleep-test--profile root
        `(:fresh-per-item t :members ((:role "lead")))
      (ordo-crew-start-profile "app")
      (should (eq (ordo-crew-member-status "lead@my-app" root) 'asleep))
      (cl-letf (((symbol-function 'ordo-crew--archive-daily) #'ignore))
        (ordo-crew--watch))
      (should (seq-find (lambda (item) (string-prefix-p "Weekly rule review" (plist-get item :title)))
                        (ordo-crew-queue-list root "lead@my-app")))
      (should (ordo-crew-member-session "lead@my-app" root)))))

(ert-deftest crew-review-the-watch-tick-admits-waiting-wakes ()
  "Finding 4: room that appears without an end is used at the next tick."
  (crew-main-test--with root
    (crew-review-test--two root 1
      (ordo-crew--notify "owner-1@my-app" root "one")
      (ordo-crew--notify "owner-2@my-app" root "two")
      (should-not (ordo-crew-member-session "owner-2@my-app" root))
      (setq ordo-crew-profiles
            (list (cons "app" (plist-put (copy-sequence (cdar ordo-crew-profiles)) :max-awake 2))))
      (cl-letf (((symbol-function 'ordo-crew--archive-daily) #'ignore))
        (ordo-crew--watch))
      (should (ordo-crew-member-session "owner-2@my-app" root)))))

(ert-deftest crew-review-wakes-keep-their-order ()
  "Finding 5: with older wakes waiting, a new one queues behind them, and
a head whose start fails stays at the head."
  (crew-main-test--with root
    (crew-review-test--two root 1
      (ordo-crew--notify "owner-1@my-app" root "one")
      (ordo-crew--notify "owner-2@my-app" root "two")
      (setq ordo-crew-profiles
            (list (cons "app" (plist-put (copy-sequence (cdar ordo-crew-profiles)) :max-awake 3))))
      (ordo-crew--notify "owner-3@my-app" root "three")
      (should-not (ordo-crew-member-session "owner-3@my-app" root))
      (should (equal (mapcar #'cadr ordo-crew--wake-queue) '("owner-2@my-app" "owner-3@my-app")))
      (cl-letf (((symbol-function 'ordo-crew--start-spec) (lambda (&rest _) (error "No start"))))
        (ordo-crew--admit root))
      (should (equal (mapcar #'cadr ordo-crew--wake-queue) '("owner-2@my-app" "owner-3@my-app")))
      (ordo-crew--admit root)
      (should (ordo-crew-member-session "owner-2@my-app" root))
      (should (ordo-crew-member-session "owner-3@my-app" root))))
  (crew-main-test--with root
    (crew-review-test--two root 1
      (ordo-crew--notify "owner-1@my-app" root "one")
      ;; A backstop wake carries no text, and still keeps its place.
      (ordo-crew-queue-create root "human" :title "Hand" :owner "owner-2@my-app")
      (cl-letf (((symbol-function 'ordo-crew--archive-daily) #'ignore))
        (ordo-crew--watch))
      (should (equal (mapcar #'cadr ordo-crew--wake-queue) '("owner-2@my-app")))
      (cl-letf (((symbol-function 'ordo-crew--start-spec) (lambda (&rest _) (error "No start"))))
        (ordo-crew-end-member "owner-1@my-app" root))
      (should (equal (mapcar #'cadr ordo-crew--wake-queue) '("owner-2@my-app"))))))

(ert-deftest crew-review-start-profile-respects-max-awake ()
  "Finding 6: the lead starts at once; members with work go through a wake."
  (crew-main-test--with root
    (ordo-crew-queue-create root "human" :title "A" :owner "owner-1@my-app")
    (ordo-crew-queue-create root "human" :title "B" :owner "owner-2@my-app")
    (crew-sleep-test--profile root
        `(:max-awake 2
          :members ((:role "owner" :name "owner-1") (:role "owner" :name "owner-2")
                    (:role "lead")))
      (let ((started (ordo-crew-start-profile "app")))
        (should (= (length started) 2))
        (should (ordo-crew-member-session "lead@my-app" root))
        (should (ordo-crew-member-session "owner-1@my-app" root))
        (should-not (ordo-crew-member-session "owner-2@my-app" root))
        (should (equal (mapcar #'cadr ordo-crew--wake-queue) '("owner-2@my-app")))))))

(ert-deftest crew-review-a-refresh-that-cannot-start-keeps-the-session ()
  "Finding 7: an unreadable brief leaves the member running, due, holding its nudges."
  (crew-main-test--with root
    (let* ((brief (make-temp-file "crew-brief" nil ".md" "Brief."))
           (old (crew-fresh-test--start root :fresh t :brief brief)))
      (delete-file brief)
      (ordo-crew--put old :pending '("held"))
      (ordo-crew--put old :refresh t)
      (should-not (ordo-crew--maybe-refresh old))
      (should (eq (ordo-crew-member-session "owner@my-app" root) old))
      (should (ordo-crew--get old :refresh))
      (should (equal (ordo-crew--get old :pending) '("held"))))))

(ert-deftest crew-review-a-woken-member-is-expected-to-act ()
  "Finding 8: the expectation set before the wake reaches the new session."
  (crew-main-test--with root
    (crew-review-test--two root 3
      (ordo-crew--expect "owner-1@my-app" root "item-x")
      (ordo-crew--notify "owner-1@my-app" root "item-x is yours")
      (should (equal (ordo-crew--get (ordo-crew-member-session "owner-1@my-app" root) :expected)
                     '(("item-x"))))
      (should-not ordo-crew--wake-expected))))

(ert-deftest crew-an-ended-member-leaves-no-limit-nudge ()
  (crew-main-test--with root
    (let* ((ordo-crew--limit-nudged nil)
           (s (car (ordo-crew-start root '("owner"))))
           (id (ordo-session-id s)))
      (setf (alist-get id ordo-crew--limit-nudged nil nil #'equal) (current-time))
      (ordo-crew-end-member "owner@my-app" root)
      (should-not ordo-crew--limit-nudged))))

;;; The pool: assignment and the slot session (2026-12-29)

(require 'ordo-crew-test-git)

(defmacro crew-pool-test--with (spec &rest body)
  "Run BODY with a started pool.  SPEC is (ROOT SIZE . PROFILE-KEYS).
ROOT is a repository on main, and slot N works in its own worktree
wt-N beside it, detached at main's commit.  PROFILE-KEYS are added to
the profile \"p\"."
  (declare (indent 1))
  (let ((root (car spec)) (size (cadr spec)) (keys (cddr spec)))
    `(crew-main-test--with ,root
       (let* ((parent (file-name-directory (directory-file-name ,root)))
              (ordo-crew-profiles
               (list (append (list "p" :root ,root
                                   :pool (list :size ,size
                                               :directory (concat parent "wt-%d/")))
                             (list ,@keys)))))
         (crew-test--repo ,root)
         (dotimes (n ,size)
           (crew-test--git ,root "worktree" "add" "-q" "--detach"
                           (format "%swt-%d" parent (1+ n))))
         (ordo-crew-start-profile "p")
         ,@body))))

(defun crew-pool-test--dir (root n)
  "The directory of slot N of ROOT's pool."
  (format "%swt-%d/" (file-name-directory (directory-file-name root)) n))

(defun crew-pool-test--name (n)
  "The member name of slot N."
  (format "w-%d@my-app" n))

(defun crew-pool-test--session (root n)
  "The running session of slot N of ROOT's pool, or nil."
  (ordo-crew-member-session (crew-pool-test--name n) root))

(defun crew-pool-test--item (session)
  "The id of the item SESSION was started for."
  (plist-get (ordo-crew--get session :spec) :item))

(defun crew-pool-test--create (root kind title &rest keys)
  "File a waiting pool item of KIND with TITLE in ROOT, as a lead would."
  (apply #'ordo-crew-queue-create root "lead" :title title :owner "pool" :kind kind keys))

(defun crew-pool-test--owner (root id)
  (plist-get (ordo-crew-queue-get root id) :owner))

(defun crew-pool-test--state (root id)
  (plist-get (ordo-crew-queue-get root id) :state))

(defun crew-pool-test--head (dir)
  "DIR's checked-out branch, or \"HEAD\" when it is detached."
  (crew-test--git-out dir "rev-parse" "--abbrev-ref" "HEAD"))

(defun crew-pool-test--commit (dir branch file)
  "In DIR, create BRANCH, commit FILE on it and return the sha."
  (crew-test--git dir "checkout" "-q" "-b" branch)
  (with-temp-file (expand-file-name file dir) (insert file "\n"))
  (crew-test--git dir "add" file)
  (crew-test--git dir "commit" "-q" "-m" file)
  (crew-test--git-out dir "rev-parse" "HEAD"))

(defun crew-pool-test--questions (root)
  "The open items that keep a slot of ROOT's pool out of assignment."
  (seq-filter (lambda (item) (and (plist-get item :pool-slot)
                                  (member (plist-get item :state) ordo-crew--open-states)))
              (ordo-crew-queue-list root)))

(ert-deftest crew-pool-runs-one-session-per-slot ()
  "R1: size 3 and five waiting items: three sessions run and two items wait."
  (crew-pool-test--with (root 3)
    (should-not (ordo-crew--member-sessions root))
    (let ((ids (cl-loop for n from 1 to 5
                        collect (crew-pool-test--create root "build" (format "Job %d" n)))))
      (should (= (length (ordo-crew--member-sessions root)) 3))
      (should (= (crew-test--starts) 3))
      (should (equal (mapcar (lambda (id) (crew-pool-test--owner root id)) ids)
                     '("w-1@my-app" "w-2@my-app" "w-3@my-app" "pool" "pool")))
      (should (equal (mapcar (lambda (id) (crew-pool-test--state root id)) ids)
                     '("PENDING" "PENDING" "PENDING" "PENDING" "PENDING")))
      (dotimes (n 3)
        (should (equal (crew-pool-test--item (crew-pool-test--session root (1+ n)))
                       (nth n ids))))
      ;; Another pass starts nothing: every slot has its session.
      (should-not (ordo-crew--assign root))
      (ordo-crew--watch)
      (should (= (crew-test--starts) 3)))))

(ert-deftest crew-pool-of-two-starts-one-session-for-one-item ()
  (crew-pool-test--with (root 2)
    (let ((id (crew-pool-test--create root "build" "Only job")))
      (should (= (crew-test--starts) 1))
      (should (equal (crew-pool-test--owner root id) "w-1@my-app"))
      (should-not (crew-pool-test--session root 2)))))

(ert-deftest crew-pool-waiting-items-start-with-the-profile ()
  "Items filed before the profile starts are taken when it does."
  (crew-pool-test--with (root 2)
    (ordo-crew-stop root)
    (should-not (member root ordo-crew--pools))
    (let ((a (crew-pool-test--create root "build" "A")))
      ;; A stopped pool takes nothing.
      (should (equal (crew-pool-test--owner root a) "pool"))
      (should-not (ordo-crew--assign root))
      (let ((started (ordo-crew-start-profile "p")))
        (should (= (length started) 1))
        (should (eq (car started) (crew-pool-test--session root 1)))
        (should (equal (crew-pool-test--owner root a) "w-1@my-app"))))))

(ert-deftest crew-pool-keeps-to-max-awake ()
  (crew-pool-test--with (root 3 :max-awake 2)
    (let ((ids (cl-loop for n from 1 to 3
                        collect (crew-pool-test--create root "build" (format "Job %d" n)))))
      (should (= (length (ordo-crew--member-sessions root)) 2))
      (should (equal (crew-pool-test--owner root (nth 2 ids)) "pool")))))

(ert-deftest crew-pool-session-works-exactly-one-item ()
  "R2: a slot closes A while B waits: A's session ends and B gets a new one."
  (crew-pool-test--with (root 1)
    (let* ((a (crew-pool-test--create root "build" "Job A"))
           (b (crew-pool-test--create root "build" "Job B"))
           (first (crew-pool-test--session root 1)))
      (should (equal (crew-pool-test--item first) a))
      (should (equal (crew-pool-test--owner root b) "pool"))
      (crew-test--ready first)
      ;; Its item is still its open work, so a turn end leaves it running.
      (should (eq first (crew-pool-test--session root 1)))
      (ordo-crew-queue-claim root (crew-pool-test--name 1) a)
      (crew-test--turn first)
      (should (eq first (crew-pool-test--session root 1)))
      (ordo-crew-queue-done root (crew-pool-test--name 1) a "ITEM a | DONE | sha none")
      ;; Closing does not end the turn: the session ends when the turn does.
      (should (eq first (crew-pool-test--session root 1)))
      (crew-test--turn first)
      (should (eq (ordo-session-status first) 'done))
      (let ((second (crew-pool-test--session root 1)))
        (should second)
        (should-not (eq second first))
        (should (equal (crew-pool-test--item second) b))
        (should (equal (crew-pool-test--owner root b) "w-1@my-app"))
        (should (= (crew-test--starts) 2))
        (crew-test--turn second)
        (let ((intro (car (crew-test--prompts second))))
          (should (string-match-p "Job B" intro))
          (should-not (string-match-p "Job A" intro)))))))

(ert-deftest crew-pool-session-ends-when-its-item-is-parked ()
  (crew-pool-test--with (root 1)
    (let* ((a (crew-pool-test--create root "build" "Job A"))
           (first (crew-pool-test--session root 1)))
      (crew-test--ready first)
      (ordo-crew-queue-claim root (crew-pool-test--name 1) a)
      (ordo-crew-queue-park root (crew-pool-test--name 1) a "Which one? (1) this; (2) that")
      (crew-test--turn first)
      (should (eq (ordo-session-status first) 'done))
      ;; A parked item is not open work, so nothing starts for it.
      (should-not (crew-pool-test--session root 1))
      (should (= (crew-test--starts) 1)))))

(ert-deftest crew-pool-review-runs-in-a-new-session-on-the-kinds-model ()
  "R3 and R5: in a pool of one, the review of a build starts in a new session,
with the review kind's model, backend and brief."
  (crew-pool-test--with (root 1 :kinds '(("build" :model "big" :backend "claude")
                                          ("review" :model "small" :backend "pi")))
    (let ((backends nil)
          (make (symbol-function 'ordo-session-make-backend)))
      (cl-letf (((symbol-function 'ordo-session-make-backend)
                 (lambda (name) (push name backends) (funcall make name))))
        (let* ((id (crew-pool-test--create root "build" "Feature"))
               (builder (crew-pool-test--session root 1))
               (me (crew-pool-test--name 1))
               (dir (crew-pool-test--dir root 1)))
          (should (equal (ordo-session-model builder) "big"))
          (should (equal (plist-get (ordo-crew--get builder :spec) :role) "build"))
          (crew-test--ready builder)
          (should (string-match-p "\\`You are w-1@my-app, a pool worker" (car (crew-test--prompts builder))))
          (should (string-match-p "You build\\." (car (crew-test--prompts builder))))
          (ordo-crew-queue-claim root me id)
          (let* ((sha (crew-pool-test--commit dir "feat" "f.txt"))
                 (review (ordo-crew-queue-handoff
                          root me id "pool"
                          (format "ITEM %s | HANDED | branch feat | sha %s | tests 1p/0f | next: review" id sha)
                          nil nil "feat" nil "review")))
            (should (equal (crew-pool-test--owner root review) "pool"))
            (crew-test--turn builder)
            (should (eq (ordo-session-status builder) 'done))
            (let ((reviewer (crew-pool-test--session root 1)))
              (should reviewer)
              (should-not (eq reviewer builder))
              (should (equal (crew-pool-test--item reviewer) review))
              (should (equal (crew-pool-test--owner root review) me))
              (should (equal (ordo-session-model reviewer) "small"))
              (should (equal (plist-get (ordo-crew--get reviewer :spec) :role) "review"))
              (should (equal (reverse backends) '("claude" "pi")))
              (should (equal (crew-pool-test--head dir) "feat"))
              (crew-test--turn reviewer)
              (let ((intro (car (crew-test--prompts reviewer))))
                (should (string-match-p "You review\\." intro))
                (should-not (string-match-p "You build\\." intro))
                (should (string-match-p "Branch: feat" intro))
                ;; The builder's hand-off is in the item the reviewer gets.
                (should (string-match-p (regexp-quote sha) intro))))))))))

(ert-deftest crew-pool-intro-carries-the-pool-protocol-and-the-item ()
  (crew-pool-test--with (root 1)
    (let* ((id (crew-pool-test--create root "build" "Feature" :brief "Add the thing." :ref "PRL-1"))
           (session (crew-pool-test--session root 1)))
      (ordo-crew-queue-note root "human" id "use the new helper")
      (crew-test--turn session)
      (let ((intro (car (crew-test--prompts session))))
        (should (= (length (crew-test--prompts session)) 1))
        (should (string-match-p "REACH OTHERS THROUGH THE POOL" intro))
        (should (string-match-p "AN ACTIVE ITEM IS YOURS" intro))
        (should-not (string-match-p "role@project" intro))
        (should-not (string-match-p "REACH OTHER MEMBERS ONLY THROUGH CREW ITEMS" intro))
        (should (string-match-p (format "Your item is %s: Feature\\.  It is PENDING: claim it" id) intro))
        (should (string-match-p "Ref: PRL-1" intro))
        (should (string-match-p "Add the thing\\." intro))
        (should (string-match-p "note by human: use the new helper" intro))))))

(ert-deftest crew-pool-protocol-rules-have-ledger-rows ()
  (let* ((file (expand-file-name "crew/briefs/HISTORY.md" ordo-crew--package-dir))
         (ledger (with-temp-buffer (insert-file-contents file) (buffer-string)))
         (labels (crew-test--brief-rule-labels '("pool-protocol"))))
    (should (member "REACH OTHERS THROUGH THE POOL" labels))
    (dolist (label labels)
      (should (string-match-p (format "^| %s (pool-protocol)" (regexp-quote label)) ledger)))
    ;; The kind briefs leave the wording of the protocol to the protocol.
    (dolist (kind ordo-crew-shipped-kinds)
      (should-not (string-match-p "Where[ \n]+the protocol says"
                                  (ordo-crew--text (plist-get (cdr kind) :brief)))))))

(ert-deftest crew-pool-context-limit-ends-the-session-and-resumes-the-item ()
  "A :fresh-at-context end in the middle of an item is a session end:
the same item starts again in a new session, with no same-spec restart."
  (crew-pool-test--with (root 1 :fresh-at-context 100000)
    (let* ((id (crew-pool-test--create root "build" "Long job"))
           (first (crew-pool-test--session root 1)))
      (should (= (plist-get (ordo-crew--get first :spec) :fresh-at-context) 100000))
      (crew-test--ready first)
      (ordo-crew-queue-claim root (crew-pool-test--name 1) id)
      (crew-sleep-test--usage first 150000 1.0)
      (crew-test--turn first)
      (should (= (length (crew-sleep-test--asks first)) 1))
      (should (eq first (crew-pool-test--session root 1)))
      (ordo-crew-queue-checkpoint root (crew-pool-test--name 1) id "half | the rest")
      (crew-test--turn first)
      (should (eq (ordo-session-status first) 'done))
      (let ((second (crew-pool-test--session root 1)))
        (should-not (eq second first))
        (should (equal (crew-pool-test--item second) id))
        (should (equal (crew-pool-test--state root id) "ACTIVE"))
        (crew-test--turn second)
        (let ((intro (car (crew-test--prompts second))))
          (should (string-match-p "It is ACTIVE: it is already yours, so continue it without crew_claim" intro))
          (should (string-match-p "Checkpoint: half | the rest" intro)))))))

(ert-deftest crew-pool-never-refreshes-a-slot-with-its-own-spec ()
  (crew-pool-test--with (root 1)
    (crew-pool-test--create root "build" "Job")
    (let ((session (crew-pool-test--session root 1)))
      (crew-test--ready session)
      (ordo-crew--put session :refresh t)
      (should-not (ordo-crew--maybe-refresh session))
      (should (eq session (crew-pool-test--session root 1)))
      (should (= (crew-test--starts) 1)))))

(ert-deftest crew-pool-slot-resumes-its-own-item-before-a-waiting-one ()
  "R9: w-2 parked C and its session ended.  The human decides C while D is
waiting and older.  w-2 starts C, and D waits for another slot."
  (crew-pool-test--with (root 2)
    (let ((x (crew-pool-test--create root "build" "Job X"))
          (w2 (crew-pool-test--name 2))
          c d)
      (should (equal (crew-pool-test--owner root x) "w-1@my-app"))
      ;; Assignment is held while the case is laid out, as it is between
      ;; two ticks: D is filed first, and C is w-2's and parked.
      (let ((ordo-crew--assigning t))
        (setq d (crew-pool-test--create root "build" "Job D")
              c (crew-pool-test--create root "build" "Job C"))
        (ordo-crew-queue-assign root c w2)
        (ordo-crew-queue-claim root w2 c)
        (ordo-crew-queue-park root w2 c "Which way? (1) left; (2) right"))
      (should-not (crew-pool-test--session root 2))
      (cl-letf (((symbol-function 'completing-read) (lambda (_p coll &rest _) (car coll))))
        (ordo-crew-decide-item root c))
      (let ((session (crew-pool-test--session root 2)))
        (should session)
        (should (equal (crew-pool-test--item session) c))
        (should (equal (crew-pool-test--state root c) "ACTIVE"))
        ;; D is older and still waits: w-1 works X.
        (should (equal (crew-pool-test--owner root d) "pool"))
        (should (equal (crew-pool-test--item (crew-pool-test--session root 1)) x))
        ;; The decision is a note on the item, and the new session reads it.
        (should (seq-find (lambda (line) (string-match-p "pool: Decision on crew item .*: 1 — left" line))
                          (plist-get (ordo-crew-queue-get root c) :log)))
        (crew-test--turn session)
        (should (= (length (crew-test--prompts session)) 1))
        (should (string-match-p "pool: Decision on crew item" (car (crew-test--prompts session))))))))

(ert-deftest crew-pool-slot-is-told-nothing-by-name-and-never-woken ()
  "R4b: a slot gets no nudge and no wake by its name.  A cancel is a note
on its item, and reaches the session that works that item."
  (crew-pool-test--with (root 2)
    (let* ((a (crew-pool-test--create root "build" "Job A"))
           (session (crew-pool-test--session root 1))
           (me (crew-pool-test--name 1))
           (other (crew-pool-test--name 2)))
      (crew-test--ready session)
      (let ((before (length (crew-test--prompts session)))
            (expected (copy-tree (ordo-crew--get session :expected))))
        (ordo-crew--notify me root "hello worker" t)
        (ordo-crew--expect me root "some-other-item")
        (should-not (ordo-crew--get session :pending))
        (should (equal (ordo-crew--get session :expected) expected))
        (should (= (length (crew-test--prompts session)) before))
        ;; No session, and still nothing starts by name.
        (ordo-crew--notify other root "hello")
        (should-not (ordo-crew-wake other root '("hello")))
        (should-not (crew-pool-test--session root 2))
        (should-not ordo-crew--wake-queue)
        (should (= (crew-test--starts) 1))
        ;; Not even when w-2 owns a PENDING item: between two ticks only
        ;; assignment starts its session.
        (let ((ordo-crew--assigning t))
          (ordo-crew-queue-assign root (crew-pool-test--create root "build" "Job C") other)
          (ordo-crew--notify other root "your item waits")
          (should-not (ordo-crew-wake other root '("your item waits")))
          (should-not (ordo-crew-wake other root nil t))
          (should-not (crew-pool-test--session root 2))
          (should-not ordo-crew--wake-queue)
          (should-not ordo-crew--wake-expected)
          (should (= (crew-test--starts) 1)))
        ;; The lead cancels the item w-1 works: the cancel is a note on the
        ;; item, and the session that works the item is given it.
        (ordo-crew--rpc-dispatch "lead" root "done" `((id . ,a) (reason . "not needed") (canceled . t)))
        (let ((text (format "Crew item %s was canceled by lead. Stop work on it." a)))
          (should (seq-find (lambda (line) (string-suffix-p (concat "pool: " text) line))
                            (plist-get (ordo-crew-queue-get root a) :log)))
          (should (equal (car (last (crew-test--prompts session))) text))
          (should (= (length (crew-test--prompts session)) (1+ before))))
        ;; Its item is gone, so the session ends with its turn.
        (crew-test--turn session)
        (should (eq (ordo-session-status session) 'done))))))

(ert-deftest crew-pool-landing-sends-a-working-slot-no-message ()
  "R4b: the gate lands a bundle whose review item came from w-1 while w-1
works another item.  That session receives no message."
  (require 'ordo-crew-gate)
  (crew-pool-test--with (root 1 :check '("true"))
    (let* ((me (crew-pool-test--name 1))
           (head (crew-test--git-out root "rev-parse" "HEAD"))
           review bundle)
      ;; The review item w-1's build handed off, closed, as the gate finds it.
      (let ((ordo-crew--assigning t))
        (setq review (ordo-crew-queue-create root me :title "Feature" :owner "human" :branch "feat"))
        (ordo-crew-queue-done root "human" review "ITEM r | DONE | sha none")
        (setq bundle (ordo-crew-queue-create root "gate" :title "Bundle" :owner "human"))
        (ordo-crew-queue-record-gate root bundle `(("GATE_ITEMS" . ,review) ("GATE_HEAD" . ,head))))
      (let* ((other (crew-pool-test--create root "build" "Another job"))
             (session (crew-pool-test--session root 1)))
        (should (equal (crew-pool-test--item session) other))
        (crew-test--ready session)
        (let ((before (crew-test--prompts session)))
          (ordo-crew-gate--landed root bundle)
          (should (equal (crew-test--prompts session) before))
          (should-not (ordo-crew--get session :pending))
          (should (eq session (crew-pool-test--session root 1)))
          (should (= (crew-test--starts) 1))
          (should (equal (crew-pool-test--state root bundle) "DONE"))
          ;; The landing is on the item it concerns.
          (should (seq-find (lambda (line) (string-match-p (format "gate: landed in %s" bundle) line))
                            (plist-get (ordo-crew-queue-get root review) :log))))))))

(ert-deftest crew-pool-prepares-the-directory-for-the-kind ()
  "A build starts detached at the item's base; a review and a fix start on
the item's branch."
  (crew-pool-test--with (root 3)
    (let ((base (crew-test--git-out root "rev-parse" "HEAD"))
          (dir-1 (crew-pool-test--dir root 1)))
      ;; Slot 1 was left at an earlier job's commit.
      (crew-pool-test--commit dir-1 "old-job" "old.txt")
      (crew-test--git dir-1 "checkout" "-q" "--detach")
      (should-not (equal (crew-test--git-out dir-1 "rev-parse" "HEAD") base))
      (crew-test--git root "branch" "feat-r")
      (crew-test--git root "branch" "feat-f")
      (let ((build (crew-pool-test--create root "build" "Build"))
            (review (crew-pool-test--create root "review" "Review" :branch "feat-r"))
            (fix (crew-pool-test--create root "fix" "Fix" :branch "feat-f")))
        (should (equal (crew-pool-test--owner root build) "w-1@my-app"))
        (should (equal (crew-pool-test--head dir-1) "HEAD"))
        (should (equal (crew-test--git-out dir-1 "rev-parse" "HEAD") base))
        (should (equal (crew-pool-test--owner root review) "w-2@my-app"))
        (should (equal (crew-pool-test--head (crew-pool-test--dir root 2)) "feat-r"))
        (should (equal (crew-pool-test--owner root fix) "w-3@my-app"))
        (should (equal (crew-pool-test--head (crew-pool-test--dir root 3)) "feat-f"))
        ;; Each claim finds its directory on the item's base.
        (ordo-crew-queue-claim root "w-1@my-app" build)
        (ordo-crew-queue-claim root "w-2@my-app" review)
        (should (equal (crew-pool-test--state root review) "ACTIVE"))))))

;; Decides the order of assignment (R6): built work goes to the gate
;; before new work is started.
(ert-deftest crew-pool-review-and-fix-go-before-older-new-work ()
  "A free slot takes a waiting review or fix before an older build."
  (crew-pool-test--with (root 1)
    (crew-test--git root "branch" "feat-r")
    (crew-test--git root "branch" "feat-f")
    (let* ((ordo-crew--assigning t)
           (build (crew-pool-test--create root "build" "Build"))
           (review (crew-pool-test--create root "review" "Review" :branch "feat-r"))
           (fix (crew-pool-test--create root "fix" "Fix" :branch "feat-f")))
      (let ((ordo-crew--assigning nil)) (ordo-crew--assign root))
      (should (equal (crew-pool-test--owner root review) "w-1@my-app"))
      (should (equal (crew-pool-test--owner root build) "pool"))
      (should (equal (crew-pool-test--owner root fix) "pool")))))

(ert-deftest crew-pool-review-waits-for-the-builders-session-to-end ()
  "A builder hands off while its session still has the branch checked out.
A free slot does not try that branch, and takes no question for it."
  (crew-pool-test--with (root 2)
    (let* ((id (crew-pool-test--create root "build" "Feature"))
           (builder (crew-pool-test--session root 1))
           (me (crew-pool-test--name 1)))
      (crew-test--ready builder)
      (ordo-crew-queue-claim root me id)
      (let* ((sha (crew-pool-test--commit (crew-pool-test--dir root 1) "feat" "f.txt"))
             (review (ordo-crew-queue-handoff
                      root me id "pool"
                      (format "ITEM %s | HANDED | branch feat | sha %s | next: review" id sha)
                      nil nil "feat" nil "review")))
        (should (equal (crew-pool-test--owner root review) "pool"))
        (should-not (crew-pool-test--session root 2))
        (should-not (crew-pool-test--questions root))
        ;; Work for another branch is not held back.
        (let ((other (crew-pool-test--create root "build" "Other")))
          (should (equal (crew-pool-test--owner root other) "w-2@my-app")))
        (crew-test--turn builder)
        (should (equal (crew-pool-test--owner root review) me))
        (should (equal (crew-pool-test--head (crew-pool-test--dir root 1)) "feat"))
        (should-not (crew-pool-test--questions root))))))

(ert-deftest crew-pool-failed-preparation-leaves-the-item-waiting ()
  "A branch that cannot be checked out: the item waits, the slot leaves
assignment with a parked question, and the next slot is not given it."
  (crew-pool-test--with (root 2)
    (let* ((bad (crew-pool-test--create root "review" "Review" :branch "no-such-branch"))
           (question (car (crew-pool-test--questions root))))
      (should (equal (crew-pool-test--owner root bad) "pool"))
      (should (equal (crew-pool-test--state root bad) "PENDING"))
      (should-not (ordo-crew--member-sessions root))
      (should (= (length (crew-pool-test--questions root)) 1))
      (should (equal (plist-get question :pool-slot) "w-1@my-app"))
      (should (equal (plist-get question :pool-item) bad))
      (should (equal (plist-get question :state) "PARKED"))
      (should (equal (plist-get question :owner) "human"))
      (should (equal (plist-get question :from) "pool"))
      (should (string-match-p "no-such-branch" (plist-get question :question)))
      (should (string-match-p (regexp-quote (abbreviate-file-name (crew-pool-test--dir root 1)))
                              (plist-get question :question)))
      ;; More passes take no second slot out for the same item.
      (ordo-crew--assign root)
      ;; The watch would also file the weekly rule review, which is a
      ;; pool item and would take w-2.
      (cl-letf (((symbol-function 'ordo-crew--ensure-rule-review) #'ignore))
        (ordo-crew--watch))
      (should (= (length (crew-pool-test--questions root)) 1))
      (should (equal (crew-pool-test--owner root bad) "pool"))
      ;; w-1 is out, so the next good item goes to w-2.
      (let ((good (crew-pool-test--create root "build" "Build")))
        (should (equal (crew-pool-test--owner root good) "w-2@my-app"))
        (should-not (crew-pool-test--session root 1))))))

(ert-deftest crew-pool-item-without-a-branch-or-base-is-not-assigned ()
  (crew-pool-test--with (root 2)
    (let ((review (crew-pool-test--create root "review" "No branch")))
      (should (equal (crew-pool-test--owner root review) "pool"))
      (should (string-match-p "records no branch"
                              (plist-get (car (crew-pool-test--questions root)) :question)))
      (should-not (ordo-crew--member-sessions root)))))

(ert-deftest crew-pool-dirty-directory-gets-no-item ()
  "A slot whose tree is dirty is passed over, and its files are not touched."
  (crew-pool-test--with (root 2)
    (let ((dir (crew-pool-test--dir root 1)))
      (with-temp-file (expand-file-name "left.txt" dir) (insert "left behind\n"))
      (let* ((before (crew-test--git-out dir "status" "--porcelain"))
             (id (crew-pool-test--create root "build" "Build"))
             (question (car (crew-pool-test--questions root))))
        (should (equal (crew-pool-test--owner root id) "w-2@my-app"))
        (should (equal (plist-get question :pool-slot) "w-1@my-app"))
        ;; The item is not held back by a slot's own dirt.
        (should-not (plist-get question :pool-item))
        (should (string-match-p "uncommitted or untracked" (plist-get question :question)))
        (should (equal (crew-test--git-out dir "status" "--porcelain") before))
        (should (equal before "?? left.txt"))))))

(ert-deftest crew-pool-two-failed-starts-wait-for-the-human ()
  (crew-pool-test--with (root 1)
    (let ((id (crew-pool-test--create root "build" "Build")))
      (ordo-session-set-status (crew-pool-test--session root 1) 'failed)
      ;; The slot still owns the item, so it starts again at once.
      (should (= (crew-test--starts) 2))
      (should (equal (crew-pool-test--item (crew-pool-test--session root 1)) id))
      (ordo-session-set-status (crew-pool-test--session root 1) 'failed)
      (should-not (crew-pool-test--session root 1))
      (ordo-crew--watch)
      (should (= (crew-test--starts) 2))
      ;; The human's wake returns the session assignment started, so the
      ;; crew list does not report that nothing is running.
      (let ((woken (ordo-crew-wake (crew-pool-test--name 1) root nil 'human)))
        (should woken)
        (should (eq woken (crew-pool-test--session root 1))))
      (should (= (crew-test--starts) 3))
      (should (equal (crew-pool-test--item (crew-pool-test--session root 1)) id)))))

(ert-deftest crew-pool-stop-ends-the-slots-and-starts-none ()
  (crew-pool-test--with (root 2)
    (crew-pool-test--create root "build" "A")
    (crew-pool-test--create root "build" "B")
    (crew-pool-test--create root "build" "C")
    (should (= (crew-test--starts) 2))
    (should (member (ordo-crew--normal-root root) (ordo-crew--running-roots)))
    (should (= (ordo-crew-stop root t) 2))
    (should-not (ordo-crew--member-sessions root))
    (ordo-crew--watch)
    (should (= (crew-test--starts) 2))))

(ert-deftest crew-pool-started-with-no-work-still-runs ()
  "A started pool with no session is a running crew: the tick reaches it."
  (crew-pool-test--with (root 1)
    (should (equal (ordo-crew--running-roots) (list (ordo-crew--normal-root root))))
    (let ((id (let ((ordo-crew--assigning t)) (crew-pool-test--create root "build" "Late"))))
      (should (equal (crew-pool-test--owner root id) "pool"))
      (ordo-crew--watch)
      (should (equal (crew-pool-test--owner root id) "w-1@my-app")))))

(ert-deftest crew-new-offers-the-pool-and-asks-for-a-kind ()
  (crew-pool-test--with (root 2 :members '((:role "owner" :name "owner-1")))
    (should (equal (ordo-crew--owner-candidates root)
                   '("owner-1@my-app" "pool")))
    (let (prompts)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (prompt coll &rest _)
                   (push (cons prompt coll) prompts)
                   (cond ((string-prefix-p "For" prompt) "pool")
                         ((string-prefix-p "Kind" prompt) "review")
                         (t (car coll)))))
                ((symbol-function 'read-string)
                 (lambda (p &rest _) (if (string-prefix-p "Title" p) "By hand" ""))))
        ;; No branch, so it stays waiting where a test can look at it.
        (let ((ordo-crew--assigning t))
          (call-interactively #'ordo-crew-new)))
      (should (equal (cdr (assoc "Kind: " prompts)) '("build" "review" "fix" "rules")))
      (let ((item (car (last (ordo-crew-queue-list root)))))
        (should (equal (plist-get item :title) "By hand"))
        (should (equal (plist-get item :kind) "review"))
        (should (equal (plist-get item :from) "human"))
        (should (ordo-crew-waiting-pool-item-p item))))
    (should-error (ordo-crew-new root "pool" "T" "b" nil "no-such-kind") :type 'ordo-crew-error)
    (should-error (ordo-crew-new root "pool" "T" "b") :type 'ordo-crew-error)))

(ert-deftest crew-without-a-pool-assigns-nothing ()
  "A profile without :pool: no slot, no assignment, and a w-N member is a member."
  (crew-main-test--with root
    (let ((ordo-crew-profiles `(("p" :root ,root :members ((:role "owner" :name "w-1"))))))
      (ordo-crew-start-profile "p")
      (should-not ordo-crew--pools)
      (should-not (ordo-crew--assign root))
      (should-not (ordo-crew--slot-p "w-1@my-app" root))
      (should (equal (ordo-crew--owner-candidates root) '("w-1@my-app")))
      (let ((session (ordo-crew-member-session "w-1@my-app" root)))
        (crew-test--ready session)
        (ordo-crew--notify "w-1@my-app" root "a nudge")
        (should (member "a nudge" (crew-test--prompts session)))))))

;;; The pool: slot directories (2026-12-29)

(defun crew-pool-test--status (dir)
  "What `git status --porcelain' prints in DIR."
  (crew-test--git-out dir "status" "--porcelain"))

(defun crew-pool-test--working (root n title)
  "File a build item TITLE, which slot N of ROOT takes; claim it on a branch.
The branch is named after TITLE, has one commit and is recorded on the
item.  Returns the item's id."
  (let ((id (crew-pool-test--create root "build" title)))
    (should (equal (crew-pool-test--owner root id) (crew-pool-test--name n)))
    (crew-test--ready (crew-pool-test--session root n))
    (ordo-crew-queue-claim root (crew-pool-test--name n) id)
    (crew-pool-test--commit (crew-pool-test--dir root n) title (concat title ".txt"))
    ;; The build brief tells a builder to record its branch when it makes it.
    (ordo-crew-queue-checkpoint root (crew-pool-test--name n) id "branch made | next: build" title)
    id))

(defun crew-pool-test--answer (root id)
  "Answer parked item ID of ROOT with its first option, as the human does."
  (cl-letf (((symbol-function 'completing-read) (lambda (_p coll &rest _) (car coll))))
    (ordo-crew-decide-item root id)))

(ert-deftest crew-pool-dead-session-leaves-its-directory-and-resumes ()
  "R10: a build session dies with uncommitted files while its item is ACTIVE.
No file changes, and w-1 starts a new session for the same item."
  (crew-pool-test--with (root 1)
    (let* ((id (crew-pool-test--working root 1 "feat"))
           (dir (crew-pool-test--dir root 1))
           (first (crew-pool-test--session root 1)))
      (with-temp-file (expand-file-name "feat.txt" dir) (insert "half an edit\n"))
      (with-temp-file (expand-file-name "new.txt" dir) (insert "not added\n"))
      (let ((before (crew-pool-test--status dir))
            (head (crew-test--git-out dir "rev-parse" "HEAD")))
        (should (equal before "M feat.txt\n?? new.txt"))
        (ordo-session-set-status first 'failed)
        (should (equal (crew-pool-test--status dir) before))
        (should (equal (crew-pool-test--head dir) "feat"))
        (should (equal (crew-test--git-out dir "rev-parse" "HEAD") head))
        (let ((second (crew-pool-test--session root 1)))
          (should second)
          (should-not (eq second first))
          (should (equal (crew-pool-test--item second) id))
          (should (equal (crew-pool-test--state root id) "ACTIVE"))
          (should-not (crew-pool-test--questions root))
          ;; The human ends that one too: still the same item, same files.
          (ordo-crew-end-member (crew-pool-test--name 1) root)
          (should (equal (crew-pool-test--status dir) before))
          (should (equal (crew-pool-test--head dir) "feat"))
          (should (equal (crew-pool-test--item (crew-pool-test--session root 1)) id)))))))

(ert-deftest crew-pool-dirty-directory-parks-a-question-on-the-human ()
  "R10: a worker closes its item and leaves an untracked file.  No file
changes, w-1 gets no new item, and the human has a parked question naming
the directory."
  (crew-pool-test--with (root 1)
    (let* ((id (crew-pool-test--working root 1 "feat"))
           (dir (crew-pool-test--dir root 1))
           (session (crew-pool-test--session root 1))
           (next (crew-pool-test--create root "build" "Next")))
      (with-temp-file (expand-file-name "scratch.txt" dir) (insert "left behind\n"))
      (let ((before (crew-pool-test--status dir)))
        (should (equal before "?? scratch.txt"))
        (ordo-crew-queue-done root (crew-pool-test--name 1) id "ITEM x | DONE | sha none")
        (crew-test--turn session)
        (should (eq (ordo-session-status session) 'done))
        (should (equal (crew-pool-test--status dir) before))
        ;; Not detached either: nothing in the directory was changed.
        (should (equal (crew-pool-test--head dir) "feat"))
        (should-not (crew-pool-test--session root 1))
        (should (equal (crew-pool-test--owner root next) "pool"))
        (should (= (crew-test--starts) 1))
        (let ((question (car (crew-pool-test--questions root))))
          (should (= (length (crew-pool-test--questions root)) 1))
          (should (equal (plist-get question :state) "PARKED"))
          (should (equal (plist-get question :owner) "human"))
          (should (equal (plist-get question :from) "pool"))
          (should (equal (plist-get question :pool-slot) "w-1@my-app"))
          (should (string-match-p (regexp-quote (abbreviate-file-name dir))
                                  (plist-get question :question)))
          (should (string-match-p (regexp-quote (abbreviate-file-name dir))
                                  (plist-get question :title)))
          (should (string-match-p "w-1" (plist-get question :title)))
          (should (assoc (ordo-crew--normal-root root) (ordo-crew-parked))))
        ;; The mark is in the queue: a restart of the crew keeps the slot out.
        (ordo-crew-stop root)
        (ordo-crew-start-profile "p")
        (ordo-crew--watch)
        (should-not (crew-pool-test--session root 1))
        (should (equal (crew-pool-test--owner root next) "pool"))
        (should (= (length (crew-pool-test--questions root)) 1))
        (should (equal (crew-pool-test--status dir) before))))))

(ert-deftest crew-pool-clean-directory-is-detached-when-the-session-ends ()
  "The clean case: HEAD is detached at the job's commit, and the branch can
then be checked out in a second worktree."
  (crew-pool-test--with (root 1)
    (let* ((id (crew-pool-test--working root 1 "feat"))
           (dir (crew-pool-test--dir root 1))
           (sha (crew-test--git-out dir "rev-parse" "HEAD"))
           (session (crew-pool-test--session root 1)))
      (should (equal (crew-pool-test--head dir) "feat"))
      (ordo-crew-queue-done root (crew-pool-test--name 1) id
                            (format "ITEM x | DONE | branch feat | sha %s" sha))
      (crew-test--turn session)
      (should (eq (ordo-session-status session) 'done))
      (should (equal (crew-pool-test--head dir) "HEAD"))
      (should (equal (crew-test--git-out dir "rev-parse" "HEAD") sha))
      (should (equal (crew-pool-test--status dir) ""))
      (should-not (crew-pool-test--questions root))
      (let ((second (concat (file-name-directory (directory-file-name root)) "second")))
        (crew-test--git root "worktree" "add" "-q" second "feat")
        (should (equal (crew-pool-test--head second) "feat"))))))

(ert-deftest crew-pool-parked-item-frees-a-clean-directory ()
  "A parked item is not open work: the clean directory is detached, and the
slot takes the next waiting item."
  (crew-pool-test--with (root 1)
    (let* ((id (crew-pool-test--working root 1 "feat"))
           (dir (crew-pool-test--dir root 1))
           (session (crew-pool-test--session root 1))
           (base (crew-test--git-out root "rev-parse" "HEAD")))
      (ordo-crew-queue-park root (crew-pool-test--name 1) id "Which? (1) a; (2) b")
      (let ((ordo-crew--assigning t))
        (crew-test--turn session))
      (should (equal (crew-pool-test--head dir) "HEAD"))
      (let ((next (crew-pool-test--create root "build" "Next")))
        (should (equal (crew-pool-test--owner root next) "w-1@my-app"))
        (should (equal (crew-test--git-out dir "rev-parse" "HEAD") base))))))

(ert-deftest crew-pool-answer-with-a-dirty-tree-parks-the-question-again ()
  "The human answers while the tree is still dirty: the question is parked
again and the slot stays out.  Answered with a clean tree, the directory
is detached and the slot takes work."
  (crew-pool-test--with (root 1)
    (let* ((id (crew-pool-test--working root 1 "feat"))
           (dir (crew-pool-test--dir root 1))
           (session (crew-pool-test--session root 1))
           (next (crew-pool-test--create root "build" "Next")))
      (with-temp-file (expand-file-name "scratch.txt" dir) (insert "left behind\n"))
      (ordo-crew-queue-done root (crew-pool-test--name 1) id "ITEM x | DONE | sha none")
      (crew-test--turn session)
      (let* ((question (plist-get (car (crew-pool-test--questions root)) :id))
             (before (crew-pool-test--status dir)))
        (crew-pool-test--answer root question)
        (should (equal (crew-pool-test--state root question) "PARKED"))
        (should (equal (plist-get (car (crew-pool-test--questions root)) :id) question))
        (should (= (length (seq-filter (lambda (line) (string-match-p "parked on human by human" line))
                                       (plist-get (ordo-crew-queue-get root question) :log)))
                   2))
        (should (string-match-p "uncommitted or untracked"
                                (plist-get (ordo-crew-queue-get root question) :question)))
        (should (equal (crew-pool-test--status dir) before))
        (should (equal (crew-pool-test--head dir) "feat"))
        (should-not (crew-pool-test--session root 1))
        (should (equal (crew-pool-test--owner root next) "pool"))
        ;; The human removes the file and answers again.
        (delete-file (expand-file-name "scratch.txt" dir))
        (crew-pool-test--answer root question)
        (should (equal (crew-pool-test--state root question) "DONE"))
        (should-not (crew-pool-test--questions root))
        (should (equal (crew-pool-test--owner root next) "w-1@my-app"))
        (should (equal (crew-pool-test--item (crew-pool-test--session root 1)) next))
        ;; Detached, then prepared for the build at its base.
        (should (equal (crew-pool-test--head dir) "HEAD"))
        (should (equal (crew-test--git-out dir "rev-parse" "HEAD")
                       (crew-test--git-out root "rev-parse" "HEAD")))))))

(ert-deftest crew-pool-answer-after-a-failed-preparation-tries-again ()
  (crew-pool-test--with (root 1)
    (let* ((review (crew-pool-test--create root "review" "Review" :branch "late-branch"))
           (question (plist-get (car (crew-pool-test--questions root)) :id)))
      (should (equal (crew-pool-test--owner root review) "pool"))
      ;; The branch now exists, and the human answers.
      (crew-test--git root "branch" "late-branch")
      (crew-pool-test--answer root question)
      (should (equal (crew-pool-test--state root question) "DONE"))
      (should (equal (crew-pool-test--owner root review) "w-1@my-app"))
      (should (equal (crew-pool-test--head (crew-pool-test--dir root 1)) "late-branch")))))

;;; The lead session (2026-12-29, R11 and R12)

(defmacro crew-lead-test--with (spec &rest body)
  "Run BODY as `crew-pool-test--with' does with SPEC, with no lead session known.
Lead sessions BODY starts are ended afterwards."
  (declare (indent 1))
  `(let ((ordo-crew--leads (make-hash-table :test #'equal)))
     (crew-pool-test--with ,spec
       (unwind-protect (progn ,@body)
         (dolist (id (hash-table-keys ordo-crew--leads))
           (when-let* ((session (ordo-session-get id)))
             (ordo-session-end session)))))))

(ert-deftest crew-lead-is-refused-for-a-profile-without-a-pool ()
  (crew-main-test--with root
    (let ((ordo-crew--leads (make-hash-table :test #'equal))
          (ordo-crew-profiles `(("named" :root ,root :members ((:role "owner"))))))
      (should (string-match-p
               "Crew profile named has no pool, so it takes no lead session"
               (cadr (should-error (ordo-crew-lead "named") :type 'user-error))))
      (should-error (ordo-crew-lead "nobody") :type 'user-error)
      (should-not crew-test--backends)
      (should (= (hash-table-count ordo-crew--leads) 0)))))

(ert-deftest crew-lead-that-fails-to-start-is-no-lead ()
  ;; The socket and the backend start can each refuse the session.
  (dolist (failing '(ordo-crew--server-socket ordo-backend-start))
    (crew-lead-test--with (root 1)
      (cl-letf (((symbol-function failing) (lambda (&rest _) (user-error "refused"))))
        (should-error (ordo-crew-lead "p") :type 'user-error))
      (should (= (hash-table-count ordo-crew--leads) 0)))))

(ert-deftest crew-lead-starts-a-session-that-acts-as-lead ()
  (crew-lead-test--with (root 1)
    (let* ((ordo-session-mcp-servers '((:name "user-server" :command "x")))
           (s (ordo-crew-lead "p")))
      (should (equal (ordo-session-project s) root))
      (should (equal (ordo-session-title s) "lead: p"))
      (should (equal (plist-get (car (ordo-session-mcp-servers s)) :name) "user-server"))
      (should (equal (crew-test--env s "CREW_AGENT") "lead"))
      (should (equal (crew-test--env s "CREW_PROJECT") root))
      (should (equal (crew-test--env s "CREW_EMACS_SOCKET") "/tmp/test-socket"))
      (should (equal (ordo-crew-session-identity s) (cons "lead" root)))
      ;; It is the human's chat and no member.
      (should-not (ordo-session-crew s))
      (should-not (ordo-crew-session-member s))
      (should-not (ordo-crew--member-sessions root))
      (should-not (crew-test--prompts s))
      ;; Its first message is the lead protocol, sent once.
      (crew-test--turn s)
      (let ((first (car (crew-test--prompts s))))
        (should (string-prefix-p "You are a lead for the crew of project my-app." first))
        (should (string-match-p "kinds of job: build, review, fix, rules\\." first))
        (should (string-suffix-p (ordo-crew--text ordo-crew--lead-protocol) first)))
      (crew-test--turn s)
      (should (= (length (crew-test--prompts s)) 1))
      ;; The crew's own bookkeeping leaves it alone.
      (ordo-crew--heard "lead" root nil)
      (ordo-crew--notify "lead" root "hello")
      ;; The weekly rule review would give the pool an item to start.
      (cl-letf (((symbol-function 'ordo-crew--ensure-rule-review) #'ignore))
        (ordo-crew--watch))
      (should (= (length (crew-test--prompts s)) 1))
      (should (eq (ordo-session-status s) 'idle))
      (should (= (ordo-crew-stop root) 0))
      (should (eq (ordo-session-status s) 'idle))
      (ordo-session-end s)
      (should-not (ordo-crew-session-identity s)))))

;; The :lead-brief profile key (2026-12-30, P9)

(defun crew-lead-test--brief-file (root)
  "The file name the :lead-brief tests use, beside ROOT."
  (expand-file-name "lead-brief.md" (file-name-directory (directory-file-name root))))

(ert-deftest crew-lead-brief-follows-the-lead-protocol ()
  (crew-lead-test--with (root 1 :lead-brief (crew-lead-test--brief-file root))
    (with-temp-file (crew-lead-test--brief-file root)
      (insert "PROJECT RULE: ask before you file a fix.\n"))
    (should (equal (ordo-crew--lead-brief root) (crew-lead-test--brief-file root)))
    (let ((s (ordo-crew-lead "p")))
      (crew-test--turn s)
      (let ((first (car (crew-test--prompts s)))
            (protocol (ordo-crew--text ordo-crew--lead-protocol)))
        (should (string-prefix-p "You are a lead for the crew of project my-app." first))
        (should (string-suffix-p
                 (concat protocol "\n\nPROJECT RULE: ask before you file a fix.")
                 first))))))

(ert-deftest crew-lead-is-refused-for-an-unreadable-lead-brief ()
  (crew-lead-test--with (root 1 :lead-brief (crew-lead-test--brief-file root))
    (let ((backends (length crew-test--backends)))
      (should (string-match-p
               (regexp-quote (crew-lead-test--brief-file root))
               (cadr (should-error (ordo-crew-lead "p") :type 'user-error))))
      (should (= (length crew-test--backends) backends))
      (should (= (hash-table-count ordo-crew--leads) 0)))))

(ert-deftest crew-lead-is-refused-for-a-lead-brief-that-is-a-directory ()
  (crew-lead-test--with (root 1 :lead-brief root)
    (let ((backends (length crew-test--backends)))
      (should-error (ordo-crew-lead "p") :type 'user-error)
      (should (= (length crew-test--backends) backends))
      (should (= (hash-table-count ordo-crew--leads) 0)))))

(ert-deftest crew-lead-without-a-lead-brief-sends-the-protocol-alone ()
  (crew-lead-test--with (root 1)
    (should-not (ordo-crew--lead-brief root))
    (let ((s (ordo-crew-lead "p")))
      (crew-test--turn s)
      (should (equal (car (crew-test--prompts s))
                     (concat "You are a lead for the crew of project my-app.  Your \
crew_* tools act as `lead`.  Its pool takes these kinds of job: build, review, fix, \
rules.\n\n"
                             (ordo-crew--text ordo-crew--lead-protocol)))))))

(ert-deftest crew-lead-sessions-take-no-place-in-the-pool ()
  "R12: a pool of three with two lead sessions still runs three workers."
  (crew-lead-test--with (root 3 :max-awake 3)
    (let ((leads (list (ordo-crew-lead "p") (ordo-crew-lead "p"))))
      (mapc #'crew-test--ready leads)
      (should-not (eq (car leads) (cadr leads)))
      (dotimes (n 3) (crew-pool-test--create root "build" (format "Job %d" n)))
      (should (crew-pool-test--session root 1))
      (should (crew-pool-test--session root 2))
      (should (crew-pool-test--session root 3))
      (should (= (length (ordo-crew--member-sessions root)) 3))
      (should-not (seq-intersection leads (ordo-crew--member-sessions root)))
      (should (equal (ordo-crew-members root)
                     '("human" "w-1@my-app" "w-2@my-app" "w-3@my-app")))
      ;; Five sessions run: the three workers and the two leads.
      (should (= (crew-test--starts) 5))
      (should-not (seq-filter #'ordo-crew-waiting-pool-item-p (ordo-crew-queue-list root))))))

(ert-deftest crew-rule-review-is-a-rules-item-in-a-pool-without-a-lead-member ()
  (crew-lead-test--with (root 1)
    (let* ((id (let ((ordo-crew--pools nil))
                 (ordo-crew--ensure-rule-review root crew-test--week-50)))
           (item (ordo-crew-queue-get root id)))
      (should (ordo-crew-waiting-pool-item-p item))
      (should (equal (plist-get item :kind) "rules"))
      (should (equal (plist-get item :from) "ordo"))
      (should (equal (plist-get item :title) "Weekly rule review 2026-W50"))
      (should (equal (plist-get item :brief)
                     (format "Review the rules in %s, as your WEEKLY rule says."
                             (expand-file-name "crew/briefs/HISTORY.md"
                                               ordo-crew--package-dir))))
      ;; Once a week, and a lead session is nobody to give it to.
      (ordo-crew-lead "p")
      (should (equal (ordo-crew--ensure-rule-review root crew-test--week-50) id))
      (should (= (length (ordo-crew-queue-list root)) 1))
      ;; Assignment gives it to a worker like any pool item.
      (ordo-crew--assign root)
      (should (equal (crew-pool-test--item (crew-pool-test--session root 1)) id)))))

(ert-deftest crew-rule-review-goes-to-a-lead-member-in-a-pool-root ()
  (crew-lead-test--with (root 1 :members '((:role "lead")))
    (should-not (ordo-crew--pool-refusal root))
    (should (ordo-crew-member-session "lead@my-app" root))
    (let ((item (ordo-crew-queue-get
                 root (ordo-crew--ensure-rule-review root crew-test--week-50))))
      (should (equal (plist-get item :owner) "lead@my-app"))
      (should-not (plist-get item :kind))
      (should (string-match-p "HISTORY\\.md, as your WEEKLY rule says" (plist-get item :brief))))
    (should-not (seq-find #'ordo-crew-pool-item-p (ordo-crew-queue-list root)))))

;; Decides when a lead hears from the crew: once, when the pool has
;; finished its work, with what landed.
(ert-deftest crew-lead-is-told-once-when-the-pool-goes-idle ()
  (crew-lead-test--with (root 1)
    (let* ((ordo-crew--pool-busy (make-hash-table :test #'equal))
           (ordo-crew--lead-news (make-hash-table :test #'equal))
           (s (ordo-crew-lead "p"))
           (queue nil))
      (crew-test--turn s)
      (cl-letf (((symbol-function 'ordo-crew-queue-list) (lambda (&rest _) queue)))
        ;; A pool that never had work says nothing.
        (ordo-crew--note-idle root)
        (should (= (length (crew-test--prompts s)) 1))
        (setq queue '((:id "a" :kind "build" :state "ACTIVE" :owner "w-1@my-app")))
        (ordo-crew--note-idle root)
        (should (= (length (crew-test--prompts s)) 1))
        ;; The gate running a bundle is still work.
        (setq queue '((:id "a" :kind "build" :state "DONE" :owner "w-1@my-app")
                      (:id "b" :from "gate" :state "ACTIVE" :owner "gate")))
        (ordo-crew--note-idle root)
        (should (= (length (crew-test--prompts s)) 1))
        ;; A bundle parked on the human is not.
        (ordo-crew--lead-news root "bundle b on main at abc1234: T-1")
        (setq queue '((:id "a" :kind "build" :state "DONE" :owner "w-1@my-app")
                      (:id "b" :from "gate" :state "PARKED" :owner "human")))
        (ordo-crew--note-idle root)
        (crew-test--turn s)
        (let ((told (car (last (crew-test--prompts s)))))
          (should (= (length (crew-test--prompts s)) 2))
          (should (string-prefix-p "CREW IDLE." told))
          (should (string-match-p "^- bundle b on main at abc1234: T-1$" told))
          (should (string-match-p "Questions parked on the human: 1\\." told)))
        ;; Told once, and the landed line is not repeated.
        (ordo-crew--note-idle root)
        (should (= (length (crew-test--prompts s)) 2))
        (should-not (gethash root ordo-crew--lead-news))))))

(ert-deftest crew-lead-that-has-not-had-its-protocol-is-not-told ()
  (crew-lead-test--with (root 1)
    (let ((s (ordo-crew-lead "p")))
      (ordo-crew--tell-leads root "CREW IDLE.")
      (crew-test--turn s)
      (should (= (length (crew-test--prompts s)) 1))
      (should (string-prefix-p "You are a lead" (car (crew-test--prompts s)))))))

(ert-deftest crew-lead-protocol-rules-have-ledger-rows ()
  (let* ((file (expand-file-name "crew/briefs/HISTORY.md" ordo-crew--package-dir))
         (ledger (with-temp-buffer (insert-file-contents file) (buffer-string)))
         (labels (crew-test--brief-rule-labels '("lead-protocol")))
         (text (ordo-crew--text ordo-crew--lead-protocol)))
    (dolist (label '("ONE ITEM PER UNIT" "SPLIT ONLY INDEPENDENT PARTS" "LIST BEFORE YOU FILE"
                     "ASK IN THE CHAT" "FILING" "OUTCOMES" "STEERING"))
      (should (member label labels)))
    (dolist (label labels)
      (should (string-match-p (format "^| %s (lead-protocol)" (regexp-quote label)) ledger)))
    ;; The examples of the design's criteria, and the tool arguments.
    (dolist (part '("adds an API endpoint and separately fixes an unrelated report query"
                    "adds a column and the screen that shows it"
                    "allow_duplicate_ref"
                    "Order entry save takes 4 seconds, bring it under 1"
                    "`owner` is `pool`, `kind` is `build`"
                    "call crew_list with its ref"))
      (should (string-match-p (regexp-quote part) text)))))

;;; Items of a member the profile dropped (2026-12-29, R18)

(defun crew-dropped-test--item (root &rest keys)
  "An item in ROOT owned by owner-1, whom no profile names; return its id."
  (apply #'ordo-crew-queue-create root "human" :title "Left behind"
         :owner "owner-1@my-app" :brief "Finish the report." keys))

(defun crew-dropped-test--parkings (root id)
  "How often the pool parked item ID of ROOT on the human."
  (seq-count (lambda (line) (string-match-p "\\] parked on human by pool: " line))
             (plist-get (ordo-crew-queue-get root id) :log)))

(ert-deftest crew-dropped-a-kind-answer-makes-a-waiting-pool-item ()
  "R18."
  (crew-pool-test--with (root 1)
    (let* ((id (crew-dropped-test--item root :ref "PRL-3" :branch "crew/3-report"))
           (before (ordo-crew-queue-get root id))
           (mine (ordo-crew-queue-create root "w-1@my-app" :title "Ask" :owner "human"))
           (gates (ordo-crew-queue-create root "gate" :title "Gate" :owner "gate")))
      (ordo-crew-start-profile "p")
      (let ((item (ordo-crew-queue-get root id)))
        (should (equal (plist-get item :state) "PARKED"))
        (should (equal (plist-get item :owner) "owner-1@my-app"))
        (should (equal (plist-get item :dropped-owner) "owner-1@my-app"))
        (should (string-match-p "owner-1@my-app owns this item and is no longer a member"
                                (plist-get item :question)))
        (should (equal (ordo-crew--options (plist-get item :question))
                       '("1 — build" "2 — review" "3 — fix" "4 — rules" "5 — cancel")))
        (should (member id (mapcar (lambda (pair) (plist-get (cdr pair) :id))
                                   (ordo-crew-parked)))))
      ;; The human's and the gate's own items are nobody's leftovers.
      (should (equal (crew-pool-test--state root mine) "PENDING"))
      (should (equal (crew-pool-test--state root gates) "PENDING"))
      ;; Starting again parks nothing a second time.
      (ordo-crew-start-profile "p")
      (should (= (crew-dropped-test--parkings root id) 1))
      (should-not (ordo-crew--member-sessions root))
      ;; The answer, as the decision prompt writes it.
      (let ((ordo-crew--pools nil))
        (ordo-crew-queue-decide root id "1 — build"))
      (let ((item (ordo-crew-queue-get root id)))
        (should (ordo-crew-waiting-pool-item-p item))
        (should (equal (plist-get item :kind) "build"))
        (should-not (plist-get item :dropped-owner))
        (dolist (key '(:ref :branch :base :brief :title))
          (should (plist-get before key))
          (should (equal (plist-get item key) (plist-get before key))))
        (should (equal (car (plist-get item :log)) (car (plist-get before :log))))
        (should (string-match-p
                 "pool: owner-1@my-app is no longer a member, so this is now a pool item of kind build"
                 (car (last (plist-get item :log))))))
      ;; It is then assigned like any pool item.
      (ordo-crew--assign root)
      (should (equal (crew-pool-test--item (crew-pool-test--session root 1)) id))
      (should (= (crew-dropped-test--parkings root id) 1)))))

(ert-deftest crew-dropped-an-active-item-waits-again-as-the-kind-chosen ()
  "R18: a kind's name alone answers too, and a claimed item goes back to PENDING."
  (crew-pool-test--with (root 1)
    (let ((id (crew-dropped-test--item root)))
      (ordo-crew-queue-claim root "owner-1@my-app" id)
      (should (equal (crew-pool-test--state root id) "ACTIVE"))
      (ordo-crew-start-profile "p")
      (should (equal (crew-pool-test--state root id) "PARKED"))
      (let ((ordo-crew--pools nil))
        (ordo-crew-queue-decide root id "fix"))
      (let ((item (ordo-crew-queue-get root id)))
        (should (ordo-crew-waiting-pool-item-p item))
        (should (equal (plist-get item :kind) "fix"))))))

(ert-deftest crew-dropped-cancel-cancels-the-item ()
  "R18."
  (crew-pool-test--with (root 1)
    (let ((id (crew-dropped-test--item root)))
      (ordo-crew-start-profile "p")
      (ordo-crew-queue-decide root id "5 — cancel")
      (let ((item (ordo-crew-queue-get root id)))
        (should (equal (plist-get item :state) "CANCELED"))
        (should (equal (plist-get item :owner) "owner-1@my-app"))
        (should-not (plist-get item :kind)))
      (should-not (ordo-crew--member-sessions root))
      (ordo-crew-start-profile "p")
      (should (equal (crew-pool-test--state root id) "CANCELED")))))

(ert-deftest crew-dropped-an-unrecognised-answer-parks-the-question-again ()
  "R18."
  (crew-pool-test--with (root 1)
    (let* ((id (crew-dropped-test--item root))
           (question (progn (ordo-crew-start-profile "p")
                            (plist-get (ordo-crew-queue-get root id) :question))))
      ;; Only an option as the prompt offers it, or an answer's name, decides.
      (dolist (answer '("later" "9" "0" "deploy" "2" "(2) Review" "2 — fix" "6 — review"))
        (ordo-crew-queue-decide root id answer)
        (let ((item (ordo-crew-queue-get root id)))
          (should (equal (plist-get item :state) "PARKED"))
          (should (equal (plist-get item :owner) "owner-1@my-app"))
          (should-not (plist-get item :kind))
          (should (equal (plist-get item :question) question))))
      (should (= (crew-dropped-test--parkings root id) 9))
      (should-not (ordo-crew--member-sessions root))
      (let ((ordo-crew--pools nil))
        (ordo-crew-queue-decide root id "review"))
      (should (equal (plist-get (ordo-crew-queue-get root id) :kind) "review")))))

(ert-deftest crew-dropped-an-answer-to-the-old-owners-question-parks-the-item ()
  "The old owner's own question is on the human already.  Its answer
cannot go back to an owner no session serves, so the kind is asked then."
  (crew-pool-test--with (root 1)
    (let ((id (crew-dropped-test--item root)))
      (ordo-crew-queue-park root "owner-1@my-app" id "Which report? (1) sales; (2) stock")
      (ordo-crew-start-profile "p")
      (let ((item (ordo-crew-queue-get root id)))
        (should (equal (plist-get item :question) "Which report? (1) sales; (2) stock"))
        (should-not (plist-get item :dropped-owner)))
      (should (= (crew-dropped-test--parkings root id) 0))
      ;; "1" answers the old question.  It does not choose `build'.
      (ordo-crew-queue-decide root id "1 — sales")
      (let ((item (ordo-crew-queue-get root id)))
        (should (equal (plist-get item :state) "PARKED"))
        (should (equal (plist-get item :dropped-owner) "owner-1@my-app"))
        (should-not (plist-get item :kind))
        (should (string-match-p "(5) cancel" (plist-get item :question)))))))

;;; The pool: review findings of 2026-12-29 (resume, held branches, R4b, R4c)

(defun crew-pool-test--finish (root n id)
  "Slot N of ROOT closes item ID, and its session ends with the turn."
  (let ((session (crew-pool-test--session root n)))
    (ordo-crew-queue-done root (crew-pool-test--name n) id "ITEM x | DONE | sha none")
    (crew-test--turn session)
    (should (eq (ordo-session-status session) 'done))))

(defun crew-pool-test--parked-build (root title &optional record)
  "Slot 1 of ROOT builds TITLE on a branch of that name, then parks it.
With RECORD the builder records the branch through crew_checkpoint, as
its brief says.  The session ends.  Returns the item's id."
  (let* ((me (crew-pool-test--name 1))
         (id (crew-pool-test--create root "build" title))
         (session (crew-pool-test--session root 1)))
    (should (equal (crew-pool-test--item session) id))
    (crew-test--ready session)
    (ordo-crew-queue-claim root me id)
    (crew-pool-test--commit (crew-pool-test--dir root 1) title (concat title ".txt"))
    (when record
      (ordo-crew--rpc-dispatch me root "checkpoint"
                               `((id . ,id) (text . "branch made | next: ask") (branch . ,title))))
    (ordo-crew-queue-park root me id "Which way? (1) left; (2) right")
    (crew-test--turn session)
    (should (eq (ordo-session-status session) 'done))
    id))

(ert-deftest crew-pool-decided-item-resumes-on-its-recorded-branch ()
  "A parked build does not hold the directory.  The slot works and closes
another item, and the decided item then starts on its recorded branch."
  (crew-pool-test--with (root 1)
    (let* ((dir (crew-pool-test--dir root 1))
           (a (crew-pool-test--parked-build root "feat-a" t))
           (b (crew-pool-test--working root 1 "feat-b")))
      (should (equal (plist-get (ordo-crew-queue-get root a) :branch) "feat-a"))
      (should (equal (crew-pool-test--head dir) "feat-b"))
      (crew-pool-test--finish root 1 b)
      (should (equal (crew-pool-test--head dir) "HEAD"))
      (crew-pool-test--answer root a)
      (let ((session (crew-pool-test--session root 1)))
        (should session)
        (should (equal (crew-pool-test--item session) a))
        (should (equal (crew-pool-test--head dir) "feat-a"))
        (should-not (crew-pool-test--questions root))))))

(ert-deftest crew-pool-decided-item-without-a-branch-resumes-at-its-base ()
  "The same with no recorded branch: the directory is detached at the base."
  (crew-pool-test--with (root 1)
    (let* ((dir (crew-pool-test--dir root 1))
           (base (crew-test--git-out root "rev-parse" "HEAD"))
           (a (crew-pool-test--parked-build root "feat-a"))
           (b (crew-pool-test--working root 1 "feat-b")))
      ;; Decided while the slot still works B, whose directory is left
      ;; at B's commit when its session ends.
      (crew-pool-test--answer root a)
      (should (equal (crew-pool-test--item (crew-pool-test--session root 1)) b))
      (crew-pool-test--finish root 1 b)
      (let ((session (crew-pool-test--session root 1)))
        (should session)
        (should (equal (crew-pool-test--item session) a))
        (should (equal (crew-pool-test--head dir) "HEAD"))
        (should (equal (crew-test--git-out dir "rev-parse" "HEAD") base))
        (should-not (crew-pool-test--questions root))))))

(ert-deftest crew-pool-dirty-tree-off-the-items-branch-parks-the-slot ()
  "A slot that has to resume an item finds a dirty tree that is not on the
item's branch: no file changes, no session starts and a question is parked."
  (crew-pool-test--with (root 1)
    (let* ((dir (crew-pool-test--dir root 1))
           (a (crew-pool-test--parked-build root "feat-a" t))
           (b (crew-pool-test--working root 1 "feat-b")))
      (crew-pool-test--answer root a)
      (with-temp-file (expand-file-name "scratch.txt" dir) (insert "left behind\n"))
      (let ((before (crew-pool-test--status dir))
            (head (crew-test--git-out dir "rev-parse" "HEAD")))
        (crew-pool-test--finish root 1 b)
        (should-not (crew-pool-test--session root 1))
        (should (equal (crew-pool-test--status dir) before))
        (should (equal (crew-pool-test--head dir) "feat-b"))
        (should (equal (crew-test--git-out dir "rev-parse" "HEAD") head))
        (should (equal (crew-pool-test--state root a) "ACTIVE"))
        (let ((question (car (crew-pool-test--questions root))))
          (should (= (length (crew-pool-test--questions root)) 1))
          (should (equal (plist-get question :pool-slot) "w-1@my-app"))
          (should (string-match-p
                   (format "uncommitted or untracked files, and it is not on the branch of item %s" a)
                   (plist-get question :question)))
          ;; Item 4: answered with a clean tree, the directory is not
          ;; detached first, and the slot goes on with its item.
          (delete-file (expand-file-name "scratch.txt" dir))
          (cl-letf* ((real (symbol-function 'ordo-crew--slot-git))
                     (calls nil)
                     ((symbol-function 'ordo-crew--slot-git)
                      (lambda (directory &rest args)
                        (push args calls)
                        (apply real directory args))))
            (crew-pool-test--answer root (plist-get question :id))
            (should (equal calls '(("checkout" "feat-a" "--")))))
          (should (equal (crew-pool-test--state root (plist-get question :id)) "DONE"))
          (should (equal (crew-pool-test--item (crew-pool-test--session root 1)) a))
          (should (equal (crew-pool-test--head dir) "feat-a")))))))

(ert-deftest crew-pool-answer-with-an-open-item-keeps-the-dirty-test ()
  "Item 4: a slot that owns an open item and answers with a dirty tree is
parked again, and nothing is checked out."
  (crew-pool-test--with (root 1)
    (let* ((dir (crew-pool-test--dir root 1))
           (a (crew-pool-test--parked-build root "feat-a" t))
           (b (crew-pool-test--working root 1 "feat-b")))
      (crew-pool-test--answer root a)
      (with-temp-file (expand-file-name "scratch.txt" dir) (insert "left behind\n"))
      (crew-pool-test--finish root 1 b)
      (let ((question (plist-get (car (crew-pool-test--questions root)) :id))
            (before (crew-pool-test--status dir)))
        (crew-pool-test--answer root question)
        (should (equal (crew-pool-test--state root question) "PARKED"))
        (should (equal (crew-pool-test--status dir) before))
        (should (equal (crew-pool-test--head dir) "feat-b"))
        (should-not (crew-pool-test--session root 1))
        (should (equal (crew-pool-test--owner root a) "w-1@my-app"))))))

(ert-deftest crew-pool-a-branch-in-an-idle-slots-directory-is-held ()
  "A slot with no session whose directory is on branch B holds B: a waiting
review for B is not given to a free slot, no question is parked and the
free slot stays in assignment."
  (crew-pool-test--with (root 2)
    (let ((dir-1 (crew-pool-test--dir root 1))
          review)
      (crew-pool-test--commit dir-1 "feat" "f.txt")
      ;; w-1 is out of assignment and has no session.
      (with-temp-file (expand-file-name "scratch.txt" dir-1) (insert "left behind\n"))
      (ordo-crew--park-slot root (ordo-crew--slot-spec "w-1@my-app" root) "its directory is dirty")
      (should (equal (ordo-crew--held-branches root "w-2@my-app") '("feat")))
      (should-not (ordo-crew--held-branches root "w-1@my-app"))
      (setq review (crew-pool-test--create root "review" "Review" :branch "feat"))
      (ordo-crew--assign root)
      (should (equal (crew-pool-test--owner root review) "pool"))
      (should-not (ordo-crew--member-sessions root))
      (should (= (length (crew-pool-test--questions root)) 1))
      (should (equal (crew-pool-test--head (crew-pool-test--dir root 2)) "HEAD"))
      ;; w-2 is still in assignment.
      (let ((build (crew-pool-test--create root "build" "Build")))
        (should (equal (crew-pool-test--owner root build) "w-2@my-app"))
        (should (equal (crew-pool-test--owner root review) "pool"))))))

(ert-deftest crew-pool-a-failing-status-is-not-clean ()
  "A directory where `git status' fails gets no checkout and no item."
  (crew-pool-test--with (root 2)
    (let ((dir (crew-pool-test--dir root 1))
          (calls nil))
      (delete-file (expand-file-name ".git" dir))
      (should (string-match-p "`git status` failed" (ordo-crew--slot-dirt dir)))
      (should-not (ordo-crew--slot-dirt (crew-pool-test--dir root 2)))
      (cl-letf* ((real (symbol-function 'ordo-crew--slot-git))
                 ((symbol-function 'ordo-crew--slot-git)
                  (lambda (directory &rest args)
                    (push directory calls)
                    (apply real directory args))))
        (let ((id (crew-pool-test--create root "build" "Build")))
          (should (equal (crew-pool-test--owner root id) "w-2@my-app"))
          (should-not (member dir calls))
          (should-not (crew-pool-test--session root 1))
          (let ((question (car (crew-pool-test--questions root))))
            (should (equal (plist-get question :pool-slot) "w-1@my-app"))
            (should (string-match-p "`git status` failed" (plist-get question :question)))))))))

(ert-deftest crew-a-pool-refuses-a-directory-that-is-no-worktree-of-its-own ()
  (crew-main-test--with root
    (let* ((base (file-name-as-directory (make-temp-file "crew-pool" t)))
           (ordo-crew-roles '(("owner" :brief "b" :backend "claude")))
           (inside (file-name-as-directory (expand-file-name "repo" base)))
           (ordo-crew-profiles
            `(("inside" :root ,(concat base "inside-root/")
               :pool (:size 1 :directory ,(concat inside "sub-%d/")))
              ("is-root" :root ,(concat base "app-1/")
               :pool (:size 1 :directory ,(concat base "app-%d/"))))))
      (dolist (dir (list (concat base "inside-root/") (concat inside "sub-1/") (concat base "app-1/")))
        (make-directory dir t))
      (crew-test--git inside "init" "-q")
      (crew-test--git (concat base "app-1/") "init" "-q")
      (let ((err (should-error (ordo-crew-start-profile "inside") :type 'user-error)))
        (should (string-match-p
                 (format "Crew slot w-1: its directory %s is not a git worktree of its own: \
it is inside the repository at "
                         (regexp-quote (concat inside "sub-1/")))
                 (cadr err))))
      (let ((err (should-error (ordo-crew-start-profile "is-root") :type 'user-error)))
        (should (string-match-p
                 (format "Crew slot w-1: its directory %s is the crew's root; give each slot \
a worktree of its own"
                         (regexp-quote (concat base "app-1/")))
                 (cadr err))))
      (should (= (crew-test--starts) 0)))))

(ert-deftest crew-a-slot-start-checks-the-pool-protocol ()
  "Item 9: a slot gets the pool protocol, so that is the file checked."
  (let ((ordo-crew-protocol "/nonexistent/protocol.md"))
    (should-not (ordo-crew--start-refusal "w-1@my-app" "build" "b" "c-1"))
    (should (string-match-p "no readable protocol file at /nonexistent/protocol.md"
                            (ordo-crew--start-refusal "owner@my-app" "owner" "b"))))
  (let ((ordo-crew--pool-protocol "/nonexistent/pool-protocol.md"))
    (should-not (ordo-crew--start-refusal "owner@my-app" "owner" "b"))
    (should (string-match-p
             "w-1@my-app (build) has no readable protocol file at /nonexistent/pool-protocol.md"
             (ordo-crew--start-refusal "w-1@my-app" "build" "b" "c-1")))))

(ert-deftest crew-pool-an-undeclared-kind-is-parked-on-the-human ()
  "A waiting item and a slot's open item whose kind the crew dropped are
parked once, with the crew's kinds and `cancel' as answers, and no tick
signals for them."
  (crew-pool-test--with (root 1 :kinds '(("docs" :brief "Write the docs.")))
    (let (waiting own messages)
      (let ((ordo-crew--assigning t))
        (setq waiting (crew-pool-test--create root "docs" "Waiting")
              own (crew-pool-test--create root "docs" "Mine"))
        (ordo-crew-queue-assign root own "w-1@my-app")
        (ordo-crew-queue-claim root "w-1@my-app" own))
      ;; The profile no longer declares `docs'.
      (setq ordo-crew-profiles
            (list (cl-list* "p" (org-plist-delete (copy-sequence (cdar ordo-crew-profiles)) :kinds))))
      (should-not (member "docs" (ordo-crew-kind-names root)))
      (cl-letf (((symbol-function 'message)
                 (lambda (format-string &rest args)
                   (when format-string
                     (push (apply #'format format-string args) messages)))))
        (should-not (ordo-crew--assign root))
        (should-not (ordo-crew--assign root)))
      (should-not (seq-find (lambda (text) (string-match-p "no work given\\|not parked" text))
                            messages))
      (should-not (ordo-crew--member-sessions root))
      (dolist (id (list waiting own))
        (let ((item (ordo-crew-queue-get root id)))
          (should (equal (plist-get item :state) "PARKED"))
          (should (= (crew-dropped-test--parkings root id) 1))
          (should (string-match-p "This item's kind is docs, which is no longer a kind of this crew"
                                  (plist-get item :question)))
          (should (equal (ordo-crew--options (plist-get item :question))
                         '("1 — build" "2 — review" "3 — fix" "4 — rules" "5 — cancel")))))
      (should (equal (crew-pool-test--owner root own) "w-1@my-app"))
      ;; A kind makes it a waiting pool item, which is then assigned.
      (ordo-crew-queue-decide root own "1 — build")
      (let ((item (ordo-crew-queue-get root own)))
        (should (equal (plist-get item :kind) "build"))
        (should (seq-find (lambda (line)
                            (string-match-p "pool: docs is no longer a kind of this crew, so this \
is now a pool item of kind build" line))
                          (plist-get item :log))))
      (should (equal (crew-pool-test--item (crew-pool-test--session root 1)) own))
      ;; `cancel' cancels the other.
      (ordo-crew-queue-decide root waiting "cancel")
      (should (equal (crew-pool-test--state root waiting) "CANCELED")))))

(defun crew-pool-test--tool (actor root name &rest arguments)
  "Call crew tool NAME as ACTOR in ROOT through the MCP path.
ARGUMENTS is a plist of argument names and values.  Returns
\(ERROR . TEXT), where ERROR is non-nil for a refusal."
  (let ((result (ordo-crew--mcp-call
                 actor root
                 `((name . ,name)
                   (arguments . ,(cl-loop for (key value) on arguments by #'cddr
                                          collect (cons key value)))))))
    (cons (eq (plist-get result :isError) t)
          (plist-get (aref (plist-get result :content) 0) :text))))

(ert-deftest crew-pool-session-tools-refuse-a-write-on-another-item ()
  "R4c: w-1 works A and also owns C, which the human has just decided.  A
crew_claim or crew_done on C from that session is refused."
  (crew-pool-test--with (root 1)
    (let* ((me (crew-pool-test--name 1))
           (a (crew-pool-test--create root "build" "Job A"))
           (session (crew-pool-test--session root 1))
           c)
      (crew-test--ready session)
      (let ((ordo-crew--assigning t))
        (setq c (crew-pool-test--create root "build" "Job C"))
        (ordo-crew-queue-assign root c me)
        (ordo-crew-queue-park root me c "Which way? (1) left; (2) right")
        (ordo-crew-queue-decide root c "1"))
      (should (equal (ordo-crew--session-item me root) a))
      (let ((before (plist-get (ordo-crew-queue-get root c) :log)))
        (dolist (call `(("crew_claim") ("crew_done" reason "ITEM c | DONE | sha none")
                        ("crew_note" text "a note") ("crew_checkpoint" text "half | rest")
                        ("crew_park" question "Which? (1) a; (2) b")
                        ("crew_handoff" to "pool" kind "review"
                         summary ,(format "ITEM %s | HANDED | sha none | next: review" c))))
          (let ((outcome (apply #'crew-pool-test--tool me root (car call) 'id c (cdr call))))
            (should (car outcome))
            (should (string-match-p
                     (format "%s on %s is refused: this session works item %s and no other"
                             (car call) c a)
                     (cdr outcome)))))
        (should (equal (crew-pool-test--state root c) "PENDING"))
        (should (equal (plist-get (ordo-crew-queue-get root c) :log) before)))
      ;; Reads are as they were, and so are writes on its own item.
      (should-not (car (crew-pool-test--tool me root "crew_show" 'id c)))
      (should-not (car (crew-pool-test--tool me root "crew_mine")))
      (should-not (car (crew-pool-test--tool me root "crew_list")))
      (should-not (car (crew-pool-test--tool me root "crew_claim" 'id a)))
      (should-not (car (crew-pool-test--tool me root "crew_note" 'id a 'text "mine")))
      ;; Anybody who is not held to one item is not refused.
      (should-not (car (crew-pool-test--tool "lead" root "crew_note" 'id c 'text "from the lead"))))))

(ert-deftest crew-pool-another-owned-item-starts-in-a-new-session ()
  "R4c, second half: C starts in a new session when A's ends."
  (crew-pool-test--with (root 1)
    (let* ((me (crew-pool-test--name 1))
           (a (crew-pool-test--create root "build" "Job A"))
           (first (crew-pool-test--session root 1))
           c)
      (crew-test--ready first)
      (let ((ordo-crew--assigning t))
        (setq c (crew-pool-test--create root "build" "Job C"))
        (ordo-crew-queue-assign root c me)
        (ordo-crew-queue-park root me c "Which way? (1) left; (2) right")
        (ordo-crew-queue-decide root c "1"))
      (should-not (car (crew-pool-test--tool me root "crew_claim" 'id a)))
      (should-not (car (crew-pool-test--tool me root "crew_done" 'id a
                                             'reason "ITEM a | DONE | sha none")))
      (should (eq first (crew-pool-test--session root 1)))
      (crew-test--turn first)
      (should (eq (ordo-session-status first) 'done))
      (let ((second (crew-pool-test--session root 1)))
        (should second)
        (should-not (eq second first))
        (should (equal (crew-pool-test--item second) c))
        (should (equal (ordo-crew--session-item me root) c))
        (should-not (car (crew-pool-test--tool me root "crew_claim" 'id c)))))))

(ert-deftest crew-pool-a-leads-note-reaches-the-session-that-works-the-item ()
  "R4b: a lead notes item A while a slot works A.  That session receives
the note, a session that works another item receives nothing, and a note
on an item nobody works starts no session."
  (crew-pool-test--with (root 2)
    (let* ((a (crew-pool-test--create root "build" "Job A"))
           (b (crew-pool-test--create root "build" "Job B"))
           (on-a (crew-pool-test--session root 1))
           (on-b (crew-pool-test--session root 2))
           (c (crew-pool-test--create root "build" "Job C")))
      (should (equal (crew-pool-test--item on-a) a))
      (should (equal (crew-pool-test--item on-b) b))
      (crew-test--ready on-a)
      (crew-test--ready on-b)
      (let ((before-a (crew-test--prompts on-a))
            (before-b (crew-test--prompts on-b)))
        (should-not (car (crew-pool-test--tool "lead" root "crew_note" 'id a 'text "go left")))
        (should (equal (crew-test--prompts on-a)
                       (append before-a
                               (list (format "Note on your crew item %s by lead: go left" a)))))
        (should (equal (crew-test--prompts on-b) before-b))
        (should-not (ordo-crew--get on-b :pending))
        (should (seq-find (lambda (line) (string-suffix-p "note by lead: go left" line))
                          (plist-get (ordo-crew-queue-get root a) :log)))
        ;; The human's note is delivered the same way.
        (ordo-crew-queue-note root "human" b "go right")
        (should (equal (car (last (crew-test--prompts on-b)))
                       (format "Note on your crew item %s by human: go right" b)))
        ;; A worker's note on its own item is not sent back to it.
        (let ((count (length (crew-test--prompts on-a))))
          (should-not (car (crew-pool-test--tool (crew-pool-test--name 1) root
                                                 "crew_note" 'id a 'text "UNDERSTOOD")))
          (should (= (length (crew-test--prompts on-a)) count)))
        ;; C waits: its note stays on the item and starts nothing.
        (let ((prompts (crew-test--all-prompts)))
          (should-not (car (crew-pool-test--tool "lead" root "crew_note" 'id c 'text "later")))
          (should (equal (crew-test--all-prompts) prompts))
          (should (equal (crew-pool-test--owner root c) "pool"))
          (should (= (crew-test--starts) 2)))))))

(ert-deftest crew-pool-a-slot-that-leaves-its-item-untouched-is-stuck ()
  "Item 8: a slot's session is expected to act on its item."
  (crew-pool-test--with (root 1)
    (let* ((me (crew-pool-test--name 1))
           (id (crew-pool-test--create root "build" "Job"))
           (session (crew-pool-test--session root 1)))
      (should (equal (ordo-crew--get session :expected) (list (list id))))
      (crew-test--ready session)
      (ordo-crew--heard me root nil)
      (should-not (ordo-crew--member-stuck session))
      (crew-test--turn session)
      (should (string-match-p (format "has not touched item %s in 2 turns" (regexp-quote id))
                              (ordo-crew--member-stuck session)))
      (ordo-crew--heard me root id)
      (should-not (ordo-crew--member-stuck session)))))

(ert-deftest crew-dropped-a-decision-expects-nothing-of-the-old-owner ()
  "Item 13: the old owner may still be recorded asleep.  A decision on its
item tells it nothing and leaves no expectation behind."
  (crew-pool-test--with (root 1)
    (let ((id (crew-dropped-test--item root)))
      (ordo-crew-start-profile "p")
      (should (equal (crew-pool-test--state root id) "PARKED"))
      (ordo-crew--record-asleep root "owner-1@my-app" '(:role "owner" :name "owner-1"))
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "1 — build")))
        (ordo-crew-decide-item root id))
      (should-not ordo-crew--wake-expected)
      (should-not ordo-crew--wake-queue)
      (should-not (ordo-crew-member-session "owner-1@my-app" root))
      (should (equal (plist-get (ordo-crew-queue-get root id) :kind) "build"))
      (should (equal (crew-pool-test--item (crew-pool-test--session root 1)) id)))))

(ert-deftest crew-dropped-the-humans-answer-wakes-nobody-and-the-item-waits ()
  "R18, by the human's own path: `ordo-crew-decide-item' answers the
question while the dropped owner is still recorded asleep.  No session
starts for that owner, and the item waits for the pool."
  (crew-pool-test--with (root 1)
    (let ((id (crew-dropped-test--item root)))
      (ordo-crew-start-profile "p")
      (ordo-crew--record-asleep root "owner-1@my-app" '(:role "owner" :name "owner-1"))
      (should (ordo-crew--asleep "owner-1@my-app" root))
      ;; Assignment is held, so the item is seen as the decision leaves it.
      (let ((ordo-crew--pools nil))
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_prompt options &rest _)
                     (should (equal options
                                    (list "1 — build" "2 — review" "3 — fix" "4 — rules"
                                          "5 — cancel" ordo-crew--type-own)))
                     "2 — review")))
          (ordo-crew-decide-item root id)))
      (should (= (crew-test--starts) 0))
      (should-not (ordo-crew-member-session "owner-1@my-app" root))
      (should-not ordo-crew--wake-expected)
      (should-not ordo-crew--wake-queue)
      (let ((item (ordo-crew-queue-get root id)))
        (should (ordo-crew-waiting-pool-item-p item))
        (should (equal (plist-get item :kind) "review"))
        (should-not (plist-get item :dropped-owner))))))

(ert-deftest crew-dropped-cancel-tells-the-owners-of-the-items-below ()
  "R18: a cancel cascades, and each owner that loses an item is told as
the `done' verb tells it.  A slot is told by a line on its item."
  (crew-pool-test--with (root 1 :members '((:role "check")))
    (let* ((id (crew-dropped-test--item root))
           (slots (ordo-crew-queue-create root "human" :title "Part" :owner "pool"
                                          :kind "build" :parent id))
           (checks (ordo-crew-queue-create root "human" :title "Look" :owner "check@my-app"
                                           :parent id))
           (gone (ordo-crew-queue-create root "human" :title "Also left"
                                         :owner "owner-2@my-app" :parent id))
           (told nil))
      (should (equal (crew-pool-test--owner root slots) (crew-pool-test--name 1)))
      (ordo-crew-start-profile "p")
      (cl-letf (((symbol-function 'ordo-crew--notify)
                 (lambda (member _root text &optional urgent)
                   (push (list member text urgent) told))))
        (ordo-crew-queue-decide root id "cancel"))
      (dolist (item (list id slots checks gone))
        (should (equal (crew-pool-test--state root item) "CANCELED")))
      (should (equal told
                     (list (list "check@my-app"
                                 (format "Crew item %s was canceled by human. Stop work on it."
                                         checks)
                                 t))))
      (should (seq-find (lambda (line)
                          (string-match-p
                           (format "pool: Crew item %s was canceled by human" slots) line))
                        (plist-get (ordo-crew-queue-get root slots) :log))))))

(ert-deftest crew-dropped-a-profile-without-a-pool-parks-nothing ()
  "R18: only a root with a pool asks, and a member of any profile for the
root still owns its items."
  (crew-main-test--with root
    (let ((ordo-crew-profiles `(("p" :root ,root :members ((:role "owner")))))
          (id (crew-dropped-test--item root)))
      (ordo-crew-start-profile "p")
      (should (equal (plist-get (ordo-crew-queue-get root id) :state) "PENDING"))
      (should-not (ordo-crew--park-dropped-items root))
      (should-not (ordo-crew-parked))))
  (crew-pool-test--with (root 1)
    (let* ((ordo-crew-profiles
            (append ordo-crew-profiles
                    `(("named" :root ,root :members ((:role "owner" :name "owner-1"))))))
           (id (crew-dropped-test--item root)))
      (ordo-crew-start-profile "p")
      (should (equal (crew-pool-test--state root id) "PENDING"))
      (should (equal (crew-pool-test--owner root id) "owner-1@my-app")))))

;;; The design's acceptance: one item from build through review to a green bundle

(defvar ordo-crew-gate-runner)
(defvar ordo-crew-gate-directory)
(defvar ordo-crew-gate-bundle-size)
(defvar ordo-crew-gate-max-wait-minutes)
(declare-function ordo-crew-gate--prop "ordo-crew-gate")

(ert-deftest crew-pool-takes-an-item-from-build-through-review-to-a-passing-bundle ()
  "A pool of 2 with a gate.  A lead files a build item with a ref.  One
session builds it and hands it to review, a second session reviews it,
and the gate cuts, checks and parks the bundle for approval.  The
:after-check command is started with `pass' and the item's id and ref."
  (require 'ordo-crew-gate)
  (pcase-let ((`(,script . ,log) (gate-test--report-script)))
    (let ((ordo-crew-gate-directory (file-name-as-directory (make-temp-file "gate-dir" t)))
          (ordo-crew-gate-runner #'gate-test--sync-run)
          ;; The defaults: the bundle is cut because the crew has stalled.
          (ordo-crew-gate-bundle-size 4)
          (ordo-crew-gate-max-wait-minutes 30))
      (cl-letf (((symbol-function 'ordo-crew-gate--unit-state) (lambda (_) "active")))
        (crew-pool-test--with (root 2 :check '("true") :after-check (list "sh" script))
          (crew-test--git root "config" "user.name" "t")
          (crew-test--git root "config" "user.email" "t@t")
          (let (build review sha builder reviewer bundle)
            ;; The lead files the work.
            (should-not (car (crew-pool-test--tool
                              "lead" root "crew_create" 'title "Stock report"
                              'brief "Add the stock report." 'owner "pool" 'kind "build"
                              'ref "PRL-9")))
            (setq build (plist-get (car (ordo-crew-queue-list root)) :id)
                  builder (crew-pool-test--session root 1))
            (should (= (length (ordo-crew-queue-list root)) 1))
            (should (equal (crew-pool-test--item builder) build))
            (should (equal (plist-get (ordo-crew--get builder :spec) :role) "build"))
            (should (= (crew-test--starts) 1))
            ;; The build session's tool calls.
            (crew-test--ready builder)
            (should-not (car (crew-pool-test--tool (crew-pool-test--name 1) root "crew_claim"
                                                   'id build)))
            (setq sha (crew-pool-test--commit (crew-pool-test--dir root 1) "report" "report.txt"))
            (should-not (car (crew-pool-test--tool
                              (crew-pool-test--name 1) root "crew_checkpoint" 'id build
                              'text "branch made | next: hand off" 'branch "report")))
            (should-not (car (crew-pool-test--tool
                              (crew-pool-test--name 1) root "crew_handoff" 'id build
                              'to "pool" 'kind "review"
                              'summary (format "ITEM %s | HANDED | branch report | sha %s | \
tests 1p/0f | next: review" build sha))))
            (crew-test--turn builder)
            (should (eq (ordo-session-status builder) 'done))
            (should (equal (crew-pool-test--state root build) "HANDED"))
            ;; Assignment starts the review in a new session.
            (setq review (plist-get (seq-find (lambda (item) (equal (plist-get item :kind) "review"))
                                              (ordo-crew-queue-list root))
                                    :id)
                  reviewer (ordo-crew-member-session (crew-pool-test--owner root review) root))
            (should reviewer)
            (should-not (eq reviewer builder))
            (should (equal (crew-pool-test--item reviewer) review))
            (should (equal (plist-get (ordo-crew--get reviewer :spec) :role) "review"))
            (should (= (crew-test--starts) 2))
            (should (equal (plist-get (ordo-crew-queue-get root review) :ref) "PRL-9"))
            (should (equal (crew-pool-test--head (plist-get (ordo-crew--get reviewer :spec) :directory)) "report"))
            ;; The review session's tool calls.
            (crew-test--ready reviewer)
            (let ((me (crew-pool-test--owner root review)))
              (should-not (car (crew-pool-test--tool me root "crew_claim" 'id review)))
              (should-not (car (crew-pool-test--tool
                                me root "crew_done" 'id review
                                'reason (format "ITEM %s | DONE | branch report | sha %s | \
tests 1p/0f" review sha)))))
            (crew-test--turn reviewer)
            (should (eq (ordo-session-status reviewer) 'done))
            (should (equal (ordo-crew-gate--prop (ordo-crew-queue-get root review) "READY") sha))
            ;; The gate cuts, checks and parks for approval.
            (ordo-crew-gate-tick root)
            (setq bundle (seq-find (lambda (item) (equal (plist-get item :from) "gate"))
                                   (ordo-crew-queue-list root)))
            (should (equal (ordo-crew-gate--prop bundle "STATE") "await"))
            (should (equal (plist-get bundle :state) "PARKED"))
            (should (equal (plist-get bundle :owner) "human"))
            (should (equal (gate-test--reports log)
                           (list (format "pass|run|%s|%s=PRL-9"
                                         (plist-get bundle :id) review))))
            (should (= (crew-test--starts) 2))))))))

;;; test-ordo-crew.el ends here
