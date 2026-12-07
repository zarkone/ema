;;; ema-tools.el --- The agent's documented functions -*- lexical-binding: t -*-

;; Copyright (C) 2026 Anatolii Smolianinov
;; Author: Anatolii Smolianinov <zarkonesmall@gmail.com>
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is part of ema.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; A "tool" here is an ordinary Emacs Lisp function with a docstring,
;; defined with `ema-deftool'.  The docstring is the only documentation:
;; the system prompt lists the most used tools with their first docstring
;; line and names the others by group, and the agent reads the rest
;; with `describe-function' semantics (`ema-doc').  The agent extends
;; itself with `ema-tool-save', which stores a new tool in
;; `ema-directory'/tools/ so the next Emacs session loads it again.
;; Skills are the same idea for prose: Markdown notes.
;;
;; A `;;;;' heading in this file is more than a comment: it is the name
;; of the tool group of every `ema-deftool' below it (see
;; `ema-tool-groups').  A new heading above a tool changes the prompt.
;;
;; The file, top to bottom:
;;
;;   `ema-deftool', the state directory, helpers that tools share
;;   The tool list of the prompt
;;   The tools, one group after the other
;;
;; More tools are in ema-review.el, ema-history.el, ema-self.el,
;; ema-org.el and ema-actions.el.

;;; Code:

(require 'subr-x)
(require 'seq)
(require 'project)
(require 'xref)
(require 'package)
(require 'imenu)
(require 'cl-lib)
(require 'pp)
(require 'vc)
(require 'grep)
(require 'eieio)
(require 'ema-llm)

(declare-function eglot-project-nickname "eglot")
(declare-function eglot-current-server "eglot")
(declare-function eglot--TextDocumentPositionParams "eglot")
(declare-function jsonrpc-request "jsonrpc")
(declare-function flymake-diagnostics "flymake")
(declare-function flymake-diagnostic-beg "flymake")
(declare-function flymake-diagnostic-type "flymake")
(declare-function flymake-diagnostic-text "flymake")

(defvar ema-tools nil
  "Symbols defined with `ema-deftool', in definition order.")

(defmacro ema-deftool (name args doc &rest body)
  "Define function NAME with ARGS, docstring DOC and BODY as an agent tool.
DOC is mandatory: its first line goes into the tool list the model reads."
  (declare (doc-string 3) (indent defun))
  (unless (stringp doc)
    (error "ema-deftool %s: a docstring is mandatory" name))
  `(progn
     (defun ,name ,args ,doc ,@body)
     (unless (memq ',name ema-tools)
       (setq ema-tools (append ema-tools (list ',name))))
     ',name))

;;;; The state directory

(defvar ema-directory (locate-user-emacs-file "ema/")
  "Directory for the agent's own state.
It holds tools/ and skills/, the history database and the .eld files
with the saved configuration, actions and agenda files.")

(defvar ema-builtin-skills-directory
  (expand-file-name "skills/" (file-name-directory
                               (or load-file-name buffer-file-name
                                   default-directory)))
  "Directory of the skills shipped with ema.")

(defun ema--state-file (name)
  "Return the path of file NAME in `ema-directory'."
  (expand-file-name name ema-directory))

(defun ema--read-state (name)
  "Return the Lisp value saved in state file NAME, or nil without the file.
A file that does not read as Lisp signals an error."
  (let ((file (ema--state-file name)))
    (when (file-readable-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (read (current-buffer))))))

(defun ema--write-state (name value)
  "Save Lisp VALUE, printed whole, in state file NAME."
  (make-directory ema-directory t)
  (with-temp-file (ema--state-file name)
    (let ((print-length nil) (print-level nil))
      (pp value (current-buffer)))))

;;;; Helpers that the tools and the chat share

(defvar ema--current-chat nil
  "The chat buffer whose cell runs now; bound while a cell runs.")

(defun ema--chat-p (buffer)
  "Non-nil when BUFFER is an ema chat."
  (with-current-buffer buffer (derived-mode-p 'ema-mode)))

(defun ema--windows-by-use ()
  "Return the windows of the selected frame, most recently used first.
The minibuffer window is left out."
  (sort (window-list (selected-frame) 'no-minibuf)
        (lambda (a b) (> (window-use-time a) (window-use-time b)))))

(defun ema--user-windows ()
  "Return the windows that do not show an ema chat, most recently used first.
The first one is where the user works: \"this buffer\" means its buffer."
  (seq-remove (lambda (w) (ema--chat-p (window-buffer w)))
              (ema--windows-by-use)))

(defun ema--side-window (buffer)
  "Display BUFFER in a window that is not the ema chat; return the window."
  (display-buffer buffer
                  '((display-buffer-reuse-window
                     display-buffer-use-some-window
                     display-buffer-pop-up-window)
                    (inhibit-same-window . t)
                    (some-window . mru))))

(defun ema--goto-line (line)
  "Move point to the start of LINE, counted in the accessible part of the buffer."
  (goto-char (point-min))
  (forward-line (1- line)))

(defun ema--first-line (text &optional width)
  "Return the first line of TEXT, cut at WIDTH columns (default 68)."
  (truncate-string-to-width (car (split-string (string-trim text) "[\r\n]"))
                            (or width 68) nil nil t))

(defun ema--diagnostic-line (diagnostic)
  "Return flymake DIAGNOSTIC as \"line: type: message\"."
  (format "%d: %s: %s"
          (line-number-at-pos (flymake-diagnostic-beg diagnostic))
          (flymake-diagnostic-type diagnostic)
          (flymake-diagnostic-text diagnostic)))

(defun ema--annotated-read (prompt rows &optional keep-order)
  "Read one of ROWS ((LABEL . NOTE)...) with NOTE as its annotation.
With KEEP-ORDER non-nil the candidates are shown in the order of ROWS."
  (let ((completion-extra-properties
         (append
          (and keep-order (list :display-sort-function #'identity))
          (list :annotation-function
                (lambda (c) (when-let* ((n (cdr (assoc c rows))))
                              (concat "   " n)))))))
    (completing-read prompt (mapcar #'car rows) nil t)))

;;;; The tool list of the prompt

;; The prompt does not list every tool with its signature: that list
;; was the largest part of the prompt.  The most used tools get a full
;; line; the others are named under their group, and the agent reads a
;; signature when it needs one (`ema-doc', `ema-tool-group').  A group
;; is the `;;;;' heading above the tool in its source file, so the
;; source is the one place that says what belongs together.

(defcustom ema-tools-daily-count 12
  "How many tools get a full line (signature and summary) in the prompt.
They are the most used ones in the history, then `ema-tools-daily-seed'."
  :type 'integer :group 'ema)

(defcustom ema-tools-daily-min-uses 5
  "A tool counts as much used when at least this many recorded cells call it."
  :type 'integer :group 'ema)

(defvar ema-tools-daily-seed
  '(ema-doc ema-buffer-text ema-search ema-outline ema-show ema-suggest
    ema-edit ema-note ema-run ema-run-result ema-git ema-shell ema-skill
    ema-xref ema-diagnostics)
  "Tools that get a full line in the prompt while the history says little.")

(defconst ema--added-group "Added tools"
  "The group of a tool that has no source heading: a stored or a session tool.")

(defun ema--file-summary (file)
  "Return what FILE says it holds: its first line without the comment marks."
  (with-temp-buffer
    (insert-file-contents file nil 0 300)
    (let ((line (car (split-string (buffer-string) "\n"))))
      (string-trim
       (replace-regexp-in-string
        "-\\*-.*-\\*-" ""
        (replace-regexp-in-string "\\`[;# ]*\\(?:[^ ]+ --- \\)?" "" line))))))

(defun ema--tool-line (sym)
  "Return the full line of tool SYM: its signature and its summary."
  (format "(%s) — %s"
          (string-join (cons (symbol-name sym)
                             (mapcar #'symbol-name (help-function-arglist sym t)))
                       " ")
          (car (split-string (or (documentation sym t) "") "\n"))))

(defun ema--file-tool-groups (file)
  "Return an alist (TOOL-NAME . GROUP) read from source FILE.
GROUP is the `;;;;' heading above the `ema-deftool' form; a tool above
the first heading belongs to the group named by the summary of FILE."
  (with-temp-buffer
    (insert-file-contents file)
    (let ((heading nil) (out nil))
      (while (re-search-forward
              "^\\(?:;;;; +\\(.+\\)\\|(ema-deftool +\\([^ \t\n()]+\\)\\)" nil t)
        (if (match-beginning 1)
            (setq heading (string-trim (match-string 1)))
          (push (cons (match-string 2) (or heading (ema--file-summary file))) out)))
      out)))

(defun ema--tool-source (sym)
  "Return the source file that defines tool SYM, or nil for an added tool."
  (let* ((file (symbol-file sym 'defun))
         (file (and file (concat (file-name-sans-extension file) ".el"))))
    (and file (file-readable-p file)
         (not (file-in-directory-p file (expand-file-name "tools/" ema-directory)))
         file)))

(defun ema-tool-groups ()
  "Return the tools by group: a list of (TITLE TOOL...), in definition order."
  (let ((files nil) (groups nil))
    (dolist (sym ema-tools)
      (let* ((file (ema--tool-source sym))
             (known (and file
                         (or (assoc file files)
                             (car (push (cons file (ema--file-tool-groups file))
                                        files)))))
             (title (or (cdr (assoc (symbol-name sym) (cdr known)))
                        ema--added-group))
             (group (assoc title groups)))
        (if group
            (nconc group (list sym))
          (setq groups (nconc groups (list (list title sym)))))))
    groups))

(defun ema--group-name (title)
  "Return the short name of group TITLE: the part before a colon or a bracket."
  (string-trim (car (split-string title "[:(]"))))

(defun ema-tools-index (&optional daily)
  "Return the tool list of the prompt.
DAILY is a list of tools: each gets a full line, its signature and its
summary.  The other tools are named under the short name of their
group; `ema-tool-group' and `ema-doc' return their signatures."
  (let* ((daily (seq-filter (lambda (sym) (memq sym daily)) ema-tools))
         (rest (delq nil
                     (mapcar
                      (lambda (group)
                        (let ((names (seq-remove (lambda (sym) (memq sym daily))
                                                 (cdr group))))
                          (and names
                               (format "%s — %s" (ema--group-name (car group))
                                       (mapconcat #'symbol-name names ", ")))))
                      (ema-tool-groups)))))
    (concat
     (and daily
          (concat "The tools you use most, with their signatures:\n\n"
                  (mapconcat #'ema--tool-line daily "\n")))
     (and daily rest "\n\n")
     (and rest
          (concat (if daily "The other tools" "The tools")
                  ", names only, by group. Before the first call of one,"
                  " read `(ema-doc 'NAME)` or, for a whole group,"
                  " `(ema-tool-group \"GROUP\")`:\n\n"
                  (string-join rest "\n"))))))

;;;; Discover and extend: documentation, stored tools

(defun ema--tools-dir ()
  "Return the directory of the stored tools; make it when it is missing."
  (let ((dir (expand-file-name "tools/" ema-directory)))
    (make-directory dir t)
    dir))

(defun ema-load-tools ()
  "Load every stored tool from `ema-directory'/tools/."
  (dolist (file (directory-files (ema--tools-dir) t "\\.el\\'"))
    (condition-case err
        (load file nil t)
      (error (message "ema: tool %s failed to load: %s"
                      (file-name-nondirectory file)
                      (error-message-string err))))))

(ema-deftool ema-doc (symbol)
  "Return the full documentation and signature of function or variable SYMBOL.
Read it before the first call of a function you do not know."
  (cond ((fboundp symbol)
         (format "%S\n%s" (cons symbol (help-function-arglist symbol t))
                 (or (documentation symbol t) "(no docstring)")))
        ((boundp symbol)
         (format "variable %s\n%s" symbol
                 (or (documentation-property symbol 'variable-documentation t)
                     "(no docstring)")))
        (t (format "%s is not defined; try (apropos-internal \"%s\")"
                   symbol symbol))))

(ema-deftool ema-tool-save (source)
  "Define and store a new tool from string SOURCE.
SOURCE is one `(ema-deftool NAME ARGS DOC BODY...)' form.
The tool works at once and is loaded again in later Emacs sessions.
Saving a tool with an existing name replaces it.  Test the body in a
cell first; store it when it works."
  (let* ((form (read source))
         (name (and (eq (car-safe form) 'ema-deftool) (cadr form))))
    (unless (and name (symbolp name))
      (error "SOURCE must be one (ema-deftool NAME ARGS DOC BODY...) form"))
    (eval form t)
    (let ((file (expand-file-name (format "%s.el" name) (ema--tools-dir))))
      (with-temp-file file
        (insert (format ";;; %s.el --- ema tool -*- lexical-binding: t -*-\n\n" name)
                (string-trim source) "\n"))
      (format "saved %s -> %s" name file))))

(ema-deftool ema-tool-delete (name)
  "Remove stored tool NAME (a symbol): its file and its list entry."
  (let ((file (expand-file-name (format "%s.el" name) (ema--tools-dir))))
    (when (file-exists-p file) (delete-file file))
    (setq ema-tools (delq name ema-tools))
    (fmakunbound name)
    (format "deleted %s" name)))

(ema-deftool ema-tool-group (&optional name)
  "Return the tools of group NAME, one per line: signature and summary.
NAME is the start of a group name in `## Tools', in any case.  Without
NAME, return every group.  `(ema-doc \='TOOL)' has the whole
documentation of one tool."
  (let* ((groups (ema-tool-groups))
         (hits (if name
                   (seq-filter (lambda (g) (string-prefix-p name (car g) t)) groups)
                 groups)))
    (unless hits
      (error "No tool group %s; groups: %s" name
             (mapconcat (lambda (g) (ema--group-name (car g))) groups ", ")))
    (mapconcat (lambda (g)
                 (concat (car g) "\n" (mapconcat #'ema--tool-line (cdr g) "\n")))
               hits "\n\n")))

;;;; Skills: prose notes

(defun ema--skills-dir ()
  "Return the directory of the user's skills; make it when it is missing."
  (let ((dir (expand-file-name "skills/" ema-directory)))
    (make-directory dir t)
    dir))

(defun ema--skill-files ()
  "Alist of (NAME . FILE); the user's skills shadow the shipped ones."
  (let (out)
    (dolist (dir (list (ema--skills-dir) ema-builtin-skills-directory))
      (when (file-directory-p dir)
        (dolist (f (directory-files dir t "\\.md\\'"))
          (unless (assoc (file-name-base f) out)
            (push (cons (file-name-base f) f) out)))))
    (sort out (lambda (a b) (string< (car a) (car b))))))

(defun ema-skills-index ()
  "Return the skill list as text: name and first line."
  (mapconcat
   (lambda (cell)
     (format "%s — %s" (car cell)
             (with-temp-buffer
               (insert-file-contents (cdr cell) nil 0 300)
               (string-trim (car (split-string (buffer-string) "\n")) "[# \t]+"))))
   (seq-remove (lambda (c) (equal (car c) "core")) (ema--skill-files))
   "\n"))

(ema-deftool ema-skill (name)
  "Return the body of skill NAME (a string): a Markdown note with know-how."
  (let ((file (cdr (assoc name (ema--skill-files)))))
    (unless file (error "No skill %s; skills: %s" name
                        (mapcar #'car (ema--skill-files))))
    (with-temp-buffer (insert-file-contents file) (buffer-string))))

(ema-deftool ema-skill-save (name text)
  "Store Markdown TEXT as skill NAME; its first line is its summary.
Use it for durable know-how: a procedure that worked, a user preference,
a fact about this machine.  It is listed in every later conversation."
  (let ((file (expand-file-name (concat name ".md") (ema--skills-dir))))
    (with-temp-file file (insert (string-trim text) "\n"))
    (format "saved skill %s -> %s" name file)))

;;;; What the user sees

(defun ema--buffer-line (buf)
  "Return one line on buffer BUF: name, modified mark, mode, file."
  (with-current-buffer buf
    (format "%s%s  [%s]%s" (buffer-name)
            (if (buffer-modified-p) "*" "")
            major-mode
            (if buffer-file-name (concat "  " (abbreviate-file-name buffer-file-name)) ""))))

(ema-deftool ema-view ()
  "Return what the user sees now: each window of the selected frame.
For each window: buffer, mode, file, visible lines, point, the active
region.  The first window is the most recently used one that is not the
ema chat: \"this buffer\", \"here\" and \"this\" mean it."
  (let ((wins (ema--user-windows)))
    (if wins
        (mapconcat #'ema--window-lines wins "\n")
      "No window besides the ema chat.")))

(defun ema--window-lines (window)
  "Return what WINDOW shows, as `ema-view' reports it."
  (with-current-buffer (window-buffer window)
    (let ((pt (window-point window))
          (pr (project-current nil)))
      (format "%s\n  lines %d-%d visible, point at line %d col %d%s%s"
              (ema--buffer-line (current-buffer))
              (line-number-at-pos (window-start window))
              (line-number-at-pos (window-end window t))
              (line-number-at-pos pt)
              (save-excursion (goto-char pt) (current-column))
              (if (use-region-p)
                  (format ", region lines %d-%d"
                          (line-number-at-pos (region-beginning))
                          (line-number-at-pos (region-end)))
                "")
              (if pr
                  (format "\n  project %s" (abbreviate-file-name (project-root pr)))
                "")))))

(ema-deftool ema-buffers (&optional regexp)
  "Return the open buffers, most recently used first, one per line.
With REGEXP, only buffers whose name or file matches.  Internal buffers
(names that start with a space) are left out."
  (mapconcat
   #'ema--buffer-line
   (seq-filter (lambda (b)
                 (and (not (string-prefix-p " " (buffer-name b)))
                      (or (null regexp)
                          (string-match-p regexp (buffer-name b))
                          (and (buffer-file-name b)
                               (string-match-p regexp (buffer-file-name b))))))
               (buffer-list))
   "\n"))

(defvar auth-sources)

(defun ema--secret-file-p (file)
  "Non-nil when FILE holds secrets: an auth-source file or a GPG file."
  (and (stringp file)
       (let ((file (expand-file-name file)))
         (or (string-match-p "\\.gpg\\'\\|/\\.authinfo\\'\\|/\\.netrc\\'" file)
             (seq-some (lambda (s)
                         (let ((f (if (stringp s) s (plist-get s :source))))
                           (and (stringp f) (equal (expand-file-name f) file))))
                       (bound-and-true-p auth-sources))))))

(defun ema--refuse-secret-file (file)
  "Signal an error when FILE holds secrets."
  (when (ema--secret-file-p file)
    (error "%s holds secrets; ema does not read it" (abbreviate-file-name file))))

(defun ema--lines (from-line to-line)
  "Return lines FROM-LINE..TO-LINE of the current buffer, as plain text."
  (save-excursion
    (save-restriction
      (widen)
      (ema--goto-line (or from-line 1))
      (let ((n (or from-line 1)) lines)
        (while (and (not (eobp)) (or (null to-line) (<= n to-line)))
          (push (buffer-substring-no-properties
                 (line-beginning-position) (line-end-position))
                lines)
          (setq n (1+ n))
          (forward-line 1))
        (string-join (nreverse lines) "\n")))))

(ema-deftool ema-buffer-text (buffer-or-file &optional from-line to-line)
  "Return the text of BUFFER-OR-FILE, as it is: no line numbers.
BUFFER-OR-FILE is a buffer name or a file path.  A file that is open is
read from its buffer, with the unsaved changes; a file that is not open
is read from disk and stays closed.  FROM-LINE and TO-LINE bound the
part; the default is the whole text.  Use this, not sed or cat."
  (let ((buf (or (get-buffer buffer-or-file)
                 (and (stringp buffer-or-file)
                      (find-buffer-visiting (expand-file-name buffer-or-file))))))
    (ema--refuse-secret-file (if buf (buffer-file-name buf) buffer-or-file))
    (cond
     (buf (with-current-buffer buf (ema--lines from-line to-line)))
     ((and (stringp buffer-or-file) (file-regular-p buffer-or-file))
      (with-temp-buffer
        (insert-file-contents buffer-or-file)
        (ema--lines from-line to-line)))
     (t (error "No buffer and no file named %s" buffer-or-file)))))

;;;; Projects

(ema-deftool ema-project (&optional dir)
  "Return the project of DIR (default: the current buffer's directory).
A plist (:root :name :files N), or nil when DIR is in no project."
  (when-let* ((default-directory (or dir default-directory))
              (pr (project-current nil)))
    (list :root (project-root pr) :name (project-name pr)
          :files (length (project-files pr)))))

(defcustom ema-project-files-page 300
  "`ema-project-files' returns at most this many files per call."
  :type 'integer :group 'ema)

(ema-deftool ema-project-files (&optional regexp dir offset)
  "Return the files of the project of DIR, relative to its root.
With REGEXP, only the matching paths.  A page of `ema-project-files-page'
files comes back, from the OFFSET-th file on (default 0); when more
follow, the last element is a string with the call for the next page.
`ema-project' has the count of all files."
  (let* ((default-directory (or dir default-directory))
         (pr (or (project-current nil) (error "Not in a project: %s" default-directory)))
         (root (project-root pr))
         (files (mapcar (lambda (f) (file-relative-name f root)) (project-files pr)))
         (files (if regexp (seq-filter (lambda (f) (string-match-p regexp f)) files) files))
         (start (or offset 0))
         (end (+ start ema-project-files-page))
         (page (seq-take (nthcdr start files) ema-project-files-page)))
    (if (> (length files) end)
        (append page
                (list (format "… files %d-%d of %d; next page: (ema-project-files %S %S %d)"
                              (1+ start) end (length files) regexp dir end)))
      page)))

(defcustom ema-search-max-hits 200
  "`ema-search' returns at most this many hits."
  :type 'integer :group 'ema)

(ema-deftool ema-search (regexp &optional files dir show)
  "Search the project for REGEXP; return \"file:line: text\" lines.
Use this, not grep in a shell.  REGEXP has Emacs syntax: \\\\| is the
alternation, \\\\( \\\\) group, a bare | or ( is literal.  The search covers
the project's files and honours its ignore rules; outside a project it
covers the directory tree.  FILES is a regexp on the relative path
\(\"\\\\.el\\\\'\" for example).  DIR is where to search (default: the
current directory); inside a project it limits the search to that
directory.  With SHOW non-nil the hits also open for the user in a grep
buffer, where next-error works.  At most `ema-search-max-hits' hits
come back; the last line says how many are left out."
  (pcase-let* ((`(,root . ,lines) (ema--search-lines regexp files dir))
               (shown (seq-take lines ema-search-max-hits))
               (left-out (- (length lines) (length shown))))
    (when (and show lines)
      (ema--show-search regexp root lines))
    (cond ((null lines) (format "no hits in %s" (abbreviate-file-name root)))
          ((> left-out 0)
           (concat (string-join shown "\n")
                   (format "\n… %d more hits: narrow REGEXP or FILES" left-out)))
          (t (string-join shown "\n")))))

(defun ema--search-lines (regexp files dir)
  "Search for REGEXP as `ema-search' does; return (ROOT . LINES).
LINES are \"file:line: text\" strings with paths relative to ROOT: the
project root, or DIR outside a project.  FILES and DIR are those of
`ema-search'."
  (let* ((default-directory (file-name-as-directory
                             (expand-file-name (or dir default-directory))))
         (pr (project-current nil))
         (root (if pr (expand-file-name (project-root pr)) default-directory))
         (wanted-p (lambda (file)
                     (or (null files)
                         (string-match-p files (file-relative-name file root)))))
         (matches
          (if pr
              (let ((paths (seq-filter wanted-p
                                       (project-files
                                        pr (and dir (list default-directory))))))
                (and paths (xref-matches-in-files regexp paths)))
            (seq-filter (lambda (match)
                          (funcall wanted-p (xref-location-group
                                             (xref-item-location match))))
                        (xref-matches-in-directory regexp "*" root nil)))))
    (cons root
          (mapcar (lambda (match)
                    (let ((loc (xref-item-location match)))
                      (format "%s:%d: %s"
                              (file-relative-name (xref-location-group loc) root)
                              (xref-location-line loc)
                              (string-trim (substring-no-properties
                                            (xref-item-summary match))))))
                  matches))))

(defun ema--show-search (regexp root lines)
  "Show the hits LINES of REGEXP under ROOT to the user in a grep buffer."
  (with-current-buffer (get-buffer-create "*ema: search*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (setq default-directory root)
      (insert (format "ema search for %s in %s\n\n" regexp (abbreviate-file-name root))
              (string-join lines "\n") "\n")
      (grep-mode)
      (goto-char (point-min)))
    (ema--side-window (current-buffer))))

;;;; Code intelligence (LSP through eglot, xref, flymake, imenu)

(defun ema--goto-symbol (symbol line)
  "Move point onto SYMBOL (a string): on LINE when given, else its first use."
  (widen)
  (ema--goto-line (or line 1))
  (unless (re-search-forward (concat "\\_<" (regexp-quote symbol) "\\_>")
                             (and line (line-end-position)) t)
    (error "Symbol %s not found%s" symbol (if line (format " on line %d" line) "")))
  (goto-char (match-beginning 0)))

(defun ema--xref-lines (xrefs)
  "Return XREFS (xref items) as \"file:line: text\" strings."
  (mapcar (lambda (x)
            (let* ((loc (xref-item-location x))
                   ;; some backends (elisp) know the line only once the
                   ;; location is resolved to a marker
                   (m (ignore-errors (xref-location-marker loc))))
              (format "%s:%s: %s"
                      (abbreviate-file-name
                       (or (and m (buffer-file-name (marker-buffer m)))
                           (ignore-errors (xref-location-group loc))
                           "?"))
                      (or (and m (with-current-buffer (marker-buffer m)
                                   (save-restriction
                                     (widen) (line-number-at-pos m))))
                          (ignore-errors (xref-location-line loc))
                          "?")
                      (string-trim (substring-no-properties (xref-item-summary x))))))
          xrefs))

(ema-deftool ema-xref (kind buffer symbol &optional line)
  "Find where SYMBOL (a string) in BUFFER is defined or used.
KIND is `definitions' or `references'.  The symbol is
taken at its first occurrence, or on LINE when given.  The answer comes
from the buffer's xref backend: the language server when eglot manages
the buffer, else etags or the elisp backend.  Returns \"file:line: text\" lines."
  (with-current-buffer buffer
    (save-excursion
      (save-restriction
        (ema--goto-symbol symbol line)
        (let* ((backend (or (xref-find-backend) (error "No xref backend here")))
               (id (xref-backend-identifier-at-point backend)))
          (ema--xref-lines
           (pcase kind
             ('definitions (xref-backend-definitions backend id))
             ('references (xref-backend-references backend id))
             (_ (error "KIND must be definitions or references")))))))))

(ema-deftool ema-lsp (buffer method symbol &optional line)
  "Send LSP request METHOD at SYMBOL in BUFFER; return the raw result.
METHOD is a keyword such as :textDocument/hover or
:textDocument/typeDefinition.  The buffer must be managed by eglot
\(start it with `eglot-ensure').  For hover, the text is under
:contents.  SYMBOL and LINE select the position as in `ema-xref'."
  (with-current-buffer buffer
    (unless (and (fboundp 'eglot-current-server) (eglot-current-server))
      (error "Buffer %s has no language server; call (eglot-ensure) in it" buffer))
    (save-excursion
      (save-restriction
        (ema--goto-symbol symbol line)
        (jsonrpc-request (eglot-current-server) method
                         (eglot--TextDocumentPositionParams))))))

(ema-deftool ema-diagnostics (&optional buffer)
  "Return the errors and warnings of BUFFER (default: current) from flymake.
With eglot these are the language server's diagnostics.  One
\"line: type: message\" string per diagnostic."
  (with-current-buffer (or buffer (current-buffer))
    (unless (bound-and-true-p flymake-mode)
      (error "flymake is not on in %s; call (flymake-mode 1)" (buffer-name)))
    (mapcar #'ema--diagnostic-line (flymake-diagnostics))))

(ema-deftool ema-outline (&optional buffer)
  "Return the definitions in BUFFER (default: current) from imenu, as \"line: name\"."
  (with-current-buffer (or buffer (current-buffer))
    (let (out)
      (cl-labels ((walk (items prefix)
                    (dolist (it items)
                      (cond ((imenu--subalist-p it)
                             (walk (cdr it) (concat prefix (car it) "/")))
                            ((and (consp it) (not (equal (car it) "*Rescan*")))
                             (let ((pos (cdr it)))
                               (push (format "%s: %s%s"
                                             (cond ((markerp pos) (line-number-at-pos pos))
                                                   ((integerp pos) (line-number-at-pos pos))
                                                   ((overlayp pos) (line-number-at-pos (overlay-start pos)))
                                                   (t "?"))
                                             prefix (car it))
                                     out)))))))
        (walk (let ((imenu-auto-rescan t)) (imenu--make-index-alist t)) ""))
      (nreverse out))))

;;;; Working in front of the user: show, edit, present, ask

;; Two things last for one turn and end in `ema--close-change-groups',
;; which the chat calls when the turn ends: the user's position is saved
;; once (`ema--push-mark'), and all edits of a buffer are one undo step
;; (`ema--open-change-group').

(defvar ema--mark-pushed nil
  "Non-nil when this turn already saved the user's position for \\[xref-go-back].")

(defun ema--push-mark ()
  "Save the user's position once a turn, so that \\[xref-go-back] returns there."
  (unless ema--mark-pushed
    (let ((win (seq-find (lambda (w)
                           (not (string-prefix-p "*ema" (buffer-name (window-buffer w)))))
                         (ema--windows-by-use))))
      (when win
        (setq ema--mark-pushed t)
        (ignore-errors
          (xref-push-marker-stack
           (with-current-buffer (window-buffer win)
             (copy-marker (window-point win)))))))))

(defvar ema--change-groups nil
  "Alist (BUFFER . HANDLE): the buffers that ema edited in this turn.")

(defun ema--open-change-group ()
  "Start an undo group for this turn in the current buffer, once."
  (unless (or (assq (current-buffer) ema--change-groups) (eq buffer-undo-list t))
    (let ((handle (prepare-change-group)))
      (activate-change-group handle)
      (push (cons (current-buffer) handle) ema--change-groups))))

(defun ema--close-change-groups ()
  "Make the edits of this turn one undo step in each buffer; end the turn's marks."
  (dolist (cell ema--change-groups)
    (when (buffer-live-p (car cell))
      (ignore-errors
        (undo-amalgamate-change-group (cdr cell))
        (accept-change-group (cdr cell)))))
  (setq ema--change-groups nil
        ema--mark-pushed nil))

(defun ema--pulse (beg end)
  "Highlight the text between BEG and END for a moment."
  (when (fboundp 'pulse-momentary-highlight-region)
    (ignore-errors (pulse-momentary-highlight-region beg end))))

(defun ema--reveal (buffer beg end)
  "Show BUFFER beside the chat with BEG near the top; highlight BEG to END."
  (with-selected-window (ema--side-window buffer)
    (goto-char beg)
    (recenter (min 5 (/ (window-height) 4)))
    (ema--pulse beg end)))

(defun ema--replace-once (old new file)
  "In the current buffer, replace the one occurrence of string OLD with NEW.
Return (BEG . END), the bounds of the new text.  OLD must occur exactly
once in the accessible part of the buffer; FILE names the buffer in the
error.  An empty OLD is for an empty buffer: NEW becomes its text."
  (goto-char (point-min))
  (let ((count (cond ((not (string-empty-p old)) (how-many (regexp-quote old)))
                     ((= (buffer-size) 0) 1)
                     (t (error "Empty OLD is only for a new, empty file")))))
    (unless (= count 1)
      (error "OLD occurs %d times in %s; it must occur once" count file))
    (unless (string-empty-p old)
      (search-forward old)
      (delete-region (match-beginning 0) (match-end 0)))
    (let ((beg (point)))
      (insert new)
      (cons beg (point)))))

(ema-deftool ema-show (buffer-or-file &optional line end-line)
  "Show BUFFER-OR-FILE to the user in a window beside the chat.
With LINE, scroll there and highlight LINE to END-LINE.  Use it to point
at the code you talk about.  Returns the buffer name."
  (let ((buf (if (and (stringp buffer-or-file) (not (get-buffer buffer-or-file)))
                 (find-file-noselect buffer-or-file)
               (get-buffer buffer-or-file))))
    (ema--push-mark)
    (if (null line)
        (ema--side-window buf)
      (pcase-let ((`(,beg . ,end)
                   (with-current-buffer buf
                     (save-excursion
                       (ema--goto-line line)
                       (cons (point)
                             (progn (forward-line (- (or end-line line) line))
                                    (line-end-position)))))))
        (ema--reveal buf beg end)))
    (buffer-name buf)))

(ema-deftool ema-edit (file old new &optional save)
  "In FILE, replace the one occurrence of string OLD with NEW; show the change.
OLD must occur exactly once: include enough context lines.  The edit is
made in the file's buffer, shown beside the chat and highlighted.  All
edits of one turn in a buffer are one undo step for the user.  With SAVE
non-nil the buffer is saved, which tools that read the disk (compilers,
the language server) need.  An empty OLD
with a new FILE creates the file."
  (let ((buf (find-file-noselect file)))
    (ema--push-mark)
    (with-current-buffer buf
      (ema--open-change-group)
      (save-excursion
        (save-restriction
          (widen)
          (pcase-let ((`(,beg . ,end) (ema--replace-once old new file)))
            (when save (save-buffer))
            (ema--reveal buf beg end)
            (format "edited %s at line %d%s" (abbreviate-file-name file)
                    (line-number-at-pos beg)
                    (if save "" " (not saved)"))))))))

(ema-deftool ema-present (name text &optional mode)
  "Show TEXT to the user in a temporary buffer *ema: NAME* beside the chat.
Use it for anything long or structured: a report, a table, a diff, a
draft.  MODE is a major mode function, such as `org-mode', `diff-mode'
or `markdown-mode'.  The same NAME replaces the earlier content."
  (let ((buf (get-buffer-create (format "*ema: %s*" name))))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert text)
        (goto-char (point-min))
        (when (and mode (fboundp mode)) (funcall mode))
        (set-buffer-modified-p nil)))
    (ema--side-window buf)
    (buffer-name buf)))

(ema-deftool ema-choose (prompt choices &optional multiple)
  "Ask the user to pick one of CHOICES (strings) in the minibuffer; return it.
PROMPT is the question.  With MULTIPLE non-nil the user can pick several
and a list comes back.  The user can also type an answer that is not in
the list.  Use it when you need a decision, not for a yes or no."
  (let ((prompt (concat (string-trim-right prompt "[: ]+") ": ")))
    (if multiple
        (completing-read-multiple prompt choices)
      (completing-read prompt choices))))

(ema-deftool ema-confirm (question)
  "Ask the user yes-or-no QUESTION in the minibuffer; return t or nil.
Use it before an action that is hard to undo."
  (y-or-n-p (concat (string-trim-right question "[? ]+") "? ")))

;;;; Status: read Emacs's, report your own

(defvar-local ema-status-text nil
  "What the agent says it is doing; shown in the chat header.")

(ema-deftool ema-status (text)
  "Tell the user what you are doing now: TEXT appears in the chat header.
Use it before a slow step.  It is cleared when your turn ends."
  (if (buffer-live-p ema--current-chat)
      (with-current-buffer ema--current-chat (setq ema-status-text text))
    (setq ema-status-text text))
  (force-mode-line-update t)
  (redisplay)
  text)

(ema-deftool ema-state (&optional buffer)
  "Return the status of BUFFER (default: current) as Emacs shows it.
A plist: :modified, :vc (branch and state), :diagnostics (flymake
counts), :lsp (the eglot server), :minor-modes, :compiling (running
compilations), :mode-line (the mode line text the user sees)."
  (with-current-buffer (or buffer (current-buffer))
    (list :modified (buffer-modified-p)
          :vc (and buffer-file-name
                   (ignore-errors
                     (let ((backend (vc-backend buffer-file-name)))
                       (and backend
                            (format "%s %s %s" backend
                                    (string-trim (substring-no-properties (or vc-mode "")))
                                    (vc-state buffer-file-name))))))
          :diagnostics (and (bound-and-true-p flymake-mode)
                            (let ((counts nil))
                              (dolist (d (flymake-diagnostics))
                                (cl-incf (alist-get (flymake-diagnostic-type d) counts 0)))
                              counts))
          :lsp (and (fboundp 'eglot-current-server)
                    (when-let* ((server (eglot-current-server)))
                      (format "%s" (eglot-project-nickname server))))
          :minor-modes (mapcar #'symbol-name local-minor-modes)
          :compiling (and (boundp 'compilation-in-progress)
                          (mapcar #'process-name compilation-in-progress))
          :mode-line (string-trim
                      (substring-no-properties (format-mode-line mode-line-format))))))

;;;; Packages

(ema-deftool ema-packages (&optional regexp)
  "Return the installed packages as \"name version — summary\", one per line.
With REGEXP, only packages whose name or summary matches.  A trailing
[loaded] means the feature is in use now.  Check here before you assume
that a package exists, and prefer what the user already has."
  (let (out)
    (dolist (cell package-alist)
      (let ((line (ema--package-line
                   cell (if (featurep (car cell)) " [loaded]" ""))))
        (when (or (null regexp) (string-match-p regexp line))
          (push line out))))
    (string-join (sort out #'string<) "\n")))

(defun ema--package-line (cell mark)
  "Return \"name version — summary\" and MARK for CELL.
CELL is an element of `package-alist' or `package-archive-contents'."
  (let ((desc (cadr cell)))
    (format "%s %s — %s%s" (car cell)
            (package-version-join (package-desc-version desc))
            (or (package-desc-summary desc) "")
            mark)))

(ema-deftool ema-package-search (regexp)
  "Search the package archives for REGEXP in the name or summary.
Returns up to 40 \"name version — summary\" lines; [installed] marks
what the user has.  Use it to find a package to suggest."
  (unless package-archive-contents (package-refresh-contents))
  (let (out)
    (dolist (cell package-archive-contents)
      (let ((line (ema--package-line
                   cell (if (package-installed-p (car cell)) " [installed]" ""))))
        (when (string-match-p regexp line) (push line out))))
    (string-join (seq-take (sort out #'string<) 40) "\n")))

(ema-deftool ema-install (package &optional why)
  "Ask the user, then install Emacs PACKAGE (a symbol) from the archives.
WHY is one line on what the package gives them; it is part of the
question.  Returns the installed version, or \"declined\".  The feature
still needs a `require'."
  (cond
   ((package-installed-p package)
    (format "%s is already installed" package))
   ((not (y-or-n-p (format "ema wants to install %s%s. Install? " package
                           (if why (concat " (" (string-trim-right why "[. ]+") ")") ""))))
    "declined")
   (t
    (unless (assq package package-archive-contents)
      (package-refresh-contents))
    (package-install package)
    (format "%s %s installed" package
            (package-version-join
             (package-desc-version (cadr (assq package package-alist))))))))

;;;; The system around Emacs

(defcustom ema-shell-timeout 10
  "Seconds after which `ema-shell' stops a command.
Emacs is frozen while `ema-shell' runs; long commands belong in `ema-run'."
  :type 'number :group 'ema)

(ema-deftool ema-shell (command &optional dir timeout)
  "Run a quick shell COMMAND in DIR (default: the current directory).
Returns (:exit CODE :output STRING); stderr is part of the output.
Emacs is frozen until the command ends, so it is stopped after TIMEOUT
seconds (default `ema-shell-timeout').  Not for: text search
\(`ema-search'), reading files (`ema-buffer-text'), git (`ema-git'),
builds, tests, linters and downloads (`ema-run')."
  (let* ((default-directory (file-name-as-directory
                             (expand-file-name (or dir default-directory))))
         (limit (or timeout ema-shell-timeout))
         (start (float-time)))
    (with-temp-buffer
      (let ((proc (make-process
                   :name "ema-shell" :buffer (current-buffer)
                   :command (list shell-file-name shell-command-switch command)
                   :connection-type 'pipe :noquery t :file-handler t
                   :sentinel #'ignore)))
        (unwind-protect
            (progn
              (ignore-errors (process-send-eof proc))
              (while (and (process-live-p proc)
                          (< (- (float-time) start) limit))
                (accept-process-output proc 0.1))
              (when (process-live-p proc)
                (delete-process proc)
                (error "The command ran longer than %s s and was stopped. Start it with (ema-run COMMAND) and read (ema-run-result) later"
                       limit))
              (accept-process-output proc 0.05)
              (list :exit (process-exit-status proc) :output (buffer-string)))
          (when (process-live-p proc) (delete-process proc)))))))

(defvar-local ema--run-status nil
  "In an ema-run buffer: how the command ended, or nil while it runs.")

(defun ema--run-buffer-name (name)
  "Return the name of the buffer of the `ema-run' command NAME."
  (format "*ema-run: %s*" (or name "check")))

(ema-deftool ema-run (command &optional dir name)
  "Start COMMAND in DIR in the background, in a compilation buffer.
For a build, tests, a linter, a download: anything that can take more
than a moment.  Emacs stays free and the user gets the usual buffer,
where next-error jumps to each error.  NAME (default \"check\") names
the buffer; use distinct names to run several commands at once.  This
returns at once: read the outcome with `(ema-run-result NAME WAIT)`."
  (require 'compile)
  (let* ((default-directory (file-name-as-directory
                             (expand-file-name (or dir default-directory))))
         (bufname (ema--run-buffer-name name))
         (old (get-buffer bufname)))
    (when (and old (get-buffer-process old))
      (error "%s still runs; read (ema-run-result) or pass another NAME" bufname))
    (let ((buf (compilation-start command nil (lambda (_mode) bufname))))
      (with-current-buffer buf
        (setq ema--run-status nil)
        (add-hook 'compilation-finish-functions
                  (lambda (b msg)
                    (with-current-buffer b (setq ema--run-status (string-trim msg))))
                  nil t))
      (format "started in %s" bufname))))

(ema-deftool ema-run-result (&optional name wait)
  "Return (:status S :output TEXT) of the command started with `ema-run'.
S is \"running\", \"finished\" or \"exited abnormally with code N\".
NAME is the name given to `ema-run'.  WAIT is the number of seconds to
wait for the end (at most 30); the wait stops when the user types.  When
the command still runs, do other work or end your turn and say so."
  (let ((buf (or (get-buffer (ema--run-buffer-name name))
                 (error "No run named %s" (or name "check"))))
        (start (float-time)))
    (when wait
      (while (and (get-buffer-process buf)
                  (< (- (float-time) start) (min wait 30))
                  (not (input-pending-p)))
        (accept-process-output (get-buffer-process buf) 0.2)))
    (with-current-buffer buf
      (list :status (or ema--run-status
                        (if (get-buffer-process buf) "running" "unknown"))
            :output (buffer-substring-no-properties (point-min) (point-max))))))

;;;; The web: search through Gemini

(defun ema--web-search-format (json)
  "Return the answer text, the queries and the sources of Gemini reply JSON."
  (let* ((cand (aref (plist-get json :candidates) 0))
         (text (mapconcat (lambda (p) (or (plist-get p :text) ""))
                          (plist-get (plist-get cand :content) :parts) ""))
         (meta (plist-get cand :groundingMetadata))
         (queries (append (plist-get meta :webSearchQueries) nil))
         (n 0))
    (concat text
            (when queries
              (concat "\n\nSearched: " (string-join queries "; ")))
            (when (plist-get meta :groundingChunks)
              (concat "\n\nSources:\n"
                      (mapconcat (lambda (c)
                                   (let ((w (plist-get c :web)))
                                     (format "[%d] %s - %s" (cl-incf n)
                                             (plist-get w :title)
                                             (plist-get w :uri))))
                                 (plist-get meta :groundingChunks) "\n"))))))

(defun ema--web-search-request (query p model)
  "Ask MODEL of provider plist P for QUERY, grounded in Google Search.
Return the parsed JSON.  curl does the call: url.el hangs on the 401 of
a bad key.  The key goes to curl in a temporary file that only the user
can read."
  (let ((cfg (make-temp-file "ema-gem"))
        (body (ema--json-encode
               (list :contents (vector (list :role "user"
                                             :parts (vector (list :text query))))
                     :tools (vector (list :google_search (make-hash-table)))))))
    (set-file-modes cfg #o600)
    (unwind-protect
        (progn
          (with-temp-file cfg
            (insert "url = \"" (plist-get p :url) "/" model ":generateContent\"\n"
                    "header = \"x-goog-api-key: " (ema-secret (plist-get p :key)) "\"\n"
                    "header = \"content-type: application/json\"\n"))
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert body)
            (let ((code (call-process-region (point-min) (point-max) "curl" t t nil
                                             "-sS" "-m" "60" "-K" cfg
                                             "--data-binary" "@-")))
              (unless (eq code 0)
                (error "web-search: curl exited with %s: %s" code (buffer-string)))
              (ema--json-parse (decode-coding-string (buffer-string) 'utf-8)))))
      (delete-file cfg))))

(ema-deftool ema-web-search (query &optional model)
  "Search the web with Gemini and Google Search; return an answer with sources.
QUERY is a question or search request in plain words.  MODEL is a Gemini
model id; the default is the model of the `gemini' row of
`ema-providers', whose key is llm.key.gemini.  Returns the answer text,
then the search queries Gemini ran, then numbered sources (title and
URL; the URLs are Google redirect links that open in a browser).  Waits
for the answer, 60 seconds at most.  Signals an error with the message
of the API when the call fails."
  (let* ((p (or (alist-get 'gemini ema-providers)
                (error "web-search: no gemini row in ema-providers")))
         (json (ema--web-search-request query p (or model (plist-get p :model)))))
    (when (plist-get json :error)
      (error "web-search: %s"
             (or (plist-get (plist-get json :error) :message) "unknown error")))
    (ema--web-search-format json)))

;;;; Git: through magit when the user has it

(declare-function magit-call-git "magit-process")
(declare-function magit-process-buffer "magit-process")
(declare-function magit-toplevel "magit-git")
(declare-function magit-refresh "magit-mode")
(declare-function magit-get-mode-buffer "magit-mode")
(declare-function magit-status-setup-buffer "magit-status")
(defvar magit-root-section)

(defconst ema--git-read-commands
  '("status" "log" "diff" "show" "blame" "grep" "ls-files" "ls-tree"
    "rev-parse" "rev-list" "describe" "shortlog" "cat-file" "merge-base"
    "name-rev" "for-each-ref" "whatchanged")
  "Git subcommands that only read; `ema-git' runs them without magit.")

(defun ema--git-plain (args)
  "Run git ARGS as a plain process; return (:exit CODE :output STRING :via git)."
  (with-temp-buffer
    (let ((code (apply #'process-file "git" nil t nil args)))
      (list :exit code :output (buffer-string) :via 'git))))

(defun ema--show-magit-status ()
  "Show the magit status buffer of this repository; do not select it.
A status buffer that is already in a window stays where it is."
  (ignore-errors
    (let ((buf (or (magit-get-mode-buffer 'magit-status-mode)
                   (save-window-excursion (magit-status-setup-buffer)))))
      (when (and (buffer-live-p buf) (not (get-buffer-window buf)))
        (ema--side-window buf)))))

(defun ema--git-magit (args)
  "Run git ARGS through magit: logged in its process buffer, then a refresh.
After a commit the magit status buffer is shown."
  (let* ((code (apply #'magit-call-git args))
         (out (ignore-errors
                (with-current-buffer (magit-process-buffer t)
                  (with-no-warnings     ; magit's section slots
                    (let ((section (car (last (eieio-oref magit-root-section 'children)))))
                      (buffer-substring-no-properties
                       (eieio-oref section 'content) (eieio-oref section 'end))))))))
    (ignore-errors (magit-refresh))
    ;; the user sees the result of a commit where they look at commits
    (when (and (equal (car args) "commit") (eql code 0))
      (ema--show-magit-status))
    (list :exit code :output (or out "") :via 'magit)))

(ema-deftool ema-git (&rest args)
  "Run git with ARGS (strings) in the current directory; use it for all git.
Returns (:exit CODE :output STRING :via magit-or-git).  A command that
changes the repository (add, commit, checkout, stash, …) goes through
magit when the user has it: it appears in the magit process buffer, the
magit buffers refresh, and a commit shows the magit status buffer.  A
read (status, log, diff, show, …) and a session without magit use plain
git.  For another repository bind
`default-directory' around the call.  To show the user the state, use
the magit commands themselves (`magit-status', `magit-diff-…', `magit-log-…').
Example: (ema-git \"commit\" \"-m\" \"Fix the parser\" \"parse.el\")"
  (unless (and args (seq-every-p #'stringp args))
    (error "ARGS must be strings: (ema-git \"log\" \"--oneline\" \"-5\")"))
  (if (and (not (member (car args) ema--git-read-commands))
           (or (featurep 'magit) (require 'magit nil t))
           (ignore-errors (magit-toplevel)))
      (ema--git-magit args)
    (ema--git-plain args)))

(provide 'ema-tools)
;;; ema-tools.el ends here
