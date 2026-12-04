// See Test.java.
package org.junit.jupiter.api;

public final class Assertions {
    private Assertions() {
    }

    public static <V> V fail(String message) {
        throw new AssertionError(message);
    }
}
