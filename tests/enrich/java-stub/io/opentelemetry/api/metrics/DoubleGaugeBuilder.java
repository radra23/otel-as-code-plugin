package io.opentelemetry.api.metrics;

// Stub (see io.opentelemetry.api.GlobalOpenTelemetry).
public class DoubleGaugeBuilder {
  private final Meter.Spec spec;

  DoubleGaugeBuilder(Meter.Spec spec) {
    this.spec = spec;
  }

  public DoubleGaugeBuilder setUnit(String unit) {
    spec.unit = unit;
    return this;
  }

  public DoubleGauge build() {
    return new DoubleGauge(spec.created("DoubleGauge"));
  }
}
