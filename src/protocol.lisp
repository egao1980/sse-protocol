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

(defvar *sse-max-line-length* (* 8 1024 1024)
  "Longest line READ-SSE-EVENT accepts: octets on a binary stream, characters
   on a character stream. NIL: no limit. Past it: SSE-PARSE-LIMIT-ERROR. The
   default leaves room for a large JSON payload on one data line.")

(defvar *sse-max-event-size* (* 16 1024 1024)
  "Most characters READ-SSE-EVENT reads for one event: all its lines,
   comments and unknown fields included. NIL: no limit. Past it:
   SSE-PARSE-LIMIT-ERROR.")

(defvar *sse-max-data-size* (* 16 1024 1024)
  "Longest data buffer of one event (its data lines joined with LF), in
   characters. NIL: no limit. Past it: SSE-PARSE-LIMIT-ERROR.")

(defconstant +sse-max-retry+ 999999999999999999
  "The reconnection time (ms) a `retry:` value of more than 18 significant
   digits reads as. Longer digit strings are not turned into bignums.")

(defun %sse-limit-error (limit value)
  (error 'sse-parse-limit-error
         :limit limit :value value
         :message (format nil "~(~a~) ~d exceeded" limit value)))

(defun skip-event (&optional condition)
  "Invoke the SKIP-EVENT restart READ-SSE-EVENT offers on an
   SSE-PARSE-LIMIT-ERROR: the rest of the event is read and dropped (nothing
   is kept), and the next event is returned. Its id and retry are not applied."
  (invoke-restart (or (find-restart 'skip-event condition)
                      (error 'control-error))))

(defclass sse-reader ()
  ((stream :initarg :stream :reader sse-reader-stream)
   (last-event-id :initarg :last-event-id :initform nil
                  :accessor sse-reader-last-event-id)
   (retry :initform nil :accessor sse-reader-retry)
   (include-empty :initarg :include-empty :initform nil
                  :reader sse-reader-include-empty-p)
   (include-keepalives :initarg :include-keepalives :initform nil
                       :reader sse-reader-include-keepalives-p)
   (max-line-length :initarg :max-line-length :initform :default
                    :accessor sse-reader-max-line-length
                    :documentation "Integer, NIL (no limit) or :DEFAULT (*SSE-MAX-LINE-LENGTH* when reading).")
   (max-event-size :initarg :max-event-size :initform :default
                   :accessor sse-reader-max-event-size
                   :documentation "Integer, NIL (no limit) or :DEFAULT (*SSE-MAX-EVENT-SIZE* when reading).")
   (max-data-size :initarg :max-data-size :initform :default
                  :accessor sse-reader-max-data-size
                  :documentation "Integer, NIL (no limit) or :DEFAULT (*SSE-MAX-DATA-SIZE* when reading).")
   (seen-bom :initform nil :accessor %sse-reader-seen-bom-p))
  (:documentation "Read state over one stream: last event id, retry, BOM seen,
   and the reader limits. Made with MAKE-SSE-READER."))

(defclass sse-connection ()
  ((url :initarg :url :reader sse-connection-url)
   (reader :initarg :reader :accessor sse-connection-reader
           :documentation "The SSE-READER events come from. A consume backend
   that reconnects sets a fresh one with (SETF SSE-CONNECTION-READER).")
   (close :initarg :close :initform nil :accessor sse-connection-closer
          :documentation "NIL or a function of (&KEY ABORT) that CLOSE-SSE
   calls before it closes the reader: the backend's release of the
   response. (SETF SSE-CONNECTION-CLOSER) replaces it."))
  (:documentation "A client SSE connection, made by a consume backend with
   initargs :URL, :READER (an SSE-READER) and :CLOSE (a function of
   (&KEY ABORT), or NIL). Backends may subclass it and specialize
   SSE-CONNECTION-READ-EVENT."))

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

(defun make-sse-reader (stream &key last-event-id include-empty include-keepalives
                                 (max-line-length :default)
                                 (max-event-size :default)
                                 (max-data-size :default))
  "An SSE-READER over STREAM. MAX-LINE-LENGTH, MAX-EVENT-SIZE and
   MAX-DATA-SIZE: an integer, NIL (no limit) or :DEFAULT, which uses
   *SSE-MAX-LINE-LENGTH*, *SSE-MAX-EVENT-SIZE* and *SSE-MAX-DATA-SIZE* as
   bound when each event is read."
  (make-instance 'sse-reader
                 :stream stream
                 :last-event-id last-event-id
                 :include-empty include-empty
                 :include-keepalives include-keepalives
                 :max-line-length max-line-length
                 :max-event-size max-event-size
                 :max-data-size max-data-size))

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

;;; One event block, filled line by line as WHATWG interprets the stream.

(defstruct (%sse-block (:constructor %make-sse-block)
                       (:conc-name %block-))
  (id nil) (event nil) (retry nil) (comment nil)
  (data nil) (data-size 0) (data-seen nil) (size 0))

(defun %ascii-digit-p (c)
  (char<= #\0 c #\9))

(defun %parse-retry (value)
  "WHATWG: a `retry:` value of ASCII digits only is the reconnection time;
   anything else is ignored (NIL). More than 18 significant digits read as
   +SSE-MAX-RETRY+."
  (when (and (plusp (length value))
             (every #'%ascii-digit-p value))
    (let* ((start (or (position #\0 value :test-not #'char=) (length value)))
           (digits (- (length value) start)))
      (cond ((zerop digits) 0)
            ((> digits 18) +sse-max-retry+)
            (t (parse-integer value :start start))))))

(defun %block-line (block line max-data-size)
  "Apply one non-empty LINE to BLOCK. MAX-DATA-SIZE: NIL or the longest data
   buffer allowed."
  (if (char= (char line 0) #\:)
      (setf (%block-comment block)
            (if (and (> (length line) 1) (char= (char line 1) #\space))
                (subseq line 2)
                (subseq line 1)))
      (let* ((colon (position #\: line))
             (name (if colon (subseq line 0 colon) line))
             (value (if colon (%field-space-value line colon) "")))
        (cond
          ((string= name "id")
           (unless (find #\nul value)
             (setf (%block-id block) value)))
          ((string= name "event")
           ;; Empty event type is the default (message). Keep NIL so
           ;; empty-data blocks are not treated as named events.
           (setf (%block-event block) (if (plusp (length value)) value nil)))
          ((string= name "retry")
           (let ((retry (%parse-retry value)))
             (when retry
               (setf (%block-retry block) retry))))
          ((string= name "data")
           (let ((size (+ (%block-data-size block)
                          (if (%block-data-seen block) 1 0)
                          (length value))))
             (when (and max-data-size (> size max-data-size))
               (%sse-limit-error :max-data-size max-data-size))
             (let ((out (or (%block-data block)
                            (setf (%block-data block) (make-string-output-stream)))))
               (when (%block-data-seen block)
                 (write-char #\newline out))
               (write-string value out))
             (setf (%block-data-size block) size
                   (%block-data-seen block) t)))))))

(defun %block-to-event (block)
  "→ (values sse-event data-seen-p) for BLOCK."
  (values (make-sse-event :id (%block-id block)
                          :event (%block-event block)
                          :retry (%block-retry block)
                          :comment (%block-comment block)
                          :data (if (%block-data block)
                                    (get-output-stream-string (%block-data block))
                                    ""))
          (%block-data-seen block)))

(defun decode-sse-block (string &key)
  "Parse one event block (no trailing blank line required).
   Returns (values event data-seen-p). The event is built from the fields
   even when the block has no data line. DATA-SEEN-P is T when the block
   had at least one data field: per WHATWG only such blocks are dispatched
   (READ-SSE-EVENT applies that rule)."
  (let ((block (%make-sse-block)))
    (dolist (raw (uiop:split-string string :separator '(#\newline)))
      (let ((line (string-right-trim '(#\return) raw)))
        (when (plusp (length line))
          (%block-line block line nil))))
    (%block-to-event block)))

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

(defun %read-binary-line (stream max-length discard)
  "Read one CR / LF / CRLF-terminated line from a binary stream → string
   (UTF-8, ill-formed sequences replaced by U+FFFD) or :eof. MAX-LENGTH:
   NIL or the most octets allowed. DISCARD: keep nothing, return the length."
  (let ((bytes (unless discard
                 (make-array 64 :element-type '(unsigned-byte 8)
                                :adjustable t :fill-pointer 0)))
        (n 0)
        (skip-lf (%take-cr stream)))
    (flet ((line ()
             (if discard n (encoding-protocol:decode-utf-8-lenient bytes))))
      (loop
        (let ((b (read-byte stream nil :eof)))
          (cond
            ((eq b :eof)
             (return (if (zerop n) :eof (line))))
            ((and skip-lf (= b 10))
             (setf skip-lf nil))
            ((= b 10)
             (return (line)))
            ((= b 13)
             (%note-cr stream)
             (return (line)))
            (t (setf skip-lf nil)
               (when (and max-length (>= n max-length))
                 (%sse-limit-error :max-line-length max-length))
               (incf n)
               (unless discard
                 (vector-push-extend b bytes)))))))))

(defun %read-character-line (stream max-length discard)
  "Read one CR / LF / CRLF-terminated line from a character stream → string
   or :eof. MAX-LENGTH: NIL or the most characters allowed. DISCARD: keep
   nothing, return the length."
  (let ((chars (unless discard
                 (make-array 64 :element-type 'character
                                :adjustable t :fill-pointer 0)))
        (n 0)
        (skip-lf (%take-cr stream)))
    (flet ((line ()
             (if discard n (subseq chars 0))))
      (loop
        (let ((c (read-char stream nil :eof)))
          (cond
            ((eq c :eof)
             (return (if (zerop n) :eof (line))))
            ((and skip-lf (char= c #\newline))
             (setf skip-lf nil))
            ((char= c #\newline)
             (return (line)))
            ((char= c #\return)
             (%note-cr stream)
             (return (line)))
            (t (setf skip-lf nil)
               (when (and max-length (>= n max-length))
                 (%sse-limit-error :max-line-length max-length))
               (incf n)
               (unless discard
                 (vector-push-extend c chars)))))))))

(defun read-sse-line (stream &key (max-length *sse-max-line-length*))
  "Read one event-stream line (CR/LF stripped). :eof at end.
   Returns as soon as the terminator arrives; the LF of a CRLF split
   across reads is skipped by the next call on the same stream. A binary
   stream is decoded as UTF-8 with replacement (U+FFFD). A line longer than
   MAX-LENGTH (octets or characters; NIL: no limit) signals
   SSE-PARSE-LIMIT-ERROR."
  (if (%binary-stream-p stream)
      (%read-binary-line stream max-length nil)
      (%read-character-line stream max-length nil)))

(defun %skip-sse-line (stream)
  "Read and drop one line. → its length, or :eof."
  (if (%binary-stream-p stream)
      (%read-binary-line stream nil t)
      (%read-character-line stream nil t)))

(defun %skip-rest-of-event (stream mid-line)
  "After a limit error: drop input through the blank line that ends the
   event (MID-LINE: first the rest of the current line). → T, or NIL at EOF."
  (when (and mid-line (eq (%skip-sse-line stream) :eof))
    (return-from %skip-rest-of-event nil))
  (loop
    (let ((n (%skip-sse-line stream)))
      (cond ((eq n :eof) (return nil))
            ((zerop n) (return t))))))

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
                                 last-event-id strip-bom
                                 (max-line-length *sse-max-line-length*)
                                 (max-event-size *sse-max-event-size*)
                                 (max-data-size *sse-max-data-size*))
  "Read one dispatched event from STREAM.
   Returns (values event last-event-id retry). EVENT is NIL at EOF.
   Incomplete blocks at EOF are discarded (WHATWG).
   LAST-EVENT-ID / RETRY update even when the block is not dispatched.
   Input past a limit signals SSE-PARSE-LIMIT-ERROR with a SKIP-EVENT
   restart. Fields are applied as lines arrive: linear in the input."
  (let ((retry nil)
        (first-line-p strip-bom))
    (loop
      (let ((block (%make-sse-block))
            (saw-line nil)
            (mid-line nil))
        (restart-case
            (loop
              (setf mid-line t)
              (let ((line (read-sse-line stream :max-length max-line-length)))
                (setf mid-line nil)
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
                   (when (and max-event-size
                              (> (incf (%block-size block) (length line))
                                 max-event-size))
                     (%sse-limit-error :max-event-size max-event-size))
                   (%block-line block line max-data-size)))))
          (skip-event ()
            :report "Drop the rest of this event and read the next one."
            (setf block nil
                  first-line-p nil)
            (unless (%skip-rest-of-event stream mid-line)
              (return-from %read-sse-event
                (values nil last-event-id retry)))))
        (when block
          (multiple-value-bind (ev data-seen-p) (%block-to-event block)
            (when (sse-event-id ev)
              (setf last-event-id (sse-event-id ev)))
            (when (sse-event-retry ev)
              (setf retry (sse-event-retry ev)))
            (unless (sse-event-id ev)
              (setf (sse-event-id ev) last-event-id))
            (when (%keep-event-p ev data-seen-p include-empty include-keepalives)
              (return-from %read-sse-event
                (values ev last-event-id retry)))))))))

(defgeneric sse-connection-read-event (connection &key include-empty include-keepalives)
  (:documentation "Read the next event from CONNECTION.
   Default reads the current reader. Consume backends may specialize
   to reopen on EOF (reconnect lives in sse-backend-http).")
  (:method ((connection sse-connection) &key include-empty include-keepalives)
    (read-sse-event (sse-connection-reader connection)
                    :include-empty include-empty
                    :include-keepalives include-keepalives)))

(defun read-sse-event (source &key include-empty include-keepalives
                                (max-line-length nil max-line-length-p)
                                (max-event-size nil max-event-size-p)
                                (max-data-size nil max-data-size-p))
  "Read the next event from a stream, SSE-READER, or SSE-CONNECTION.
   NIL at EOF. Framing is protocol-local — no backend required.
   Keepalives are skipped unless INCLUDE-KEEPALIVES.
   Dispatch follows WHATWG: a block without a data field (e.g. `event: x`
   alone, or `id: 1` alone) is not returned; `data:` alone is returned with
   data \"\". INCLUDE-EMPTY also returns blocks without a data field.
   A binary stream is decoded as UTF-8 with replacement.
   Limits: MAX-LINE-LENGTH, MAX-EVENT-SIZE, MAX-DATA-SIZE (NIL: none). A
   key given here wins; else the reader's own (MAKE-SSE-READER); else
   *SSE-MAX-LINE-LENGTH*, *SSE-MAX-EVENT-SIZE*, *SSE-MAX-DATA-SIZE*. For a
   connection the keys bind those specials around the read. Past a limit:
   SSE-PARSE-LIMIT-ERROR, with restart SKIP-EVENT.
   Connection reconnect/retry is a consume-backend concern."
  (let ((*sse-max-line-length* (if max-line-length-p max-line-length *sse-max-line-length*))
        (*sse-max-event-size* (if max-event-size-p max-event-size *sse-max-event-size*))
        (*sse-max-data-size* (if max-data-size-p max-data-size *sse-max-data-size*)))
    (flet ((limit (supplied-p own special)
             (cond (supplied-p special)
                   ((eq own :default) special)
                   (t own))))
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
                                :strip-bom strip
                                :max-line-length (limit max-line-length-p
                                                        (sse-reader-max-line-length source)
                                                        *sse-max-line-length*)
                                :max-event-size (limit max-event-size-p
                                                       (sse-reader-max-event-size source)
                                                       *sse-max-event-size*)
                                :max-data-size (limit max-data-size-p
                                                      (sse-reader-max-data-size source)
                                                      *sse-max-data-size*))
             (setf (sse-reader-last-event-id source) last-id)
             (when retry
               (setf (sse-reader-retry source) retry))
             ev)))
        (stream
         (%read-sse-event source :include-empty include-empty
                                 :include-keepalives include-keepalives
                                 :strip-bom (%first-event-read-p source)))))))

(defun write-sse-event (stream event &key flush)
  "Write EVENT onto STREAM (character or UTF-8 binary). FLUSH → finish-output.
   Not synchronized: with a running SSE-KEEPALIVE on STREAM use
   WRITE-SSE-EVENT-WITH-KEEPALIVE."
  (let ((wire (encode-sse-event event)))
    (if (%binary-stream-p stream)
        (write-sequence (encoding-protocol:encode-to-octets wire :encoding :utf-8) stream)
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
