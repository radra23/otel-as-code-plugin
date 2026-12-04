package io.opentelemetry.api.metrics;

// Stub (see io.opentelemetry.api.GlobalOpenTelemetry).
public class LongCounter {
  private final Meter.Spec spec;

  LongCounter(Meter.Spec spec) {
    this.spec = spec;
  }

  public void add(long value) {
    spec.call("add", value);
  }
}
