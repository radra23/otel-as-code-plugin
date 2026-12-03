// Stub of the one OpenTelemetry API entry point an /otel-enrich Java metric uses, for
// tests/enrich.test.sh (no network). Same names and signatures as opentelemetry-api; each call is
// printed to stderr as a METRIC line. tests/e2e/enrich.sh compiles against the real API instead.
package io.opentelemetry.api;

import io.opentelemetry.api.metrics.Meter;

public final class GlobalOpenTelemetry {
  private GlobalOpenTelemetry() {}

  public static Meter getMeter(String instrumentationScopeName) {
    return new Meter(instrumentationScopeName);
  }
}
