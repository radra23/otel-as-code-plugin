package io.opentelemetry.api.metrics;

import java.util.List;

// Stub (see io.opentelemetry.api.GlobalOpenTelemetry).
public class DoubleHistogramBuilder {
  private final Meter.Spec spec;

  DoubleHistogramBuilder(Meter.Spec spec) {
    this.spec = spec;
  }

  public DoubleHistogramBuilder setUnit(String unit) {
    spec.unit = unit;
    return this;
  }

  public DoubleHistogramBuilder setExplicitBucketBoundariesAdvice(List<Double> bucketBoundaries) {
    spec.bounds = bucketBoundaries.size();
    return this;
  }

  public DoubleHistogram build() {
    return new DoubleHistogram(spec.created("DoubleHistogram"));
  }
}
