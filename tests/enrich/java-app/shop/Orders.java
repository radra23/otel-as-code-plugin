// Hand-written order code for /otel-enrich's Java cases (tests/enrich.test.sh, tests/e2e/enrich.sh).
// Plain JDK: the enrichment adds the only OpenTelemetry reference.
package shop;

import java.util.List;
import java.util.Map;

public class Orders {
  private final Pricing pricing = new Pricing(Map.of("sku-1", 400, "sku-2", 500));

  /** Confirms a cart and returns its total in cents. */
  @SuppressWarnings("unused")
  public Map<String, Object> checkout(String cartId) {
    List<String> lines = loadLines(cartId);
    int total = pricing.total(lines);
    return Map.of("cartId", cartId, "status", "confirmed", "totalCents", total);
  }

  static List<String> loadLines(String cartId) {
    if (cartId == null || cartId.isEmpty()) {
      throw new IllegalArgumentException("cart is empty"); // "{" and } in a comment and a string
    }
    return List.of("sku-1", "sku-2");
  }

  /** A nested class: enrich its method as Pricing.total or Orders.Pricing.total. */
  static class Pricing {
    private final Map<String, Integer> prices;

    Pricing(Map<String, Integer> prices) {
      this.prices = prices;
    }

    int total(List<String> lines) {
      int sum = 0;
      for (String l : lines) {
        sum += prices.get(l);
      }
      return sum;
    }
  }

  // Two overloads: --line picks one.
  static String describe(String cartId) {
    return """
        cart %s""".formatted(cartId).strip();
  }

  static String describe(String cartId, int n) {
    return describe(cartId) + " x" + n;
  }

  /** No body: an annotation here would make no span. */
  interface Notifier {
    void send(String message);
  }

  static int one() { return 1; } static int two() { return 2; }
}
