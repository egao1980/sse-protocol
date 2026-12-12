(in-package #:sse-protocol)

;;; WHATWG event-stream framing. HTTP attach is backends (open-sse / serve-sse).
;;; Stream read/write lives here — no backend required.

(defclass sse-event ()
  ((id :initarg :id :initform nil :accessor sse-event-id)
   (event :initarg :event :initform nil :accessor sse-event-type)
   (data :initarg :data :initform "" :accessor sse-event-data)
   (retry :initarg :retry :initform nil :accessor sse-event-retry)
   (comment :initarg :comment :initform nil :accessor sse-event-comment)))

(defun sse-event-p (x)
  (typep x 'sse-event))

(defun make-sse-event (&rest args &key &allow-other-keys)
  (apply #'make-instance 'sse-event args))

(defclass sse-backend () ())

(defvar *sse-backend* nil)

(defclass sse-reader ()
  ((stream :initarg :stream :reader sse-reader-stream)
   (last-event-id :initarg :last-event-id :initform nil
                  :accessor sse-reader-last-event-id)
   (retry :initform nil :accessor sse-reader-retry)
   (include-empty :initarg :include-empty :initform nil
                  :reader sse-reader-include-empty-p)
   (include-keepalives :initarg :include-keepalives :initform nil
                       :reader sse-reader-include-keepalives-p)
   (seen-bom :initform nil :accessor %sse-reader-seen-bom-p)))

(defclass sse-connection ()
  ((url :initarg :url :reader sse-connection-url)
   (reader :initarg :reader :reader sse-connection-reader)
   (close :initarg :close :initform nil :reader sse-connection-closer)))

(defun sse-connection-last-event-id (connection)
  (sse-reader-last-event-id (sse-connection-reader connection)))

(defun close-sse-reader (reader &key abort)
  (let ((s (sse-reader-stream reader)))
    (when (and s (open-stream-p s))
      (close s :abort abort)))
  reader)

(defun close-sse (connection &key abort)
  (let ((fn (sse-connection-closer connection)))
    (when fn (funcall fn :abort abort)))
  (close-sse-reader (sse-connection-reader connection) :abort abort)
  connection)

(defun make-sse-reader (stream &key last-event-id include-empty include-keepalives)
  (make-instance 'sse-reader
                 :stream stream
                 :last-event-id last-event-id
                 :include-empty include-empty
                 :include-keepalives include-keepalives))

(defun %field-space-value (line colon)
  "WHATWG: if the first value char is U+0020 SPACE, drop it."
  (let ((start (1+ colon)))
    (if (and (< start (length line))
             (char= (char line start) #\space))
        (subseq line (1+ start))
        (subseq line start))))

(defun %strip-bom (line)
  (if (and (stringp line)
           (plusp (length line))
           (char= (char line 0) #\ufeff))
      (subseq line 1)
      line))

(defun %control-block-p (event)
  "T when EVENT is a comment and/or retry block with no data, type or id.
   Such blocks are not meant to dispatch (keepalives, retry hints)."
  (and (zerop (length (or (sse-event-data event) "")))
       (null (sse-event-type event))
       (null (sse-event-id event))
       (or (sse-event-comment event) (sse-event-retry event))
       t))

(defun %split-sse-lines (string)
  "Split STRING at CR LF, lone CR and LF: the line ends the decoder sees."
  (let ((lines '()) (start 0) (i 0) (n (length string)))
    (loop while (< i n)
          do (let ((c (char string i)))
               (cond ((or (char= c #\Newline) (char= c #\Return))
                      (push (subseq string start i) lines)
                      (incf i (if (and (char= c #\Return)
                                       (< (1+ i) n)
                                       (char= (char string (1+ i)) #\Newline))
                                  2 1))
                      (setf start i))
                     (t (incf i)))))
    (push (subseq string start) lines)
    (nreverse lines)))

(defun %single-line-field (name value)
  "VALUE printed for field NAME; signals SSE-ERROR when it holds CR or LF."
  (let ((text (princ-to-string value)))
    (when (find-if (lambda (c) (member c '(#\Return #\Newline))) text)
      (error 'sse-error
             :message (format nil "~a field contains a line break: ~s" name text)))
    text))

(defun encode-sse-event (event &key)
  "Serialize EVENT to a WHATWG event-stream block (trailing blank line).
   Every event that is not a comment/retry-only control block carries a
   data line, so it dispatches in a browser EventSource: empty or NIL data
   is written as a bare `data:` line (dispatched with data \"\").
   Data and comment are split at CR LF, CR and LF (each becomes its own
   line; the reader joins data lines with LF). A CR or LF in the id, event
   type or retry signals SSE-ERROR."
  (let ((id (and (sse-event-id event) (%single-line-field "id" (sse-event-id event))))
        (type (and (sse-event-type event)
                   (%single-line-field "event" (sse-event-type event))))
        (retry (and (sse-event-retry event)
                    (%single-line-field "retry" (sse-event-retry event)))))
    (with-output-to-string (out)
      (when (sse-event-comment event)
        (dolist (line (%split-sse-lines (sse-event-comment event)))
          (format out ":~a~%" line)))
      (when id (format out "id: ~a~%" id))
      (when type (format out "event: ~a~%" type))
      (when retry (format out "retry: ~a~%" retry))
      (let ((data (or (sse-event-data event) "")))
        (cond
          ((plusp (length data))
           (dolist (line (%split-sse-lines data))
             (format out "data: ~a~%" line)))
          ((%control-block-p event))
          ;; WHATWG: a block whose data buffer stays empty is not dispatched.
          ;; A bare `data:` line makes the buffer "\n", dispatched as "".
          (t (format out "data:~%"))))
      (terpri out))))

(defun decode-sse-block (string &key)
  "Parse one event block (no trailing blank line required).
   Returns (values event data-seen-p). The event is built from the fields
   even when the block has no data line. DATA-SEEN-P is T when the block
   had at least one data field: per WHATWG only such blocks are dispatched
   (READ-SSE-EVENT applies that rule)."
  (let ((id nil) (event nil) (retry nil) (comment nil) (data-parts '())
        (data-seen nil))
    (dolist (raw (uiop:split-string string :separator '(#\newline)))
      (let ((line (string-right-trim '(#\return) raw)))
        (cond
          ((zerop (length line)))
          ((char= (char line 0) #\:)
           (setf comment (let ((c (subseq line 1)))
                           (if (and (plusp (length c)) (char= (char c 0) #\space))
                               (subseq c 1)
                               c))))
          (t
           (let* ((colon (position #\: line))
                  (name (if colon (subseq line 0 colon) line))
                  (value (if colon (%field-space-value line colon) "")))
             (cond
               ((string= name "id")
                (unless (find #\nul value)
                  (setf id value)))
               ((string= name "event")
                ;; Empty event type is the default (message). Keep NIL so
                ;; empty-data blocks are not treated as named events.
                (setf event (if (plusp (length value)) value nil)))
               ((string= name "retry")
                (when (and (plusp (length value))
                           (every #'digit-char-p value))
                  (setf retry (parse-integer value))))
               ((string= name "data")
                (setf data-seen t)
                (push value data-parts))))))))
    (values (make-sse-event :id id :event event :retry retry :comment comment
                            :data (format nil "~{~a~^~%~}" (nreverse data-parts)))
            data-seen)))

(defun %binary-stream-p (stream)
  "T when STREAM should be read with READ-BYTE.
   Gray HTTP body streams often omit STREAM-ELEMENT-TYPE — treat those as binary."
  (let ((et (ignore-errors (stream-element-type stream))))
    (not (and et (ignore-errors (subtypep et 'character))))))

;;; A CR ends a line at once (WHATWG). An LF right after it belongs to the
;;; same CRLF and is dropped on the next read, so a live stream never waits
;;; for a byte past a complete line. Per-stream read state (pending CR,
;;; stream started) is kept in a weak table keyed by stream.

(defvar *%stream-flags*
  (make-hash-table :test 'eq
                   #+(or sbcl ecl abcl) :weakness
                   #+ccl :weak
                   #+(or sbcl ecl abcl ccl) :key))

(defvar *%stream-flags-lock* (bt:make-lock "sse-stream-flags"))

(defun %set-stream-flag (stream flag)
  "Set FLAG on STREAM. T when it was not set before."
  (bt:with-lock-held (*%stream-flags-lock*)
    (let ((flags (gethash stream *%stream-flags*)))
      (unless (member flag flags)
        (setf (gethash stream *%stream-flags*) (cons flag flags))
        t))))

(defun %take-stream-flag (stream flag)
  "T (and clear it) when FLAG is set on STREAM."
  (bt:with-lock-held (*%stream-flags-lock*)
    (let ((flags (gethash stream *%stream-flags*)))
      (when (member flag flags)
        (let ((rest (remove flag flags)))
          (if rest
              (setf (gethash stream *%stream-flags*) rest)
              (remhash stream *%stream-flags*)))
        t))))

(defun %note-cr (stream)
  (%set-stream-flag stream :after-cr))

(defun %take-cr (stream)
  "T (and forget it) when the last line read from STREAM ended in CR."
  (%take-stream-flag stream :after-cr))

(defun %first-event-read-p (stream)
  "T on the first event read from bare STREAM (WHATWG: BOM only there)."
  (%set-stream-flag stream :started))

(defun %octets-to-utf8 (bytes)
  (babel:octets-to-string bytes :encoding :utf-8))

(defun %read-binary-line (stream)
  "Read one CR / LF / CRLF-terminated line from a binary stream → UTF-8 string or :eof."
  (let ((bytes (make-array 0 :element-type '(unsigned-byte 8)
                              :adjustable t :fill-pointer 0))
        (skip-lf (%take-cr stream)))
    (loop
      (let ((b (read-byte stream nil :eof)))
        (cond
          ((eq b :eof)
           (return (if (zerop (length bytes))
                       :eof
                       (%octets-to-utf8 bytes))))
          ((and skip-lf (= b 10))
           (setf skip-lf nil))
          ((= b 10)
           (return (%octets-to-utf8 bytes)))
          ((= b 13)
           (%note-cr stream)
           (return (%octets-to-utf8 bytes)))
          (t (setf skip-lf nil)
             (vector-push-extend b bytes)))))))

(defun %read-character-line (stream)
  "Read one CR / LF / CRLF-terminated line from a character stream."
  (let ((chars (make-array 0 :element-type 'character
                              :adjustable t :fill-pointer 0))
        (skip-lf (%take-cr stream)))
    (loop
      (let ((c (read-char stream nil :eof)))
        (cond
          ((eq c :eof)
           (return (if (zerop (length chars))
                       :eof
                       (coerce chars 'string))))
          ((and skip-lf (char= c #\newline))
           (setf skip-lf nil))
          ((char= c #\newline)
           (return (coerce chars 'string)))
          ((char= c #\return)
           (%note-cr stream)
           (return (coerce chars 'string)))
          (t (setf skip-lf nil)
             (vector-push-extend c chars)))))))

(defun read-sse-line (stream)
  "Read one event-stream line (CR/LF stripped). :eof at end.
   Returns as soon as the terminator arrives; the LF of a CRLF split
   across reads is skipped by the next call on the same stream."
  (if (%binary-stream-p stream)
      (%read-binary-line stream)
      (%read-character-line stream)))

(defvar *sse-keepalive-event-type* "ping"
  "Event type treated as a keepalive when data is empty or equals *SSE-KEEPALIVE-PAYLOAD*.")

(defvar *sse-keepalive-payload* "ping"
  "Comment text (:comment style) or data payload (:event style).")

(defun sse-keepalive-p (event)
  "T for comment-only blocks or configured ping events (empty / payload data)."
  (and (sse-event-p event)
       (or (and (sse-event-comment event)
                (zerop (length (or (sse-event-data event) "")))
                (null (sse-event-type event)))
           (and (equal (sse-event-type event) *sse-keepalive-event-type*)
                (or (zerop (length (or (sse-event-data event) "")))
                    (equal (sse-event-data event) *sse-keepalive-payload*))))))

(defun %dispatchable-p (data-seen-p include-empty)
  "WHATWG dispatch: only a block with a data field fires (its data may be
   \"\"). INCLUDE-EMPTY also returns blocks without one (id-only, a bare
   event: line), which a browser would not dispatch."
  (or include-empty data-seen-p))

(defun %keepalive-block-p (event data-seen-p)
  "SSE-KEEPALIVE-P for a parsed block. A block with a data field (even
   `data:` alone) is an event, not a comment-only keepalive."
  (and (sse-keepalive-p event)
       (or (not data-seen-p)
           (equal (sse-event-type event) *sse-keepalive-event-type*))))

(defun %keep-event-p (event data-seen-p include-empty include-keepalives)
  (if (%keepalive-block-p event data-seen-p)
      include-keepalives
      (%dispatchable-p data-seen-p include-empty)))

(defun %read-sse-event (stream &key include-empty include-keepalives
                                 last-event-id strip-bom)
  "Read one dispatched event from STREAM.
   Returns (values event last-event-id retry). EVENT is NIL at EOF.
   Incomplete blocks at EOF are discarded (WHATWG).
   LAST-EVENT-ID / RETRY update even when the block is not dispatched."
  (let ((retry nil)
        (first-line-p strip-bom))
    (loop
      (let ((lines '())
            (saw-line nil))
        (loop
          (let ((line (read-sse-line stream)))
            (when (and first-line-p (stringp line))
              (setf line (%strip-bom line)
                    first-line-p nil))
            (cond
              ((eq line :eof)
               ;; WHATWG: pending data at EOF is discarded.
               (return-from %read-sse-event
                 (values nil last-event-id retry)))
              ((zerop (length line))
               (when saw-line (return)))
              (t
               (setf saw-line t)
               (push line lines)))))
        (multiple-value-bind (ev data-seen-p)
            (decode-sse-block (format nil "~{~a~%~}" (nreverse lines)))
          (when (sse-event-id ev)
            (setf last-event-id (sse-event-id ev)))
          (when (sse-event-retry ev)
            (setf retry (sse-event-retry ev)))
          (unless (sse-event-id ev)
            (setf (sse-event-id ev) last-event-id))
          (when (%keep-event-p ev data-seen-p include-empty include-keepalives)
            (return (values ev last-event-id retry))))))))

(defgeneric sse-connection-read-event (connection &key include-empty include-keepalives)
  (:documentation "Read the next event from CONNECTION.
   Default reads the current reader. Consume backends may specialize
   to reopen on EOF (reconnect lives in sse-backend-http).")
  (:method ((connection sse-connection) &key include-empty include-keepalives)
    (read-sse-event (sse-connection-reader connection)
                    :include-empty include-empty
                    :include-keepalives include-keepalives)))

(defun read-sse-event (source &key include-empty include-keepalives)
  "Read the next event from a stream, SSE-READER, or SSE-CONNECTION.
   NIL at EOF. Framing is protocol-local — no backend required.
   Keepalives are skipped unless INCLUDE-KEEPALIVES.
   Dispatch follows WHATWG: a block without a data field (e.g. `event: x`
   alone, or `id: 1` alone) is not returned; `data:` alone is returned with
   data \"\". INCLUDE-EMPTY also returns blocks without a data field.
   Connection reconnect/retry is a consume-backend concern."
  (etypecase source
    (sse-connection
     (sse-connection-read-event source
                                :include-empty include-empty
                                :include-keepalives include-keepalives))
    (sse-reader
     (let ((strip (not (%sse-reader-seen-bom-p source))))
       (setf (%sse-reader-seen-bom-p source) t)
       (multiple-value-bind (ev last-id retry)
           (%read-sse-event (sse-reader-stream source)
                            :include-empty (or include-empty
                                               (sse-reader-include-empty-p source))
                            :include-keepalives (or include-keepalives
                                                    (sse-reader-include-keepalives-p source))
                            :last-event-id (sse-reader-last-event-id source)
                            :strip-bom strip)
         (setf (sse-reader-last-event-id source) last-id)
         (when retry
           (setf (sse-reader-retry source) retry))
         ev)))
    (stream
     (%read-sse-event source :include-empty include-empty
                             :include-keepalives include-keepalives
                             :strip-bom (%first-event-read-p source)))))

(defun write-sse-event (stream event &key flush)
  "Write EVENT onto STREAM (character or UTF-8 binary). FLUSH → finish-output."
  (let ((wire (encode-sse-event event)))
    (if (%binary-stream-p stream)
        (write-sequence (babel:string-to-octets wire :encoding :utf-8) stream)
        (write-string wire stream))
    (when flush (finish-output stream))
    event))

(defun map-sse-events (function source &key include-empty include-keepalives)
  "Call FUNCTION with each event from SOURCE until EOF. Returns T.
   Bare streams are wrapped in an SSE-READER so last-event-id / retry persist."
  (let ((src (if (streamp source)
                 (make-sse-reader source :include-empty include-empty
                                         :include-keepalives include-keepalives)
                 source)))
    (loop for ev = (read-sse-event src :include-empty include-empty
                                       :include-keepalives include-keepalives)
          while ev
          do (funcall function ev))
    t))

(defun collect-sse-events (source &key include-empty include-keepalives)
  (let ((out '()))
    (map-sse-events (lambda (ev) (push ev out)) source
                    :include-empty include-empty
                    :include-keepalives include-keepalives)
    (nreverse out)))

(defgeneric backend-read-sse-event (backend stream &key)
  (:documentation "Read one event from STREAM via BACKEND.
   Keys are those of READ-SSE-EVENT (:include-empty, :include-keepalives).")
  (:method ((backend sse-backend) stream
            &key include-empty include-keepalives &allow-other-keys)
    (read-sse-event stream :include-empty include-empty
                           :include-keepalives include-keepalives)))

(defgeneric backend-write-sse-event (backend stream event &key flush)
  (:method ((backend sse-backend) stream event &key flush)
    (write-sse-event stream event :flush flush)))

(defgeneric backend-open-sse (backend url &key last-event-id headers timeout
                                          method content reconnect
                                          default-retry reconnect-limit)
  (:documentation "Client: open URL as an SSE connection.
   RECONNECT / DEFAULT-RETRY / RECONNECT-LIMIT are consume-backend
   policy (sse-backend-http). Framing stays here."))

(defgeneric backend-serve-sse (backend handler &key host port path)
  (:documentation "Server: serve HANDLER (env → events | writer)."))

(defun %ensure-backend (&optional (backend *sse-backend*))
  (or backend
      (error 'sse-error
             :message "*sse-backend* is nil — load sse-backend-http or sse-backend-clack")))

(defun open-sse (url &key last-event-id headers timeout (method :get) content
                       reconnect default-retry reconnect-limit
                       (backend *sse-backend*))
  "Open URL via *SSE-BACKEND*.
   RECONNECT T asks the consume backend to reopen on read error/EOF
   after (or SSE-READER-RETRY DEFAULT-RETRY) ms, sending Last-Event-ID.
   The reconnect loop is implemented in sse-backend-http, not here."
  (backend-open-sse (%ensure-backend backend) url
                    :last-event-id last-event-id
                    :headers headers
                    :timeout timeout
                    :method method
                    :content content
                    :reconnect reconnect
                    :default-retry default-retry
                    :reconnect-limit reconnect-limit))

(defun serve-sse (handler &key host port path (backend *sse-backend*))
  (backend-serve-sse (%ensure-backend backend) handler
                     :host host :port port :path path))
