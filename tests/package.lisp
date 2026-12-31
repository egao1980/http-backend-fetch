(defpackage #:http-backend-fetch/tests
  (:use #:cl #:rove)
  (:local-nicknames (#:hp #:http-protocol)
                    (#:bridge #:js-bridge-protocol)
                    (#:event #:event-protocol)
                    (#:gray #:trivial-gray-streams)
                    (#:fetch #:http-backend-fetch)))
(in-package #:http-backend-fetch/tests)

;;; The loopback bridge stands in for js/http-fetch.js: these tests are about what goes
;;; over the bridge and what comes of the answers. The JavaScript is tested in a browser
;;; (tests/browser/).

(defun object (&rest plist)
  (let ((table (make-hash-table :test 'equal)))
    (loop for (name value) on plist by #'cddr
          do (setf (gethash name table) value))
    table))

(defun octets (&rest values)
  (coerce values '(simple-array (unsigned-byte 8) (*))))

(defun utf-8 (text)
  (encoding-protocol:encode-to-octets text :encoding :utf-8))

(defun answer (status body &rest headers)
  "A response as the browser's side sends it. BODY is a string or octets, which go beside it
(see BODY-APART), or NIL (no body: a streamed one)."
  (let ((answer (object "status" status
                        "url" "http://a.example/final"
                        "headers" (coerce (loop for (name value) on headers by #'cddr
                                                collect (vector name value))
                                          'vector))))
    (when body
      (setf (gethash "body" answer) body))
    answer))

(defun body-apart (result)
  "RESULT without its \"body\", and that body, a string or octets, as the octets beside it."
  (let ((body (and (hash-table-p result) (gethash "body" result))))
    (if body
        (let ((rest (object)))
          (maphash (lambda (key value)
                     (unless (string= key "body") (setf (gethash key rest) value)))
                   result)
          (values rest (list (if (stringp body) (utf-8 body) body))))
        result)))

;;; The loopback bridge answers a Lisp error with the name of its type.
(define-condition js-error (error)
  ((message :initarg :message :reader js-error-message))
  (:report (lambda (condition stream) (write-string (js-error-message condition) stream))))
(define-condition |NetworkError| (js-error) ())
(define-condition |TimeoutError| (js-error) ())
(define-condition |IncompleteResponse| (js-error) ())
(define-condition |ResponseTooLarge| (js-error) ())
(define-condition |SyntaxError| (js-error) ())

(defvar *bridge*)
(defvar *client*)
(defvar *backend*)
(defvar *emit* nil "What gives the last http.fetch its results.")

(defvar *sent-octets* '() "The octet vectors beside the last http.send or http.fetch.")

(defun call-with-browser (send refused native thunk)
  (let* ((*bridge* (bridge:make-loopback-bridge :octets native))
         (*backend* (fetch:make-fetch-backend))
         (*client* (hp:make-http-client *backend*))
         (*emit* nil)
         (*sent-octets* '()))
    (bridge:loopback-register *bridge* "http.refusedHeaders"
                              (lambda (args)
                                (remove-if-not (lambda (name) (member name refused :test #'string=))
                                               (map 'vector (lambda (header) (aref header 0))
                                                    (gethash "headers" args)))))
    (bridge:loopback-register *bridge* "http.send"
                              (lambda (args &optional octets)
                                (setf *sent-octets* octets)
                                (body-apart (funcall send args))))
    (bridge:loopback-register *bridge* "http.fetch"
                              (lambda (args emit &optional octets)
                                (declare (ignore args))
                                (setf *sent-octets* octets
                                      *emit* emit))
                              :async t)
    (bridge:with-js-bridge (*bridge*)
      (funcall thunk))))

(defmacro with-browser ((&key (send '(constantly (answer 200 "ok"))) refused (native t)) &body body)
  "Run BODY with a browser whose http.send is the function SEND and that refuses the headers
REFUSED. http.fetch leaves its results to EMIT and PUMP. With NATIVE NIL the bridge cannot
move octets."
  `(call-with-browser ,send ,refused ,native (lambda () ,@body)))

(defun request (method url &rest options)
  (apply #'hp:make-http-request :method method :url url options))

(defun send (method url &rest options)
  (hp:send *backend* *client* (apply #'request method url options)))

(defun sent (&optional (name "http.send"))
  "The arguments of the last call of the function NAME."
  (cdr (find name (reverse (bridge:loopback-calls *bridge*)) :key #'car :test #'string=)))

(defun sent-headers (&optional (name "http.send"))
  (map 'list (lambda (header) (cons (aref header 0) (aref header 1)))
       (gethash "headers" (sent name))))

(defun emit (value &rest options)
  "One result of http.fetch, delivered."
  (multiple-value-bind (value octets) (body-apart value)
    (apply *emit* value :octets octets options))
  (bridge:loopback-pump *bridge*))
