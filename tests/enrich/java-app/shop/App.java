// The HTTP side of the Java enrich fixture: the JDK's own HttpServer, which the OpenTelemetry Java
// agent traces, so an enriched method's span lands inside the request's trace.
package shop;

import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.util.Map;

public class App {
  public static void main(String[] args) throws IOException {
    int port = Integer.parseInt(System.getenv().getOrDefault("PORT", "8080"));
    Orders orders = new Orders();
    HttpServer server = HttpServer.create(new InetSocketAddress(port), 0);
    server.createContext("/health", ex -> respond(ex, 200, "{\"status\":\"ok\"}"));
    server.createContext("/checkout", ex -> handleCheckout(ex, orders));
    server.start();
    System.out.println("enrich-java listening on port " + port);
  }

  static void handleCheckout(HttpExchange ex, Orders orders) throws IOException {
    String query = ex.getRequestURI().getQuery();
    String cart = query != null && query.startsWith("cart=") ? query.substring(5) : "";
    try {
      Map<String, Object> out = orders.checkout(cart);
      respond(ex, 200, "{\"status\":\"" + out.get("status") + "\",\"totalCents\":" + out.get("totalCents") + "}");
    } catch (IllegalArgumentException e) {
      respond(ex, 400, e.getMessage());
    }
  }

  static void respond(HttpExchange ex, int code, String body) throws IOException {
    byte[] b = body.getBytes(StandardCharsets.UTF_8);
    ex.sendResponseHeaders(code, b.length);
    try (OutputStream os = ex.getResponseBody()) {
      os.write(b);
    }
  }
}
