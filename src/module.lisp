(in-package #:http-backend-fetch)

;;; The JavaScript half. A build copies the file beside the worker's script.
(bridge:register-js-module
 "http-fetch"
 :pathname (asdf:system-relative-pathname "http-backend-fetch" "js/http-fetch.js")
 :provides '("http.refusedHeaders" "http.send" "http.fetch"))
