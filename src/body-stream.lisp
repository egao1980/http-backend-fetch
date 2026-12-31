(in-package #:http-backend-fetch)

;;; The body of a streamed response. It is http-protocol's pipe, written by later messages
;;; of the browser. There is one thread, so a read cannot wait for one: it signals where the
;;; pipe would wait.

(defclass fetch-body-stream (hp:http-body-pipe)
  ((on-close :initarg :on-close :reader body-on-close
             :documentation "Called when the reader closes the stream.")
   (failure :initform nil :accessor body-failure
            :documentation "The condition that ended the body before its end, or NIL.")))

(defun fail-body (stream failure)
  "End STREAM with FAILURE, which a read signals after the octets that came before it."
  (setf (body-failure stream) failure)
  (let ((on-data (hp:body-pipe-on-data stream)))
    (when on-data (funcall on-data))))

(defun check-readable (stream)
  "Return when a read of STREAM can go on: there are octets, or it is at its end."
  (unless (hp:http-body-pipe-listen stream)
    (error (or (body-failure stream)
               (make-condition 'hp:unsupported-operation
                               :operation 'read
                               :message "the next part of the body comes in a later message, and a read cannot wait for it. Ask LISTEN first, and set (http-protocol:body-pipe-on-data stream) to hear of it")))))

(defmethod gray:stream-listen ((stream fetch-body-stream))
  "True when a read returns octets, the end, or a failure."
  (or (and (body-failure stream) t) (call-next-method)))

(defmethod gray:stream-read-byte :before ((stream fetch-body-stream))
  (check-readable stream))

(defmethod gray:stream-read-sequence ((stream fetch-body-stream) sequence start end &key)
  (loop with position = start
        while (< position end)
        do (check-readable stream)
           (when (hp:http-body-pipe-eof-p stream) (return position))
           (setf position (hp:http-body-pipe-read-available stream sequence position end))
        finally (return position)))

(defmethod close :after ((stream fetch-body-stream) &key abort)
  (declare (ignore abort))
  (funcall (body-on-close stream)))
