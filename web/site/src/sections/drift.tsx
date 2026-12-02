import { displayClass, Icon, insetClass, raisedClass } from "#design";
import pullRequestIcon from "lucide-static/icons/git-pull-request.svg?raw";
import section from "./section.module.css";
import styles from "./drift.module.css";

const before = "log.info`order ${order.id} paid ";
const after = " in ${ms}ms`;";

export function Drift() {
  return (
    <section id="drift" class={section.section} aria-labelledby="drift-title">
      <div class={section.wrap}>
        <h2 id="drift-title" class={[displayClass("md"), section.title]}>
          When a pull request changes a logging statement, dipper finds what it affects.
        </h2>
        <div class={[section.prose, section.twoUp]}>
          <p>
            dipper works out which fields, charts and alerts the change affects, and prepares the new parser before the
            code ships.
          </p>
          <p>
            dipper reads the pull request and writes nothing to it. The CLI has a <code>drift</code> command, so the
            same check runs in your CI.
          </p>
        </div>

        <div class={[raisedClass, styles.figure]}>
          <div class={styles.diff}>
            <p class={styles.head}>
              <Icon svg={pullRequestIcon} class={styles.icon} />
              src/orders/checkout.ts
            </p>
            <pre class={styles.listing}>
              <code>
                <span class={[styles.line, styles.del]}>
                  <span class={styles.sign} aria-hidden="true">
                    -
                  </span>
                  <span class="sr-only">Removed: </span>
                  {before}
                  <mark class={[section.hole, styles.hole]}>{"${cents}"}</mark>
                  {after}
                </span>
                <span class={[styles.line, styles.add]}>
                  <span class={styles.sign} aria-hidden="true">
                    +
                  </span>
                  <span class="sr-only">Added: </span>
                  {before}
                  <mark class={[section.hole, styles.hole]}>{"${amount}"}</mark>
                  {after}
                </span>
              </code>
            </pre>
          </div>
          <div class={styles.arrow} aria-hidden="true" />
          <div class={[insetClass, styles.report]}>
            <p class={styles.head}>
              Drift report <span class={styles.event}>order.paid</span>
            </p>
            <dl class={section.rows}>
              <div>
                <dt>Field</dt>
                <dd>
                  <code>cents</code> becomes <code>amount</code>
                </dd>
              </div>
              <div>
                <dt>Affects</dt>
                <dd>
                  The charts and alerts that read <code>cents</code>
                </dd>
              </div>
              <div>
                <dt>Parser</dt>
                <dd>New parser prepared before the code ships.</dd>
              </div>
            </dl>
          </div>
        </div>
      </div>
    </section>
  );
}
