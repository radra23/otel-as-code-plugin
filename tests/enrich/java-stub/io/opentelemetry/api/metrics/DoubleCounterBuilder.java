package io.opentelemetry.api.metrics;

// Stub (see io.opentelemetry.api.GlobalOpenTelemetry).
public class DoubleCounterBuilder {
  private final Meter.Spec spec;

  DoubleCounterBuilder(Meter.Spec spec) {
    this.spec = spec;
  }

  public DoubleCounterBuilder setUnit(String unit) {
    spec.unit = unit;
    return this;
  }

  public DoubleCounter build() {
    return new DoubleCounter(spec.created("DoubleCounter"));
  }
}
