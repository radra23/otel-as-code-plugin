package com.example.shop;

import java.util.Map;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RestController;

@SpringBootApplication
@RestController
public class ShopApplication {
  public static void main(String[] args) {
    SpringApplication.run(ShopApplication.class, args);
  }

  @PostMapping("/orders/{id}")
  Map<String, Object> place(@PathVariable String id, @RequestBody Map<String, Object> body) {
    if (!"test-only".equals(System.getenv("SHOP_SECRET"))) {
      throw new IllegalStateException("SHOP_SECRET is not set");
    }
    return Map.of("id", id, "qty", body.get("qty"));
  }
}
