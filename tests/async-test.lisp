(in-package #:http-backend-fetch/tests)

;;; SEND-ASYNC: http.fetch, whose results are later messages.

(defvar *got* nil "What the callbacks got, newest first.")

(defun start (&rest options)
  "SEND-ASYNC a GET with callbacks that push to *GOT*."
  (setf *got* '())
  (hp:send-async *backend* *client* (apply #'request :get "http://a.example/" options)
                 :callback (lambda (response) (push response *got*))
                 :error-callback (lambda (condition) (push condition *got*))))

(defun start-stream (&rest options)
  "Start a streamed request whose response has begun. Return the handle and the body."
  (let ((handle (apply #'start :want-stream t options)))
    (emit (answer 200 nil) :more t)
    (values handle (hp:response-body (first *got*)))))

(defun canceled-in-the-browser-p ()
  (null (bridge:pending-calls)))

(defun read-text (stream length)
  (let* ((buffer (make-array length :element-type '(unsigned-byte 8)))
         (end (read-sequence buffer stream)))
    (encoding-protocol:decode (subseq buffer 0 end) :encoding :utf-8)))

(deftest the-response-comes-later
  (with-browser ()
    (start)
    (ok (null *got*))
    (ok (null (gethash "stream" (sent "http.fetch"))))
    (emit (answer 200 "hello" "x-a" "1"))
    (ok (= 1 (length *got*)))
    (ok (equalp (utf-8 "hello") (hp:response-body (first *got*))))
    (ok (equal "1" (hp:response-header (first *got*) "x-a")))))

(deftest-parametrize a-binary-body-both-ways-later
    ((native) :ids ("native" "base64")
     (t)
     (nil))
  (with-browser (:native native)
    (let ((got nil))
      (hp:send-async *backend* *client* (request :post "http://a.example/" :content (octets 1 200))
                     :callback (lambda (response) (setf got response)))
      (ok (equalp (list (octets 1 200)) *sent-octets*))
      (emit (answer 200 (octets 3 128)))
      (ok (equalp (octets 3 128) (hp:response-body got))))
    (testing "no body at all"
      (start)
      (emit (answer 204 nil))
      (ok (equalp (octets) (hp:response-body (first *got*)))))))

(deftest options-of-an-asynchronous-request
  (with-browser ()
    (start :timeout '(:read 2) :extras '(:credentials :omit))
    (ok (= 2000 (gethash "readTimeoutMs" (sent "http.fetch"))))
    (ok (eq :null (gethash "timeoutMs" (sent "http.fetch"))))
    (ok (equal "omit" (gethash "credentials" (sent "http.fetch"))))
    (ok (equal '(:retry) (refusals (lambda () (start :retry 2)))))
    (ok (signals (start :proxy "http://p:1") 'hp:unsupported-operation))))

(deftest a-failure-goes-to-the-error-callback
  (with-browser ()
    (start)
    (emit nil :error "boom")
    (ok (typep (first *got*) 'hp:http-error))
    (ok (search "boom" (princ-to-string (first *got*))))
    (ok (= 1 (length *got*)))))

(deftest a-response-over-a-limit-goes-to-the-error-callback
  (with-browser ()
    (setf (hp:http-client-defaults *client*) '(:max-response-header-octets 10))
    (start)
    (emit (answer 200 "hello" "x-a" "a long value"))
    (ok (typep (first *got*) 'hp:http-response-too-large))
    (ok (= 1 (length *got*)))))

(deftest a-stream
  (with-browser ()
    (multiple-value-bind (handle body) (start-stream)
      (declare (ignore handle))
      (ok (gethash "stream" (sent "http.fetch")))
      (ok (not (listen body)))
      (emit (object "body" "one ") :more t)
      (ok (listen body))
      (ok (equal "one " (read-text body 4)))
      (emit (object "body" "two") :more t)
      (emit (object "end" t))
      (ok (equal "two" (read-text body 100)))
      (ok (eq :eof (read-byte body nil :eof))))))

(deftest a-stream-tells-of-each-chunk
  (with-browser ()
    (multiple-value-bind (handle body) (start-stream)
      (declare (ignore handle))
      (let ((buffer (make-array 100 :element-type '(unsigned-byte 8)))
            (chunks '()))
        (setf (hp:body-pipe-on-data body)
              (lambda ()
                (loop while (listen body)
                      for end = (hp:stream-read-available body buffer)
                      until (zerop end)
                      do (push (encoding-protocol:decode (subseq buffer 0 end) :encoding :utf-8)
                               chunks))))
        (emit (object "body" "one") :more t)
        (emit (object "body" "two") :more t)
        (emit (object "end" t))
        (ok (equal '("two" "one") chunks))
        (ok (hp:http-body-pipe-eof-p body))))))

(deftest a-read-does-not-wait
  (with-browser ()
    (multiple-value-bind (handle body) (start-stream)
      (declare (ignore handle))
      (ok (signals (read-byte body) 'hp:unsupported-operation))
      (ok (signals (read-text body 1) 'hp:unsupported-operation))
      (ok (signals (hp:stream-read-available body (make-array 1 :element-type '(unsigned-byte 8)))
                   'hp:unsupported-operation)))))

(deftest a-stream-that-breaks
  (with-browser ()
    (multiple-value-bind (handle body) (start-stream)
      (declare (ignore handle))
      (let ((woken 0))
        (setf (hp:body-pipe-on-data body) (lambda () (incf woken)))
        (emit (object "body" "ab") :more t)
        (emit nil :error "gone")
        (ok (= 2 woken)))
      (ok (equal "ab" (read-text body 2)) "what came before the failure is there")
      (ok (listen body))
      (ok (signals (read-byte body) 'hp:http-error))
      (ok (not (hp:http-body-pipe-eof-p body)) "it did not reach its end")
      (ok (= 1 (length *got*)) "the error callback is for a request without a response"))))

(deftest cancel
  (with-browser ()
    (testing "before the response: no callback runs"
      (let ((handle (start)))
        (hp:cancel-request *backend* handle)
        (ok (canceled-in-the-browser-p))
        (emit (answer 200 "late"))
        (ok (null *got*))
        (ok (eq handle (hp:cancel-request *backend* handle)) "again: nothing")))
    (testing "while the body streams: the reader gets http-canceled"
      (multiple-value-bind (handle body) (start-stream)
        (hp:cancel-request *backend* handle)
        (ok (canceled-in-the-browser-p))
        (ok (signals (read-byte body) 'hp:http-canceled))))
    (testing "closing the body"
      (let ((body (nth-value 1 (start-stream))))
        (close body)
        (ok (canceled-in-the-browser-p))))))

(deftest cancel-tokens
  (with-browser ()
    (let ((token (event:make-cancel-token)))
      (start :token token)
      (event:request-cancel token)
      (ok (canceled-in-the-browser-p))
      (ok (typep (first *got*) 'event:event-canceled))
      (testing "a canceled one sends nothing"
        (let ((calls (length (bridge:loopback-calls *bridge*))))
          (start :token token)
          (ok (typep (first *got*) 'event:event-canceled))
          (ok (= calls (length (bridge:loopback-calls *bridge*)))))))
    (testing "after the end it has no effect"
      (let ((token (event:make-cancel-token)))
        (start :token token)
        (emit (answer 200 "ok"))
        (event:request-cancel token)
        (ok (= 1 (length *got*)))))))
