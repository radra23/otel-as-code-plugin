// Package metric is a stub of the part of go.opentelemetry.io/otel/metric that /otel-enrich's Go
// metrics use, for tests/enrich.test.sh: the enriched code builds and runs against it with no
// network. The real signatures take more options; the calls the enrichment writes fit both.
package metric

import "context"

// Option is WithUnit's or WithExplicitBucketBoundaries' result.
type Option struct {
	Unit   string
	Bounds []float64
}

func WithUnit(u string) Option { return Option{Unit: u} }

func WithExplicitBucketBoundaries(b ...float64) Option { return Option{Bounds: b} }

type Float64Counter interface {
	Add(ctx context.Context, v float64)
}

type Float64Histogram interface {
	Record(ctx context.Context, v float64)
}

type Float64Gauge interface {
	Record(ctx context.Context, v float64)
}

type Meter interface {
	Float64Counter(name string, opts ...Option) (Float64Counter, error)
	Float64Histogram(name string, opts ...Option) (Float64Histogram, error)
	Float64Gauge(name string, opts ...Option) (Float64Gauge, error)
}
