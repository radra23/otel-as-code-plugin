package io.opentelemetry.api.metrics;

// Stub (see io.opentelemetry.api.GlobalOpenTelemetry).
public class DoubleCounter {
  private final Meter.Spec spec;

  DoubleCounter(Meter.Spec spec) {
    this.spec = spec;
  }

  public void add(double value) {
    spec.call("add", value);
  }
}
