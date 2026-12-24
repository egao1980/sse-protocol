(defsystem "sse-protocol"
  :version "0.2.0"
  :description "CLOS SSE (text/event-stream) protocol for cl-stack"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ("uiop" "bordeaux-threads" "io-protocol"
               (:version "encoding-protocol" "0.13.0"))
  :properties (:cl-repo (:ci (:with ("dissect"))))
  :serial t
  :pathname "src"
  :components ((:file "package")
               (:file "conditions")
               (:file "protocol")
               (:file "keepalive")
               (:file "object-stream"))
  :in-order-to ((test-op (test-op "sse-protocol/tests"))))

(defsystem "sse-protocol/tests"
  :depends-on ("sse-protocol" (:version "rove" "0.15.1") (:version "rove-fixtures" "0.1.2")
               "trivial-gray-streams" "bordeaux-threads" "babel" "encoding-protocol")
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:module "fixtures"
                :components ((:static-file "wpt-format.sexp")
                             (:static-file "eventsource-fixtures.sexp")
                             (:static-file "retry-id-vectors.sexp")))
               (:file "fixture-loader")
               (:file "protocol-test")
               (:file "compliance-test")
               (:file "keepalive-test")
               (:file "object-stream-test")
               (:file "live-stream-test")
               (:file "limits-test"))
  :perform (test-op (o c)
                    (unless (symbol-call :rove :run c)
                      (error "tests failed for ~A" (component-name c)))))
