;;; ordo-serve.el --- the daemon that serves retrieval -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; One process that does nothing but answer ordo: retrieval for the CLI and the
;; MCP callers.
;;
;; WHY A SECOND EMACS RATHER THAN THE ONE THE OPERATOR IS USING.  The fused arm
;; embeds the query before it queries, and `llm-embedding' is a blocking HTTP
;; round trip, so every agent search freezes the interactive frame for its
;; duration and agents queue behind one another.  A process that serves
;; nothing else can be blocked; a process holding the operator's buffers
;; cannot.
;;
;; WHERE ITS CODE COMES FROM.  On a host with an ordo checkout this file is
;; loaded with the checkout on `load-path', ahead of any installed copy, so
;; the daemon serves the same code as the interactive Emacs that loads ordo
;; from that checkout.  That is why the unit passes `-L', and the socket is
;; not the interactive daemon's.
;;
;; WHY IT READS NO INIT FILE.  `-Q' means the operator's configuration is not
;; read, and that is the point: a serving process must not inherit a UI's state
;; and must not start a watcher or a timer that assumes interactive Emacs.
;; What it does need from that configuration comes from `ordo-config-file'
;; instead -- the index plan, the enabled collections, the named scopes and the
;; embedding provider -- so a process with no init file still searches the
;; corpus the operator searches.  With no such file the compiled defaults
;; apply, and an unscoped query then searches `builtin manuals' alone: that
;; mismatch is the bug the configuration file exists to remove, and it is why
;; this daemon is only correct on a host whose config file is in place.
;;
;; HOW IT IS STARTED.  The systemd user unit owns the flags:
;;
;;   emacs -Q --init-directory ~/.config/emacs --fg-daemon=ordo \
;;         -L ~/projects/ordo \
;;         --eval "(progn (require 'package) (package-initialize))" \
;;         -l ordo-serve
;;
;; `--init-directory' is load-bearing, and it is not a way of loading init.el:
;; `-Q' includes `-q', so no init file is read, but `user-emacs-directory'
;; becomes the real one -- and `ordo-db-directory' defaults to
;; `<user-emacs-directory>/ordo' while `package-user-dir' defaults to
;; `<user-emacs-directory>/elpa', where this machine's dependencies are.  That
;; is how the live index and the packages are found without this file naming a
;; path, and it is also why starting the daemon without it silently serves an
;; empty database in ~/.emacs.d.

;;; Code:

;; The CLI's verbs.  `ordo-watch' is deliberately absent: a serving process
;; must not reindex a file because somebody saved it in another Emacs, and the
;; interactive one already does that.
(require 'ordo)
(require 'ordo-tool)

;; A daemon has no frame of its own, so a command that displays an ordo
;; buffer would raise one on the operator's desktop, from a process nobody
;; is looking at.  Such a buffer can be read with `C-x b', so displaying it
;; is not worth a window appearing unbidden.  `allow-no-window'
;; is what makes the entry authoritative: without it `display-buffer' falls
;; through to its other rules and creates the frame anyway.
(add-to-list 'display-buffer-alist
             '("\\`\\*ordo-" (display-buffer-no-window) (allow-no-window . t)))

(provide 'ordo-serve)
;;; ordo-serve.el ends here
