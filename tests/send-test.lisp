(in-package #:http-backend-fetch/tests)

;;; SEND: one synchronous call of http.send.

(deftest a-response
  (with-browser (:send (constantly (answer 201 "hé" "Content-Type" "text/plain" "X-A" "1")))
    (let ((response (send :get "http://a.example/x")))
      (ok (= 201 (hp:response-status response)))
      (ok (equalp (utf-8 "hé") (hp:response-body response)))
      (ok (typep (hp:response-body response) '(vector (unsigned-byte 8))))
      (ok (equal "1" (hp:response-header response "x-a")))
      (ok (equal "text/plain" (hp:response-header response :content-type)))
      (ok (equal "http://a.example/final" (hp:response-url response)))
      (ok (null (hp:response-http-version response))))))

(deftest what-the-browser-gets
  (with-browser ()
    (send :post "http://a.example/x" :params '(("q" . "a b")) :content (octets 0 255 10)
          :headers '(("X-A" . "1")) :timeout 2.5)
    (let ((args (sent)))
      (ok (equal "POST" (gethash "method" args)))
      (ok (search "http://a.example/x?q=a" (gethash "url" args)))
      (ok (equalp (list (octets 0 255 10)) *sent-octets*))
      (ok (equal "same-origin" (gethash "credentials" args)))
      (ok (= 2500 (gethash "timeoutMs" args)))
      (ok (equal '(("x-a" . "1")) (sent-headers))))
    (send :get "http://a.example/x")
    (ok (null *sent-octets*))
    (ok (= 30000 (gethash "timeoutMs" (sent))) "http-protocol's default")
    (send :post "http://a.example/x" :content (octets))
    (ok (equalp (list (octets)) *sent-octets*) "an empty body is a body")))

(deftest-parametrize a-binary-body-both-ways
    ((native) :ids ("native" "base64")
     (t)
     (nil))
  (with-browser (:native native :send (constantly (answer 200 (octets 0 255 10))))
    (let ((response (send :post "http://a.example/" :content (octets 255 0))))
      (ok (equalp (octets 0 255 10) (hp:response-body response)))
      (ok (equalp (list (octets 255 0)) *sent-octets*)))))

(deftest an-empty-body
  (dolist (sent (list "" nil))
    (with-browser (:send (constantly (answer 204 sent)))
      (let ((body (hp:response-body (send :delete "http://a.example/"))))
        (ok (equalp (octets) body))
        (ok (typep body '(vector (unsigned-byte 8))))))))

(deftest bodies-of-the-protocol
  (with-browser ()
    (flet ((body () (first *sent-octets*))
           (content-type () (cdr (assoc "content-type" (sent-headers) :test #'string=))))
      (send :post "http://a.example/" :form-data '(("a" . "1")))
      (ok (equalp (utf-8 "a=1") (body)))
      (ok (equal "application/x-www-form-urlencoded" (content-type)))
      (send :post "http://a.example/" :files `(("f" . ,(hp:make-http-file (octets 1 2) :filename "x"))))
      (ok (search "multipart/form-data; boundary=" (content-type)))
      (ok (search (octets 1 2) (body)))
      (send :put "http://a.example/" :content (hp:make-octet-input-stream (octets 7 8 9)))
      (ok (equalp (octets 7 8 9) (body)) "a stream is read to its end"))))

(deftest headers
  (with-browser ()
    (setf (hp:http-client-headers *client*) '(("X-A" . "client") ("X-B" . "client")))
    (send :get "http://a.example/" :headers '(("x-a" . "request") ("x-b" . nil))
                                   :auth '(:bearer "t") :range '(0 9))
    (ok (equal '(("authorization" . "Bearer t") ("range" . "bytes=0-9") ("x-a" . "request"))
               (sort (sent-headers) #'string< :key #'car)))
    (testing "the default User-Agent is the browser's own, a chosen one goes out"
      (send :get "http://a.example/" :headers '(("User-Agent" . "mine/1")))
      (ok (equal "mine/1" (cdr (assoc "user-agent" (sent-headers) :test #'string=)))))))

(deftest a-decoded-body-has-no-content-encoding
  (with-browser (:send (constantly (answer 200 "decoded" "content-encoding" "gzip"
                                           "content-length" "27" "etag" "e")))
    (let ((response (send :get "http://a.example/")))
      (ok (null (hp:response-header response "content-encoding")))
      (ok (null (hp:response-header response "content-length")))
      (ok (equal "e" (hp:response-header response "etag"))))))

(deftest-parametrize a-failure-is-a-condition-of-the-protocol
    ((name type)
     ('|NetworkError| 'hp:http-connection-error)
     ('|IncompleteResponse| 'hp:http-incomplete-response)
     ('|TimeoutError| 'hp:http-timeout-error)
     ('|ResponseTooLarge| 'hp:http-response-too-large)
     ('|SyntaxError| 'hp:http-protocol-error))
  (with-browser (:send (lambda (args) (declare (ignore args)) (error name :message "why")))
    (let ((condition (handler-case (send :get "http://a.example/")
                       (error (condition) condition))))
      (ok (eq type (type-of condition)))
      (ok (search "why" (princ-to-string condition))))))

(deftest a-missing-file-says-so
  (bridge:with-js-bridge ((bridge:make-loopback-bridge))
    (let ((backend (fetch:make-fetch-backend)))
      (ok (signals (hp:send backend (hp:make-http-client backend)
                            (request :get "http://a.example/"))
                   'bridge:js-function-missing)))))

(deftest response-limits
  (with-browser (:send (constantly (answer 200 "ok" "x-long" (make-string 100 :initial-element #\a))))
    (setf (hp:http-client-defaults *client*)
          '(:max-response-header-octets 50 :max-response-body-octets 1000))
    (let ((condition (handler-case (send :get "http://a.example/") (error (condition) condition))))
      (ok (typep condition 'hp:http-response-too-large))
      (ok (eq :max-response-header-octets (hp:http-response-too-large-limit-name condition)))
      (ok (= 1000 (gethash "maxBody" (sent)))))))

(deftest retries
  (let ((statuses (list 503 200)))
    (with-browser (:send (lambda (args) (declare (ignore args)) (answer (pop statuses) "")))
      (ok (= 200 (hp:response-status
                  (send :get "http://a.example/"
                        :retry (hp:make-http-retry :total 2 :backoff-factor 0)))))
      (ok (null statuses)))))

(deftest a-canceled-token-sends-nothing
  (with-browser ()
    (let ((token (event:make-cancel-token)))
      (event:request-cancel token)
      (ok (signals (send :get "http://a.example/" :token token) 'event:event-canceled))
      (ok (null (sent))))))

(deftest the-facade-takes-the-backend
  (with-browser (:send (constantly (answer 404 "no")))
    (hp:with-http-backend (*backend*)
      (ok (= 404 (hp:response-status (http:get "http://a.example/"))))
      (ok (signals (http:get "http://a.example/" :raise-for-status t) 'hp:http-client-error)))))

(deftest the-javascript-module
  (let ((module (bridge:find-js-module "http-fetch")))
    (ok (probe-file (bridge:js-module-pathname module)))
    (with-browser ()
      (ok (null (bridge:missing-js-functions))))))
