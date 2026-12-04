// The two JUnit Jupiter names the generated Java test uses, with JUnit's signatures, so
// tests/telemetry-test.test.sh can compile it offline. tests/e2e/telemetry-test.sh runs it on real JUnit.
package org.junit.jupiter.api;

import java.lang.annotation.ElementType;
import java.lang.annotation.Retention;
import java.lang.annotation.RetentionPolicy;
import java.lang.annotation.Target;

@Target({ElementType.ANNOTATION_TYPE, ElementType.METHOD})
@Retention(RetentionPolicy.RUNTIME)
public @interface Test {
}
