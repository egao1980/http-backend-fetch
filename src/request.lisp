(in-package #:http-backend-fetch)

;;; A request as the browser gets it, and what the browser decides for itself.

(defconstant +browser-redirects+ 20
  "The redirects a browser follows (Fetch standard, HTTP-redirect fetch).")

(defun object (&rest plist)
  (let ((table (make-hash-table :test 'equal)))
    (loop for (name value) on plist by #'cddr
          do (setf (gethash name table) value))
    table))

(defun refuse (operation why)
  "Signal that OPERATION, an option of the request, cannot be honoured. Returns when the
caller chooses CONTINUE: the request goes out without the option."
  (cerror "Send the request without this option."
          'hp:unsupported-operation :operation operation :message why))

(defun check-options (client request blocking)
  "REFUSE each option of CLIENT and REQUEST that a browser does not leave to a script. With
BLOCKING, also those that only fetch can honour."
  (let ((defaults (hp:http-client-defaults client))
        (timeout (hp:effective-timeout request client)))
    (loop for (operation refused-p why)
            in `((:verify ,(not (eq t (hp:http-client-verify client)))
                  "the browser checks TLS certificates itself")
                 (:proxy ,(or (hp:http-request-proxy request) (hp:http-client-proxy client))
                  "the browser uses the proxy of its own settings")
                 (:pool ,(not (eq t (hp:http-client-pool client)))
                  "the browser keeps the connections")
                 (:max-redirects ,(/= +browser-redirects+
                                      (or (hp:http-request-max-redirects request)
                                          (hp:http-client-max-redirects client)
                                          +browser-redirects+))
                  ,(format nil "the browser follows up to ~D redirects and shows only the last response"
                           +browser-redirects+))
                 (:cookies ,(or (hp:http-request-cookies request)
                                (let ((jar (hp:http-client-cookie-jar client)))
                                  (and jar (cl-cookie:cookie-jar-cookies jar))))
                  "the browser keeps the cookies and sends them itself")
                 (:accept-encoding ,(not (member (hp:http-request-accept-encoding request)
                                                 '(:default t)))
                  "the browser chooses the content codings")
                 (:decompress ,(not (hp:http-request-decompress request))
                  "the browser decodes the body before a script sees it")
                 (:max-interim-responses ,(getf defaults :max-interim-responses)
                  "the browser does not show 1xx responses")
                 (:max-content-codings ,(getf defaults :max-content-codings)
                  "the browser decodes the body before a script sees it")
                 (:connect-timeout ,(hp:timeout-connect timeout)
                  "the browser does not say when it is connected; use :total")
                 ,@(if blocking
                       `((:read-timeout ,(hp:timeout-read timeout)
                          "a synchronous request has a total timeout only; use :total, or send-async")
                         (:want-stream ,(hp:http-request-want-stream request)
                          "a synchronous request returns the whole body; use send-async. CONTINUE reads it all and returns a stream over it")
                         (:credentials ,(eq :omit (credentials request))
                          "a synchronous request cannot leave out the credentials; use send-async"))
                       `((:retry ,(let ((retry (hp:effective-retry request client)))
                                    (and retry (plusp (hp:retry-total retry))))
                          "send-async makes one attempt"))))
          when refused-p
            do (refuse operation why))))

(defun credentials (request)
  "When cookies and HTTP authentication of the browser go along: the :CREDENTIALS of the
request's :EXTRAS."
  (let ((credentials (getf (hp:http-request-extras request) :credentials :same-origin)))
    (check-type credentials (member :same-origin :include :omit))
    credentials))

(deftype cache-mode ()
  "How a request uses the browser's HTTP cache (Fetch standard, request cache mode).
\"only-if-cached\" is not here: the browser allows it for a kind of request we never make."
  '(member :default :no-store :no-cache :reload :force-cache))

(defun cache-mode-message (mode)
  (format nil "~S is not a cache mode: :default, :no-store, :no-cache, :reload or :force-cache"
          mode))

(defun cache-mode (request default blocking)
  "The cache mode of REQUEST: the :CACHE of its :EXTRAS, or DEFAULT, that of the backend.
REFUSE one that is none and, with BLOCKING, any but :DEFAULT."
  (let ((mode (getf (hp:http-request-extras request) :cache default)))
    (unless (typep mode 'cache-mode)
      (refuse :cache (cache-mode-message mode))
      (setf mode default))
    (when (and blocking (not (eq mode :default)))
      (refuse :cache "a synchronous request has no cache mode; use send-async")
      (setf mode :default))
    mode))

(defun request-body (method request)
  "The body of REQUEST as octets or NIL, and the headers that describe it."
  (when (hp:http-body-pipe-p (hp:http-request-content request))
    (error 'hp:unsupported-operation
           :operation :stream-body
           :message "a body that is written while it is sent needs a second thread"))
  (multiple-value-bind (content headers) (hp:prepare-request-body request)
    (let ((octets (if (streamp content)
                      (with-open-stream (stream content) (hp:slurp-octets stream))
                      content)))
      (cond ((and octets (member method '("GET" "HEAD") :test #'string=))
             (refuse :content (format nil "the browser sends no body with ~A" method))
             (values nil '()))
            (t (values octets headers))))))

(defun default-user-agent-p (header)
  "True for the User-Agent that http-protocol adds to a request that names none. The browser
sends its own; this one would only make a request to another origin need permission."
  (and (string-equal (car header) "user-agent")
       (equal (cdr header) hp:*default-user-agent*)))

(defun request-headers (client request body-headers)
  "The headers that go out, a list of (name . value), names in lower case."
  (let* ((headers (loop for (name . value)
                          in (hp:inject-auth-range-headers
                              (hp:merge-headers (hp:merge-headers (hp:http-client-headers client)
                                                                  (hp:http-request-headers request))
                                                body-headers)
                              :auth (hp:effective-auth client request)
                              :range (hp:http-request-range request))
                        collect (cons (string-downcase name) value)))
         (headers (remove-if #'default-user-agent-p headers))
         (refused (and headers
                       (call-browser client "http.refusedHeaders"
                                     (object "headers" (json-headers headers))))))
    (map nil (lambda (name)
               (refuse :headers (format nil "the browser does not let a script set ~A" name)))
         refused)
    (remove-if (lambda (header) (find (car header) refused :test #'string=)) headers)))

(defun json-headers (headers)
  (map 'vector (lambda (header) (vector (car header) (cdr header))) headers))

(defun milliseconds (seconds)
  (if seconds (max 1 (round (* 1000 seconds))) :null))

(defun browser-request (client request &key blocking (cache :default))
  "REQUEST as js/http-fetch.js takes it, and its body: a list of one octet vector, or NIL.
CACHE is the cache mode of the backend."
  (let ((method (string-upcase (hp:http-request-method request)))
        (timeout (hp:effective-timeout request client))
        (stream (and (not blocking) (hp:http-request-want-stream request))))
    (when (member method '("CONNECT" "TRACE" "TRACK") :test #'string=)
      (error 'hp:unsupported-operation
             :operation :method
             :message (format nil "the browser does not let a script send ~A" method)))
    (check-options client request blocking)
    (setf cache (cache-mode request cache blocking))
    (multiple-value-bind (octets body-headers) (request-body method request)
      (values (object "method" method
                      "url" (hp:http-request-url request)
                      "headers" (json-headers (request-headers client request body-headers))
                      "credentials" (string-downcase (credentials request))
                      "cache" (string-downcase cache)
                      "timeoutMs" (milliseconds (hp:timeout-total timeout))
                      "readTimeoutMs" (milliseconds (hp:timeout-read timeout))
                      "maxBody" (or (and (not stream)
                                         (hp:client-response-limit client :max-response-body-octets))
                                    :null)
                      "stream" (and stream t))
              (and octets (list octets))))))
