(in-package #:sse-protocol/tests)

(deftest object-stream-roundtrip
  (let ((raw (with-output-to-string (out)
               (let ((s (sse-protocol:make-sse-output-stream out)))
                 (io-protocol:write-object s (ev :id "1" :data "hello"))
                 (io-protocol:write-object s "plain")))))
    (with-input-from-string (in raw)
      (let ((s (sse-protocol:make-sse-input-stream in)))
        (let ((a (io-protocol:read-object s))
              (b (io-protocol:read-object s))
              (c (io-protocol:read-object s)))
          (ok (sse-protocol:sse-event-p a))
          (ok (equal "hello" (sse-protocol:sse-event-data a)))
          (ok (equal "plain" (sse-protocol:sse-event-data b)))
          (ok (eq :eof c)))))))

(deftest object-stream-from-reader
  (let* ((wire (wire :id "7" :data "x"))
         (reader (sse-protocol:make-sse-reader (make-string-input-stream wire)))
         (s (sse-protocol:make-sse-input-stream reader))
         (ev (io-protocol:read-object s)))
    (ok (equal "x" (sse-protocol:sse-event-data ev)))
    (ok (equal "7" (sse-protocol:sse-reader-last-event-id reader)))
    (ok (eq :eof (io-protocol:read-object s)))))

(deftest object-stream-not-prin1
  (let ((raw (with-output-to-string (out)
               (io-protocol:write-object
                (sse-protocol:make-sse-output-stream out)
                (ev :data "hi")))))
    (ok (search "data: hi" raw))
    (ok (not (search "SSE-EVENT" raw)))))

;;; #14: a connection source stays the read and close target.

(defclass %replacing-connection (sse-protocol:sse-connection)
  ((next :initarg :next :accessor %replacing-next)))

(defmethod sse-protocol:sse-connection-read-event
    ((c %replacing-connection) &key include-empty include-keepalives)
  ;; Like sse-backend-http reconnect: on EOF swap in a fresh reader.
  (or (call-next-method)
      (let ((next (%replacing-next c)))
        (when next
          (setf (%replacing-next c) nil
                (sse-protocol:sse-connection-reader c) next)
          (sse-protocol:read-sse-event next
                                       :include-empty include-empty
                                       :include-keepalives include-keepalives)))))

(defun %string-reader (string)
  (sse-protocol:make-sse-reader (make-string-input-stream string)))

(deftest object-stream-connection-reconnects
  (let* ((conn (make-instance '%replacing-connection
                              :url "http://example/sse"
                              :reader (%string-reader (wire :data "first"))
                              :next (%string-reader (wire :data "second"))))
         (s (sse-protocol:make-sse-input-stream conn)))
    (ok (equal "first" (sse-protocol:sse-event-data (io-protocol:read-object s))))
    (ok (equal "second" (sse-protocol:sse-event-data (io-protocol:read-object s))))
    (ok (eq :eof (io-protocol:read-object s)))
    (ok (eq (sse-protocol:sse-reader-stream (sse-protocol:sse-connection-reader conn))
            (io-protocol:underlying-stream s)))))

(deftest object-stream-connection-close
  (let* ((calls 0)
         (conn (make-instance 'sse-protocol:sse-connection
                              :url "http://example/sse"
                              :reader (%string-reader (wire :data "x"))
                              :close (lambda (&key abort)
                                       (declare (ignore abort))
                                       (incf calls))))
         (s (sse-protocol:make-sse-input-stream conn)))
    (close s)
    (close s)
    (ok (= 1 calls))
    (ok (not (open-stream-p (sse-protocol:sse-reader-stream
                             (sse-protocol:sse-connection-reader conn)))))))

(deftest object-stream-connection-include-keepalives
  (let* ((conn (make-instance 'sse-protocol:sse-connection
                              :url "http://example/sse"
                              :reader (%string-reader
                                       (concatenate 'string
                                                    (wire :comment "ping")
                                                    (wire :data "x")))))
         (s (sse-protocol:make-sse-input-stream conn :include-keepalives t)))
    (ok (sse-protocol:sse-keepalive-p (io-protocol:read-object s)))
    (ok (equal "x" (sse-protocol:sse-event-data (io-protocol:read-object s))))))
