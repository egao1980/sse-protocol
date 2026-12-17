(in-package #:sse-protocol/tests)

;;; Reader limits (sse-protocol#23), UTF-8 replacement (#24), WHATWG retry/id.

(defun %octets (string)
  (encoding-protocol:encode-to-octets string :encoding :utf-8))

(defun %data-line (n)
  "A `data: ` line whose value is N x characters, then a blank line."
  (concatenate 'string "data: " (make-string n :initial-element #\x)
               (string #\newline) (string #\newline)))

(defun %read-first (wire &rest keys &key octets &allow-other-keys)
  (let ((keys (loop for (k v) on keys by #'cddr
                    unless (eq k :octets) collect k and collect v)))
    (if octets
        (call-with-octet-input (%octets wire)
                               (lambda (in) (apply #'sse-protocol:read-sse-event in keys)))
        (with-input-from-string (in wire)
          (apply #'sse-protocol:read-sse-event in keys)))))

(deftest-parametrize line-limit
    ((octets) :ids ("characters" "octets")
     (nil)
     (t))
  ;; `data: ` is 6 characters: the line is 6 + N long.
  (testing "a line at the limit reads"
    (let ((ev (%read-first (%data-line 94) :max-line-length 100 :octets octets)))
      (ok (= 94 (length (sse-protocol:sse-event-data ev))))))
  (testing "limit + 1 signals sse-parse-limit-error"
    (ok (signals (%read-first (%data-line 95) :max-line-length 100 :octets octets)
                 'sse-protocol:sse-parse-limit-error))
    (let ((c (handler-case (%read-first (%data-line 95) :max-line-length 100
                                                         :octets octets)
               (sse-protocol:sse-limit-error (c) c))))
      (ok (typep c 'sse-protocol:sse-decode-error))
      (ok (eq :max-line-length (sse-protocol:sse-limit-error-limit c)))
      (ok (eql 100 (sse-protocol:sse-limit-error-value c)))
      (ok (not (search "xxxx" (princ-to-string c))) "no input in the report")))
  (testing "the special is the default"
    (let ((sse-protocol:*sse-max-line-length* 100))
      (ok (signals (%read-first (%data-line 95) :octets octets)
                   'sse-protocol:sse-parse-limit-error))))
  (testing "NIL lifts the limit"
    (let ((sse-protocol:*sse-max-line-length* 10))
      (ok (= 95 (length (sse-protocol:sse-event-data
                         (%read-first (%data-line 95) :max-line-length nil
                                                      :octets octets))))))))

(deftest default-limits
  (ok (integerp sse-protocol:*sse-max-line-length*))
  (ok (<= (* 1024 1024) sse-protocol:*sse-max-line-length*))
  (ok (<= sse-protocol:*sse-max-line-length* sse-protocol:*sse-max-event-size*))
  (ok (integerp sse-protocol:*sse-max-data-size*)))

(deftest event-size-limit
  (let ((wire (format nil "data: aaaa~%:cccccccccc~%:cccccccccc~%data: b~%~%")))
    (ok (signals (%read-first wire :max-event-size 25)
                 'sse-protocol:sse-parse-limit-error))
    (ok (equal (format nil "aaaa~%b")
               (sse-protocol:sse-event-data (%read-first wire :max-event-size 40))))
    (let ((c (handler-case (%read-first wire :max-event-size 25)
               (sse-protocol:sse-limit-error (c) c))))
      (ok (eq :max-event-size (sse-protocol:sse-limit-error-limit c))))))

(deftest comment-flood-without-blank-line
  ;; Comment lines are kept per event only as the last one, but they still
  ;; count toward the event size: a stream of them never ends the event.
  (let ((wire (with-output-to-string (o)
                (dotimes (i 1000) (format o ":ping~%"))
                (format o "data: x~%~%"))))
    (ok (signals (%read-first wire :max-event-size 1000)
                 'sse-protocol:sse-parse-limit-error))))

(deftest data-size-limit
  (let ((wire (format nil "data: aaaa~%data: bbbb~%~%")))
    ;; Data buffer = "aaaa" LF "bbbb" = 9 characters.
    (ok (equal (format nil "aaaa~%bbbb")
               (sse-protocol:sse-event-data (%read-first wire :max-data-size 9))))
    (let ((c (handler-case (%read-first wire :max-data-size 8)
               (sse-protocol:sse-limit-error (c) c))))
      (ok (typep c 'sse-protocol:sse-parse-limit-error))
      (ok (eq :max-data-size (sse-protocol:sse-limit-error-limit c))))))

(deftest-parametrize skip-event-restart
    ((octets) :ids ("characters" "octets")
     (nil)
     (t))
  (let ((wire (concatenate 'string
                           (format nil "id: 1~%")
                           (%data-line 500)
                           (format nil "data: next~%~%"))))
    (testing "an overlong line: the rest of its event is dropped"
      (let ((ev (handler-bind ((sse-protocol:sse-limit-error
                                 (lambda (c) (sse-protocol:skip-event c))))
                  (%read-first wire :max-line-length 100 :octets octets))))
        (ok (equal "next" (sse-protocol:sse-event-data ev)))
        (ok (null (sse-protocol:sse-event-id ev))
            "the skipped event's id is not applied")))
    (testing "an overlong line ending the stream: NIL"
      (ok (null (handler-bind ((sse-protocol:sse-limit-error
                                 (lambda (c) (sse-protocol:skip-event c))))
                  (%read-first (%data-line 500) :max-line-length 100
                                                :octets octets)))))))

(deftest skip-event-after-event-limit
  (let ((wire (format nil "data: a~%data: b~%data: c~%~%data: next~%~%")))
    (with-input-from-string (in wire)
      (let ((reader (sse-protocol:make-sse-reader in :max-data-size 4)))
        ;; Read outside OK: Rove's OK handles errors itself.
        (multiple-value-bind (first second)
            (handler-bind ((sse-protocol:sse-limit-error
                             (lambda (c) (sse-protocol:skip-event c))))
              (values (sse-protocol:read-sse-event reader)
                      (sse-protocol:read-sse-event reader)))
          (ok (equal "next" (sse-protocol:sse-event-data first)))
          (ok (null second)))))))

(deftest reader-limit-slots
  (with-input-from-string (in (%data-line 95))
    (let ((reader (sse-protocol:make-sse-reader in :max-line-length 100)))
      (ok (eql 100 (sse-protocol:sse-reader-max-line-length reader)))
      (ok (signals (sse-protocol:read-sse-event reader)
                   'sse-protocol:sse-parse-limit-error))))
  (testing "a reader without its own limit uses the special when it reads"
    (with-input-from-string (in (%data-line 95))
      (let ((reader (sse-protocol:make-sse-reader in)))
        (let ((sse-protocol:*sse-max-line-length* 100))
          (ok (signals (sse-protocol:read-sse-event reader)
                       'sse-protocol:sse-parse-limit-error)))))))

(deftest connection-limits-through-keys
  (let* ((reader (sse-protocol:make-sse-reader (make-string-input-stream (%data-line 95))))
         (conn (make-instance 'sse-protocol:sse-connection :url "http://h/" :reader reader)))
    (ok (signals (sse-protocol:read-sse-event conn :max-line-length 100)
                 'sse-protocol:sse-parse-limit-error))))

(defun %time-read (wire)
  (let ((start (get-internal-real-time)))
    (call-with-octet-input (%octets wire)
                           (lambda (in) (sse-protocol:collect-sse-events in)))
    (max 1 (- (get-internal-real-time) start))))

(deftest linear-time
  ;; Quadratic work would make 4x the input take about 16x the time.
  (flet ((long-line (n) (%data-line n))
         (many-lines (n) (with-output-to-string (o)
                           (dotimes (i n) (format o "data: x~%"))
                           (terpri o))))
    (dolist (make (list #'long-line #'many-lines))
      (let* ((small (%time-read (funcall make 200000)))
             (large (%time-read (funcall make 800000))))
        (ok (< (/ large small) 10)
            (format nil "4x input took ~,1fx the time" (/ large small)))))))

(deftest invalid-utf-8-replaced
  (let ((octets (concatenate '(vector (unsigned-byte 8))
                             (%octets "data: a")
                             #(#xff #xfe)
                             (%octets (format nil "~%~%data: next~%~%")))))
    (call-with-octet-input
     octets
     (lambda (in)
       (let ((first (sse-protocol:read-sse-event in)))
         (ok (equal (coerce (list #\a (code-char #xfffd) (code-char #xfffd)) 'string)
                    (sse-protocol:sse-event-data first))))
       (ok (equal "next" (sse-protocol:sse-event-data (sse-protocol:read-sse-event in))))))))

(deftest write-binary-uses-utf-8
  (let ((ev (ev :data (coerce (list #\a (code-char #x1F600)) 'string))))
    (ok (equalp (%octets (sse-protocol:encode-sse-event ev))
                (let ((out (make-array 0 :element-type '(unsigned-byte 8)
                                         :adjustable t :fill-pointer 0)))
                  (uiop:with-temporary-file (:pathname path :prefix "sse-w-")
                    (with-open-file (s path :direction :output
                                            :element-type '(unsigned-byte 8)
                                            :if-exists :supersede)
                      (sse-protocol:write-sse-event s ev))
                    (with-open-file (s path :element-type '(unsigned-byte 8))
                      (loop for b = (read-byte s nil) while b
                            do (vector-push-extend b out))))
                  out)))))

;;; WHATWG retry / id vectors, frozen with httpx-sse as the second reference.

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defparameter *retry-id-vectors* (load-fixtures "retry-id-vectors.sexp")))

(defun %vector-result (wire)
  (multiple-value-bind (events last-id retry) (collect-from-string wire)
    (list :events (mapcar (lambda (e)
                            (list :data (sse-protocol:sse-event-data e)
                                  :id (or (sse-protocol:sse-event-id e) "")))
                          events)
          :last-event-id (or last-id "")
          :reader-retry retry)))

(defun %expected (fx)
  (list :events (getf fx :events)
        :last-event-id (unescape-wire (getf fx :last-event-id))
        :reader-retry (getf fx :reader-retry)))

(defun %httpx-expected (fx)
  (let ((h (getf fx :httpx)))
    (list :events (mapcar #'unescape-event-spec (getf h :events))
          :last-event-id (unescape-wire (getf h :last-event-id))
          :reader-retry (getf h :reader-retry))))

(deftest-parametrize retry-id-whatwg
    ((fx) :rows (mapcar #'list *retry-id-vectors*))
  (ok (equal (%expected fx) (%vector-result (getf fx :wire)))
      (getf fx :name))
  (ok (equal (%expected fx)
             (let ((octets (%octets (getf fx :wire))))
               (call-with-octet-input
                octets
                (lambda (in)
                  (let ((reader (sse-protocol:make-sse-reader in)))
                    (list :events (mapcar (lambda (e)
                                            (list :data (sse-protocol:sse-event-data e)
                                                  :id (or (sse-protocol:sse-event-id e) "")))
                                          (sse-protocol:collect-sse-events reader))
                          :last-event-id (or (sse-protocol:sse-reader-last-event-id reader) "")
                          :reader-retry (sse-protocol:sse-reader-retry reader)))))))
      (format nil "~a (octets)" (getf fx :name))))

(deftest retry-id-httpx-agreement
  ;; Informational: httpx-sse reads retry with int(), so it takes " 5",
  ;; "-1", "1_0" and non-ASCII digits that WHATWG ignores.
  (let ((agree (count-if (lambda (fx) (equal (%expected fx) (%httpx-expected fx)))
                         *retry-id-vectors*)))
    (format t "~&  httpx-sse agrees with WHATWG on ~d of ~d retry/id vectors~%"
            agree (length *retry-id-vectors*))
    (ok (plusp agree))))

(deftest retry-huge-value-capped
  (let ((digits (make-string 100000 :initial-element #\9)))
    (multiple-value-bind (events last-id retry)
        (collect-from-string (format nil "retry: ~a~%data: x~%~%" digits))
      (declare (ignore events last-id))
      (ok (eql sse-protocol:+sse-max-retry+ retry))))
  (multiple-value-bind (events last-id retry)
      (collect-from-string (format nil "retry: 000000000000000000000000000012~%data: x~%~%"))
    (declare (ignore events last-id))
    (ok (eql 12 retry))))
