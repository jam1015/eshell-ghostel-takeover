;;; eshell-ghostel-takeover.el --- Run eshell TUIs in ghostel, in place -*- lexical-binding: t -*-
;;
;; Copyright (C) 2026 Jordan Mandel
;; Author: Jordan Mandel
;; Created: 2026-12-10
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (ghostel "0.68.0"))
;; Keywords: terminals, processes
;;
;; This file is not part of GNU Emacs.
;;
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;;; Commentary:
;;
;; A replacement for `eat-eshell-mode' built on ghostel.
;;
;; Every interactive external command eshell runs keeps running as an
;; ordinary eshell process.  Its output is watched, and the moment the
;; program needs a real terminal it is handed to a ghostel terminal
;; that takes over the eshell window(s):
;;
;; * alt-screen   The program enters the alternate screen (vim, htop,
;;                less, fzf, ...).  When it leaves the alternate screen
;;                the window goes back to eshell, like a real terminal.
;; * cursor       The program uses cursor control beyond colors
;;                (readline/pyrepl REPLs, progress bars, bracketed
;;                paste).  The window goes back to eshell when the
;;                program exits, and the final rendered output is copied
;;                into the eshell buffer so nothing is lost.
;;
;; No list of "visual commands" is needed; `eshell-visual-commands'
;; and friends are emptied while the mode is on.  To force a command
;; into ghostel from its first byte, prefix it with `tui':
;;
;;   ~ $ tui ssh myhost
;;
;; The ghostel terminal is "bridged" (see `ghostel-make-terminal'):
;; ghostel only renders and forwards keystrokes; the process still
;; belongs to eshell, so exit status, `eshell-kill-hook', the prompt,
;; etc. behave as usual.  Killing the takeover buffer hangs up the
;; program (SIGHUP), like closing a terminal window.
;;
;; Enable with:
;;
;;   (add-hook 'eshell-load-hook #'eshell-ghostel-takeover-mode)
;;
;;; Code:

(require 'ghostel)
(require 'esh-proc)
(require 'esh-mode)

(declare-function eshell-named-command "esh-cmd" (command &optional args))
(defvar eshell-visual-commands)
(defvar eshell-visual-subcommands)
(defvar eshell-visual-options)
(defvar eshell-complex-commands)
(defvar eshell-in-pipeline-p)

(defgroup eshell-ghostel-takeover nil
  "Hand eshell's terminal programs to ghostel."
  :group 'eshell
  :prefix "eshell-ghostel-takeover-")

(defcustom eshell-ghostel-takeover-triggers '(alt-screen cursor)
  "What output makes a program take over its eshell window.
`alt-screen': the program enters the alternate screen.
`cursor': the program uses non-color control sequences (cursor
movement, erasing, bracketed paste, ...).
With neither, only commands prefixed with `tui' use ghostel."
  :type '(set (const alt-screen) (const cursor)))

(defcustom eshell-ghostel-takeover-term "xterm-256color"
  "Value of TERM for processes started from eshell."
  :type 'string)

(defcustom eshell-ghostel-takeover-environment
  '("COLORTERM=truecolor" "LESS=-FR")
  "Extra environment entries set in eshell buffers.
Each is applied only when the variable is not already set, so your
own settings win.  LESS=-FR (no -X) makes `less', and git's pager,
use the alternate screen when output exceeds one screen, so it takes
over the window instead of stalling in eshell."
  :type '(repeat string))

(defcustom eshell-ghostel-takeover-strip-controls t
  "Remove non-color control sequences from output shown in eshell.
Eshell only understands colors; other sequences would show as junk.
Only matters when `cursor' is not in the triggers, or for the
sequences that do not trigger a takeover (titles, charsets)."
  :type 'boolean)

(defcustom eshell-ghostel-takeover-replay-limit 262144
  "Most characters of earlier output to move into a takeover.
When a program takes over because of cursor control (a REPL), what it
printed before that, such as R's or Python's banner, moves from eshell
into the terminal so the session reads as one.  Beyond this size it
stays in eshell instead."
  :type 'integer)

(defcustom eshell-ghostel-takeover-buffer-name-format "*%s*"
  "Format for takeover buffer names; %s is the process name."
  :type 'string)

;;;; Escape sequences

(defconst eshell-ghostel-takeover--alt-enter-re
  "\e\\[\\?\\(?:1049\\|1047\\|47\\)h"
  "Entering the alternate screen.")

(defconst eshell-ghostel-takeover--alt-leave-re
  "\e\\[\\?\\(?:1049\\|1047\\|47\\)l"
  "Leaving the alternate screen.")

(defconst eshell-ghostel-takeover--cursor-re
  "\e\\[[0-?]*[ -/]*[@-ln-~]"
  "Any CSI sequence except SGR (colors), which eshell renders itself.")

(defconst eshell-ghostel-takeover--strip-re
  (concat eshell-ghostel-takeover--cursor-re
          "\\|\e\\][^\a\e]*\\(?:\a\\|\e\\\\\\)" ; OSC (titles, cwd, links)
          "\\|\e[()*+][0-9A-Za-z]"              ; charset designation
          "\\|\e[=>78DEHMc]")                   ; keypad, save/restore, ...
  "Sequences removed from output that stays in eshell.")

(defconst eshell-ghostel-takeover--partial-re
  "\e\\(?:\\[[0-?]*[ -/]*\\|\\][^\a\e]*\\|[()*+]\\)?\\'"
  "An escape sequence cut off at the end of a chunk of output.")

;;;; State
;;
;; Per-process state lives in process properties:
;;   :egt-buffer   the takeover buffer, nil when output goes to eshell
;;   :egt-kind     `alt-screen', `cursor' or `forced'
;;   :egt-carry    a partial escape sequence held for the next chunk
;;   :egt-coding   the process coding systems before the takeover
;;   :egt-adjust   its `adjust-window-size-function' before the takeover
;;   :egt-history  output shown in eshell so far, as received (or
;;                 `overflow'), replayed when a `cursor' takeover starts
;;   :egt-output-start  marker in eshell just before the output

(defvar-local eshell-ghostel-takeover--force-next nil
  "Non-nil: the next process started in this eshell takes over at once.")

(defvar-local eshell-ghostel-takeover--process nil
  "In a takeover buffer, the eshell process it shows.")

(defvar-local eshell-ghostel-takeover--handing-back nil
  "Non-nil while this takeover buffer is being closed by us.")

(defun eshell-ghostel-takeover-buffer (&optional buffer-or-process)
  "Return the live takeover buffer for BUFFER-OR-PROCESS, or nil.
BUFFER-OR-PROCESS is an eshell process or buffer; default the
current buffer."
  (let* ((proc (if (processp buffer-or-process)
                   buffer-or-process
                 (get-buffer-process (or buffer-or-process (current-buffer)))))
         (buf (and proc (process-get proc :egt-buffer))))
    (and (buffer-live-p buf) buf)))

;;;; Takeover and hand-back

(defun eshell-ghostel-takeover--send (proc bytes)
  "Send BYTES typed in the takeover terminal to PROC."
  (when (process-live-p proc)
    (process-send-string proc bytes)))

(defun eshell-ghostel-takeover--resize (proc size)
  "Give PROC and the current takeover terminal SIZE, (COLS . ROWS)."
  (when (process-live-p proc)
    (set-process-window-size proc (cdr size) (car size)))
  (ghostel-set-size size))

(defun eshell-ghostel-takeover--start (proc kind)
  "Hand PROC's display to a new ghostel terminal; KIND says why.
Return the takeover buffer, or nil when ghostel cannot be used."
  (when (fboundp 'ghostel--new)         ; native module loaded
    (let* ((esh (process-buffer proc))
           (windows (and (buffer-live-p esh)
                         (get-buffer-window-list esh nil t)))
           (buf (generate-new-buffer
                 (format eshell-ghostel-takeover-buffer-name-format
                         (or (process-get proc :egt-name)
                             (process-name proc))))))
      ;; Show it first, so the terminal is sized to the window it gets.
      (dolist (w windows) (set-window-buffer w buf))
      (process-put proc :egt-coding (process-coding-system proc))
      (process-put proc :egt-adjust
                   (process-get proc 'adjust-window-size-function))
      (process-put proc 'adjust-window-size-function #'ignore)
      (set-process-coding-system proc 'binary 'binary)
      (with-current-buffer buf
        (when esh
          (setq default-directory (buffer-local-value 'default-directory esh)))
        (ghostel-make-terminal
         buf
         :send (lambda (bytes) (eshell-ghostel-takeover--send proc bytes))
         :resize (lambda (size) (eshell-ghostel-takeover--resize proc size)))
        (setq eshell-ghostel-takeover--process proc)
        ;; A terminal screen; line numbers would only misalign it.
        (when (bound-and-true-p display-line-numbers-mode)
          (display-line-numbers-mode -1))
        (add-hook 'kill-buffer-hook #'eshell-ghostel-takeover--on-kill nil t)
        (let ((size (ghostel-terminal-size)))
          (set-process-window-size proc (cdr size) (car size))))
      (process-put proc :egt-buffer buf)
      (process-put proc :egt-kind kind)
      (process-put proc :egt-echo nil)
      buf)))

(defun eshell-ghostel-takeover--restore-process (proc)
  "Undo the takeover's changes to PROC."
  (when-let* ((coding (process-get proc :egt-coding)))
    (when (process-live-p proc)
      (set-process-coding-system proc (car coding) (cdr coding))))
  (process-put proc 'adjust-window-size-function
               (process-get proc :egt-adjust))
  (process-put proc :egt-buffer nil)
  (process-put proc :egt-kind nil))

(defun eshell-ghostel-takeover--rendered-text (buf)
  "Return BUF's rendered terminal text, trailing blank lines removed."
  (with-current-buffer buf
    (when (fboundp 'ghostel--redraw-now) ; flush a pending render
      (ghostel--redraw-now buf t))
    (let ((text (string-trim-right
                 (filter-buffer-substring (point-min) (point-max)))))
      (if (string-empty-p text) "" (concat text "\n")))))

(defun eshell-ghostel-takeover--finish (proc &optional keep-output)
  "Close PROC's takeover and show its eshell buffer again.
With KEEP-OUTPUT, copy the rendered terminal text into eshell."
  (let ((buf (process-get proc :egt-buffer))
        (esh (process-buffer proc)))
    (when (buffer-live-p buf)
      (when (and keep-output (buffer-live-p esh))
        (let ((text (eshell-ghostel-takeover--rendered-text buf)))
          (unless (string-empty-p text)
            (eshell-interactive-output-filter esh text))))
      (dolist (w (get-buffer-window-list buf nil t))
        (if (buffer-live-p esh)
            (progn (set-window-buffer w esh)
                   (set-window-point w (with-current-buffer esh (point-max))))
          (switch-to-prev-buffer w)))
      (with-current-buffer buf
        (setq eshell-ghostel-takeover--handing-back t))
      (kill-buffer buf))
    (eshell-ghostel-takeover--restore-process proc)))

(defun eshell-ghostel-takeover--on-kill ()
  "The user killed a takeover buffer: hang up its program."
  (let ((proc eshell-ghostel-takeover--process))
    (when (and proc (not eshell-ghostel-takeover--handing-back))
      (eshell-ghostel-takeover--restore-process proc)
      (when (process-live-p proc)
        (signal-process proc 'SIGHUP)))))

;;;; Output routing

(defun eshell-ghostel-takeover--strip (string)
  "Remove from STRING the sequences eshell cannot render."
  (if eshell-ghostel-takeover-strip-controls
      (replace-regexp-in-string eshell-ghostel-takeover--strip-re "" string t t)
    string))

(defun eshell-ghostel-takeover--trigger (string)
  "Return (KIND . POS) for the first takeover trigger in STRING, or nil."
  (let (best)
    (dolist (kind eshell-ghostel-takeover-triggers)
      (let ((re (pcase kind
                  ('alt-screen eshell-ghostel-takeover--alt-enter-re)
                  ('cursor eshell-ghostel-takeover--cursor-re))))
        (when (and re (string-match re string)
                   (or (null best) (< (match-beginning 0) (cdr best))))
          (setq best (cons kind (match-beginning 0))))))
    best))

(defun eshell-ghostel-takeover--record (proc string)
  "Add STRING, output of PROC shown in eshell, to its history."
  (let ((history (process-get proc :egt-history)))
    (unless (eq history 'overflow)
      (setq history (concat history string))
      (process-put proc :egt-history
                   (if (> (length history) eshell-ghostel-takeover-replay-limit)
                       'overflow
                     history)))))

(defun eshell-ghostel-takeover--take-history (proc)
  "Remove PROC's earlier output from eshell and return it as received.
Return nil, leaving eshell alone, when there is none or too much."
  (let ((history (process-get proc :egt-history))
        (start (process-get proc :egt-output-start))
        (esh (process-buffer proc)))
    (when (and (stringp history) (not (string-empty-p history))
               (markerp start) (buffer-live-p esh)
               (eq (marker-buffer start) esh))
      (with-current-buffer esh
        (let ((inhibit-read-only t))
          (delete-region (min (1+ start) eshell-last-output-end)
                         eshell-last-output-end)))
      (process-put proc :egt-history nil)
      history)))

(defun eshell-ghostel-takeover--dispatch (orig proc string)
  "Route STRING, output of PROC, to eshell (via ORIG) or its terminal."
  (let ((buf (eshell-ghostel-takeover-buffer proc)))
    (if buf
        ;; Taken over: raw bytes go to the terminal.  An alt-screen
        ;; takeover ends when the program leaves the alternate screen.
        (if (and (eq (process-get proc :egt-kind) 'alt-screen)
                 (string-match eshell-ghostel-takeover--alt-leave-re string))
            (let ((end (match-end 0))
                  (decoding (car (process-get proc :egt-coding))))
              (with-current-buffer buf
                (ghostel-write-output (substring string 0 end)))
              (eshell-ghostel-takeover--finish proc)
              (let ((rest (substring string end)))
                (unless (string-empty-p rest)
                  (eshell-ghostel-takeover--dispatch
                   orig proc (decode-coding-string rest (or decoding 'utf-8))))))
          (with-current-buffer buf
            (ghostel-write-output string)))
      ;; In eshell: look for a trigger, else show it (stripped) in eshell.
      (let* ((raw string)
             (string (eshell-ghostel-takeover--strip-echo proc string))
             (trigger (and (not (string-empty-p string))
                           (eshell-ghostel-takeover--trigger string))))
        (if (not trigger)
            (unless (string-empty-p string)
              (eshell-ghostel-takeover--record proc raw)
              (funcall orig proc (eshell-ghostel-takeover--strip string)))
          (let* ((kind (car trigger))
                 (tail (substring string (cdr trigger)))
                 ;; Everything before the trigger, echo included.
                 (head (substring raw 0 (- (length raw) (length tail))))
                 (replay (and (eq kind 'cursor)
                              (fboundp 'ghostel--new)
                              (progn (eshell-ghostel-takeover--record proc head)
                                     (eshell-ghostel-takeover--take-history
                                      proc)))))
            (unless (or replay (string-empty-p head))
              (funcall orig proc (eshell-ghostel-takeover--strip
                                  (substring string 0 (cdr trigger)))))
            (if-let* ((buf (eshell-ghostel-takeover--start proc kind)))
                (progn
                  ;; A REPL's banner etc. belongs on the terminal too.
                  (when replay
                    (with-current-buffer buf
                      (ghostel-write-output
                       (encode-coding-string replay 'utf-8-unix))))
                  (eshell-ghostel-takeover--dispatch
                   orig proc (encode-coding-string tail 'utf-8-unix)))
              ;; No native module: degrade to plain eshell output.
              (funcall orig proc (eshell-ghostel-takeover--strip tail)))))))))

(defun eshell-ghostel-takeover--filter (orig proc string)
  "Process filter around ORIG for PROC: route STRING.
A trailing partial escape sequence is held back until the next
chunk, so triggers split across reads are still seen."
  (let ((string (concat (or (process-get proc :egt-carry) "") string))
        carry)
    (when (string-match eshell-ghostel-takeover--partial-re string)
      (setq carry (substring string (match-beginning 0))
            string (substring string 0 (match-beginning 0))))
    (process-put proc :egt-carry carry)
    (unless (string-empty-p string)
      (eshell-ghostel-takeover--dispatch orig proc string))))

(defun eshell-ghostel-takeover--sentinel (proc _event)
  "Before eshell's sentinel: close PROC's takeover when it ends."
  (when (memq (process-status proc) '(exit signal))
    (let ((carry (process-get proc :egt-carry))
          (buf (eshell-ghostel-takeover-buffer proc)))
      (process-put proc :egt-carry nil)
      (when (and buf carry)
        (with-current-buffer buf (ghostel-write-output carry)))
      (when buf
        ;; An alt-screen program that died on the alternate screen
        ;; leaves nothing worth keeping; anything else does.
        (eshell-ghostel-takeover--finish
         proc (not (eq (process-get proc :egt-kind) 'alt-screen)))))))

;;;; Hooking into eshell

(defconst eshell-ghostel-takeover--wrapper
  "stty onlcr echo <&1 2>/dev/null; exec \"$0\" \"$@\""
  "Shell script run in front of each interactive command.
Emacs creates ptys the way comint wants them, unlike a terminal
emulator's, and this restores two settings before exec'ing the
command:

ONLCR  without it a program's bare LF would not return to column 0
       in ghostel.  Eshell already folds the CRLF back to LF.
ECHO   readline only echoes what you type if the terminal echoed
       when it started; without it, typing into R, bash, gdb ...
       shows nothing.  Echo of input eshell itself sent is removed
       again (see `eshell-ghostel-takeover--strip-echo').")

(defconst eshell-ghostel-takeover--interpreters
  '("sh" "bash" "dash" "zsh" "env")
  "Interpreters eshell puts in front of scripts.
A takeover buffer is named after the script, not the interpreter.")

(defun eshell-ghostel-takeover--command-name (command args)
  "Name for the takeover buffer of COMMAND run with ARGS."
  (let ((name (file-name-nondirectory command)))
    (if (and (member name eshell-ghostel-takeover--interpreters)
             (stringp (car args))
             (file-name-absolute-p (car args)))
        (file-name-nondirectory (car args))
      name)))

;;;; Echo of eshell's own input
;;
;; With ECHO on, input eshell sends to a program that stays in eshell
;; (`read', `cat', a y/n prompt) comes back as output, after eshell
;; already shows it.  The sent text is remembered and matching output
;; dropped.  During a takeover nothing is remembered: there the echo
;; is the only display of what was typed.

(defun eshell-ghostel-takeover--note-sent (proc string)
  "Remember STRING, sent to PROC, as echo to expect."
  (when (and (processp proc)
             (process-get proc :egt-echoes)
             (not (process-get proc :egt-buffer))
             (stringp string))
    (process-put proc :egt-echo
                 (concat (process-get proc :egt-echo) string))))

(defun eshell-ghostel-takeover--before-send-string (proc string)
  "Before `process-send-string' of STRING to PROC."
  (eshell-ghostel-takeover--note-sent proc string))

(defun eshell-ghostel-takeover--before-send-region (proc start end)
  "Before `process-send-region' of START..END to PROC."
  (when (and (processp proc) (process-get proc :egt-echoes))
    (eshell-ghostel-takeover--note-sent
     proc (buffer-substring-no-properties start end))))

(defun eshell-ghostel-takeover--strip-echo (proc string)
  "Return STRING, output of PROC, without the echo PROC is expected to give."
  (let ((expect (process-get proc :egt-echo)))
    (if (not expect)
        string
      (let ((i 0) (j 0) (n (length string)) (m (length expect)))
        (while (and (< i n) (< j m)
                    (cond ((eq (aref string i) (aref expect j))
                           (setq i (1+ i) j (1+ j)))
                          ;; The terminal echoes LF as CRLF.
                          ((and (eq (aref string i) ?\r)
                                (eq (aref expect j) ?\n))
                           (setq i (1+ i)))))
          nil)
        (cond ((>= j m)                 ; all of it echoed
               (process-put proc :egt-echo nil)
               (substring string i))
              ((>= i n)                 ; echoed so far; more to come
               (process-put proc :egt-echo (substring expect j))
               "")
              (t                        ; not an echo (e.g. a password)
               (process-put proc :egt-echo nil)
               string))))))

(defun eshell-ghostel-takeover--gather (orig command args)
  "Around `eshell-gather-process-output' (ORIG) for COMMAND and ARGS.
Interactive local commands run through the `stty' wrapper; the
resulting process is then watched for takeover triggers."
  (let ((wrap (and (not (file-remote-p default-directory))
                   (memq (bound-and-true-p eshell-in-pipeline-p) '(nil last))
                   (eshell-interactive-output-p)
                   (file-executable-p "/bin/sh"))))
    (eshell-ghostel-takeover--setup
     (if wrap
         ;; TERM is set here, not only in the buffer's environment, so
         ;; it holds whatever order eshell's setup hooks ran in.
         (let ((process-environment
                (cons (concat "TERM=" eshell-ghostel-takeover-term)
                      process-environment)))
           (let ((proc (funcall orig "/bin/sh"
                                (append (list "-c" eshell-ghostel-takeover--wrapper
                                              command)
                                        args))))
             (when (processp proc) (process-put proc :egt-echoes t))
             proc))
       (funcall orig command args))
     (eshell-ghostel-takeover--command-name command args))))

(defun eshell-ghostel-takeover--setup (proc &optional name)
  "Watch PROC, just made by `eshell-gather-process-output'; return it.
NAME is the command's name, used for the takeover buffer."
  (when (and (processp proc) name)
    (process-put proc :egt-name name))
  (when (and (processp proc) (buffer-live-p (process-buffer proc)))
    (with-current-buffer (process-buffer proc)
      (when (and (derived-mode-p 'eshell-mode)
                 (markerp eshell-last-output-end))
        ;; On the character before the output: eshell inserts with
        ;; `insert-before-markers', which would push a marker at the
        ;; output's start past the output.
        (process-put proc :egt-output-start
                     (copy-marker (max (point-min)
                                       (1- eshell-last-output-end)))))))
  (when (and (processp proc)
             (process-tty-name proc)    ; stdout is a pty, not a pipe
             (eq (process-filter proc) #'eshell-interactive-process-filter))
    (add-function :around (process-filter proc)
                  #'eshell-ghostel-takeover--filter)
    (add-function :before (process-sentinel proc)
                  #'eshell-ghostel-takeover--sentinel)
    (when (buffer-live-p (process-buffer proc))
      (with-current-buffer (process-buffer proc)
        (when eshell-ghostel-takeover--force-next
          (setq eshell-ghostel-takeover--force-next nil)
          (eshell-ghostel-takeover--start proc 'forced)))))
  proc)

(defun eshell-ghostel-takeover--clear-force ()
  "Drop a `tui' request that no external process used."
  (setq eshell-ghostel-takeover--force-next nil))

(defun eshell-ghostel-takeover--setup-environment ()
  "Set TERM and friends for processes started from this eshell."
  (add-hook 'eshell-post-command-hook
            #'eshell-ghostel-takeover--clear-force nil t)
  (setenv "TERM" eshell-ghostel-takeover-term)
  (dolist (entry eshell-ghostel-takeover-environment)
    (let ((name (substring entry 0 (string-search "=" entry))))
      (unless (getenv name)
        (setenv name (substring entry (1+ (length name))))))))

(defun eshell/tui (&rest args)
  "Run ARGS as a command shown in ghostel from the start."
  (unless args (error "Usage: tui COMMAND [ARGS...]"))
  (setq eshell-ghostel-takeover--force-next t)
  (throw 'eshell-replace-command
         `(eshell-named-command ',(car args) ',(cdr args))))

(put 'eshell/tui 'eshell-no-numeric-conversions t)

(defvar eshell-ghostel-takeover--saved-visual nil
  "Values of the eshell visual-command options before the mode.")

;;;###autoload
(define-minor-mode eshell-ghostel-takeover-mode
  "Show terminal programs run from eshell in ghostel, in place.
See the commentary of `eshell-ghostel-takeover' for details."
  :global t
  (if eshell-ghostel-takeover-mode
      (progn
        (when (and (not (fboundp 'ghostel--new)) (fboundp 'ghostel--load-module))
          (ghostel--load-module t))     ; offers to install it
        (advice-add 'eshell-gather-process-output :around
                    #'eshell-ghostel-takeover--gather)
        (advice-add 'process-send-string :before
                    #'eshell-ghostel-takeover--before-send-string)
        (advice-add 'process-send-region :before
                    #'eshell-ghostel-takeover--before-send-region)
        ;; `tui' replaces itself with the real command, which eshell
        ;; only allows for commands it evaluates the slow way.
        (with-eval-after-load 'esh-cmd
          (add-to-list 'eshell-complex-commands "tui"))
        (add-hook 'eshell-mode-hook #'eshell-ghostel-takeover--setup-environment)
        ;; Eshells opened before the mode (e.g. at start-up).
        (dolist (buf (buffer-list))
          (with-current-buffer buf
            (when (derived-mode-p 'eshell-mode)
              (eshell-ghostel-takeover--setup-environment))))
        (unless eshell-ghostel-takeover--saved-visual
          (setq eshell-ghostel-takeover--saved-visual
                (list (bound-and-true-p eshell-visual-commands)
                      (bound-and-true-p eshell-visual-subcommands)
                      (bound-and-true-p eshell-visual-options))))
        (setq eshell-visual-commands nil
              eshell-visual-subcommands nil
              eshell-visual-options nil))
    (advice-remove 'eshell-gather-process-output
                   #'eshell-ghostel-takeover--gather)
    (advice-remove 'process-send-string
                   #'eshell-ghostel-takeover--before-send-string)
    (advice-remove 'process-send-region
                   #'eshell-ghostel-takeover--before-send-region)
    (remove-hook 'eshell-mode-hook #'eshell-ghostel-takeover--setup-environment)
    (when eshell-ghostel-takeover--saved-visual
      (pcase-let ((`(,cmds ,subs ,opts) eshell-ghostel-takeover--saved-visual))
        (setq eshell-visual-commands cmds
              eshell-visual-subcommands subs
              eshell-visual-options opts))
      (setq eshell-ghostel-takeover--saved-visual nil))))

(provide 'eshell-ghostel-takeover)
;;; eshell-ghostel-takeover.el ends here
