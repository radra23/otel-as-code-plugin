// Hand-written order code for /otel-enrich's Go cases (tests/enrich.test.sh, tests/e2e/enrich.sh).
// Plain standard library: the enrichment adds the only OpenTelemetry import.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
)

// Store keeps the carts in memory.
type Store struct {
	prices map[string]int
}

var errEmptyCart = errors.New("cart is empty")

// Checkout confirms a cart and returns its total in cents.
func Checkout(ctx context.Context, store *Store, cartID string) (map[string]any, error) {
	lines, err := loadLines(ctx, cartID)
	if err != nil {
		return nil, err
	}
	total := store.Total(ctx, lines)
	return map[string]any{"cartId": cartID, "status": "confirmed", "totalCents": total}, nil
}

func loadLines(ctx context.Context, cartID string) ([]string, error) {
	if cartID == "" {
		return nil, errEmptyCart
	}
	return []string{"sku-1", "sku-2"}, nil // "{" and } in a comment must not confuse the scanner
}

// Total is a method: enrich it as Store.Total.
func (s *Store) Total(ctx context.Context, lines []string) int {
	sum := 0
	for _, l := range lines {
		sum += s.prices[l]
	}
	return sum
}

// HandleCheckout is a net/http handler: its span starts from the request's context.
func HandleCheckout(w http.ResponseWriter, r *http.Request) {
	out, err := Checkout(r.Context(), defaultStore, r.URL.Query().Get("cart"))
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(out)
}

// describe has no context: a span around it would start a new trace, so it is refused.
func describe(cartID string) string {
	return "cart " + cartID
}

var defaultStore = &Store{prices: map[string]int{"sku-1": 400, "sku-2": 500}}
