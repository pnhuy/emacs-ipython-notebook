;;; ein-pyenv.el --- Kernels from Python environments -*- lexical-binding: t -*-

;; Copyright (C) 2026 Huy Pham

;; This file is NOT part of GNU Emacs.

;; ein-pyenv.el is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; ein-pyenv.el is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with ein-pyenv.el.  If not, see <http://www.gnu.org/licenses/>.

;;; Commentary:

;; Run a notebook's kernel with the Python of any virtual environment
;; or conda environment, as VS Code does, without installing a
;; kernelspec into it.
;;
;; EIN writes a kernelspec for the environment's Python into
;; `ein:pyenv-data-directory', which servers EIN starts read through
;; JUPYTER_PATH.  The session uses that kernel; the notebook's saved
;; metadata names the portable "python3" kernel, so the file still
;; opens on other machines.
;;
;; `ein:select-python-environment' chooses an environment for the
;; current notebook and remembers it for the notebook's file.  A
;; notebook inside a project with a .venv (or venv, env) uses it, after
;; asking once per environment (`ein:pyenv-auto-select').

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'json)
(require 'ein-core)
(require 'ein-log)
(require 'ein-classes)

(declare-function ein:query-kernelspecs "ein-query")
(declare-function ein:jupyter-my-url-or-port "ein-jupyter")
(declare-function ein:jupyter-running-notebook-directory "ein-jupyter")
(declare-function ein:get-notebook "ein-notebook")
(declare-function ein:notebook-switch-kernel "ein-notebook")
(declare-function ein:process-url-match "ein-process")
(declare-function ein:$process-dir "ein-process")
(defvar ein:notebook-session-kernel-functions)

(defgroup ein-pyenv nil
  "Kernels from Python environments."
  :group 'ein)

(defcustom ein:pyenv-data-directory (locate-user-emacs-file "ein/jupyter/")
  "Jupyter data directory private to EIN.
Its kernels/ subdirectory holds the kernelspecs EIN writes for Python
environments.  Servers EIN starts find them through JUPYTER_PATH;
other servers do not."
  :type 'directory)

(defcustom ein:pyenv-auto-select 'ask
  "Whether a notebook inside a project uses the project's environment.
The environment is the nearest directory named in
`ein:pyenv-project-names' above the notebook.  `ask' asks once per
environment, since its Python is a program from the project; t uses
it without asking; nil never does.  A choice made with
`ein:select-python-environment' always wins."
  :type '(choice (const :tag "Ask once per environment" ask)
                 (const :tag "Always" t)
                 (const :tag "Never" nil)))

(defcustom ein:pyenv-project-names '(".venv" "venv" "env")
  "Names of a project's environment directory."
  :type '(repeat string))

(defcustom ein:pyenv-search-patterns
  '("~/.virtualenvs/*" "~/.local/share/virtualenvs/*" "~/.pyenv/versions/*"
    "~/miniconda3" "~/miniconda3/envs/*" "~/anaconda3" "~/anaconda3/envs/*"
    "~/miniforge3" "~/miniforge3/envs/*" "~/mambaforge/envs/*" "~/.conda/envs/*")
  "Wildcards of directories that may be Python environments.
`ein:select-python-environment' offers those with a Python."
  :type '(repeat string))

(defconst ein:pyenv-portable-kernelspec
  '(:name "python3" :display_name "Python 3 (ipykernel)" :language "python")
  "The kernelspec saved in a notebook that runs on an environment's kernel.")

;;; Environments

(defun ein:pyenv-python (env)
  "The Python executable of environment directory ENV, or nil."
  (cl-find-if #'file-executable-p
              (list (expand-file-name "bin/python" env)
                    (expand-file-name "Scripts/python.exe" env))))

(defun ein:pyenv-project-env (filename)
  "The environment directory of the project around FILENAME, or nil.
The nearest one wins."
  (let (best)
    (dolist (name ein:pyenv-project-names)
      (when-let* ((root (locate-dominating-file
                         filename
                         (lambda (dir) (ein:pyenv-python (expand-file-name name dir)))))
                  (env (directory-file-name (expand-file-name name root))))
        (when (or (null best) (> (length env) (length best)))
          (setq best env))))
    best))

(defun ein:pyenv--label (env)
  "How environment directory ENV is shown."
  (format "%s  %s" (file-name-nondirectory env)
          (abbreviate-file-name (file-name-directory env))))

(defun ein:pyenv-environments (&optional filename)
  "Alist (LABEL . PYTHON) of the Python environments EIN can find.
The project environment of FILENAME comes first."
  (let (seen found)
    (cl-flet ((add (env)
                (when-let* ((env (and (stringp env) (not (string-empty-p env))
                                      (directory-file-name (expand-file-name env))))
                            (python (ein:pyenv-python env))
                            (key (file-truename env))
                            ((not (member key seen))))
                  (push key seen)
                  (push (cons (ein:pyenv--label env) python) found))))
      (when filename (add (ein:pyenv-project-env filename)))
      (add (getenv "VIRTUAL_ENV"))
      (add (getenv "CONDA_PREFIX"))
      (add (bound-and-true-p python-shell-virtualenv-root))
      (dolist (pattern ein:pyenv-search-patterns)
        (mapc #'add (file-expand-wildcards (expand-file-name pattern)))))
    (nreverse found)))

;;; Kernelspecs

(defun ein:pyenv-kernel-name (python)
  "Name of the kernel EIN writes for executable PYTHON."
  (concat "ein-venv-" (substring (md5 (expand-file-name python)) 0 12)))

(defun ein:pyenv--display-name (python)
  "Display name of the kernel for PYTHON."
  (let ((env (file-name-directory (directory-file-name (file-name-directory python)))))
    (format "Python (%s)" (abbreviate-file-name (directory-file-name env)))))

(defun ein:pyenv-write-kernelspec (python)
  "Write the kernelspec for PYTHON in `ein:pyenv-data-directory'.
Return its kernel name."
  (let* ((python (expand-file-name python))
         (name (ein:pyenv-kernel-name python))
         (dir (expand-file-name (concat "kernels/" name) ein:pyenv-data-directory))
         (spec `((argv . [,python "-m" "ipykernel_launcher" "-f" "{connection_file}"])
                 (display_name . ,(ein:pyenv--display-name python))
                 (language . "python")
                 (metadata . ((ein_portable
                               . ((name . ,(plist-get ein:pyenv-portable-kernelspec :name))
                                  (display_name . ,(plist-get ein:pyenv-portable-kernelspec
                                                              :display_name))
                                  (language . "python")))))))
         (json-encoding-pretty-print t))
    (with-file-modes #o700 (make-directory dir t))
    (let ((coding-system-for-write 'utf-8-unix))
      (with-temp-file (expand-file-name "kernel.json" dir)
        (insert (json-encode spec) "\n")))
    name))

(defcustom ein:pyenv-probe-timeout 5
  "Seconds to wait for a Python asked whether it has ipykernel or pip.
A Python that does not answer in time (a hung network mount, a broken
interpreter) counts as having neither."
  :type 'number
  :group 'ein
  :package-version '(ein . "0.18"))

(defvar ein:pyenv--ipykernel (make-hash-table :test #'equal)
  "PYTHON to t when it has ipykernel, `no' when it has not.
Choosing an environment explicitly asks again.")

(defun ein:pyenv--probe-async (python args callback)
  "Run PYTHON with ARGS, then call CALLBACK with non-nil when it exits 0.
Give up after `ein:pyenv-probe-timeout' seconds."
  (let* ((done nil)
         (finish (lambda (ok)
                   (unless done
                     (setq done t)
                     (funcall callback ok))))
         (proc (condition-case nil
                   (make-process
                    :name "ein:pyenv-probe"
                    :command (cons python args)
                    :buffer nil :noquery t :connection-type 'pipe
                    :stderr null-device
                    :sentinel (lambda (proc _event)
                                (unless (process-live-p proc)
                                  (funcall finish (eq 0 (process-exit-status proc))))))
                 (error nil))))
    (if (not proc)
        (funcall finish nil)
      (run-at-time ein:pyenv-probe-timeout nil
                   (lambda ()
                     (when (process-live-p proc)
                       (ein:log 'info "%s did not answer in %s s"
                                (abbreviate-file-name python) ein:pyenv-probe-timeout)
                       (delete-process proc)
                       (funcall finish nil)))))))

(defun ein:pyenv--probe (python &rest args)
  "Non-nil when PYTHON with ARGS exits 0 within `ein:pyenv-probe-timeout'."
  (let ((result 'pending))
    (ein:pyenv--probe-async python args (lambda (ok) (setq result ok)))
    (while (eq result 'pending)
      (accept-process-output nil 0.05))
    result))

(defun ein:pyenv--has-ipykernel-async (python callback)
  "Call CALLBACK with non-nil when PYTHON can import ipykernel."
  (pcase (gethash python ein:pyenv--ipykernel)
    ('t (funcall callback t))
    ('no (funcall callback nil))
    (_ (ein:pyenv--probe-async
        python '("-c" "import ipykernel")
        (lambda (ok)
          (puthash python (if ok t 'no) ein:pyenv--ipykernel)
          (funcall callback ok))))))

(defun ein:pyenv-has-ipykernel-p (python)
  "Non-nil when PYTHON can import ipykernel."
  (let ((result 'pending))
    (ein:pyenv--has-ipykernel-async python (lambda (ok) (setq result ok)))
    (while (eq result 'pending)
      (accept-process-output nil 0.05))
    result))

(defcustom ein:pyenv-uv-command "uv"
  "The uv executable, used to install ipykernel into environments made
by uv or lacking pip."
  :type 'string
  :group 'ein
  :package-version '(ein . "0.18"))

(defun ein:pyenv--has-pip-p (python)
  "Non-nil when PYTHON can run pip."
  (ein:pyenv--probe python "-m" "pip" "--version"))

(defun ein:pyenv--uv-venv-p (python)
  "Non-nil when PYTHON's environment was created by uv."
  (let ((cfg (expand-file-name "../pyvenv.cfg" (file-name-directory python))))
    (and (file-readable-p cfg)
         (with-temp-buffer
           (insert-file-contents cfg)
           (re-search-forward "^uv[ \t]*=" nil t)))))

(defun ein:pyenv-install-command (python)
  "The command installing ipykernel for PYTHON, or nil when there is none.
uv for environments made by uv or without pip, else pip."
  (let ((uv (and ein:pyenv-uv-command (executable-find ein:pyenv-uv-command))))
    (cond ((and uv (or (ein:pyenv--uv-venv-p python)
                       (not (ein:pyenv--has-pip-p python))))
           (list uv "pip" "install" "--python" python "ipykernel"))
          ((ein:pyenv--has-pip-p python)
           (list python "-m" "pip" "install" "ipykernel")))))

(defun ein:pyenv--with-ipykernel (python then &optional fallback)
  "Call THEN once PYTHON has ipykernel, installing it when the user agrees.
Call FALLBACK if installation is declined, unavailable, or fails."
  ;; The user chose PYTHON: ask it again, it may have ipykernel by now.
  (remhash python ein:pyenv--ipykernel)
  (let* ((short (abbreviate-file-name python))
         (command (and (not (ein:pyenv-has-ipykernel-p python))
                       (ein:pyenv-install-command python)))
         (tool (if (equal (cadr command) "-m") "pip" "uv")))
    (cond
     ((ein:pyenv-has-ipykernel-p python) (funcall then))
     ((null command)
      (if fallback
          (progn
            (message "%s has no ipykernel and neither pip nor uv is available" short)
            (funcall fallback))
        (user-error "%s needs ipykernel to run notebooks, and has neither pip nor uv; \
install ipykernel into it" short)))
     ((and (not (and fallback noninteractive))
           (condition-case err
               (y-or-n-p (format "%s has no ipykernel.  Install it with %s? " short tool))
             (quit (unless fallback (signal (car err) (cdr err))))))
      (let ((buffer (get-buffer-create "*ein:install*")))
        (with-current-buffer buffer
          (let ((inhibit-read-only t)) (erase-buffer)))
        (message "Installing ipykernel for %s with %s..." short tool)
        (make-process
         :name "ein:install" :buffer buffer :noquery t
         :command command
         :sentinel (lambda (proc _event)
                     (unless (process-live-p proc)
                       (remhash python ein:pyenv--ipykernel)
                       (if (and (zerop (process-exit-status proc))
                                (ein:pyenv-has-ipykernel-p python))
                           (funcall then)
                         (display-buffer (process-buffer proc))
                         (message "Installing ipykernel failed; see *ein:install*")
                         (when fallback (funcall fallback))))))))
     (fallback (funcall fallback))
     (t (user-error "%s needs ipykernel to run notebooks" short)))))

;;; Choices

(defvar ein:pyenv--state nil
  "Alist with `files' (FILE . PYTHON) and `envs' (PYTHON . ALLOWED).")

(defvar ein:pyenv--state-loaded nil)

(defun ein:pyenv--state-file ()
  (expand-file-name "choices.eld" ein:pyenv-data-directory))

(defun ein:pyenv--state (key)
  "The alist under KEY in the remembered choices."
  (unless ein:pyenv--state-loaded
    (setq ein:pyenv--state-loaded t
          ein:pyenv--state
          (ignore-errors
            (with-temp-buffer
              (insert-file-contents (ein:pyenv--state-file))
              (read (current-buffer))))))
  (alist-get key ein:pyenv--state))

(defun ein:pyenv--remember (key item value)
  "Remember VALUE for ITEM under KEY, on disk too."
  (let ((alist (ein:pyenv--state key)))
    (setf (alist-get item alist nil nil #'equal) value)
    (setf (alist-get key ein:pyenv--state) alist))
  (with-file-modes #o700
    (make-directory (file-name-directory (ein:pyenv--state-file)) t))
  (let ((print-length nil) (print-level nil))
    (with-temp-file (ein:pyenv--state-file)
      (prin1 ein:pyenv--state (current-buffer)))))

(defun ein:pyenv--project-allowed-p (python)
  "Whether the project environment's PYTHON may run kernels."
  (pcase ein:pyenv-auto-select
    ('nil nil)
    ('t t)
    (_ (let ((known (assoc python (ein:pyenv--state 'envs))))
         (if known
             (cdr known)
           (let ((allowed (y-or-n-p
                           (format "Run this project's notebooks with %s? "
                                   (abbreviate-file-name python)))))
             (ein:pyenv--remember 'envs python allowed)
             allowed))))))

(defun ein:pyenv-python-for (filename)
  "The Python FILENAME's kernel should use, or nil for the server's default.
Return (PYTHON . EXPLICIT), EXPLICIT when the user chose it."
  (let ((chosen (cdr (assoc (expand-file-name filename) (ein:pyenv--state 'files)))))
    (cond
     ((and chosen (file-executable-p chosen)) (cons chosen t))
     ((when-let* ((env (ein:pyenv-project-env filename))
                  (python (ein:pyenv-python env))
                  ((ein:pyenv--project-allowed-p python)))
        (cons python nil))))))

;;; Opening notebooks

(defvar ein:pyenv--sessions (make-hash-table :test #'equal)
  "(URL-OR-PORT . PATH) to (KERNEL-NAME . EXPLICIT).")

(defun ein:pyenv--session-kernel (notebook)
  "The environment kernel prepared for NOTEBOOK, or nil.
A project environment is not used for a notebook in another language."
  (when-let* ((entry (gethash (cons (ein:$notebook-url-or-port notebook)
                                    (ein:$notebook-notebook-path notebook))
                              ein:pyenv--sessions)))
    (let ((kernelspec (ein:$notebook-kernelspec notebook)))
      (unless (and (not (cdr entry)) kernelspec
                   (not (equal (ein:$kernelspec-language kernelspec) "python")))
        (car entry)))))

(add-hook 'ein:notebook-session-kernel-functions #'ein:pyenv--session-kernel)

(defun ein:pyenv-prepare (filename url-or-port path callback)
  "Arrange for notebook PATH on URL-OR-PORT, the file FILENAME, to start
on its environment's kernel, then call CALLBACK with no arguments.
Offer to install ipykernel into the selected environment when needed.
Without an available environment kernel, just call CALLBACK."
  (let ((key (cons url-or-port path)))
    (remhash key ein:pyenv--sessions)
    (pcase (and filename (ein:pyenv-python-for filename))
      (`(,python . ,explicit)
       (let ((ready (lambda ()
                      (puthash key (cons (ein:pyenv-write-kernelspec python) explicit)
                               ein:pyenv--sessions)
                      (ein:query-kernelspecs url-or-port callback))))
         (ein:pyenv--has-ipykernel-async
          python
          (lambda (ok)
            (if ok
                (funcall ready)
              (ein:pyenv--with-ipykernel python ready callback))))))
      (_ (funcall callback)))))

;;; Choosing

(defun ein:pyenv--notebook-file (notebook)
  "The local file of NOTEBOOK, when its server is local."
  (let ((url-or-port (ein:$notebook-url-or-port notebook))
        (path (ein:$notebook-notebook-path notebook)))
    (when-let* ((dir (cond
                      ((and (fboundp 'ein:jupyter-my-url-or-port)
                            (equal url-or-port (ein:jupyter-my-url-or-port)))
                       (ein:jupyter-running-notebook-directory))
                      ((fboundp 'ein:process-url-match)
                       (when-let* ((proc (ignore-errors (ein:process-url-match url-or-port))))
                         (ein:$process-dir proc))))))
      (expand-file-name path dir))))

(defun ein:pyenv-read-python (&optional filename)
  "Read a Python executable, offering the environments around FILENAME."
  (let* ((envs (ein:pyenv-environments filename))
         (other "Other Python executable...")
         (choice (completing-read "Python environment: "
                                  (append (mapcar #'car envs) (list other))
                                  nil t)))
    (if (equal choice other)
        (expand-file-name (read-file-name "Python executable: " nil nil t nil
                                          #'file-executable-p))
      (cdr (assoc choice envs)))))

(defun ein:pyenv-use-python (notebook python)
  "Run NOTEBOOK's kernel with PYTHON from now on."
  (let ((python (expand-file-name python))
        (url-or-port (ein:$notebook-url-or-port notebook))
        (path (ein:$notebook-notebook-path notebook))
        (file (ein:pyenv--notebook-file notebook)))
    (ein:pyenv--with-ipykernel
     python
     (lambda ()
       (let ((name (ein:pyenv-write-kernelspec python)))
         (when file (ein:pyenv--remember 'files file python))
         (puthash (cons url-or-port path) (cons name t) ein:pyenv--sessions)
         (ein:query-kernelspecs
          url-or-port
          (lambda ()
            (if (ein:get-kernelspec url-or-port name)
                (ein:notebook-switch-kernel notebook name)
              (message "%s did not start from EIN, so it cannot see environment kernels; \
`M-x ein:stop' it and reopen the notebook" url-or-port)))))))))

;;;###autoload
(defun ein:select-python-environment (python)
  "Run the current notebook's kernel with the Python of an environment.
Offers the project's .venv, the active virtualenv and conda
environments, and any Python executable.  The choice is remembered
for the notebook's file; the notebook itself keeps naming the
portable python3 kernel."
  (interactive
   (let ((notebook (or (ein:get-notebook) (user-error "Not in a notebook"))))
     (list (ein:pyenv-read-python (ein:pyenv--notebook-file notebook)))))
  (ein:pyenv-use-python (or (ein:get-notebook) (user-error "Not in a notebook"))
                        python))

(provide 'ein-pyenv)

;;; ein-pyenv.el ends here
