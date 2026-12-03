// A stand-in for opentelemetry-instrumentation-annotations' @WithSpan, so tests/enrich.test.sh can
// compile and run enriched Java with no network: the same name, target and retention, and the one
// element the enrichment sets. The span itself is the Java agent's; tests/e2e/enrich.sh proves it.
package io.opentelemetry.instrumentation.annotations;

import java.lang.annotation.ElementType;
import java.lang.annotation.Retention;
import java.lang.annotation.RetentionPolicy;
import java.lang.annotation.Target;

@Retention(RetentionPolicy.RUNTIME)
@Target({ElementType.METHOD, ElementType.CONSTRUCTOR})
public @interface WithSpan {
  String value() default "";
}
