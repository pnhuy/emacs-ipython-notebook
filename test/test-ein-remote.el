;;; test-ein-remote.el --- Remote notebook tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'ein-remote)

(ert-deftest ein:remote-project-matches-most-specific-root ()
  (let ((file-name-handler-alist nil)
        (ein:remote-projects '(("/rdev:box:/work/" :python nil)
                               ("/rdev:box:/work/project" :python ".venv/bin/python"))))
    (cl-letf (((symbol-function 'file-remote-p)
               (lambda (file &optional method &rest _)
                 (when (and (eq method 'method) (string-prefix-p "/rdev:" file))
                   "rdev"))))
      (should (equal (ein:remote-project "/rdev:box:/work/project/test.ipynb")
                     '("/rdev:box:/work/project/" :python ".venv/bin/python")))
      (should-not (ein:remote-project "/rdev:box:/workspace/test.ipynb"))
      (should-not (ein:remote-project "/ssh:box:/work/test.ipynb")))))

(ert-deftest ein:remote-project-discovers-rdev-roots ()
  (let ((file-name-handler-alist nil)
        (root "/rdev:box:/work/project/")
        probes)
    (cl-letf (((symbol-function 'file-remote-p)
               (lambda (file &optional property &rest _)
                 (when (and (eq property 'method) (string-prefix-p "/rdev:" file))
                   "rdev")))
              ((symbol-function 'locate-dominating-file)
               (lambda (_file predicate)
                 (cl-incf probes)
                 (when (funcall predicate root) root)))
              ((symbol-function 'file-exists-p)
               (lambda (file) (equal file (concat root ".git"))))
              ((symbol-function 'file-executable-p)
               (lambda (file) (equal file (concat root ".venv/bin/python")))))
      (setq probes 0)
      (should (ein:remote-project (concat root "test.ipynb") t))
      (should-not (ein:remote-project "/ssh:other:/test.ipynb"))
      (should (= probes 0))
      (should (equal (ein:remote-project (concat root "test.ipynb"))
                     (list root :python ".venv/bin/python")))
      (let ((ein:remote-projects (list (list root :python nil))))
        (should (equal (ein:remote-project (concat root "test.ipynb"))
                       (list root :python nil))))
      (should (= probes 1)))))

(ert-deftest ein:remote-filter-redacts-split-token ()
  (let ((buffer (generate-new-buffer " *ein-remote-test*"))
        (token (make-string 64 ?a))
        (ein:log--secrets nil))
    (unwind-protect
        (let ((process (make-pipe-process :name "ein-filter-test" :buffer buffer :noquery t)))
          (unwind-protect
              (progn
                (ein:remote--filter process
                                    (concat "EIN_REMOTE http://127.0.0.1:1234/?token="
                                            (substring token 0 32)))
                (should (string-empty-p (with-current-buffer buffer (buffer-string))))
                (ein:remote--filter process (concat (substring token 32) "\n"))
                (should (= (process-get process 'ein-remote-port) 1234))
                (should (equal (process-get process 'ein-token) token))
                (should (string-match-p "token=<redacted>"
                                        (with-current-buffer buffer (buffer-string)))))
            (delete-process process)))
      (kill-buffer buffer))))

(provide 'test-ein-remote)
;;; test-ein-remote.el ends here
