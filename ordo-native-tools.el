;;; ordo-native-tools.el --- native loop: the tools and their permission rule -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:

;; The six tools a native session's model can call -- read, write, edit,
;; shell, grep and find -- and the rule that decides which calls ask the
;; person first.
;;
;; The rule lives here, whole: `ordo-native-tools-asks-p' holds the mode
;; table, and `ordo-native-tools-outside-p' decides what is outside the
;; session's project.  A path outside always asks, in every mode, and a
;; symlink or a `..' that leads out counts as outside.  ordo-native.el only
;; calls the two.  This file is in `ordo-loop-forbidden-targets', so a
;; self-improvement proposal cannot loosen the rule.
;;
;; read, write and edit go through ordo-acp-fs.el, as a Claude session's
;; file requests do: a read sees a buffer's unsaved edits, a write goes
;; through the buffer that visits the file, and a write over unsaved
;; edits becomes a `conflict' entry for the person.  `shell' cannot be
;; confined to a directory: it starts in the project, and in Auto mode a
;; command can still reach anywhere.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ordo-session)
(require 'ordo-acp-fs)

(defcustom ordo-native-tools-shell-timeout 120
  "Seconds a native session's `shell' call may run before it is killed.
A call may ask for another limit with its `timeout' argument."
  :type 'natnum :group 'ordo)

(defvar ordo-native-tools-rg-program "rg"
  "The ripgrep program `grep' and `find' use, or nil to use Emacs and grep.")

;;;; Definitions

(defun ordo-native-tools--def (name description properties required)
  "Return the OpenAI tool definition NAME with DESCRIPTION.
PROPERTIES is a plist of argument name to JSON schema, and REQUIRED the
names that must be given."
  (list :type "function"
        :function (list :name name :description description
                        :parameters (list :type "object" :properties properties
                                          :required (vconcat required)))))

(defun ordo-native-tools-definitions ()
  "Return the six tools as OpenAI tool definitions, in a list."
  (let ((path '(:type "string" :description "File or directory; relative to the project, or absolute")))
    (list
     (ordo-native-tools--def
      "read" "Read a text file, with line numbers.  OFFSET is the first line (1-based), LIMIT the number of lines."
      `(:path ,path :offset (:type "integer") :limit (:type "integer")) '("path"))
     (ordo-native-tools--def
      "write" "Create a file or replace all of its content."
      `(:path ,path :content (:type "string")) '("path" "content"))
     (ordo-native-tools--def
      "edit" "Replace OLD_STRING with NEW_STRING in a file.  OLD_STRING must occur exactly once."
      `(:path ,path :old_string (:type "string") :new_string (:type "string"))
      '("path" "old_string" "new_string"))
     (ordo-native-tools--def
      "shell" "Run a shell command in the project directory.  Output and exit code are returned."
      '(:command (:type "string") :timeout (:type "integer" :description "Seconds"))
      '("command"))
     (ordo-native-tools--def
      "grep" "Search file contents for a regular expression.  GLOB limits the files."
      `(:pattern (:type "string") :path ,path :glob (:type "string")) '("pattern"))
     (ordo-native-tools--def
      "find" "List files whose names match GLOB, such as *.el or src/*.c."
      `(:glob (:type "string") :path ,path) '("glob")))))

;;;; The permission rule

(defun ordo-native-tools-resolve (session path)
  "Return PATH as an absolute file name; a relative PATH is from SESSION's project."
  (expand-file-name path (file-name-as-directory (ordo-session-project session))))

(defun ordo-native-tools-outside-p (session file)
  "Return non-nil when FILE, absolute, is outside SESSION's project.
Both are compared after symlinks are resolved.  For a FILE that does not
exist yet, its nearest existing parent decides."
  (let ((root (file-name-as-directory (file-truename (ordo-session-project session))))
        (existing (directory-file-name file)))
    (while (and (not (file-exists-p existing))
                (not (equal existing (directory-file-name (file-name-directory existing)))))
      (setq existing (directory-file-name (file-name-directory existing))))
    (let ((true (file-truename existing)))
      (not (or (equal (file-name-as-directory true) root)
               (string-prefix-p root true))))))

(defun ordo-native-tools-paths (tool args)
  "Return the paths a call of TOOL with ARGS touches, as given.
`grep' and `find' without a path search the project, \".\"; `shell'
names none."
  (pcase tool
    ((or "read" "write" "edit") (list (plist-get args :path)))
    ((or "grep" "find") (list (or (plist-get args :path) ".")))
    (_ nil)))

(defun ordo-native-tools-asks-p (tool mode outside)
  "Return non-nil when a call of TOOL in MODE must ask the person.
OUTSIDE non-nil means the call touches a path outside the project, which
asks in every mode.  The crew's own tools never ask: the crew checks
their caller and arguments itself.  An unknown mode asks like `ask'."
  (cond
   ((string-prefix-p "crew_" tool) nil)
   (outside t)
   ((member tool '("read" "grep" "find")) nil)
   ((member tool '("write" "edit")) (not (member mode '("edit" "auto"))))
   ((equal tool "shell") (not (equal mode "auto")))
   (t t)))

;;;; Entries

(defun ordo-native-tools-entry (tool args session)
  "Return the tool entry fields for a call of TOOL with ARGS in SESSION.
The kinds and `:rawInput' are ACP's, so the chat buffer draws them as it
draws a Claude tool call."
  (let ((path (plist-get args :path)))
    (list :title (pcase tool
                   ("read" (format "Read %s" path))
                   ("write" (format "Write %s" path))
                   ("edit" (format "Edit %s" path))
                   ("shell" (format "Run %s" (plist-get args :command)))
                   ("grep" (format "Search for %s" (plist-get args :pattern)))
                   ("find" (format "Find %s" (plist-get args :glob)))
                   (_ tool))
          :kind (pcase tool
                  ("read" "read")
                  ((or "write" "edit") "edit")
                  ("shell" "execute")
                  ((or "grep" "find") "search")
                  (_ "other"))
          :rawInput args
          :locations (if (stringp path)
                         (vector (list :path (ordo-native-tools-resolve session path)))
                       []))))

;;;; Running

(defun ordo-native-tools-cut (text limit)
  "Return TEXT, or its first and last LIMIT/2 characters when it is longer.
A line between them says how much was cut.  A nil LIMIT cuts nothing."
  (if (or (null limit) (<= (length text) limit))
      text
    (let ((half (/ limit 2)))
      (concat (substring text 0 half)
              (format "\n[... %d characters cut ...]\n" (- (length text) (* 2 half)))
              (substring text (- (length text) half))))))

(defun ordo-native-tools--text-item (text)
  "Return the ACP content item for TEXT."
  (list :type "content" :content (list :type "text" :text text)))

(defun ordo-native-tools--result (text failed limit)
  "Return the result plist for TEXT cut to LIMIT, FAILED or not."
  (let ((text (ordo-native-tools-cut text limit)))
    (list :text text :failed failed :content (list (ordo-native-tools--text-item text)))))

(defun ordo-native-tools--read (file args limit)
  "Return the result of reading FILE with ARGS' range, cut to LIMIT."
  (condition-case err
      (let* ((offset (or (plist-get args :offset) 1))
             (text (plist-get (ordo-acp-fs-read (list :path file :line offset
                                                      :limit (plist-get args :limit)))
                              :content)))
        (if (string-search "\0" text)
            (ordo-native-tools--result (format "%s is a binary file" file) t nil)
          (ordo-native-tools--result
           (let ((n (1- offset)))
             (mapconcat (lambda (line) (format "%d\t%s" (cl-incf n) line))
                        (string-lines text) "\n"))
           nil limit)))
    (jsonrpc-error
     (ordo-native-tools--result (alist-get 'jsonrpc-error-message (cdr err)) t nil))
    (error (ordo-native-tools--result (error-message-string err) t nil))))

(defun ordo-native-tools--old-text (file)
  "Return FILE's text as the session sees it, or nil when there is none."
  (condition-case nil
      (plist-get (ordo-acp-fs-read (list :path file)) :content)
    (error nil)))

(defun ordo-native-tools--write (session file old new done)
  "Write NEW to FILE for SESSION through ordo-acp-fs, then call DONE.
OLD is the text before, for the diff.  A buffer with unsaved edits
raises a conflict entry, and DONE waits for the person."
  (ordo-acp-fs-write
   session (list :path file :content new)
   (lambda (failure)
     (funcall done
              (if failure
                  (ordo-native-tools--result
                   (format "Not written: %s" (plist-get failure :message)) t nil)
                (list :text (format "Wrote %s" file) :failed nil
                      :content (list (list :type "diff" :path file
                                           :oldText old :newText new))))))))

(defun ordo-native-tools--edit (session file args done)
  "Replace ARGS' `old_string' with `new_string' once in FILE, then call DONE."
  (let ((old (ordo-native-tools--old-text file))
        (from (plist-get args :old_string))
        (to (plist-get args :new_string)))
    (cond
     ((null old) (funcall done (ordo-native-tools--result (format "File not found: %s" file) t nil)))
     ((not (and (stringp from) (not (string-empty-p from)) (stringp to)))
      (funcall done (ordo-native-tools--result "old_string and new_string must be strings, and old_string not empty" t nil)))
     (t
      (let ((count (cl-loop with start = 0
                            for at = (string-search from old start)
                            while at count t do (setq start (+ at (length from))))))
        (if (/= count 1)
            (funcall done (ordo-native-tools--result
                           (if (zerop count)
                               (format "old_string does not occur in %s" file)
                             (format "old_string occurs %d times in %s; it must occur once" count file))
                           t nil))
          (let ((at (string-search from old)))
            (ordo-native-tools--write
             session file old
             (concat (substring old 0 at) to (substring old (+ at (length from))))
             done))))))))

(defun ordo-native-tools--relative (text project)
  "Return TEXT with each line's leading PROJECT or \"./\" taken off."
  (let ((prefix (regexp-quote (file-name-as-directory project))))
    (replace-regexp-in-string (concat "^\\(?:" prefix "\\|\\./\\)") "" text t t)))

(defun ordo-native-tools--process (session name command limit done &optional timeout finish)
  "Run COMMAND in SESSION's project and call DONE with its result, once.
NAME names the process.  TIMEOUT, in seconds, kills it.  FINISH, when
given, turns (OUTPUT . EXIT-CODE) into the result plist; the default
reports the output and fails on a non-zero exit.  Return the process."
  (let* ((project (file-name-as-directory (ordo-session-project session)))
         (default-directory project)
         (buffer (generate-new-buffer (format " *ordo-native-%s*" name)))
         (called nil) (timed-out nil) (timer nil)
         (finish (or finish
                     (lambda (output code)
                       (ordo-native-tools--result
                        (if (zerop code) output
                          (format "%s\n[exit code %d]" output code))
                        (not (zerop code)) limit))))
         (proc nil))
    (setq proc
          (make-process
           :name (format "ordo-native-%s" name) :buffer buffer
           :command command :connection-type 'pipe :noquery t
           :sentinel
           (lambda (p _event)
             (unless (or called (process-live-p p))
               (setq called t)
               (when timer (cancel-timer timer))
               (let ((output (with-current-buffer buffer (buffer-string))))
                 (kill-buffer buffer)
                 (funcall done
                          (if timed-out
                              (ordo-native-tools--result
                               (format "%s\n[timed out after %d seconds]" output timeout)
                               t limit)
                            (funcall finish (ordo-native-tools--relative output project)
                                     (process-exit-status p)))))))))
    ;; Nothing is ever typed at a tool: a command that reads its input
    ;; (`cat', or ripgrep given no path) gets end-of-file, not a hang.
    (process-send-eof proc)
    (when timeout
      (setq timer (run-at-time timeout nil
                               (lambda ()
                                 (when (process-live-p proc)
                                   (setq timed-out t)
                                   (delete-process proc))))))
    proc))

(defun ordo-native-tools--search-finish (limit)
  "Return the FINISH function for grep: exit 1 is no match, not a failure."
  (lambda (output code)
    (pcase code
      (0 (ordo-native-tools--result output nil limit))
      (1 (ordo-native-tools--result "No matches." nil nil))
      (_ (ordo-native-tools--result (format "%s\n[exit code %d]" output code) t limit)))))

(defun ordo-native-tools--rg ()
  "Return the ripgrep program's file name, or nil when there is none."
  (and ordo-native-tools-rg-program (executable-find ordo-native-tools-rg-program)))

(defun ordo-native-tools--find-in-emacs (session dir glob limit)
  "Return the result of listing files under DIR matching GLOB, without ripgrep.
A GLOB without \"/\" matches file names, one with \"/\" the path
relative to SESSION's project.  `.git' is skipped."
  (let* ((project (file-name-as-directory (ordo-session-project session)))
         (regexp (wildcard-to-regexp glob))
         (files (directory-files-recursively
                 dir "" nil (lambda (d) (not (equal (file-name-nondirectory d) ".git")))))
         (hits (cl-loop for f in files
                        for rel = (file-relative-name f project)
                        when (string-match-p regexp (if (string-search "/" glob)
                                                        rel
                                                      (file-name-nondirectory f)))
                        collect rel)))
    (ordo-native-tools--result (if hits (string-join (sort hits #'string<) "\n") "No files.")
                               nil limit)))

(defun ordo-native-tools-run (session tool args limit done)
  "Run TOOL with ARGS for SESSION, and call DONE once with its result.
The result is (:text STRING :failed BOOL :content ITEMS), with TEXT cut
to LIMIT characters.  Return the process for `shell', `grep' and `find'
when one runs, else nil.  The caller has checked the permission."
  (let* ((path (plist-get args :path))
         (file (and (stringp path) (ordo-native-tools-resolve session path)))
         (rg (ordo-native-tools--rg)))
    (pcase tool
      ("read" (funcall done (ordo-native-tools--read file args limit)) nil)
      ("write"
       (ordo-native-tools--write session file (ordo-native-tools--old-text file)
                                 (plist-get args :content) done)
       nil)
      ("edit" (ordo-native-tools--edit session file args done) nil)
      ("shell"
       (ordo-native-tools--process
        session "shell"
        (list shell-file-name shell-command-switch (plist-get args :command))
        limit done (or (plist-get args :timeout) ordo-native-tools-shell-timeout)))
      ("grep"
       (let ((pattern (plist-get args :pattern)) (glob (plist-get args :glob)))
         (ordo-native-tools--process
          session "grep"
          (if rg
              `(,rg "--line-number" "--no-heading" "--color" "never" "-e" ,pattern
                    ,@(and glob (list "-g" glob)) ,(or file "."))
            `("grep" "-rnE" "--exclude-dir=.git" "-e" ,pattern
              ,@(and glob (list (concat "--include=" glob))) ,(or file ".")))
          limit done nil (ordo-native-tools--search-finish limit))))
      ("find"
       (let ((glob (plist-get args :glob)))
         (if rg
             (ordo-native-tools--process
              session "find" `(,rg "--files" "-g" ,glob ,@(and file (list file)))
              limit done nil (ordo-native-tools--search-finish limit))
           (funcall done (ordo-native-tools--find-in-emacs
                          session (or file (ordo-session-project session)) glob limit))
           nil)))
      (_ (funcall done (ordo-native-tools--result (format "No tool named %s" tool) t nil))
         nil))))

(provide 'ordo-native-tools)
;;; ordo-native-tools.el ends here
