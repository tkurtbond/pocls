;; Drives pocls through eglot in batch Emacs on Peaseblossom's source:
;; TRYDIR=DIR emacs --batch -Q -l tools/try-eglot.el  (see PLAN.md).
;; DIR gets the log and the cache; nothing is written in Peaseblossom.
(require 'eglot)
(require 'cl-lib)
(defvar try-dir (getenv "TRYDIR"))
(defvar pb (or (getenv "PEASEBLOSSOM") (expand-file-name "~/Repos/Oberon/Peaseblossom/")))
(define-derived-mode oberon-mode prog-mode "Oberon")
(add-to-list 'auto-mode-alist '("\\.[Mm]od\\'" . oberon-mode))
(setq eglot-sync-connect t eglot-autoshutdown t eglot-events-buffer-config '(:size 0))
(add-to-list 'eglot-server-programs
  `(oberon-mode . (,(expand-file-name "../bin/pocls" (file-name-directory load-file-name)) "--log" ,(concat try-dir "/pocls.log")
     :initializationOptions
     (:cacheDir ,(concat try-dir "/cache")
      :arguments ["-OC"]
      :importPath ["src/front" "src/back/llvm" "src/back/vax" "src/back/vax/host"
                   "rtl/llvm" "src/driver" "src/driver/llvm" "build/gen"]))))


(defun wait-for (pred secs)
  (let ((end (+ (float-time) secs)))
    (while (and (not (funcall pred)) (< (float-time) end))
      (accept-process-output nil 0.1)
      (flymake-start))
    (funcall pred)))

(defvar got-diags nil)
(defun diags-now () (flymake-diagnostics))

(defun show-diags (label)
  (message "== %s: %d diagnostics" label (length (flymake-diagnostics)))
  (dolist (d (seq-take (flymake-diagnostics) 6))
    (message "   line %d: %s" (line-number-at-pos (flymake-diagnostic-beg d))
             (car (split-string (flymake-diagnostic-text d) "\n")))))

(defun at (re) (goto-char (point-min)) (re-search-forward re) (goto-char (match-beginning 1)))

(defun hover-at (re)
  (at re)
  (let ((r (jsonrpc-request (eglot-current-server) :textDocument/hover
                            (eglot--TextDocumentPositionParams))))
    (message "== hover %s => %s" re
             (if r (string-trim (plist-get (plist-get r :contents) :value)) "nil"))))

(defun def-at (re)
  (at re)
  (let* ((id (xref-backend-identifier-at-point 'eglot))
         (defs (xref-backend-definitions 'eglot id)))
    (message "== definition %s => %s" re
             (mapconcat (lambda (x) (let ((l (xref-item-location x)))
                                      (format "%s:%s" (file-name-nondirectory (xref-file-location-file l))
                                              (xref-file-location-line l))))
                        defs ", "))))

(defun visit (file)
  (find-file (concat pb file))
  (unless (eglot-current-server) (apply #'eglot (eglot--guess-contact)))
  (unless (eglot-current-server) (error "no eglot for %s" file))
  (let ((t0 (float-time)))
    ;; quiet: wait until pocls has published (or a few seconds of nothing)
    (wait-for (lambda () (flymake-diagnostics)) 4)
    (message "== opened %s (%.1f s)" file (- (float-time) t0))))

(visit "src/front/Parser.Mod")
(show-diags "Parser.Mod")
(hover-at "\\(Lexer\\)\\.")
(hover-at "Lexer\\.\\(Next\\)")
(def-at "Lexer\\.\\(Next\\)")
(def-at "IMPORT[^;]*\\(SyntaxTree\\)")
(let ((items (funcall imenu-create-index-function)))
  (message "== imenu: %d top-level entries, %d under the first: %s" (length items)
           (length (cdar items)) (mapcar #'car (seq-take (cdar items) 8))))

;; an unsaved error
(defun flush () (eglot--signal-textDocument/didChange))
(defun wait-msg (re)
  (let ((t0 (float-time)))
    (wait-for (lambda () (cl-some (lambda (d) (string-match-p re (flymake-diagnostic-text d)))
                                  (flymake-diagnostics))) 20)
    (message "== waited %.1f s for %s" (- (float-time) t0) re)))
(at "\\(BEGIN\\)\n")
(forward-line 1) (insert "  undeclaredThing := 1;\n")
(flush)
(wait-msg "undeclaredThing")
(show-diags "Parser.Mod with an error")
(forward-line -1) (delete-region (line-beginning-position) (line-beginning-position 2)) (flush)
(wait-for (lambda () (null (flymake-diagnostics))) 20)
(show-diags "Parser.Mod undone")

(visit "src/driver/Poc.Mod")
(show-diags "Poc.Mod")
(hover-at "SemanticActions\\.\\(CheckModule\\)")
(def-at "SemanticActions\\.\\(CheckModule\\)")
(def-at "CheckModule(module, \\(ParseModuleAdapter\\)")
(def-at "VAR \\(parser\\): Parser.Parser")
(hover-at "\\(parser\\), buffer, length")

;; rename an exported procedure of Parser, unsaved: Poc.Mod should notice
(with-current-buffer "Parser.Mod"
  (goto-char (point-min))
  (while (re-search-forward "\\bInitInterfaceParser\\b" nil t) (replace-match "InitInterfaceParser2"))
  (flush))
(wait-msg "InitInterfaceParser")
(show-diags "Poc.Mod after renaming Parser.InitInterfaceParser")
(dolist (b (buffer-list)) (with-current-buffer b (set-buffer-modified-p nil)))
(eglot-shutdown-all)
