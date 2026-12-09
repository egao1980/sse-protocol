(defsystem "sse-protocol"
  :version "0.1.5"
  :description "CLOS SSE (text/event-stream) protocol for cl-stack"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ("uiop" "babel" "bordeaux-threads" "io-protocol")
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
  :depends-on ("sse-protocol" "rove" "trivial-gray-streams" "bordeaux-threads" "babel")
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:module "fixtures"
                :components ((:static-file "wpt-format.sexp")
                             (:static-file "eventsource-fixtures.sexp")))
               (:file "fixture-loader")
               (:file "protocol-test")
               (:file "compliance-test")
               (:file "keepalive-test")
               (:file "object-stream-test")
               (:file "live-stream-test"))
  :perform (test-op (o c)
             (unless (symbol-call :rove :run c)
               (error "tests failed for ~A" (component-name c)))))
