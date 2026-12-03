package io.opentelemetry.api.metrics;

// Stub (see io.opentelemetry.api.GlobalOpenTelemetry).
public class LongCounterBuilder {
  private final Meter.Spec spec;

  LongCounterBuilder(Meter.Spec spec) {
    this.spec = spec;
  }

  public LongCounterBuilder setUnit(String unit) {
    spec.unit = unit;
    return this;
  }

  public DoubleCounterBuilder ofDoubles() {
    return new DoubleCounterBuilder(spec);
  }

  public LongCounter build() {
    return new LongCounter(spec.created("LongCounter"));
  }
}
