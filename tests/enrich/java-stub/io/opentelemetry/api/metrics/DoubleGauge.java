package io.opentelemetry.api.metrics;

// Stub (see io.opentelemetry.api.GlobalOpenTelemetry).
public class DoubleGauge {
  private final Meter.Spec spec;

  DoubleGauge(Meter.Spec spec) {
    this.spec = spec;
  }

  public void set(double value) {
    spec.call("set", value);
  }
}
