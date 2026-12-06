(in-package #:sse-protocol)

;;; High-level SSE as io-protocol object streams.
;;; Independent of keepalives: this only maps sse-event ↔ framing.

(defclass sse-object-input-stream (io-protocol:object-input-stream)
  ((source :initarg :source :reader sse-input-source
           :documentation "SSE-READER or SSE-CONNECTION: the read and close target.")
   (include-empty :initarg :include-empty :initform nil)
   (include-keepalives :initarg :include-keepalives :initform nil)
   (closed :initform nil :accessor %sse-input-closed-p)))

(defun sse-input-reader (stream)
  "Current SSE-READER behind STREAM (a connection may swap it on reconnect)."
  (let ((src (sse-input-source stream)))
    (if (typep src 'sse-connection)
        (sse-connection-reader src)
        src)))

(defclass sse-object-output-stream (io-protocol:object-output-stream)
  ())

(defun %coerce-sse-event (object)
  (etypecase object
    (sse-event object)
    (string (make-sse-event :data object))))

(defun make-sse-input-stream (source &key last-event-id include-empty include-keepalives)
  "Wrap SOURCE (stream, sse-reader, or sse-connection) as an object-input-stream.
   READ-OBJECT → SSE-EVENT or :EOF. A connection stays the read target
   (READ-SSE-EVENT, so backend reconnect applies) and the close target
   (CLOSE-SSE). LAST-EVENT-ID seeds a reader made for a bare stream."
  (let ((src (etypecase source
               ((or sse-connection sse-reader) source)
               (stream (make-sse-reader source
                                        :last-event-id last-event-id
                                        :include-empty include-empty
                                        :include-keepalives include-keepalives)))))
    (make-instance 'sse-object-input-stream
                   :source src
                   :include-empty include-empty
                   :include-keepalives include-keepalives)))

(defun make-sse-output-stream (underlying)
  "Wrap UNDERLYING as an object-output-stream. WRITE-OBJECT takes an SSE-EVENT or string."
  (make-instance 'sse-object-output-stream :underlying underlying))

(defmethod io-protocol:underlying-stream ((s sse-object-input-stream))
  (let ((reader (sse-input-reader s)))
    (and reader (sse-reader-stream reader))))

(defmethod io-protocol:read-object ((s sse-object-input-stream) &key)
  (or (read-sse-event (sse-input-source s)
                      :include-empty (slot-value s 'include-empty)
                      :include-keepalives (slot-value s 'include-keepalives))
      :eof))

(defmethod close ((s sse-object-input-stream) &key abort)
  "Close the source once: CLOSE-SSE for a connection, else its reader."
  (unless (%sse-input-closed-p s)
    (setf (%sse-input-closed-p s) t)
    (let ((src (sse-input-source s)))
      (if (typep src 'sse-connection)
          (close-sse src :abort abort)
          (close-sse-reader src :abort abort))))
  t)

(defmethod io-protocol:write-object ((s sse-object-output-stream) object &key)
  (write-sse-event (io-protocol:underlying-stream s) (%coerce-sse-event object) :flush t)
  object)
