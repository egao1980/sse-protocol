(in-package #:sse-protocol)

(define-condition sse-error (error)
  ((message :initarg :message :reader sse-error-message :initform nil))
  (:report (lambda (c s)
             (format s "sse error~@[: ~a~]" (sse-error-message c)))))

(define-condition sse-decode-error (sse-error) ()
  (:documentation "The event stream could not be parsed."))

(define-condition sse-limit-error (sse-error)
  ((limit :initarg :limit :reader sse-limit-error-limit :initform nil
          :documentation ":MAX-LINE-LENGTH, :MAX-EVENT-SIZE or :MAX-DATA-SIZE.")
   (value :initarg :value :reader sse-limit-error-value :initform nil
          :documentation "The limit in force."))
  (:documentation "Input exceeds a reader limit (see *SSE-MAX-LINE-LENGTH*,
*SSE-MAX-EVENT-SIZE* and *SSE-MAX-DATA-SIZE*)."))

(define-condition sse-parse-limit-error (sse-decode-error sse-limit-error) ()
  (:documentation "READ-SSE-EVENT met a line, event or data buffer past its
limit. An SSE-DECODE-ERROR and an SSE-LIMIT-ERROR. The SKIP-EVENT restart
discards the rest of the event and reads the next one."))
