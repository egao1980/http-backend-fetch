(defsystem "http-backend-fetch"
  :version "0.2.0"
  :description "http-protocol client backend for a Lisp image in a web worker: the browser makes the requests, through synchronous XMLHttpRequest (send) and fetch (send-async, streams, cancellation)"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ((:version "http-protocol" "0.17.0")
               ;; octets beside the JSON value: how bodies cross the bridge
               (:version "js-bridge-protocol" "0.2.0")
               ;; cancel tokens
               (:version "event-protocol" "0.11.0")
               ;; the client's cookie jar, which must be empty
               "cl-cookie"
               "trivial-gray-streams")
  :serial t
  :components ((:module "src"
                :serial t
                :components ((:file "package")
                             (:file "request")
                             (:file "response")
                             (:file "body-stream")
                             (:file "backend")
                             (:file "module")))
               ;; The file of the registered JavaScript module.
               (:module "js"
                :components ((:static-file "http-fetch.js"))))
  :in-order-to ((test-op (test-op "http-backend-fetch/tests"))))

(defsystem "http-backend-fetch/tests"
  :depends-on ("http-backend-fetch"
               (:version "json-protocol" "0.22.0")
               (:version "encoding-protocol" "0.26.1")
               (:version "rove" "0.16.4"))
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "send-test")
               (:file "options-test")
               (:file "async-test"))
  :perform (test-op (o c)
                    (unless (symbol-call :rove :run c)
                      (error "tests failed for ~A" (component-name c)))))
