(in-package #:http-backend-fetch/tests)

;;; What the browser does not leave to a script is refused, never dropped.

(defun refusals (thunk)
  "Call THUNK, choosing CONTINUE at each refusal. Return the refused operations."
  (let ((refused '()))
    (handler-bind ((hp:unsupported-operation
                     (lambda (condition)
                       (push (hp:unsupported-operation-operation condition) refused)
                       (continue condition))))
      (funcall thunk))
    (nreverse refused)))

(deftest-parametrize a-request-option-is-refused
    ((operation options)
     (:proxy '(:proxy "http://proxy:8080"))
     (:max-redirects '(:max-redirects 0))
     (:max-redirects '(:max-redirects 5))
     (:cookies '(:cookies (("a" . "1"))))
     (:accept-encoding '(:accept-encoding nil))
     (:accept-encoding '(:accept-encoding "gzip"))
     (:decompress '(:decompress nil))
     (:connect-timeout '(:timeout (:connect 1 :total 5)))
     (:read-timeout '(:timeout (:read 1 :total 5)))
     (:want-stream '(:want-stream t))
     (:credentials '(:extras (:credentials :omit)))
     (:content '(:content "body")))
  (with-browser ()
    (testing "unhandled: an error, and nothing is sent"
      (ok (signals (apply #'send :get "http://a.example/" options) 'hp:unsupported-operation))
      (ok (null (sent))))
    (testing "CONTINUE sends the request without it"
      (ok (equal (list operation)
                 (refusals (lambda () (apply #'send :get "http://a.example/" options)))))
      (ok (sent)))))

(deftest-parametrize a-client-option-is-refused
    ((operation options)
     (:verify '(:verify nil))
     (:proxy '(:proxy "http://proxy:8080"))
     (:pool '(:pool nil))
     (:max-redirects '(:max-redirects 5))
     (:max-interim-responses '(:defaults (:max-interim-responses 3)))
     (:max-content-codings '(:defaults (:max-content-codings 3))))
  (with-browser ()
    (setf *client* (apply #'hp:make-http-client *backend* options))
    (ok (equal (list operation) (refusals (lambda () (send :get "http://a.example/")))))
    (ok (sent))))

(deftest a-cookie-in-the-jar-is-refused
  (with-browser ()
    (hp:merge-response-cookies (hp:http-client-cookie-jar *client*) "http://a.example/"
                               '(("set-cookie" . "a=1")))
    (ok (equal '(:cookies) (refusals (lambda () (send :get "http://a.example/")))))))

(deftest a-header-the-browser-keeps-is-refused
  (with-browser (:refused '("host" "cookie"))
    (flet ((run () (send :get "http://a.example/"
                         :headers '(("Host" . "b") ("Cookie" . "a=1") ("X-A" . "1")))))
      (ok (signals (run) 'hp:unsupported-operation))
      (ok (null (sent)))
      (ok (equal '(:headers :headers) (refusals #'run)))
      (ok (equal '(("x-a" . "1")) (sent-headers))))))

(deftest what-cannot-go-out-at-all
  (with-browser ()
    (ok (signals (send :trace "http://a.example/") 'hp:unsupported-operation))
    (ok (signals (send :connect "http://a.example/") 'hp:unsupported-operation))
    (ok (signals (send :post "http://a.example/" :content (hp:make-http-body-pipe))
                 'hp:unsupported-operation))
    (ok (signals (send :get "http://a.example/" :http-version :http/2)
                 'hp:http-version-not-available))
    (ok (signals (send :get "http://a.example/" :http-version :http/1.1)
                 'hp:http-version-not-available))
    (ok (null (sent)))))

(deftest want-stream-continued-is-a-stream-over-the-whole-body
  (with-browser (:send (constantly (answer 200 "abc")))
    (let ((response (handler-bind ((hp:unsupported-operation #'continue))
                      (send :get "http://a.example/" :want-stream t))))
      (ok (equalp (utf-8 "abc") (hp:slurp-octets (hp:response-body response)))))))

(deftest credentials
  (with-browser ()
    (send :get "http://a.example/" :extras '(:credentials :include))
    (ok (equal "include" (gethash "credentials" (sent))))))

(deftest no-proxy-lookup
  (with-browser ()
    (let ((hp:*default-proxy-config* nil))
      (send :get "http://a.example/")
      (ok (null hp:*default-proxy-config*) "the system's proxy settings were not looked for"))))
