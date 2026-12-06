(in-package #:sse-protocol/tests)

;;; #15: a producer that keeps the connection open after a complete event.
;;; The pipe blocks on read until fed or closed, like a live socket.

(defclass %pipe ()
  ((items :initform '() :accessor %pipe-items)
   (closed :initform nil :accessor %pipe-closed)
   (lock :initform (bt:make-lock "pipe") :reader %pipe-lock)
   (cv :initform (bt:make-condition-variable) :reader %pipe-cv)))

(defclass %char-pipe (%pipe trivial-gray-streams:fundamental-character-input-stream) ())
(defclass %byte-pipe (%pipe trivial-gray-streams:fundamental-binary-input-stream) ())

;; Element types come from the Gray base classes (binary has none → read-byte).

(defun %pipe-feed (pipe items)
  (bt:with-lock-held ((%pipe-lock pipe))
    (setf (%pipe-items pipe) (append (%pipe-items pipe) (coerce items 'list)))
    (bt:condition-notify (%pipe-cv pipe))))

(defun %pipe-finish (pipe)
  (bt:with-lock-held ((%pipe-lock pipe))
    (setf (%pipe-closed pipe) t)
    (bt:condition-notify (%pipe-cv pipe))))

(defun %pipe-take (pipe)
  "Next item; blocks while the producer is open and idle. :EOF once finished."
  (bt:with-lock-held ((%pipe-lock pipe))
    (loop
      (cond ((%pipe-items pipe) (return (pop (%pipe-items pipe))))
            ((%pipe-closed pipe) (return :eof))
            (t (bt:condition-wait (%pipe-cv pipe) (%pipe-lock pipe)))))))

(defmethod trivial-gray-streams:stream-read-char ((s %char-pipe))
  (%pipe-take s))

(defmethod trivial-gray-streams:stream-unread-char ((s %char-pipe) char)
  (bt:with-lock-held ((%pipe-lock s))
    (push char (%pipe-items s)))
  nil)

(defmethod trivial-gray-streams:stream-read-byte ((s %byte-pipe))
  (%pipe-take s))

(defun %wire-items (pipe string)
  (if (typep pipe '%byte-pipe)
      (babel:string-to-octets string :encoding :utf-8)
      string))

(defun %read-before-deadline (pipe source &key (seconds 2))
  "Read one event from SOURCE on a thread. Returns (values event in-time-p).
   The pipe is finished after the deadline, so the reader always ends."
  (let* ((box (list nil nil))
         (th (bt:make-thread
              (lambda ()
                (setf (first box) (sse-protocol:read-sse-event source)
                      (second box) t))
              :name "sse-live-reader"))
         (deadline (+ (get-internal-real-time)
                      (* seconds internal-time-units-per-second))))
    (loop until (or (second box) (> (get-internal-real-time) deadline))
          do (sleep 0.01))
    (let ((in-time (second box)))
      (%pipe-finish pipe)
      (bt:join-thread th)
      (values (first box) in-time))))

(defun %make-pipe (kind)
  (make-instance (ecase kind (:char '%char-pipe) (:byte '%byte-pipe))))

(defun %crs (&rest parts)
  "Join PARTS; :cr / :lf stand for the control characters."
  (with-output-to-string (out)
    (dolist (p parts)
      (case p
        (:cr (write-char #\return out))
        (:lf (write-char #\newline out))
        (t (write-string p out))))))

(deftest-parametrize live-cr-event-dispatches-without-lookahead
    ((kind)
     (:char)
     (:byte))
  (let ((pipe (%make-pipe kind)))
    (%pipe-feed pipe (%wire-items pipe (%crs "data: done" :cr :cr)))
    (multiple-value-bind (ev in-time) (%read-before-deadline pipe pipe)
      (ok in-time "event dispatched while the producer is still open")
      (ok (and ev (equal "done" (sse-protocol:sse-event-data ev)))))))

(deftest-parametrize live-cr-reader-keeps-crlf-split
    ((kind)
     (:char)
     (:byte))
  ;; CRLF split across writes: the LF after a CR still pairs with it.
  (let* ((pipe (%make-pipe kind))
         (reader (sse-protocol:make-sse-reader pipe)))
    (%pipe-feed pipe (%wire-items pipe (%crs "data: a" :cr :lf "data: b" :cr :cr)))
    (multiple-value-bind (ev in-time) (%read-before-deadline pipe reader)
      (declare (ignore in-time))
      (ok (and ev (equal (format nil "a~%b") (sse-protocol:sse-event-data ev))))))
  (let ((pipe (%make-pipe kind)))
    (%pipe-feed pipe (%wire-items pipe (%crs "data: a" :cr)))
    (%pipe-feed pipe (%wire-items pipe (%crs :lf "data: b" :cr :lf :cr :lf)))
    (%pipe-finish pipe)
    (let ((evs (sse-protocol:collect-sse-events pipe)))
      (ok (equal (list (format nil "a~%b"))
                 (mapcar #'sse-protocol:sse-event-data evs))))))

(deftest-parametrize read-sse-line-crlf-across-calls
    ((kind)
     (:char)
     (:byte))
  (let ((pipe (%make-pipe kind)))
    (%pipe-feed pipe (%wire-items pipe (%crs "a" :cr :lf "b" :cr "c" :lf)))
    (%pipe-finish pipe)
    (ok (equal '("a" "b" "c" :eof)
               (loop repeat 4 collect (sse-protocol:read-sse-line pipe))))))
