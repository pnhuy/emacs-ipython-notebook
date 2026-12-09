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
