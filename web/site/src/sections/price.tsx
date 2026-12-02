import { displayClass, raisedClass } from "#design";
import section from "./section.module.css";
import styles from "./price.module.css";

export function Price() {
  return (
    <section id="price" class={section.section} aria-labelledby="price-title">
      <div class={[section.wrap, section.split]}>
        <div>
          <h2 id="price-title" class={[displayClass("md"), section.title]}>
            One meter. AI included.
          </h2>
          <div class={section.prose}>
            <p>One price per GB ingested. AI included. Unlimited seats.</p>
          </div>
        </div>
        <div class={[raisedClass, styles.meter]}>
          <div class={styles.dial} aria-hidden="true">
            <div class={styles.ruler} />
            <div class={styles.needle}>
              <span class={styles.needleLabel}>GB ingested</span>
            </div>
          </div>
          <dl class={section.rows}>
            <div>
              <dt>Meter</dt>
              <dd>GB ingested</dd>
            </div>
            <div>
              <dt>AI use</dt>
              <dd>Included, with a fair-use allowance</dd>
            </div>
            <div>
              <dt>Seats</dt>
              <dd>Unlimited</dd>
            </div>
          </dl>
        </div>
      </div>
    </section>
  );
}
