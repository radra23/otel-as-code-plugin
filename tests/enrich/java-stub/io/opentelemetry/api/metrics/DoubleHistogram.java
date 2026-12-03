package io.opentelemetry.api.metrics;

// Stub (see io.opentelemetry.api.GlobalOpenTelemetry).
public class DoubleHistogram {
  private final Meter.Spec spec;

  DoubleHistogram(Meter.Spec spec) {
    this.spec = spec;
  }

  public void record(double value) {
    spec.call("record", value);
  }
}
