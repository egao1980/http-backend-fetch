;;;; cases.lisp -- The cases run.js runs, in the image: http-parity's, as far as they make
;;;; sense in a browser, and what a browser does differently. Under Node.js there is no
;;;; XMLHttpRequest, no CORS and no list of forbidden headers: (:browser t) cases stay out.

(defpackage #:http-fetch-cases
  (:use #:cl)
  (:local-nicknames (#:hp #:http-protocol)
                    (#:bridge #:js-bridge-protocol)
                    (#:event #:event-protocol))
  (:export #:start #:entry))
(in-package #:http-fetch-cases)

(defvar *cases* '() "Lists of a name, options and a function, newest first.")
(defvar *base* nil "The origin of the page and the test server.")
(defvar *other* nil "Another origin.")
(defvar *failures* '())
(defvar *notes* '())
(defvar *done* t "False while a case waits for later messages.")

(defmacro defcase (name (&key browser) &body body)
  "A case is over when BODY returns, unless it called LATER; then when FINISH is called."
  `(push (list ,name ,browser (lambda () ,@body)) *cases*))

(defmacro check (form)
  `(handler-case (unless ,form (push ,(format nil "~(~s~)" form) *failures*))
     (error (condition)
       (push (format nil "~(~s~): ~a: ~a" ',form (type-of condition) condition) *failures*))))

(defun note (control &rest arguments)
  (push (apply #'format nil control arguments) *notes*))

(defun later () (setf *done* nil))
(defun finish () (setf *done* t))

(defun object (&rest plist)
  (let ((table (make-hash-table :test 'equal)))
    (loop for (name value) on plist by #'cddr
          do (setf (gethash name table) value))
    table))

(defun url (path) (concatenate 'string *base* path))
(defun other-url (path) (concatenate 'string *other* path))

(defun decode (octets) (encoding-protocol:decode octets :encoding :utf-8))
(defun text (response) (decode (hp:response-body response)))
(defun json (response) (json-protocol:decode (text response)))
(defun ref (table &rest keys)
  (reduce (lambda (table key) (gethash key table)) keys :initial-value table))

(defun failure (thunk)
  "The condition THUNK signals, or NIL."
  (handler-case (progn (funcall thunk) nil)
    (error (condition) condition)))

(defun wait-for (ms continue)
  "Call CONTINUE from a later message."
  (bridge:js-call-async "cases.sleep" ms (lambda (value) (declare (ignore value)) (funcall continue))))

(defun send-async (method path &rest options)
  "SEND-ASYNC with the :THEN and :CATCH of OPTIONS as callbacks. Return the handle."
  (let ((then (getf options :then))
        (catch (getf options :catch))
        (options (loop for (key value) on options by #'cddr
                       unless (member key '(:then :catch)) collect key and collect value)))
    (later)
    (hp:send-async hp:*http-backend* hp:*http-client*
                   (apply #'hp:make-http-request
                          :method method
                          :url (if (search "://" path) path (url path))
                          options)
                   :callback (lambda (response)
                               (if then
                                   (funcall then response)
                                   (progn (check (null 'a-response)) (finish))))
                   :error-callback (lambda (condition)
                                     (if catch
                                         (funcall catch condition)
                                         (progn (push (princ-to-string condition) *failures*)
                                                (finish)))))))

(defun drain (body)
  "The text BODY has now."
  (let ((buffer (make-array 4096 :element-type '(unsigned-byte 8))))
    (with-output-to-string (out)
      (loop while (listen body)
            for end = (hp:stream-read-available body buffer)
            until (zerop end)
            do (write-string (decode (subseq buffer 0 end)) out)))))

;;;; http-parity, the blocking API

(defcase "get, and params with several values" (:browser t)
  (let* ((response (http:get (url "/get") :params '(("key1" . "value1")
                                                    ("key2" . ("value2" "value3"))
                                                    ("skip" . nil))))
         (json (json response)))
    (check (= 200 (hp:response-status response)))
    (check (search "key1=value1&key2=value2&key2=value3" (hp:response-url response)))
    (check (equalp #("value2" "value3") (ref json "args" "key2")))
    (check (equal "application/json" (hp:response-header response "content-type")))))

(defcase "post echo, put, patch, delete, head, options" (:browser t)
  (check (equal "hello-parity"
                (ref (json (http:post (url "/post") :content "hello-parity"
                                                    :headers '(("content-type" . "text/plain"))))
                     "data")))
  (loop for (function path method) in '((http:put "/put" "PUT") (http:patch "/patch" "PATCH")
                                        (http:delete "/delete" "DELETE"))
        do (check (equal method (ref (json (funcall function (url path) :content "{}")) "method"))))
  (let ((head (http:head (url "/get"))))
    (check (= 200 (hp:response-status head)))
    (check (zerop (length (hp:response-body head)))))
  (check (= 200 (hp:response-status (http:options (url "/get"))))))

(defcase "json both ways, control characters" (:browser t)
  (check (equal "parity" (ref (json (http:get (url "/json")))
                              "slideshow" "title")))
  (let ((sent (format nil "a~cb~cc\"d\\e~c" #\Tab (code-char 1) #\Return)))
    (check (equal sent (ref (json (http:post (url "/post") :content sent)) "data")))))

(defcase "bodies, byte for byte: binary, UTF-8, a byte order mark, empty" (:browser t)
  (dolist (body (list (coerce (loop for i below 256 collect i) '(vector (unsigned-byte 8)))
                      (encoding-protocol:encode-to-octets "π é 🙂" :encoding :utf-8)
                      (coerce '(#xef #xbb #xbf 65) '(vector (unsigned-byte 8)))
                      (coerce '() '(vector (unsigned-byte 8)))))
    (check (equalp body (hp:response-body (http:post (url "/echo") :content body)))))
  (check (equalp (coerce (loop for i below 1000 collect (mod i 256)) '(vector (unsigned-byte 8)))
                 (hp:response-body (http:get (url "/bytes/1000"))))))

(defcase "form and multipart" (:browser t)
  (check (equal "a=1&b=x+y" (ref (json (http:post (url "/post") :form-data '(("a" . "1") ("b" . "x y"))))
                                 "data")))
  (let ((json (json (http:post (url "/post")
                               :files `(("file" . ,(hp:make-http-file
                                                    (encoding-protocol:encode-to-octets "parity-upload" :encoding :utf-8)
                                                    :filename "note.txt" :content-type "text/plain")))))))
    (check (search "parity-upload" (ref json "data")))
    (check (search "filename=\"note.txt\"" (ref json "data")))
    (check (search "multipart/form-data; boundary=" (ref json "headers" "content-type")))))

(defcase "basic and bearer authentication" (:browser t)
  (check (= 200 (hp:response-status (http:get (url "/basic-auth/user/pass") :auth '(:basic "user" "pass")))))
  (check (equal "parity-token" (ref (json (http:get (url "/bearer") :auth '(:bearer "parity-token"))) "token"))))

(defcase "gzip, deflate and br, decoded by the browser" (:browser t)
  (loop for (path key) in '(("/gzip" "gzipped") ("/deflate" "deflated") ("/brotli" "brotli"))
        do (let ((response (http:get (url path))))
             (check (eq t (ref (json response) key)))
             (check (null (hp:response-header response "content-encoding"))))))

(defcase "redirects: followed by the browser, the last URL, no history" (:browser t)
  (let ((response (http:get (url "/redirect/2"))))
    (check (= 200 (hp:response-status response)))
    (check (equal (url "/get") (hp:response-url response)))
    (check (null (hp:response-history response))))
  (check (typep (failure (lambda () (http:get (url "/redirect/2") :max-redirects 1)))
                'hp:unsupported-operation))
  (let ((condition (failure (lambda () (http:get (url "/redirect/21"))))))
    (note "21 redirects: ~a: ~a" (type-of condition) condition)
    (check (typep condition 'hp:http-connection-error))))

(defcase "status, raise-for-status" (:browser t)
  (check (= 404 (hp:response-status (http:get (url "/status/404")))))
  (check (= 204 (hp:response-status (http:get (url "/status/204")))))
  (check (typep (failure (lambda () (http:get (url "/status/404") :raise-for-status t)))
                'hp:http-client-error)))

(defcase "a timeout" (:browser t)
  (let ((condition (failure (lambda () (http:get (url "/delay/2") :timeout 0.3)))))
    (note "~a: ~a" (type-of condition) condition)
    (check (typep condition 'hp:http-timeout-error))))

(defcase "cookies are the browser's" (:browser t)
  (let ((response (http:get (url "/cookies/set?session=parity"))))
    (check (null (hp:response-header response "set-cookie")))
    (check (search "session=parity" (ref (json (http:get (url "/cookies"))) "cookies")))))

(defcase "a retry" (:browser t)
  (check (equal "attempt 2"
                (text (http:get (url (format nil "/flaky/~d" (random 1000000)))
                                :retry (hp:make-http-retry :total 2 :backoff-factor 0.01))))))

;;;; What the browser decides

(defcase "headers: which the browser refuses, and its own User-Agent" (:browser t)
  (let ((refused '()))
    (handler-bind ((hp:unsupported-operation
                     (lambda (condition) (push (princ-to-string condition) refused) (continue condition))))
      (let ((headers (ref (json (http:get (url "/get")
                                          :headers '(("Host" . "elsewhere") ("Cookie" . "a=1")
                                                     ("Origin" . "http://x") ("Referer" . "http://x")
                                                     ("Sec-X" . "1") ("X-Mine" . "1"))))
                          "headers")))
        (check (= 5 (length refused)))
        (check (equal "1" (gethash "x-mine" headers)))
        (check (null (gethash "sec-x" headers)))
        (check (search "Mozilla" (gethash "user-agent" headers))))))
  (note "an explicit User-Agent: ~a"
        (or (failure (lambda () (http:get (url "/get") :headers '(("User-Agent" . "mine/1")))))
            "sent")))

(defcase "CORS: refused, allowed, a preflight" (:browser t)
  (let ((condition (failure (lambda () (http:get (other-url "/get"))))))
    (note "~a: ~a" (type-of condition) condition)
    (check (typep condition 'hp:http-connection-error))
    (check (search "CORS" (princ-to-string condition))))
  (let ((response (http:get (other-url "/get?allow="))))
    (check (= 200 (hp:response-status response)))
    (check (null (hp:response-header response "x-hidden"))))
  (check (typep (failure (lambda () (http:get (other-url "/get?allow=") :headers '(("X-Mine" . "1")))))
                'hp:http-connection-error))
  (check (equal "1" (ref (json (http:get (other-url "/get?allow=x-mine") :headers '(("X-Mine" . "1"))))
                         "headers" "x-mine"))))

(defun check-sentences (condition)
  "The browser's message and ours are two sentences, with one full stop between them."
  (let* ((text (princ-to-string condition))
         (end (search " The browser does not say why: " text)))
    (check (and end (char= #\. (char text (1- end))) (char/= #\. (char text (- end 2)))))))

(defcase "nobody listens" (:browser t)
  (let ((condition (failure (lambda () (http:get "http://127.0.0.1:1/")))))
    (note "~a: ~a" (type-of condition) condition)
    (check (typep condition 'hp:http-connection-error))
    (check-sentences condition)))

(defcase "a body over the limit" (:browser t)
  (http:with-client (client :defaults '(:max-response-body-octets 100))
    (check (typep (failure (lambda () (http:get (url "/bytes/1000")))) 'hp:http-response-too-large))
    (check (= 100 (length (hp:response-body (http:get (url "/bytes/100"))))))))

;;;; SEND-ASYNC, also under Node.js

(defcase "async: get" ()
  (send-async :get "/get" :then (lambda (response)
                                  (check (equal "GET" (ref (json response) "method")))
                                  (finish))))

(defcase "async: the facade's promise" ()
  (later)
  (blackbird:catcher
   (blackbird:attach (http:get-async (url "/json"))
                     (lambda (response)
                       (check (equal "parity" (ref (json response) "slideshow" "title")))
                       (finish)))
   (t (condition) (push (princ-to-string condition) *failures*) (finish))))

(defcase "async: a binary body both ways, headers, authentication" ()
  (let ((body (coerce (loop for i below 256 collect i) '(vector (unsigned-byte 8)))))
    (send-async :post "/echo" :content body
                              :then (lambda (response)
                                      (check (equalp body (hp:response-body response)))
                                      (send-async :get "/bearer" :auth '(:bearer "t")
                                                                 :then (lambda (response)
                                                                         (check (equal "t" (ref (json response) "token")))
                                                                         (finish)))))))

(defcase "async: gzip and redirects" ()
  (send-async :get "/gzip"
              :then (lambda (response)
                      (check (eq t (ref (json response) "gzipped")))
                      (check (null (hp:response-header response "content-encoding")))
                      (send-async :get "/redirect/2"
                                  :then (lambda (response)
                                          (check (equal (url "/get") (hp:response-url response)))
                                          (finish))))))

(defcase "async: total and read timeouts" ()
  (send-async :get "/delay/2" :timeout 0.2
                              :catch (lambda (condition)
                                       (check (typep condition 'hp:http-timeout-error))
                                       (send-async :get "/delay/2" :timeout '(:read 0.2)
                                                                   :catch (lambda (condition)
                                                                            (note "~a" condition)
                                                                            (check (typep condition 'hp:http-timeout-error))
                                                                            (finish))))))

(defcase "async: nobody listens" ()
  (send-async :get "http://127.0.0.1:1/" :catch (lambda (condition)
                                                  (note "~a: ~a" (type-of condition) condition)
                                                  (check (typep condition 'hp:http-connection-error))
                                                  (check-sentences condition)
                                                  (finish))))

;;;; The browser's HTTP cache. /cached/ID/AGE says how often the server was asked for it.

(defun check-cache (path steps)
  "Ask for PATH once for each of STEPS, lists of the request's :EXTRAS and the text to get,
or the type of the failure. Then finish."
  (if (null steps)
      (finish)
      (destructuring-bind (extras expected) (first steps)
        (flet ((got (value)
                 (unless (equal expected value)
                   (push (format nil "~a ~s: ~s, not ~s" path extras value expected) *failures*))
                 (check-cache path (rest steps))))
          (send-async :get path :extras extras
                      :then (lambda (response) (got (text response)))
                      :catch (lambda (condition) (got (type-of condition))))))))

(defcase "async: cache modes of a request" (:browser t)
  (check-cache "/cached/modes/600" '((() "1")
                                     (() "1") ; the browser's cache, the server is not asked
                                     ((:cache :no-store) "2")
                                     (() "1") ; and that answer was not kept
                                     ((:cache :reload) "3")
                                     (() "3") ; this one was
                                     ((:cache :no-cache) "4")
                                     (() "4"))))

(defcase "async: a stale answer, and force-cache" (:browser t)
  (check-cache "/cached/stale/0" '((() "1") (() "2") ((:cache :force-cache) "2"))))

(defcase "async: the cache mode of the backend" (:browser t)
  (setf hp:*http-backend* (http-backend-fetch:make-fetch-backend :cache :no-store))
  (check-cache "/cached/backend/600" '((() "1") (() "2")
                                       ((:cache :reload) "3")
                                       ((:cache :default) "3"))))

(defcase "async: a server that is gone, with and without the cache" (:browser t)
  (check-cache "/cached/gone/600/1" '((() "1")
                                      (() "1") ; no failure: the default mode hides it
                                      ((:cache :no-store) hp:http-connection-error)
                                      ((:cache :no-cache) hp:http-connection-error)
                                      ((:cache :reload) hp:http-connection-error))))

(defcase "send: the header cache-control: no-cache in place of a cache mode" (:browser t)
  (flet ((got (&rest options) (text (apply #'http:get (url "/cached/send/600") options))))
    (check (equal "1" (got)))
    (check (equal "1" (got)))
    (check (equal "2" (got :headers '(("cache-control" . "no-cache")))))
    (check (equal "2" (got)))))

(defcase "async: a CORS refusal" (:browser t)
  (send-async :get (other-url "/get") :catch (lambda (condition)
                                               (check (typep condition 'hp:http-connection-error))
                                               (check (search "CORS" (princ-to-string condition)))
                                               (finish))))

(defcase "async: a body that breaks off" ()
  (send-async :get "/break" :catch (lambda (condition)
                                     (note "~a: ~a" (type-of condition) condition)
                                     (check (typep condition 'hp:http-incomplete-response))
                                     (finish))))

(defcase "a stream: chunks as they come" ()
  (send-async :get "/stream/5/40/a" :want-stream t
              :then (lambda (response)
                      (let ((body (hp:response-body response))
                            (chunks '()))
                        (check (not (hp:http-body-pipe-eof-p body)))
                        (setf (hp:body-pipe-on-data body)
                              (lambda ()
                                (let ((text (drain body)))
                                  (unless (string= "" text) (push text chunks)))
                                (when (hp:http-body-pipe-eof-p body)
                                  (note "~d chunks in ~d messages" 5 (length chunks))
                                  (check (< 1 (length chunks)))
                                  (check (equal (format nil "~{chunk ~d é~%~}" '(1 2 3 4 5))
                                                (apply #'concatenate 'string (reverse chunks))))
                                  (finish))))))))

(defun check-aborted (id)
  "Ask the server whether the client of the stream ID left, and finish."
  (wait-for 200 (lambda ()
                  (send-async :get (format nil "/aborted/~a" id)
                              :then (lambda (response)
                                      (check (eq t (json response)))
                                      (finish))))))

(defun cancel-stream (id cancel)
  "Start a stream and call CANCEL with its handle and body after the first chunk."
  (let ((handle nil))
    (setf handle
          (send-async :get (format nil "/stream/100/20/~a" id) :want-stream t
                      :then (lambda (response)
                              (let ((body (hp:response-body response)))
                                (setf (hp:body-pipe-on-data body)
                                      (lambda ()
                                        (setf (hp:body-pipe-on-data body) nil)
                                        (check (search "chunk 1" (drain body)))
                                        (funcall cancel handle body)
                                        (check-aborted id)))))))))

(defcase "a stream canceled: the connection ends" ()
  (cancel-stream "cancel" (lambda (handle body)
                            (hp:cancel-request hp:*http-backend* handle)
                            (check (typep (failure (lambda () (read-byte body))) 'hp:http-canceled)))))

(defcase "a stream closed: the connection ends" ()
  (cancel-stream "close" (lambda (handle body) (declare (ignore handle)) (close body))))

(defcase "a stream and a cancel token" ()
  (let ((token (event:make-cancel-token)))
    (send-async :get "/stream/100/20/token" :want-stream t :token token
                :then (lambda (response)
                        (event:request-cancel token)
                        (check (typep (failure (lambda () (read-byte (hp:response-body response))))
                                      'event:event-canceled))
                        (check-aborted "token")))))

(defcase "a stream that goes silent: the read timeout" ()
  (send-async :get "/stream/5/20/stall?stall" :want-stream t :timeout '(:read 0.3)
              :then (lambda (response)
                      (let ((body (hp:response-body response))
                            (text ""))
                        (setf (hp:body-pipe-on-data body)
                              (lambda ()
                                (handler-case (setf text (concatenate 'string text (drain body)))
                                  (hp:http-timeout-error ()
                                    (check (search "chunk 2" text))
                                    (finish)))))))))

(defcase "a stream that breaks off" ()
  (send-async :get "/break" :want-stream t
              :then (lambda (response)
                      (let ((body (hp:response-body response))
                            (text ""))
                        (setf (hp:body-pipe-on-data body)
                              (lambda ()
                                (handler-case (setf text (concatenate 'string text (drain body)))
                                  (hp:http-incomplete-response ()
                                    (check (equal "the beginning" text))
                                    (finish)))))))))

;;;; What run.js calls

(bridge:define-operation "cases" (args)
  (declare (ignore args))
  (map 'vector (lambda (case) (object "name" (first case) "needsBrowser" (and (second case) t)))
       (reverse *cases*)))

(bridge:define-operation "run" (args)
  (setf *base* (gethash "base" args)
        *other* (gethash "other" args)
        *failures* '()
        *notes* '()
        *done* t
        hp:*http-backend* (http-backend-fetch:make-fetch-backend)
        hp:*http-client* (hp:make-http-client hp:*http-backend*))
  (let ((condition (failure (third (find (gethash "name" args) *cases* :key #'first :test #'string=)))))
    (when condition
      (push (format nil "~a: ~a" (type-of condition) condition) *failures*)
      (finish))))

(bridge:define-operation "report" (args)
  (declare (ignore args))
  (object "done" (and *done* t)
          "failures" (coerce (reverse *failures*) 'vector)
          "notes" (coerce (reverse *notes*) 'vector)))

;;; Measurements: run.js SITE BROWSER --measure. Each moves one body and gives its length;
;;; the time is taken outside.
(defvar *upload* nil "The body of the uploads.")

(bridge:define-operation "prepare" (args)
  (setf *base* (gethash "base" args)
        hp:*http-client* (hp:make-http-client hp:*http-backend*)
        *upload* (make-array (gethash "octets" args) :element-type '(unsigned-byte 8)
                                                     :initial-element 200))
  t)

(bridge:define-operation "download" (path)
  (length (hp:response-body (http:get (url path)))))

(bridge:define-operation "upload" (path)
  (parse-integer (text (http:post (url path) :content *upload*))))

(bridge:define-operation "download-stream" (path)
  (setf *failures* '() *notes* '())
  (let ((buffer (make-array 65536 :element-type '(unsigned-byte 8)))
        (octets 0)
        (began (get-internal-real-time)))
    (send-async :get path :want-stream t
                :then (lambda (response)
                        (let ((body (hp:response-body response)))
                          (setf (hp:body-pipe-on-data body)
                                (lambda ()
                                  (loop while (listen body)
                                        for end = (hp:stream-read-available body buffer)
                                        until (zerop end)
                                        do (incf octets end))
                                  (when (hp:http-body-pipe-eof-p body)
                                    (note "~d" octets)
                                    (note "~,1f" (/ (- (get-internal-real-time) began)
                                                    (/ internal-time-units-per-second 1000.0)))
                                    (finish))))))))
  t)

(defun start (text)
  "Called by JavaScript once."
  (declare (ignore text))
  (setf bridge:*js-bridge* (js-bridge-backend-miser:make-miser-bridge)
        hp:*http-backend* (http-backend-fetch:make-fetch-backend))
  "")

(defun entry (text)
  "Called by JavaScript with each message."
  (bridge:handle-message text))
