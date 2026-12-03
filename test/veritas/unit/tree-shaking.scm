;; olive-css
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for the content-aware tree-shaker in @code{(olive-css
;;; tree-shaking)}: class-name escaping, HTML scanning and its options, the
;;; pruning rules, parameterized end-to-end runs, and the no-leakage invariant
;;; against the checked-in @file{public/sample.html} fixture and the prebuilt
;;; @file{resources/css/olive.min.css}.
;;;
;;; The file path mirrors the module name, because that is how the Veritas
;;; runner resolves it: @file{test/veritas/unit/tree-shaking.scm} declares
;;; @code{(veritas unit tree-shaking)} and exports @code{spec}.  Run everything
;;; with @code{maak test}.
;;;
;;; A note on timing: the arguments of @code{test} and @code{assert-*} are
;;; evaluated when the suite is built, so state that changes while tests run
;;; cannot be read through them.  This suite therefore builds its fixtures and
;;; computes the values it asserts on when the module is loaded, which happens
;;; once, right before @code{spec} runs; only the cleanup waits for the suites
;;; to finish.
;;;
;;;
;;; Code:

(define-module (veritas unit tree-shaking)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (veritas veritas)
  #:use-module (olive-css license)
  #:use-module (olive-css tree-shaking)
  #:export (spec))

;;; ---------------------------------------------------------------------------
;;; Helpers
;;; ---------------------------------------------------------------------------

;; The character CSS escapes inside a class name, and the newline used to check
;; that output is minified.  Both are built from character codes so the tests
;; never depend on how a backslash is spelled in source.
(define backslash
  (integer->char 92))
(define newline-char
  (integer->char 10))

(define (escaped suffix)
  "The backslash CSS puts in front of SUFFIX inside a class name."
  (string-append (string backslash) suffix))

(define (remove-tree path)
  "Best-effort recursive removal of PATH, files and directories alike.  The
suites run concurrently, so a name another suite has already removed is not an
error."
  (catch #t
    (lambda ()
      (when (file-exists? path)
        (if (eq? 'directory
                 (stat:type (stat path)))
            (begin
              (for-each (lambda (entry)
                          (remove-tree (string-append path "/" entry)))
                        (scandir path
                                 (lambda (name)
                                   (not (member name
                                                '("." ".."))))))
              (rmdir path))
            (delete-file path))))
    (lambda (key . args) #f)))

(define (ensure-dir path)
  "Create PATH and its parents when they do not exist yet."
  (unless (file-exists? path)
    (ensure-dir (dirname path))
    (mkdir path)))

(define (write-text-file! path text)
  "Write TEXT to PATH, creating the parent directories as needed."
  (ensure-dir (dirname path))
  (call-with-output-file path
    (lambda (port)
      (display text port))))

(define (read-text-file path)
  (call-with-input-file path
    get-string-all))

(define (mentions? haystack needle)
  "True when HAYSTACK contains NEEDLE."
  (if (string-contains haystack needle) #t #f))

(define (contains? names name)
  "Whether the list NAMES holds NAME.  A real boolean, because assert-true and
assert-false compare with eq?."
  (if (member name names) #t #f))

(define (count-occurrences haystack needle)
  "How many times NEEDLE appears in HAYSTACK."
  (let loop
    ((from 0)
     (found 0))
    (let ((hit (string-contains haystack needle from)))
      (if hit
          (loop (+ hit
                   (string-length needle))
                (+ found 1)) found))))

(define (class-name-end selector start)
  "Exclusive end index of the class name beginning at START in SELECTOR, where
an escaped character belongs to the name."
  (let loop
    ((i start))
    (cond
      ((>= i
           (string-length selector))
       i)
      ((char=? (string-ref selector i) backslash)
       (loop (+ i 2)))
      ((or (char-alphabetic? (string-ref selector i))
           (char-numeric? (string-ref selector i))
           (char=? (string-ref selector i) #\-)
           (char=? (string-ref selector i) #\_))
       (loop (+ i 1)))
      (else i))))

(define (class-names-in-selector selector)
  "The class names SELECTOR references.  Because escaped characters belong to
the name, `md:hover:bg-x/50' is one name rather than three."
  (let loop
    ((i 0)
     (acc '()))
    (cond
      ((>= i
           (string-length selector))
       (reverse acc))
      ((char=? (string-ref selector i) backslash)
       (loop (+ i 2) acc))
      ((char=? (string-ref selector i) #\.)
       (let ((end (class-name-end selector
                                  (+ i 1))))
         (loop end
               (cons (substring selector
                                (+ i 1) end) acc))))
      (else (loop (+ i 1) acc)))))

(define (selector-preludes css)
  "Every selector or at-rule prelude in CSS, descending into grouping rules so
the rules nested in media queries and the dark-mode scope are visited too."
  (append-map (lambda (block)
                (let ((prelude (car block))
                      (body (cdr block)))
                  (cond
                    ((not body)
                     (list prelude))
                    ((mentions? body "{")
                     (selector-preludes body))
                    (else (list prelude)))))
              (parse-css-blocks css)))

(define (class-names-in-stylesheet css)
  "The distinct class names the selectors of CSS reference."
  (delete-duplicates (append-map class-names-in-selector
                                 (selector-preludes css))))

;;; ---------------------------------------------------------------------------
;;; A small stylesheet that exercises every pruning rule
;;; ---------------------------------------------------------------------------

(define fixture-css
  (string-append "*{box-sizing:border-box}"
                 ".used{color:red}"
                 ".unused{color:blue}"
                 "@media (width >= 40rem){.used-md{color:green}"
                 ".unused-md{color:pink}}"
                 "@media (width >= 80rem){.unused-xl{color:black}}"
                 ".kept-list,.unused-list{color:olive}"
                 ":where([data-theme=dark], [data-theme=dark] *)"
                 "{.dark-used{color:white}.dark-unused{color:gray}}"
                 "@keyframes spin{to{transform:rotate(1turn)}}"
                 "@view-transition{navigation:auto}"
                 "@layer base;"))

(define fixture-used-classes
  '("used" "used-md" "dark-used" "kept-list"))

(define fixture-pruned
  (tree-shake-css fixture-css fixture-used-classes))

;;; ---------------------------------------------------------------------------
;;; Fixture trees
;;; ---------------------------------------------------------------------------

(define scan-root
  "/tmp/olive-css-veritas-scan")
(define scan-site
  (string-append scan-root "/site"))

(define (build-scan-fixture!)
  (remove-tree scan-root)
  (write-text-file! (string-append scan-site "/index.html")
                    (string-append
                     "<div class=\"bg-jeans-blue-500 hover:bg-white"
                     " bg-jeans-blue-500\">Hello Olive CSS!</div>"))
  (write-text-file! (string-append scan-site "/sub/page.htm")
                    "<p class=\"text-onyx-500\">nested page</p>")
  ;; Not HTML, so it is only read when scanned-file-types says so.
  (write-text-file! (string-append scan-site "/notes.txt")
                    "<div class=\"bg-mantis-900\">notes</div>")
  ;; Inside a skipped directory, so it is only read when that option is cleared.
  (write-text-file! (string-append scan-site "/.git/ignored.html")
                    "<div class=\"bg-onyx-900\">history</div>")
  ;; An SXML template, in the shape Artanis and any SXML generator write: the
  ;; class attribute is a list, which only the sxml mode reads.
  (write-text-file! (string-append scan-site "/views/page.scm")
                    (string-append "(div (@ (class \"p-4 md:p-8\")) \"hi\")\n"
                                   "(p (@ (class \"text-onyx-500\")))"))
  ;; A JSX attribute, which the html mode reads as well as `class'.
  (write-text-file! (string-append scan-site "/component.jsx")
                    "<div className=\"bg-mantis-900\">jsx</div>")
  ;; A JSX expression, which only the jsx mode reads.
  (write-text-file! (string-append scan-site "/views/slot.tsx")
                    (string-append "<span className={on ? \"bg-terra-500\" :"
                                   " clsx(\"text-wine-500\", on && \"p-2\")}>"
                                   "</span>\n"))
  ;; A Vue template: the class is an object of keys.
  (write-text-file! (string-append scan-site "/views/App.vue")
                    (string-append "<template>\n<div :class=\"{ 'text-iris-500':"
                                   " on }\">vue</div>\n</template>\n"))
  ;; A Svelte component: the class is a directive.
  (write-text-file! (string-append scan-site "/views/Button.svelte")
                    "<button class:bg-melon-500={on}>svelte</button>\n")
    ;; Hiccup data, as Clojure and ClojureScript write it.
    (write-text-file! (string-append scan-site "/views/view.clj")
                      (string-append "[:div.flex {:class [:bg-sienna-500]}]"
                                     "\n"))
      ;; A script that toggles classes, and an Angular template with a binding.
  (write-text-file! (string-append scan-site "/app.js")
                    (string-append "el.classList.add(\"bg-naples-yellow-500\");\n"))
  (write-text-file! (string-append scan-site "/views/binding.html")
                    "<div [class.bg-bistre-500]=\"ok\"></div>\n")
  ;; A Guile view that builds its class with a helper, as the applications of
  ;; this framework do: `(class ,(mk-class '(p-2 ...)))'.
  (write-text-file! (string-append scan-site "/views/helper.scm")
                    (string-append "(div (@ (class ,(mk-class"
                                   " '(bg-umber-500 flex)))))\n"))
  ;; A Phoenix template, whose class is a bound expression like every other
  ;; server-rendered framework writes it.
  (write-text-file! (string-append scan-site "/views/card.heex")
                    "<div class={\"bg-onyx-900 flex\"}>card</div>\n")
  ;; A file no mode knows, carrying a marker the build reads with its own
  ;; extractor.
  (write-text-file! (string-append scan-site "/handmade.txt")
                    "data-classes: bg-buff-500 p-6\n"))

(define (classes-used-under path)
  "The classes a scan of PATH finds with the default options."
  (parameterize ((artifact-path path))
    (scan-used-classes path)))

;; Built now rather than in a #:before-all hook: the arguments of the
;; assertions below are evaluated while this module loads, which is before any
;; hook would have run.
(build-scan-fixture!)

(define scan-used
  ;; 3: the two from index.html, plus the nested .htm page.
  (classes-used-under scan-site))

(define scan-used-skipping-nothing
  (parameterize ((artifact-path scan-site)
                 (skipped-directories '()))
    (scan-used-classes scan-site)))

(define scan-used-text-files
  (parameterize ((artifact-path scan-site)
                 (scanned-file-types '(".txt")))
    (scan-used-classes scan-site)))

(define scan-used-sxml-template
  (parameterize ((artifact-path scan-site)
                 (scan-mode 'sxml)
                 (scanned-file-types '(".scm")))
    (scan-used-classes scan-site)))

(define scan-used-jsx
  (parameterize ((artifact-path scan-site)
                 (scanned-file-types '(".jsx")))
    (scan-used-classes scan-site)))

;; The language modes carry their own suffixes, so naming the mode is enough: a
;; JSX or Svelte project reads its own files without also setting
;; `scanned-file-types'.
(define scan-used-jsx-mode
  (parameterize ((artifact-path scan-site)
                 (scan-mode 'jsx))
    (scan-used-classes scan-site)))

(define scan-used-vue-mode
  (parameterize ((artifact-path scan-site)
                 (scan-mode 'vue))
    (scan-used-classes scan-site)))

(define scan-used-svelte-mode
  (parameterize ((artifact-path scan-site)
                 (scan-mode 'svelte))
    (scan-used-classes scan-site)))

(define scan-used-hiccup-mode
  (parameterize ((artifact-path scan-site)
                 (scan-mode 'hiccup))
    (scan-used-classes scan-site)))

(define scan-used-mixed-modes
  (parameterize ((artifact-path scan-site)
                 (scan-mode '(html jsx)))
    (scan-used-classes scan-site)))

;; The second batch of languages: a script, an Angular binding, Astro and Elm.
(define scan-used-js-mode
  (parameterize ((artifact-path scan-site)
                 (scan-mode 'js))
    (scan-used-classes scan-site)))

(define scan-used-angular-mode
  (parameterize ((artifact-path scan-site)
                 (scan-mode 'angular))
    (scan-used-classes scan-site)))

(define scan-used-guile-mode
  (parameterize ((artifact-path scan-site)
                 (scan-mode 'guile))
    (scan-used-classes scan-site)))

;; The same reader under its generic name, which is what a Racket or Chicken
;; application would ask for.
(define scan-used-scheme-mode
  (parameterize ((artifact-path scan-site)
                 (scan-mode 'scheme))
    (scan-used-classes scan-site)))

(define scan-used-server-template-mode
  (parameterize ((artifact-path scan-site)
                 (scan-mode 'server-templates))
    (scan-used-classes scan-site)))

(define scan-used-template-alias
  (parameterize ((artifact-path scan-site)
                 (scan-mode 'templates))
    (scan-used-classes scan-site)))

;; A reader a build writes itself, for a shape no mode knows.
(define (marker-classes text)
  "The classes TEXT names after the `data-classes:' marker."
  (let ((at (string-contains text "data-classes:")))
    (if at
        (map escape-class-name
             (string-tokenize (substring text (+ at 13))))
        '())))

(define scan-used-own-reader
  (parameterize ((artifact-path scan-site)
                 (scanned-file-types '(".txt"))
                 (scan-extractors (list marker-classes)))
    (scan-used-classes scan-site)))

(define scan-used-manifest
  (parameterize ((artifact-path scan-site)
                 (scan-mode 'manifest)
                 (preserved-classes '("bg-onyx-900")))
    (scan-used-classes scan-site)))

(define e2e-root
  "/tmp/olive-css-veritas-e2e")
(define e2e-site
  (string-append e2e-root "/site"))
(define e2e-stylesheet
  (string-append e2e-root "/style.css"))

(define (build-e2e-fixture!)
  (remove-tree e2e-root)
  (write-text-file! (string-append e2e-site "/index.html")
                    "<div class=\"bg-jeans-blue-500 hover:bg-white\">hi</div>")
  (write-text-file! e2e-stylesheet
                    (string-append ".bg-jeans-blue-500{color:red}" "."
                                   (escape-class-name "hover:bg-white")
                                   ":hover{color:blue}"
                                   ".never-used{color:green}")))

(define e2e-result
  (begin
    (build-e2e-fixture!)
    (parameterize ((artifact-path e2e-site)
                   (base-stylesheet-path e2e-stylesheet)
                   (output-css-target "app.min.css"))
      (tree-shake))))

(define e2e-destination
  (assoc-ref e2e-result
             'destination))

;; A build scans its sources and writes the stylesheet into the site directory,
;; so the target may sit outside the scanned one.  An absolute target is taken
;; as it is.
(define e2e-outside-target
  (string-append e2e-root "/outside.min.css"))

(define e2e-outside-result
  (parameterize ((artifact-path e2e-site)
                 (base-stylesheet-path e2e-stylesheet)
                 (output-css-target e2e-outside-target))
    (tree-shake)))

;; The manifest mode of the same site: no file is read, the classes are the
;; ones the build declares.
(define e2e-manifest-result
  (parameterize ((artifact-path e2e-site)
                 (base-stylesheet-path e2e-stylesheet)
                 (output-css-target "manifest.min.css")
                 (scan-mode 'manifest)
                 (preserved-classes '("bg-jeans-blue-500")))
    (tree-shake)))

(define e2e-manifest-css
  (read-text-file (string-append e2e-site "/manifest.min.css")))

;;; ---------------------------------------------------------------------------
;;; Selectors that name more than one class
;;; ---------------------------------------------------------------------------

(define variant-css
  (string-append ".group:hover .group-hover" (escaped ":flex")
                 "{display:flex}"
                 ".peer:checked ~ .peer-checked" (escaped ":opacity-50")
                 "{opacity:0.5}"
                 "." (escaped "@sm") (escaped ":flex") "{display:flex}"))

(define marker-only-pruned
  (tree-shake-css variant-css '("group" "peer")))

(define variant-kept
  (tree-shake-css variant-css (list "group" (escape-class-name "group-hover:flex"))))

(define pattern-kept
  (tree-shake-css variant-css '("peer") #:patterns (list "group-hover:.*")))

(define container-class-kept
  (tree-shake-css variant-css (list (escape-class-name "@sm:flex"))))

;;; ---------------------------------------------------------------------------
;;; The real build, pruned once for the no-leakage tests
;;; ---------------------------------------------------------------------------

(define sample-stylesheet
  "resources/css/olive.min.css")

(define sample-css-length
  (string-length (read-text-file sample-stylesheet)))

(define sample-used
  (scan-used-classes "public"))

(define sample-pruned
  (tree-shake-css (read-text-file sample-stylesheet) sample-used))

(define sample-classes-in-output
  (class-names-in-stylesheet sample-pruned))

;;; ---------------------------------------------------------------------------
;;; Escaping
;;; ---------------------------------------------------------------------------

(define escaping-suite
  (suite "class-name escaping"
         (test "state variants and opacity modifiers are escaped"
               (assert-equal #:expect (string-append "hover"
                                                     (escaped ":bg-x"))
                             #:got (escape-class-name "hover:bg-x")
                             #:name "hover:bg-x")
               (assert-equal #:expect (string-append "bg-x"
                                                     (escaped "/50"))
                             #:got (escape-class-name "bg-x/50")
                             #:name "bg-x/50")
               (assert-equal #:expect (string-append "md"
                                                     (escaped ":hover")
                                                     (escaped ":bg-x")
                                                     (escaped "/50"))
                             #:got (escape-class-name "md:hover:bg-x/50")
                             #:name
                             "stacked variant carrying an opacity modifier")
               (assert-equal #:expect (string-append "mask-t-from-50"
                                                     (escaped "%"))
                             #:got (escape-class-name "mask-t-from-50%")
                             #:name "percentage-suffixed mask utility"))
         (test "ordinary names pass through untouched"
               (assert-equal #:expect "bg-jeans-blue-500"
                             #:got (escape-class-name "bg-jeans-blue-500")
                             #:name "hyphenated utility name")
               (assert-equal #:expect "sr-only"
                             #:got (escape-class-name "sr-only")
                             #:name "double-barrelled utility name"))))

;;; ---------------------------------------------------------------------------
;;; HTML scanning and its options
;;; ---------------------------------------------------------------------------

(define scanning-suite
  (suite "HTML scanning and options"
         #:after-all (lambda (vc)
                       (remove-tree scan-root))
         (test "recurses into subdirectories for .html and .htm files"
               (assert-equal #:expect 3
                             #:got (length scan-used)
                             #:name "three classes across two files")
               (assert-true (contains? scan-used "bg-jeans-blue-500")
                            #:name "the .html file is scanned")
               (assert-true (contains? scan-used "text-onyx-500")
                            #:name "the nested .htm file is scanned"))
         (test "reads every class attribute and de-duplicates"
               (assert-equal #:expect 1
                #:got (length (filter (lambda (name)
                                        (string=? name "bg-jeans-blue-500"))
                                      scan-used))
                #:name "a class repeated in one attribute is reported once")
               (assert-true (contains? scan-used
                                       (escape-class-name "hover:bg-white"))
                            #:name "variant names are escaped when scanned"))
         (test "skipped-directories keeps version control contents out"
               (assert-false (contains? scan-used "bg-onyx-900")
                             #:name "nothing under .git is scanned by default")
               (assert-true (contains? scan-used-skipping-nothing
                                       "bg-onyx-900")
                            #:name "clearing the option does reach .git"))
         (test "scanned-file-types selects which files are read"
               (assert-false (contains? scan-used "bg-mantis-900")
                             #:name "a .txt file is ignored by default")
               (assert-true (contains? scan-used-text-files "bg-mantis-900")
                            #:name "binding the option reads the .txt file"))))

;;; ---------------------------------------------------------------------------
;;; Pruning
;;; ---------------------------------------------------------------------------

(define pruning-suite
  (suite "pruning rules"
         (test "keeps what the pages use and drops the rest"
               (assert-true (mentions? fixture-pruned ".used{")
                            #:name "the used rule survives")
               (assert-false (mentions? fixture-pruned ".unused{")
                             #:name "the unused rule is dropped"))
         (test "prunes inside media queries"
               ;; Counted rather than matched as text, so the assertion does not
               ;; depend on how the minifier writes the media feature.
               (assert-equal #:expect 1
                             #:got (count-occurrences fixture-pruned "@media")
                             #:name "only the used media query is written")
               (assert-true (mentions? fixture-pruned ".used-md{")
                            #:name "the used rule inside it survives")
               (assert-false (mentions? fixture-pruned ".unused-md{")
                             #:name "the unused rule inside it is dropped"))
         (test "drops a grouping rule that became empty"
               (assert-false (mentions? fixture-pruned ".unused-xl{")
                             #:name "the rule of the 80rem query is gone")
               (assert-false (mentions? fixture-pruned "80rem")
                             #:name
                             "a media query whose every rule was dropped"))
         (test "keeps only the used part of a selector list"
               (assert-true (mentions? fixture-pruned ".kept-list{")
                            #:name "the used selector of the list survives")
               (assert-false (mentions? fixture-pruned ".unused-list")
                             #:name
                             "the unused selector of the list is dropped"))
         (test "prunes inside the dark-mode scope"
               (assert-true (mentions? fixture-pruned
                                       ":where([data-theme=dark]")
                            #:name "the dark scope itself survives")
               (assert-true (mentions? fixture-pruned ".dark-used{")
                            #:name "the used rule inside it survives")
               (assert-false (mentions? fixture-pruned ".dark-unused{")
                             #:name "the unused rule inside it is dropped"))
         (test "keeps rules that carry no class"
               (assert-true (mentions? fixture-pruned "box-sizing:border-box")
                            #:name "the reset rule survives")
               (assert-true (mentions? fixture-pruned "@keyframes spin")
                            #:name "keyframes survive")
               (assert-true (mentions? fixture-pruned "@view-transition")
                            #:name "view transitions survive")
               (assert-true (mentions? fixture-pruned "@layer base;")
                            #:name "an at-rule without a block survives"))
         (test "writes minified output"
               (assert-false (mentions? fixture-pruned
                                        (string newline-char))
                             #:name "no newlines in the pruned stylesheet")
               (assert-true (string-prefix? "/*" fixture-pruned)
                            #:name "the stylesheet opens with a comment"))
         (test "the license header is a parameter"
               (assert-true (> (string-length (license-header)) 0)
                            #:name "the header has a default value")
               (assert-true (mentions? fixture-pruned
                                       "olive-css - Utility-class")
                            #:name "the header is written by default")
               (assert-false (mentions? (parameterize ((license-header ""))
                                          (tree-shake-css fixture-css
                                           fixture-used-classes))
                                        "olive-css - Utility-class")
                #:name "binding the header to the empty string omits it"))))

;;; ---------------------------------------------------------------------------
;;; End to end, driven by the parameters
;;; ---------------------------------------------------------------------------

(define end-to-end-suite
  (suite "tree-shake through its parameters"
         #:after-all (lambda (vc)
                       (remove-tree e2e-root))
         (test "writes to the configured directory and target"
               (assert-equal #:expect (string-append e2e-site "/app.min.css")
                             #:got e2e-destination
                             #:name
                             "the destination resolves inside artifact-path")
               (assert-true (file-exists? e2e-destination)
                            #:name "the pruned stylesheet was written")
               (assert-true (mentions? (read-text-file e2e-destination)
                                       ".bg-jeans-blue-500{")
                            #:name "the used rule was kept")
               (assert-false (mentions? (read-text-file e2e-destination)
                                        ".never-used{")
                             #:name "the unused rule was dropped"))
         (test "an absolute target is written where it says"
               (assert-equal #:expect e2e-outside-target
                             #:got (assoc-ref e2e-outside-result
                                              'destination)
                             #:name "the destination is the path itself")
               (assert-true (file-exists? e2e-outside-target)
                            #:name "the file exists outside the scanned tree")
               (assert-true (mentions? (read-text-file e2e-outside-target)
                                       ".bg-jeans-blue-500{")
                            #:name "it is a pruned stylesheet"))
         (test "a target is a name or a path"
               (assert-equal #:expect "site/app.min.css"
                             #:got (output-path "site" "app.min.css")
                             #:name "a bare name lands inside the scanned tree")
               (assert-equal #:expect "pub/css/app.min.css"
                             #:got (output-path "site" "pub/css/app.min.css")
                             #:name "a path with a directory is taken as written")
               (assert-equal #:expect "/tmp/app.css"
                             #:got (output-path "site" "/tmp/app.css")
                             #:name "an absolute path is taken as written"))
         (test "reports what it did"
               (assert-equal #:expect 2
                             #:got (assoc-ref e2e-result
                                              'used-classes)
                             #:name "two classes are in use")
               (assert-equal #:expect (string-length (read-text-file
                                                      e2e-stylesheet))
                             #:got (assoc-ref e2e-result
                                              'input-bytes)
                             #:name
                             "input-bytes reports the source stylesheet")
               (assert-equal #:expect (string-length (read-text-file
                                                      e2e-destination))
                             #:got (assoc-ref e2e-result
                                              'output-bytes)
                             #:name "output-bytes reports what was written"))))

;;; ---------------------------------------------------------------------------
;;; No leakage, against the real build and the checked-in fixture
;;; ---------------------------------------------------------------------------

(define no-leakage-suite
  (suite "no leakage on the checked-in sample"
         (test "the sample fixture drives a substantial prune"
               (assert-true (> (length sample-used) 20)
                            #:name "the sample uses a good number of classes")
               (assert-true (< (string-length sample-pruned)
                               (/ sample-css-length 100))
                            #:name "the pruned stylesheet is a tiny fraction")
               (assert-false (mentions? sample-pruned
                                        (string newline-char))
                             #:name "the pruned stylesheet is minified"))
         (test "exactly the classes the sample uses survive"
               ;; Passed as separate cases on purpose: a Veritas test keeps only the
               ;; assertions that are direct arguments, so wrapping these in a
               ;; `let' would silently drop all but the last one.
               (assert-equal #:expect '()
                             #:got (lset-difference string=?
                                                    sample-classes-in-output
                                                    sample-used)
                             #:name "no unused class is left in the output")
               (assert-equal #:expect '()
                             #:got (lset-difference string=? sample-used
                                                    sample-classes-in-output)
                             #:name "every used class is in the output")
               (assert-equal #:expect (length sample-used)
                             #:got (length sample-classes-in-output)
                             #:name "the output references no other class"))))

;;; ---------------------------------------------------------------------------
;;; Entry-point
;;; ---------------------------------------------------------------------------

(define scanning-modes-suite
  (suite "scanning modes"
         #:after-all (lambda (vc)
                       (remove-tree scan-root))
         (test "the sxml mode reads class attributes in SXML templates"
               (assert-false (contains? scan-used "p-4")
                             #:name "nothing under a .scm file by default")
               (assert-true (contains? scan-used-sxml-template "p-4")
                            #:name "the SXML class attribute is read")
               (assert-true (contains? scan-used-sxml-template
                                       (escape-class-name "md:p-8"))
                            #:name "every class of the list is read"))
         (test "className is read like class"
               (assert-true (contains? scan-used-jsx "bg-mantis-900")
                            #:name "a JSX class attribute"))
         (test "the manifest mode scans nothing"
               (assert-equal #:expect '()
                             #:got scan-used-manifest
                             #:name "no file is read in manifest mode")
               (assert-true (mentions? e2e-manifest-css ".bg-jeans-blue-500{")
                            #:name "the declared class survives the prune")
               (assert-false (mentions? e2e-manifest-css
                                        (escape-class-name "hover:bg-white"))
                             #:name "everything else is dropped")
               (assert-equal #:expect 'manifest
                             #:got (assoc-ref e2e-manifest-result
                                              'mode)
                             #:name "the mode is reported"))))

(define multi-class-suite
  (suite "selectors that name more than one class"
         (test "a marker class does not keep a variant on its own"
               (assert-false (mentions? marker-only-pruned
                                        (escape-class-name "group-hover:flex"))
                             #:name "group alone does not keep group-hover")
               (assert-false (mentions? marker-only-pruned
                                        (escape-class-name "peer-checked:opacity-50"))
                             #:name "peer alone does not keep peer-checked"))
         (test "the utility class keeps its variant"
               (assert-true (mentions? variant-kept
                                       (escape-class-name "group-hover:flex"))
                            #:name "the variant class keeps the rule"))
         (test "a pattern keeps a family no scan can enumerate"
               (assert-true (mentions? pattern-kept
                                       (escape-class-name "group-hover:flex"))
                            #:name "the pattern keeps the rule")
               (assert-false (mentions? pattern-kept
                                        (escape-class-name "peer-checked:opacity-50"))
                             #:name "a rule the pattern does not name is dropped"))
         (test "a container variant class is escaped like any other"
               (assert-true (mentions? container-class-kept
                                       (escape-class-name "@sm:flex"))
                            #:name "the escaped @ survives the scan and prune"))))

(define (scanned extractor text)
  "The class names EXTRACTOR finds in TEXT, sorted so a claim about the set does
not depend on the order the extractor walks it."
  (delete-duplicates (sort (extractor text) string<?)))

(define helper-view
  ;; A view as the applications write it: the class is a quoted list handed to
  ;; a helper, inside an SXML attribute.
  "(div (@ (class ,(mk-class '(bg-stone-900/75 flex)))))")

(define helper-cond-view
  "(mk-class (cond [(equal? size \"small\") '(grid md:grid-cols-6)]))")

(define language-suite
  (suite "scanning languages"
         (test "a Guile view's class helper is read"
               (assert-equal #:expect (list (escape-class-name
                                             "bg-stone-900/75")
                                            "flex")
                             #:got (scanned guile-classes helper-view)
                             #:name "a quoted list handed to the helper")
               (assert-equal #:expect (list "grid"
                                            (escape-class-name "md:grid-cols-6"))
                             #:got (scanned guile-classes helper-cond-view)
                             #:name "a list inside the helper's own cond")
               (assert-equal #:expect '("flex")
                             #:got (scanned guile-classes
                                            "(mk-class (list 'flex))")
                             #:name "a quoted symbol rather than a list")
               (assert-equal #:expect '("p-4")
                             #:got
                             (parameterize ((class-call-names '("classes")))
                               (scanned guile-classes
                                        (string-append "(classes '(p-4))"
                                                       " (mk-class '(m-2))")))
                             #:name "the helper's name is a parameter")
               (assert-equal #:expect '()
                             #:got (scanned guile-classes
                                            "(mk-classy '(p-4))")
                             #:name "a longer name is not the helper"))
         (test "the guile mode reads the views of an application"
               (assert-true (contains? scan-used-guile-mode "bg-umber-500")
                            #:name "the class inside mk-class is found")
               (assert-true (contains? scan-used-guile-mode "flex")
                            #:name "every class of the list is found")
               (assert-false (contains? scan-used "bg-umber-500")
                             #:name "an SXML-only scan misses it"))
         (test "a bound class is read however the framework spells it"
               (assert-equal #:expect '("active")
                             #:got (scanned bound-classes
                                            "<div [class.active]=\"ok\">")
                             #:name "Angular's per-class binding")
               (assert-equal #:expect '("p-4")
                             #:got (scanned bound-classes
                                            "<div class:p-4={on}>")
                             #:name "Svelte's directive")
               (assert-equal #:expect '("flex" "p-4")
                             #:got (scanned bound-classes
                                            "<div class:p-4={on} class=\"flex\">")
                             #:name "a directive beside a literal attribute")
               (assert-equal #:expect '("bg-onyx-900" "flex")
                             #:got (scanned bound-classes
                                            "<div class={\"bg-onyx-900 flex\"}>")
                             #:name "a bound attribute in a server template")
               (assert-equal #:expect '("p-4")
                             #:got (scanned bound-classes
                                            "<div class:list={[\"p-4\"]}>")
                             #:name "Astro's class:list, without a stray `list'"))
         (test "the scheme mode reads a view's helper and its SXML"
               (assert-true (contains? scan-used-scheme-mode "bg-umber-500")
                            #:name "the class inside mk-class is found")
               (assert-true (contains? scan-used-scheme-mode "p-4")
                            #:name "the SXML attribute is read too")
               (assert-equal #:expect scan-used-guile-mode
                             #:got scan-used-scheme-mode
                             #:name "guile is the same reader by its old name"))
         (test "a server template's bound class is read"
               (assert-true (contains? scan-used-server-template-mode
                                       "bg-onyx-900")
                            #:name "the .heex binding")
               (assert-equal #:expect scan-used-server-template-mode
                             #:got scan-used-template-alias
                             #:name "templates is the same reader by its old name"))
         (test "a build adds a reader of its own"
               (assert-true (contains? scan-used-own-reader "bg-buff-500")
                            #:name "the marker the build reads")
               (assert-false (contains? scan-used-own-reader "bg-onyx-900")
                             #:name "the mode's own files are not read"))
         (test "a script that manipulates classes is read"
               (assert-equal #:expect '("bg-x-500" "p-4")
                             #:got
                             (scanned js-classes
                                      (string-append "el.classList.add("
                                                     "\"bg-x-500\", \"p-4\")"))
                             #:name "classList.add")
               (assert-equal #:expect (list "gap-2" (escape-class-name "md:flex"))
                             #:got
                             (scanned js-classes
                                      (string-append "el.className ="
                                                     " \"md:flex gap-2\""))
                             #:name "a whole className, variant included")
               (assert-equal #:expect '("m-2")
                             #:got
                             (scanned js-classes
                                      (string-append "el.setAttribute("
                                                     "\"class\", \"m-2\")"))
                             #:name "setAttribute"))
         (test "an Angular binding is read"
               (assert-equal #:expect '("active")
                             #:got (scanned angular-classes
                                            "<div [class.active]=\"ok\">")
                             #:name "a per-class binding")
               (assert-equal #:expect '("active" "text-onyx-500")
                             #:got
                             (scanned angular-classes
                                      (string-append "<div [ngClass]=\"{" "'text-onyx-500':"
                                                     " ok, active: emphatic}\">"))
                             #:name "ngClass, quoted and bare keys")
               (assert-equal #:expect '("m-2" "p-4")
                             #:got
                             (scanned angular-classes
                                      (string-append "<div [class]=\"'p-4"
                                                     " m-2'\">"))
                             #:name "a bound string"))
         (test "an Astro class:list is read"
               (assert-equal #:expect '("m-2" "p-4")
                             #:got
                             (scanned astro-classes
                                      (string-append "<div class:list={[\"p-4\","
                                                     " ok && \"m-2\"]}>"))
                             #:name "an array of strings")
               (assert-equal #:expect '("flex" "gap-2")
                             #:got (scanned astro-classes
                                            "<div class=\"flex gap-2\">")
                             #:name "the ordinary attribute"))
         (test "Elm's class and classList are read"
               (assert-equal #:expect '("flex")
                             #:got (scanned elm-classes
                                            "Html.Attributes.class \"flex\"")
                             #:name "a class function")
               (assert-equal #:expect '("m-2" "p-4")
                             #:got
                             (scanned elm-classes
                                      (string-append "classList [ ( \"p-4\","
                                                     " True ), ( \"m-2\", x ) ]"))
                             #:name "a classList of tuples"))
         (test "a template engine contributes its literal classes"
               (assert-equal #:expect '("m-2" "p-4")
                             #:got
                             (scanned templates-classes
                                      (string-append "<div class=\"p-4"
                                                     " {{ $active ? 'm-2' : '' }}\">"))
                             #:name "the literal class and the one in the expression"))
         (test "JSX reads an attribute, an expression and a helper call"
               (assert-equal #:expect '("bg-x-500" "bg-y-500")
                             #:got (scanned jsx-classes
                                            (string-append "<div className={on ?"
                                                           " \"bg-x-500\" :"
                                                           " \"bg-y-500\"}>"))
                             #:name "both branches of a ternary")
               (assert-equal #:expect '("m-2" "m-4" "p-4")
                             #:got (scanned jsx-classes
                                            (string-append "<div className={`p-4"
                                                           " ${on ? 'm-2' : 'm-4'}`}>"))
                             #:name "the static text and both expressions")
               (assert-equal #:expect '("bg-x-500" "flex" "p-4")
                             #:got (scanned jsx-classes
                                            (string-append "clsx(\"flex p-4\", on"
                                                           " && \"bg-x-500\")"))
                             #:name "a clsx call"))
         (test "Vue reads a bound class object and array"
               (assert-equal #:expect '("active" "text-onyx-500")
                             #:got (scanned vue-classes
                                            (string-append "<div :class=\"{ active:"
                                                           " on, 'text-onyx-500': off }\">"))
                             #:name "a quoted key and a bare one")
               (assert-equal #:expect '("m-2" "p-4")
                             #:got (scanned vue-classes
                                            "<div v-bind:class=\"['p-4', 'm-2']\">")
                             #:name "v-bind and an array of strings")
               (assert-equal #:expect '("m-2" "p-4")
                             #:got (scanned vue-classes
                                            "<div :class=\"'p-4 m-2'\">")
                             #:name "one string holding two classes"))
         (test "Svelte reads a class directive beside an attribute"
               (assert-equal #:expect '("m-2" "p-4")
                             #:got (scanned svelte-classes
                                            (string-append "<div class:p-4={on}"
                                                           " class=\"m-2\">"))
                             #:name "the directive name and the attribute"))
         (test "hiccup reads a class map, a keyword vector and the tag shorthand"
               (assert-equal #:expect '("flex" "p-4")
                             #:got (scanned hiccup-classes
                                            "{:class \"p-4 flex\"}")
                             #:name "a string value")
               (assert-equal #:expect (list (escape-class-name "md:flex") "p-4")
                             #:got (scanned hiccup-classes
                                            "{:class [:md:flex :p-4]}")
                             #:name "a keyword vector, variants included")
               (assert-equal #:expect '("flex" "p-4")
                             #:got (scanned hiccup-classes
                                            "[:div.flex.p-4 {:id \"x\"}]")
                             #:name "the .class shorthand on the tag"))
         (test "a language mode carries its own file suffixes"
               (assert-true (contains? scan-used-js-mode
                                       "bg-naples-yellow-500")
                            #:name "the js mode reads the script")
               (assert-true (contains? scan-used-angular-mode
                                       "bg-bistre-500")
                            #:name "the angular mode reads the binding")
               (assert-false (contains? scan-used-angular-mode
                                        "bg-naples-yellow-500")
                             #:name "a template is not a script")
               (assert-true (contains? scan-used-jsx-mode "bg-terra-500")
                            #:name "the jsx mode reads the .tsx expression")
               (assert-true (contains? scan-used-vue-mode
                                       "text-iris-500")
                            #:name "the vue mode reads the .vue template")
               (assert-true (contains? scan-used-svelte-mode
                                       "bg-melon-500")
                            #:name "the svelte mode reads the .svelte directive")
               (assert-true (contains? scan-used-hiccup-mode
                                       "bg-sienna-500")
                            #:name "the hiccup mode reads the .clj data")
               (assert-false (contains? scan-used-jsx-mode "text-iris-500")
                             #:name "a mode does not read another's files"))
         (test "several modes scan the same tree at once"
               (assert-true (contains? scan-used-mixed-modes
                                       "bg-jeans-blue-500")
                            #:name "the HTML page")
               (assert-true (contains? scan-used-mixed-modes
                                       "bg-terra-500")
                            #:name "the JSX expression")
               (assert-false (contains? scan-used-mixed-modes
                                        "text-iris-500")
                            #:name "a language left out of the list")
               (assert-equal #:expect (list ".html" ".htm" ".jsx" ".tsx" ".js"
                                            ".ts" ".mdx")
                             #:got (parameterize ((scanned-file-types #f)
                                                  (scan-mode '(html jsx)))
                                     (scan-suffixes))
                             #:name "the suffixes are the union of the modes'")
               (assert-equal #:expect '(".txt")
                             #:got (parameterize ((scanned-file-types '(".txt"))
                                                  (scan-mode '(html jsx)))
                                     (scan-suffixes))
                             #:name "the parameter still decides when it is set"))
         (test "an unknown mode is an error that names the modes"
               (assert-true (if (catch 'misc-error
                                  (lambda ()
                                    (parameterize ((scan-mode 'nonsense))
                                      (scan-suffixes)) #f)
                                  (lambda (key . args) #t))
                                #t #f)
                            #:name "an unknown mode is reported, not ignored"))))

(define (spec)
  (veritas-run escaping-suite scanning-suite pruning-suite end-to-end-suite
               no-leakage-suite scanning-modes-suite language-suite
               multi-class-suite))
