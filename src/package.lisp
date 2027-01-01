(defpackage #:http-backend-fetch
  (:use #:cl)
  (:local-nicknames (#:hp #:http-protocol)
                    (#:bridge #:js-bridge-protocol)
                    (#:event #:event-protocol)
                    (#:gray #:trivial-gray-streams))
  (:export #:fetch-backend
           #:make-fetch-backend
           #:fetch-backend-cache))
