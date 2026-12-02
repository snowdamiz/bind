import { createSignal, For, Show } from "solid-js";
import { Button } from "#design";
import styles from "./turn-demo.module.css";

const LINE = 'level=warn route=/checkout latency_ms=812 msg="slow upstream"';

function fields(line: string): [string, string][] {
  return [...line.matchAll(/(\w+)=("[^"]*"|\S+)/g)].map((m) => [m[1] ?? "", (m[2] ?? "").replace(/^"|"$/g, "")]);
}

export default function TurnDemo() {
  const [turned, setTurned] = createSignal(false);
  return (
    <div class={styles.demo}>
      <code class={styles.line}>{LINE}</code>
      <Button variant="primary" aria-pressed={turned() ? "true" : "false"} onClick={() => setTurned((t) => !t)}>
        {turned() ? "Show the raw line" : "Turn it into fields"}
      </Button>
      <Show when={turned()}>
        <dl class={styles.fields} data-testid="fields">
          <For each={fields(LINE)}>
            {([key, value]) => (
              <div class={styles.field}>
                <dt>{key}</dt>
                <dd>{value}</dd>
              </div>
            )}
          </For>
        </dl>
      </Show>
    </div>
  );
}
