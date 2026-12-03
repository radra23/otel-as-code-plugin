// Package otel is a stub of the calls /otel-enrich's Go code makes, for tests/enrich.test.sh.
// Spans: Tracer(name).Start(ctx, name) and span.End(). Metrics: Meter(name) and its Float64
// instruments. Every call is printed to stderr, with the span the context carries.
package otel

import (
	"context"
	"fmt"
	"os"
	"strings"

	"go.opentelemetry.io/otel/metric"
)

type key struct{}

type tracer struct{ name string }

type span struct{ name string }

func Tracer(name string) *tracer { return &tracer{name} }

func (t *tracer) Start(ctx context.Context, name string) (context.Context, *span) {
	parent, _ := ctx.Value(key{}).(string)
	fmt.Fprintf(os.Stderr, "SPAN start %s parent=%s tracer=%s\n", name, parent, t.name)
	return context.WithValue(ctx, key{}, name), &span{name}
}

func (s *span) End() { fmt.Fprintf(os.Stderr, "SPAN end %s\n", s.name) }

type meter struct{ name string }

type inst struct{ name string }

func Meter(name string) metric.Meter { return meter{name} }

func describe(opts []metric.Option) string {
	var parts []string
	for _, o := range opts {
		if o.Unit != "" {
			parts = append(parts, "unit="+o.Unit)
		}
		if o.Bounds != nil {
			parts = append(parts, fmt.Sprintf("bounds=%d", len(o.Bounds)))
		}
	}
	return strings.Join(parts, ",")
}

func (m meter) make(kind, name string, opts []metric.Option) inst {
	fmt.Fprintf(os.Stderr, "METRIC new %s %s meter=%s %s\n", kind, name, m.name, describe(opts))
	return inst{name}
}

func (m meter) Float64Counter(n string, o ...metric.Option) (metric.Float64Counter, error) {
	return m.make("counter", n, o), nil
}

func (m meter) Float64Histogram(n string, o ...metric.Option) (metric.Float64Histogram, error) {
	return m.make("histogram", n, o), nil
}

func (m meter) Float64Gauge(n string, o ...metric.Option) (metric.Float64Gauge, error) {
	return m.make("gauge", n, o), nil
}

func (i inst) Add(ctx context.Context, v float64) {
	s, _ := ctx.Value(key{}).(string)
	fmt.Fprintf(os.Stderr, "METRIC add %s %g span=%s\n", i.name, v, s)
}

func (i inst) Record(ctx context.Context, v float64) {
	s, _ := ctx.Value(key{}).(string)
	fmt.Fprintf(os.Stderr, "METRIC record %s %g span=%s\n", i.name, v, s)
}
