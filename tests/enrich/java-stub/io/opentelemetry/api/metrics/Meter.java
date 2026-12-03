package io.opentelemetry.api.metrics;

// Stub (see io.opentelemetry.api.GlobalOpenTelemetry).
public class Meter {
  final String scope;

  public Meter(String scope) {
    this.scope = scope;
  }

  public LongCounterBuilder counterBuilder(String name) {
    return new LongCounterBuilder(new Spec(scope, name, "counter"));
  }

  public DoubleHistogramBuilder histogramBuilder(String name) {
    return new DoubleHistogramBuilder(new Spec(scope, name, "histogram"));
  }

  public DoubleGaugeBuilder gaugeBuilder(String name) {
    return new DoubleGaugeBuilder(new Spec(scope, name, "gauge"));
  }

  // What a builder collected; created() prints the METRIC new line.
  static final class Spec {
    final String scope, name, kind;
    String unit = "";
    int bounds = -1;

    Spec(String scope, String name, String kind) {
      this.scope = scope;
      this.name = name;
      this.kind = kind;
    }

    Spec created(String type) {
      System.err.println("METRIC new " + kind + " " + type + " " + name + " meter=" + scope + " unit=" + unit
          + (bounds >= 0 ? " bounds=" + bounds : ""));
      return this;
    }

    void call(String what, Object value) {
      System.err.println("METRIC " + what + " " + name + " " + value);
    }
  }
}
