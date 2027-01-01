(in-package #:http-backend-fetch)

(defclass fetch-backend (hp:http-backend)
  ((cache :initarg :cache :initform :default :reader fetch-backend-cache
          :documentation "How its requests use the browser's HTTP cache: :DEFAULT, :NO-STORE,
:NO-CACHE, :RELOAD or :FORCE-CACHE. A request's :EXTRAS (:CACHE mode) goes before it."))
  (:default-initargs :name "fetch")
  (:documentation "The browser as an HTTP client. It calls js/http-fetch.js over
JS-BRIDGE-PROTOCOL:*JS-BRIDGE*."))

(defmethod initialize-instance :after ((backend fetch-backend) &key)
  (with-slots (cache) backend
    (unless (typep cache 'cache-mode)
      (cerror "Use the browser's default, :DEFAULT."
              'hp:unsupported-operation :operation :cache :message (cache-mode-message cache))
      (setf cache :default))))

(defun make-fetch-backend (&key (cache :default))
  "The browser as an HTTP client. CACHE is the cache mode of its requests: :DEFAULT, :NO-STORE,
:NO-CACHE, :RELOAD or :FORCE-CACHE. Any other signals HTTP-PROTOCOL:UNSUPPORTED-OPERATION."
  (make-instance 'fetch-backend :cache cache))

(defmethod hp:backend-http-versions ((backend fetch-backend))
  '(:http/1.1 :http/2))

(defmethod hp:backend-supports-http-version-p ((backend fetch-backend) version)
  "The browser speaks both, and chooses: a script can force neither."
  (eq :auto (hp:normalize-http-version version)))

(defmethod hp:backend-supports-cancel-token-p ((backend fetch-backend))
  t)

(defmethod hp:make-http-client ((backend fetch-backend) &rest options
                                &key (max-redirects +browser-redirects+) &allow-other-keys)
  (apply #'call-next-method backend :max-redirects max-redirects options))

;;; Blocking: a synchronous XMLHttpRequest. Nothing else runs in the worker meanwhile.

(defmethod hp:send ((backend fetch-backend) client request &key)
  (let ((token (hp:http-request-token request)))
    (when token (event:check-cancel token)))
  (multiple-value-bind (payload body) (browser-request client request
                                                       :blocking t :cache (fetch-backend-cache backend))
    (hp:call-with-retry
     request client
     (lambda ()
       (multiple-value-bind (answer octets) (call-browser client "http.send" payload body)
         (let ((octets (whole-body octets)))
           (make-response answer
                          (if (hp:http-request-want-stream request)
                              (hp:make-octet-input-stream octets)
                              octets)
                          client request)))))))

;;; Not blocking: fetch, whose results are later messages.

(defclass fetch-handle ()
  ((bridge :initform bridge:*js-bridge* :reader handle-bridge)
   (token :initarg :token :reader handle-token)
   (on-error :initarg :on-error :reader handle-on-error)
   (open-p :initform t :accessor handle-open-p
           :documentation "False once the exchange has ended, one way or another.")
   (call :initform nil :accessor handle-call :documentation "The PENDING-CALL.")
   (registration :initform nil :accessor handle-registration
                 :documentation "Of the token's ON-CANCEL.")
   (body :initform nil :accessor handle-body
         :documentation "The FETCH-BODY-STREAM, once the caller has it."))
  (:documentation "What SEND-ASYNC returns."))

(defun end-exchange (handle &optional failure)
  "End the exchange of HANDLE, stop the browser if it is still busy with it, and give
FAILURE to who waits: the reader of the body, else the error callback."
  (when (handle-open-p handle)
    (setf (handle-open-p handle) nil)
    (when (handle-registration handle)
      (event:remove-on-cancel (handle-token handle) (handle-registration handle)))
    (when (handle-call handle)
      (bridge:cancel-js-call (handle-call handle) :bridge (handle-bridge handle)))
    (cond ((null failure))
          ((handle-body handle) (fail-body (handle-body handle) failure))
          (t (funcall (handle-on-error handle) failure)))))

(defun receive (handle result octets client request callback)
  "Take RESULT, a result of http.fetch, and the OCTETS that came with it: a whole response,
or of a streamed one first the response, then the chunks, then a result without octets."
  (flet ((respond (body)
           (let ((response (handler-case (make-response result body client request)
                             (hp:http-error (failure)
                               (end-exchange handle failure)
                               nil))))
             (when response
               (if (streamp body)
                   (setf (handle-body handle) body)
                   (end-exchange handle))
               (funcall callback response)))))
    (cond ((and (handle-body handle) octets)
           (hp:write-body-pipe (handle-body handle) (first octets)))
          ((handle-body handle)
           (end-exchange handle)
           (hp:close-body-pipe (handle-body handle)))
          ((hp:http-request-want-stream request)
           (respond (make-instance 'fetch-body-stream
                                   :on-close (lambda () (end-exchange handle)))))
          (t (respond (whole-body octets))))))

(defmethod hp:send-async ((backend fetch-backend) client request &key callback error-callback)
  (let* ((token (hp:http-request-token request))
         (handle (make-instance 'fetch-handle :token token
                                              :on-error (or error-callback #'error)))
         (reason (and token (event:cancel-token-reason token))))
    (if reason
        (end-exchange handle reason)
        (multiple-value-bind (payload body) (browser-request client request
                                                             :cache (fetch-backend-cache backend))
          (setf (handle-call handle)
                (bridge:js-call-async
                 "http.fetch" payload
                 (lambda (result &optional octets)
                   (receive handle result octets client request (or callback #'identity)))
                 :octets body
                 :error-callback
                 (lambda (failure)
                   (end-exchange handle (failure-condition failure client)))
                 :bridge (handle-bridge handle)))
          (when token
            (setf (handle-registration handle)
                  (event:on-cancel token (lambda (reason) (end-exchange handle reason)))))))
    handle))

(defmethod hp:cancel-request ((backend fetch-backend) (handle fetch-handle))
  "Abort the request. No callback runs; the reader of a streamed body gets HTTP-CANCELED."
  (end-exchange handle (and (handle-body handle)
                            (make-condition 'hp:http-canceled :message "request canceled")))
  handle)
