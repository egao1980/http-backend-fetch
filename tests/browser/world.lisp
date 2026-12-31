;;;; world.lisp -- Load http-backend-fetch and the bridge on Miser's WebAssembly VM.
;;;; build.sh gives the paths, loads cases.lisp after this and saves the world.

(in-package #:cl-user)

(defvar *systems*)
(defvar *backend*)
(defvar *fasls*)
(defvar *js-files*)

(asdf:initialize-source-registry
 (list :source-registry (list :tree *systems*) (list :directory *backend*)
       :ignore-inherited-configuration))
(asdf:initialize-output-translations
 (list :output-translations (list t *fasls*) :ignore-inherited-configuration))
(asdf:load-system "js-bridge-backend-miser")
(asdf:load-system "http-backend-fetch")

;;; The JavaScript halves of the loaded systems.
(with-open-file (out *js-files* :direction :output :if-exists :supersede)
  (dolist (module (js-bridge-protocol:js-modules))
    (format out "~a~%" (namestring (js-bridge-protocol:js-module-pathname module)))))
