import { displayClass, insetClass, raisedClass } from "#design";
import section from "./section.module.css";
import styles from "./how.module.css";

const LINES = [
  ["8f2a91", "1299", "41"],
  ["3c07de", "4500", "38"],
  ["b91f40", "899", "52"],
  ["77ac13", "12000", "47"],
  ["e4d902", "2350", "36"],
  ["0a6b5f", "1299", "44"],
  ["5e81c7", "640", "61"],
];

const WAKES = [
  ["A new kind of log line", "The agent writes a parser for the new shape."],
  ["A code push", "dipper indexes the changed logging statements."],
  ["A new field", "The dashboard agent adds what the field makes possible."],
  ["A question", "Chat runs queries and answers from the results."],
];

export function How() {
  return (
    <section id="how" aria-labelledby="how-title">
      <div class={[section.section, section.wrap]}>
        <h2 id="how-title" class={[displayClass("md"), section.title]}>
          The agent reads shapes, not lines.
        </h2>
        <div class={[section.prose, section.twoUp]}>
          <p>
            A shape is one logging statement, and a million lines of it are still one shape. The agent sees each shape
            once, with the code that wrote it and five sample lines, and writes a parser. A shape costs one model call
            however many lines it has.
          </p>
          <p>
            From then on, plain code handles every line of that shape within seconds, and that code never calls a model.
            Code also reparses the lines you already stored, up to 30 days back.
          </p>
        </div>

        <div class={[raisedClass, styles.collapse]}>
          <div class={styles.lines} aria-hidden="true">
            {LINES.map(([id, cents, ms], i) => (
              <p class={i < 4 ? undefined : i < 5 ? styles.fade1 : styles.fade2}>
                <span class={styles.lit}>order</span> {id} <span class={styles.lit}>paid</span> {cents}{" "}
                <span class={styles.lit}>in</span> {ms}
                <span class={styles.lit}>ms</span>
              </p>
            ))}
            <p class={styles.more}>and every later line of this statement</p>
          </div>
          <div class={styles.brace} aria-hidden="true" />
          <div class={[insetClass, styles.shape]}>
            <p class={styles.shapeHead}>
              <span>One shape</span>
              <span class={styles.shapeMeta}>src/orders/checkout.ts</span>
            </p>
            <p class={styles.template}>
              order <span class={[section.chip, styles.chip]}>order_id</span> paid{" "}
              <span class={[section.chip, styles.chip]}>cents</span> in <span class={[section.chip, styles.chip]}>ms</span>ms
            </p>
            <dl class={[section.rows, styles.rows]}>
              <div>
                <dt>Model calls</dt>
                <dd>One, for the whole shape</dd>
              </div>
              <div>
                <dt>Later lines</dt>
                <dd>Plain code, within seconds</dd>
              </div>
            </dl>
          </div>
        </div>
      </div>

      <div class={[section.section, section.wrap]}>
        <h3 class={displayClass("sm")}>Events wake the agent, not a clock.</h3>
        <p class={styles.subtext}>
          A few jobs do run on a clock. dipper checks alert rules every minute, refreshes field statistics once a
          day and reviews each dashboard once a week. Of these, only the weekly review can call a model.
        </p>
        <ol class={styles.track}>
          {WAKES.map(([name, did]) => (
            <li class={styles.wake}>
              <span class={styles.mark} aria-hidden="true" />
              <span class={styles.wakeName}>{name}</span>
              <span class={styles.wakeDid}>{did}</span>
            </li>
          ))}
        </ol>

        <dl class={styles.notes}>
          <div id="dashboards" class={[styles.note, styles.noteWide]}>
            <dt>Dashboards</dt>
            <dd>
              The dashboard agent builds the first dashboard once 3 event types have a parser and 200 events exist, or
              10 minutes after the first event. It adds charts as new data allows, repairs a chart within 5 minutes
              when its field goes away, and reviews each dashboard weekly. It works from summaries of event types,
              fields and statistics, never from log text.
            </dd>
          </div>
          <div class={styles.note}>
            <dt>Alerts</dt>
            <dd>dipper checks every alert each minute against the latest numbers, without a model.</dd>
          </div>
          <div class={styles.note}>
            <dt>Chat</dt>
            <dd>Ask a question. Chat answers from queries it runs, and you can save the answer to a page.</dd>
          </div>
        </dl>
      </div>
    </section>
  );
}
