package main

import (
	"context"
	"os"
	"os/signal"
	"syscall"
)

// ctxDone closes on SIGTERM or SIGINT, so main returns and the deferred shutdown flushes spans.
func ctxDone() <-chan struct{} {
	ctx, _ := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	return ctx.Done()
}
