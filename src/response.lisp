(in-package #:http-backend-fetch)

;;; What comes back: a response, or a failure as a condition of http-protocol.

(defun failure-condition (failure client)
  "The HTTP-ERROR for FAILURE, a JS-CALL-ERROR of js/http-fetch.js. A missing JavaScript
function stays what it is: the file was not loaded."
  (let ((name (bridge:js-call-error-name failure))
        (message (bridge:js-call-error-message failure)))
    (flet ((named-p (candidate) (string= name candidate)))
      (cond ((typep failure 'bridge:js-function-missing) failure)
            ((named-p "TimeoutError")
             (make-condition 'hp:http-timeout-error :message message))
            ((named-p "NetworkError")
             (make-condition 'hp:http-connection-error :message message))
            ((named-p "IncompleteResponse")
             (make-condition 'hp:http-incomplete-response :message message))
            ((named-p "ResponseTooLarge")
             (make-condition 'hp:http-response-too-large
                             :limit-name :max-response-body-octets
                             :limit (hp:client-response-limit client :max-response-body-octets)
                             :detail message))
            (t (make-condition 'hp:http-protocol-error
                               :message (format nil "~A: ~A" name message)))))))

(defun call-browser (client name payload)
  "JS-CALL, with a failure signalled as FAILURE-CONDITION."
  (handler-case (bridge:js-call name payload)
    (bridge:js-call-error (failure) (error (failure-condition failure client)))))

(defun decode-body (body)
  "The octets of BODY, a body as js/http-fetch.js sends it."
  (let ((text (gethash "text" body)))
    (if text
        (encoding-protocol:encode-to-octets text :encoding :utf-8)
        (encoding-protocol:decode (gethash "base64" body) :encoding :base64))))

(defun response-header-table (headers client)
  "HEADERS, an array of [name, value], as the table of an HTTP-RESPONSE. The browser has
decoded the body, so a Content-Encoding and the length of what it encoded are left out."
  (let ((table (make-hash-table :test 'equal))
        (limit (hp:client-response-limit client :max-response-header-octets))
        (octets 0))
    (loop for header across headers
          for name = (string-downcase (aref header 0))
          for value = (aref header 1)
          do (incf octets (+ (length name) (length value) 4)) ; colon, space, CR LF
             (setf (gethash name table) value))
    (when (and limit (> octets limit))
      (error 'hp:http-response-too-large
             :limit-name :max-response-header-octets :limit limit
             :detail (format nil "a header block of ~D octets" octets)))
    (when (remhash "content-encoding" table)
      (remhash "content-length" table))
    table))

(defun make-response (head body client request)
  "The HTTP-RESPONSE for HEAD, a response as js/http-fetch.js sends it, with BODY."
  (make-instance 'hp:http-response
                 :status (gethash "status" head)
                 :headers (response-header-table (gethash "headers" head) client)
                 :body body
                 :url (gethash "url" head)
                 :request request))
