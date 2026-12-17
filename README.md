# sse-protocol

CLOS SSE (text/event-stream) protocol for cl-stack.

Part of [cl-stack](https://github.com/egao1980/cl-stack) agent-wire ([brief](https://github.com/egao1980/cl-stack/blob/main/docs/capabilities/agent-wire.md)).

Tracks: https://github.com/egao1980/cl-stack/issues/184

```lisp
(asdf:load-system "sse-protocol")

(let ((ev (sse-protocol:make-sse-event :id "1" :event "ping" :data "hi")))
  (sse-protocol:decode-sse-block (sse-protocol:encode-sse-event ev)))

(with-input-from-string (in (sse-protocol:encode-sse-event ev))
  (sse-protocol:collect-sse-events in))
```

Framing is protocol-local (`read-sse-event` / `write-sse-event`). `open-sse` / `serve-sse` need `sse-backend-http` or `sse-backend-clack`.

Dispatch follows WHATWG. `encode-sse-event` writes a bare `data:` line when an event with a type or id (or no fields at all) has empty or NIL data, so a browser `EventSource` fires it with data `""`. Comment-only and retry-only blocks (keepalives, retry hints) carry no data line. `read-sse-event` / `collect-sse-events` return only blocks that had a data field (`data:` alone gives `""`). A block like `event: x` with no data line is not returned unless you pass `:include-empty t`. `decode-sse-block` parses any block and returns a second value, `data-seen-p`.

Lines end at CR, LF or CRLF. `encode-sse-event` splits `data` and `comment` at the same three line ends, so a CR in data cannot start a new field (CR in data reads back as LF). A CR or LF in `id`, `event` or `retry` signals `sse-error`. A CR completes the line at once, so an event ending in CR dispatches on a live connection without waiting for more bytes. A `data:` field makes a block an event even when it also carries a comment.

Reading is bounded. Three limits, each a special, a `make-sse-reader` option and a `read-sse-event` key (NIL = no limit):

| Limit | Default | Counts |
|---|---|---|
| `*sse-max-line-length*` | 8 MiB | one line (octets on a binary stream, characters on a character stream) |
| `*sse-max-event-size*` | 16 MiB | all lines of one event, comments included |
| `*sse-max-data-size*` | 16 MiB | the joined data buffer |

Past one: `sse-parse-limit-error` (an `sse-decode-error` and an `sse-limit-error`, with `sse-limit-error-limit` / `-value`; the input is not in the report). Restart `skip-event` drops the rest of that event without keeping it and reads the next one:

```lisp
(handler-bind ((sse-protocol:sse-limit-error #'sse-protocol:skip-event))
  (sse-protocol:read-sse-event reader))
```

A binary stream is decoded as UTF-8 with replacement (U+FFFD), as WHATWG says, through encoding-protocol.

`retry:` is parsed onto `sse-reader-retry`: ASCII digits only (WHATWG), anything else is ignored; more than 18 significant digits read as `+sse-max-retry+`. An `id:` holding NUL is ignored. Vectors: `tests/fixtures/retry-id-vectors.sexp`, from `scripts/gen-retry-id-vectors.py` (WHATWG expectations, httpx-sse as second reference: 13 of 22 agree; httpx-sse reads retry with `int()`).

A consume backend swaps the reader and the close hook with `(setf sse-connection-reader)` and `(setf sse-connection-closer)`.

Client reconnect (`open-sse :reconnect t` — sleep that delay, reopen with `Last-Event-ID`) lives in **sse-backend-http**, not here.

Keepalives (independent of object streams): comment `: ping` by default. `make-sse-keepalive` starts an idle timer; `read-sse-event` (and the default `backend-read-sse-event`) skips them unless `:include-keepalives t`. Style `:comment` | `:event`; interval via `*sse-keepalive-interval*` (default 15s) or `make-sse-keepalive :interval`. With a keepalive running, write events with `write-sse-event-with-keepalive` (same lock, notes activity), so a keepalive never lands inside an event. The thread ends by itself when a write fails; the error is in `sse-keepalive-error`.

Object streams (`io-protocol`, independent of keepalives):

```lisp
(let ((out (sse-protocol:make-sse-output-stream stream)))
  (io-protocol:write-object out (sse-protocol:make-sse-event :data "hi")))

(let ((in (sse-protocol:make-sse-input-stream stream)))
  (io-protocol:read-object in)) ; → sse-event or :eof
```

Given an `sse-connection`, the object stream reads through `read-sse-event` on the connection (backend reconnect applies) and `close` calls `close-sse` once.

WHATWG `eventsource/format-*` and rexxars/eventsource-fixtures static parse routes are frozen under `tests/fixtures/*.sexp` (Lisp-owned; no JS refresh). MIME/charset/reconnect/EventSource API tests are out of scope.

```
sbcl --load scripts/roundtrip.lisp
```

CI: canned [`cl-repository`](https://github.com/egao1980/cl-repository) (`test-system.yml` / `setup-client` + `ci`). Deps from `ghcr.io/egao1980/cl-systems`.

## License

MIT
