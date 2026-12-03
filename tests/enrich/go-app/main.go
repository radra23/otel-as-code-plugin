// The e2e server (tests/e2e/enrich.sh): the golden tracing.go is copied in beside it, and the
// wiring is the documented /otel-instrument one (InitOtel + otelhttp.NewHandler).
package main

import (
	"context"
	"net/http"
	"os"

	"go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp"
)

func main() {
	shutdown, err := InitOtel(context.Background())
	if err != nil {
		panic(err)
	}
	defer shutdown(context.Background())

	mux := http.NewServeMux()
	mux.HandleFunc("/health", func(w http.ResponseWriter, r *http.Request) { w.Write([]byte("ok")) })
	mux.HandleFunc("/checkout", HandleCheckout)
	srv := &http.Server{Addr: ":" + os.Getenv("PORT"), Handler: otelhttp.NewHandler(mux, "enrich-go-orders")}
	go srv.ListenAndServe()
	<-ctxDone()
	srv.Shutdown(context.Background())
}
