(in-package #:sse-protocol/tests)

(deftest keepalive-comment-shape
  (let ((ev (sse-protocol:make-sse-keepalive-event :style :comment :payload "ping")))
    (ok (sse-protocol:sse-keepalive-p ev))
    (ok (equal (format nil ":ping~%~%") (sse-protocol:encode-sse-event ev)))))

(deftest keepalive-event-shape
  (let ((ev (sse-protocol:make-sse-keepalive-event :style :event :payload "ping")))
    (ok (sse-protocol:sse-keepalive-p ev))
    (ok (equal "ping" (sse-protocol:sse-event-type ev)))))

(deftest keepalive-not-application-ping
  (ok (not (sse-protocol:sse-keepalive-p
            (ev :event "ping" :data "ok"))))
  (ok (not (sse-protocol:sse-keepalive-p
            (ev :event "ready")))))

(deftest read-skips-keepalives
  (let* ((wire (concatenate 'string
                            (sse-protocol:encode-sse-event
                             (sse-protocol:make-sse-keepalive-event))
                            (wire :data "hi")))
         (evs (collect-string wire)))
    (ok (= 1 (length evs)))
    (ok (equal "hi" (sse-protocol:sse-event-data (first evs))))))

(deftest read-include-keepalives
  (let* ((wire (concatenate 'string
                            (sse-protocol:encode-sse-event
                             (sse-protocol:make-sse-keepalive-event))
                            (wire :data "hi")))
         (evs (sse-protocol:collect-sse-events
               (make-string-input-stream wire) :include-keepalives t)))
    (ok (= 2 (length evs)))
    (ok (sse-protocol:sse-keepalive-p (first evs)))))

(deftest write-sse-keepalive
  (let ((s (with-output-to-string (out)
             (sse-protocol:write-sse-keepalive out :style :comment :payload "ka"))))
    (ok (equal (format nil ":ka~%~%") s))))

(deftest maybe-write-after-interval
  (let ((out (make-string-output-stream)))
    (let ((ka (sse-protocol:make-sse-keepalive out :interval 0.01 :start nil)))
      (sleep 0.03)
      (ok (sse-protocol:maybe-write-sse-keepalive ka))
      (ok (search ":ping" (get-output-stream-string out))))))

(deftest keepalive-thread-emits
  (let ((out (make-string-output-stream))
        (ka nil))
    (unwind-protect
         (progn
           (setf ka (sse-protocol:make-sse-keepalive out :interval 0.05 :start t))
           (sleep 0.18)
           (sse-protocol:stop-sse-keepalive ka)
           (ok (search ":ping" (get-output-stream-string out))))
      (when ka (sse-protocol:stop-sse-keepalive ka)))))

;;; #24 (12): application writes and keepalives share one lock; the thread
;;; ends by itself when the stream fails.

(defclass %slow-sink (trivial-gray-streams:fundamental-character-output-stream)
  ((out :initform (make-string-output-stream) :reader %sink-out)
   (lock :initform (bt:make-lock "sink") :reader %sink-lock)))

(defmethod trivial-gray-streams:stream-write-char ((s %slow-sink) c)
  (bt:with-lock-held ((%sink-lock s)) (write-char c (%sink-out s)))
  c)

(defmethod trivial-gray-streams:stream-write-string ((s %slow-sink) string &optional (start 0) end)
  ;; One character at a time with a pause: a write that is not under the
  ;; keepalive lock gets a keepalive in the middle.
  (loop for i from start below (or end (length string))
        do (trivial-gray-streams:stream-write-char s (char string i))
           (when (char= (char string i) #\newline) (sleep 0.002)))
  string)

(defmethod trivial-gray-streams:stream-finish-output ((s %slow-sink)) nil)

(deftest write-with-keepalive-keeps-events-whole
  (let* ((sink (make-instance '%slow-sink))
         (ka (sse-protocol:make-sse-keepalive sink :interval 0.001 :start nil))
         (data (format nil "~{~a~^~%~}" (loop for i below 40 collect (format nil "line ~d" i))))
         (stop nil)
         (pinger (bt:make-thread
                  (lambda ()
                    (loop until stop
                          do (sse-protocol:maybe-write-sse-keepalive ka)
                             (sleep 0.001))))))
    (unwind-protect
         (dotimes (i 3)
           (sse-protocol:write-sse-event-with-keepalive ka (ev :data data))
           (sleep 0.01))
      (setf stop t)
      (bt:join-thread pinger))
    (let ((events (sse-protocol:collect-sse-events
                   (make-string-input-stream
                    (bt:with-lock-held ((%sink-lock sink))
                      (get-output-stream-string (%sink-out sink)))))))
      (ok (= 3 (length events)))
      (ok (every (lambda (e) (equal data (sse-protocol:sse-event-data e))) events)))))

(deftest keepalive-thread-stops-on-stream-error
  (let* ((out (make-string-output-stream))
         (ka (sse-protocol:make-sse-keepalive out :interval 0.01 :start nil)))
    (close out)
    (sse-protocol:start-sse-keepalive ka)
    (let ((thread (sse-protocol:sse-keepalive-thread ka)))
      (loop repeat 200 while (bt:thread-alive-p thread) do (sleep 0.01))
      (ok (not (bt:thread-alive-p thread)) "thread ended")
      (ok (typep (sse-protocol:sse-keepalive-error ka) 'error))
      (sse-protocol:stop-sse-keepalive ka))))

;;; #16: a comment does not turn an empty-data event into a keepalive.

(defun %block-data (string &rest keys)
  (mapcar #'sse-protocol:sse-event-data
          (with-input-from-string (in string)
            (apply #'sse-protocol:collect-sse-events in keys))))

(deftest comment-with-empty-data-dispatches
  ;; mixed block: comment + bare data:
  (ok (equal '("" "next")
             (%block-data (format nil ":c~%data:~%~%data: next~%~%"))))
  ;; empty-data-only block
  (ok (equal '("" "next")
             (%block-data (format nil "data:~%~%data: next~%~%"))))
  ;; comment-only block stays a keepalive
  (ok (equal '("next")
             (%block-data (format nil ":c~%~%data: next~%~%"))))
  (ok (equal '("" "next")
             (%block-data (format nil ":c~%~%data: next~%~%") :include-keepalives t)))
  ;; named ping with empty data is still a keepalive
  (ok (equal '("next")
             (%block-data (format nil "event: ping~%data:~%~%data: next~%~%")))))

;;; #20: the default backend-read-sse-event passes :include-keepalives.

(deftest backend-read-include-keepalives
  (let ((wire (concatenate 'string
                           (sse-protocol:encode-sse-event
                            (sse-protocol:make-sse-keepalive-event))
                           (wire :data "hi")))
        (backend (make-instance 'sse-protocol:sse-backend)))
    (with-input-from-string (in wire)
      (ok (sse-protocol:sse-keepalive-p
           (sse-protocol:backend-read-sse-event backend in :include-keepalives t))))
    (with-input-from-string (in wire)
      (ok (equal "hi" (sse-protocol:sse-event-data
                       (sse-protocol:backend-read-sse-event backend in)))))))
