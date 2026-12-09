;;; ein-remote.el --- Open rdev notebooks through Jupyter -*- lexical-binding: t; -*-

;;; Code:

(require 'ein-jupyter)
(require 'ein-pyenv)

(defcustom ein:remote-projects nil
  "Trusted rdev project roots and their Jupyter settings.
Each entry is (ROOT . OPTIONS).  ROOT includes the /rdev:HOST: prefix.
OPTIONS is a plist with optional :ssh-host, :server-python and :python.
Defaults are the rdev host, python3 on the remote PATH, and
.venv/bin/python relative to ROOT.  An explicit nil :python uses the
server's kernels as configured.  Set this in your Emacs configuration."
  :type '(alist :key-type directory :value-type plist)
  :group 'ein
  :risky t)

(defun ein:remote-project (filename &optional no-probe)
  "Return the configured or discovered rdev project containing FILENAME.
With NO-PROBE, return t when discovery would require remote filesystem checks."
  (when (equal (file-remote-p filename 'method) "rdev")
    (let ((file (expand-file-name filename))
          best)
      (dolist (entry ein:remote-projects)
        (let ((root (file-name-as-directory (car entry))))
          (when (and (string-prefix-p root file)
                     (or (not best) (> (length root) (length (car best)))))
            (setq best (cons root (cdr entry))))))
      (or best no-probe
          (when-let* ((root (locate-dominating-file
                             file
                             (lambda (dir)
                               (or (file-exists-p (expand-file-name "pyproject.toml" dir))
                                   (file-exists-p (expand-file-name ".git" dir)))))))
            (list (file-name-as-directory root)
                  :python (when (file-executable-p
                                 (expand-file-name ".venv/bin/python" root))
                            ".venv/bin/python")))))))

(defvar ein:remote--servers (make-hash-table :test #'equal))

(defconst ein:remote--bootstrap
  "import json, os, pathlib, secrets, socket, subprocess, sys, tempfile
python = sys.argv[1]
with tempfile.TemporaryDirectory(prefix='ein-jupyter-') as data:
    if python:
        subprocess.run([python, '-c', 'import ipykernel'], check=True)
        spec = pathlib.Path(data, 'kernels', 'ein-project')
        spec.mkdir(parents=True)
        (spec / 'kernel.json').write_text(json.dumps({
            'argv': [python, '-m', 'ipykernel_launcher', '-f', '{connection_file}'],
            'display_name': 'Python (project environment)', 'language': 'python',
            'metadata': {'ein_portable': {'name': 'python3', 'display_name': 'Python 3', 'language': 'python'}}
        }))
    os.environ['JUPYTER_PATH'] = data + (os.pathsep + os.environ['JUPYTER_PATH'] if os.environ.get('JUPYTER_PATH') else '')
    token = secrets.token_hex(32)
    os.environ['JUPYTER_TOKEN'] = token
    from jupyter_server.serverapp import ServerApp
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    app = ServerApp.instance()
    app.initialize(['--no-browser', '--ip=127.0.0.1', '--port=' + str(port),
                    '--ServerApp.port_retries=0', '--ServerApp.root_dir=' + os.getcwd(),
                    '--ServerApp.base_url=/', '--ServerApp.password='])
    print(f'EIN_REMOTE http://127.0.0.1:{port}/?token={token}', flush=True)
    app.start()
")

(defun ein:remote--filter (process output)
  (let ((text (concat (process-get process 'ein-remote-tail) output)))
    ;; Register the token before any part of the announcement enters the log.
    (if-let* ((end (cl-position ?\n text :from-end t)))
        (let ((lines (substring text 0 (1+ end))))
          (process-put process 'ein-remote-tail (substring text (1+ end)))
          (when (string-match "^EIN_REMOTE http://127\\.0\\.0\\.1:\\([0-9]+\\)/[?]token=\\([[:xdigit:]]\\{64\\}\\)$" lines)
            (process-put process 'ein-remote-port (string-to-number (match-string 1 lines)))
            (process-put process 'ein-token (ein:log--register-secret (match-string 2 lines))))
          (ein:jupyter--server-filter process lines))
      (process-put process 'ein-remote-tail text))))

(defun ein:remote--sentinel (process _event)
  (unless (process-live-p process)
    (let* ((server (or (process-get process 'ein-server) process))
           (root (process-get server 'ein-root))
           (tunnel (process-get server 'ein-tunnel)))
      (when (eq (gethash root ein:remote--servers) server)
        (remhash root ein:remote--servers)
        (when-let* ((url (process-get server 'ein-url)))
          (ein:notebooklist-list-remove url))
        (dolist (entry (process-get server 'ein-open-queue))
          (funcall (cdr entry)))
        (process-put server 'ein-open-queue nil))
      (when (and tunnel (process-live-p tunnel)) (delete-process tunnel))
      (when (process-live-p server) (signal-process server 'SIGTERM)))))

(defun ein:remote--server (root options python)
  (let ((server (gethash root ein:remote--servers)))
    (if (and server (process-live-p server))
        (if (process-get server 'ein-url) server
          (user-error "Jupyter is already starting for %s" root))
      (let* ((local-dir temporary-file-directory)
             (host (or (plist-get options :ssh-host) (file-remote-p root 'host)))
             (log (get-buffer-create (format "*ein Jupyter %s*" root)))
             (local-port (or (ein:jupyter--free-port)
                             (user-error "No free local port for Jupyter")))
             (ready nil))
        (setq server
              (let ((default-directory root))
                (make-process :name "ein-remote-jupyter" :buffer log
                              :command (list (or (plist-get options :server-python) "python3")
                                             "-u" "-c" ein:remote--bootstrap
                                             (if python (file-local-name python) ""))
                              :connection-type 'pipe :file-handler t :noquery t
                              :filter #'ein:remote--filter :sentinel #'ein:remote--sentinel)))
        (process-put server 'ein-root root)
        (puthash root server ein:remote--servers)
        (unwind-protect
            (progn
              (unless (and (ein:jupyter--wait-until-ready server ein:jupyter-server-startup-timeout)
                           (process-get server 'ein-remote-port))
                (user-error "Remote Jupyter did not start. See %s" (buffer-name log)))
              (let* ((default-directory local-dir)
                     (tunnel
                      (make-process
                       :name "ein-jupyter-tunnel" :buffer log :noquery t
                       :connection-type 'pipe
                       :command (list "ssh" "-T" "-o" "BatchMode=yes"
                                      "-o" "ExitOnForwardFailure=yes"
                                      "-L" (format "127.0.0.1:%s:127.0.0.1:%s"
                                                   local-port (process-get server 'ein-remote-port))
                                      "--" host "echo EIN_TUNNEL_READY; exec cat")
                       :filter (lambda (process output)
                                 (let ((text (concat (process-get process 'ein-tail) output)))
                                   (when (string-match-p "^EIN_TUNNEL_READY$" text)
                                     (process-put process 'ein-ready t))
                                   (process-put process 'ein-tail (substring text (max 0 (- (length text) 80)))))
                                 (internal-default-process-filter process output)))))
                (process-put tunnel 'ein-server server)
                (set-process-sentinel tunnel #'ein:remote--sentinel)
                (process-put server 'ein-tunnel tunnel)
                ;; SSH starts the command only after setting up local forwarding.
                (unless (and (ein:jupyter--wait-until-ready tunnel ein:jupyter-server-startup-timeout)
                             (process-live-p tunnel) (process-live-p server))
                  (user-error "Jupyter SSH tunnel failed. See %s" (buffer-name log)))
                (process-put server 'ein-url (ein:url (format "http://127.0.0.1:%s" local-port))))
              (setq ready t)
              server)
          (unless ready
            (remhash root ein:remote--servers)
            (when (process-live-p server) (signal-process server 'SIGTERM))))))))

(defun ein:remote-open (project filename callback errback no-pop)
  "Open FILENAME using PROJECT's Jupyter server."
  (let* ((root (car project))
         (options (cdr project))
         (python (when-let* ((path (if (plist-member options :python)
                                      (plist-get options :python)
                                    ".venv/bin/python")))
                   (expand-file-name path root)))
         (path (substring filename (length root))))
    (unless (file-regular-p filename)
      (user-error "Remote notebook does not exist: %s" filename))
    (let* ((server (ein:remote--server root options python))
           (url (process-get server 'ein-url))
           (open (lambda (_buffer url)
                   (when python
                     (puthash (cons url path) '("ein-project") ein:pyenv--sessions))
                   (ein:notebook-open url path nil callback errback no-pop))))
      (if (ein:notebooklist-list-get url)
          (funcall open nil url)
        (let ((queue (process-get server 'ein-open-queue)))
          (process-put server 'ein-open-queue (cons (cons open errback) queue))
          (unless queue
            (ein:notebooklist-login--iteration
             url
             (lambda (buffer url)
               (let ((entries (process-get server 'ein-open-queue)))
                 (process-put server 'ein-open-queue nil)
                 (dolist (entry (nreverse entries))
                   (funcall (car entry) buffer url))))
             (lambda (&rest args)
               (let ((entries (process-get server 'ein-open-queue)))
                 (process-put server 'ein-open-queue nil)
                 (dolist (entry entries)
                   (apply (cdr entry) args))))
             (process-get server 'ein-token) 0 nil)))))))

;;;###autoload
(defun ein:remote-stop ()
  "Stop a Jupyter server started for an rdev project."
  (interactive)
  (let* ((roots (hash-table-keys ein:remote--servers))
         (root (if roots (completing-read "Stop Jupyter for project: " roots nil t)
                 (user-error "No EIN remote servers are running"))))
    (signal-process (gethash root ein:remote--servers) 'SIGTERM)))

(provide 'ein-remote)
;;; ein-remote.el ends here
