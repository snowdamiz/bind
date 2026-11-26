import { createSignal, onCleanup } from "solid-js";
import checkIcon from "lucide-static/icons/check.svg?raw";
import copyIcon from "lucide-static/icons/copy.svg?raw";
import { Button } from "./button.tsx";
import { Icon } from "./icon.tsx";
import styles from "./code-block.module.css";

type CopyState = "idle" | "copied" | "failed";

const ANNOUNCEMENT: Record<CopyState, string> = {
  idle: "",
  copied: "Copied to the clipboard.",
  failed: "Copy failed. Select the text and copy it.",
};

export function CodeBlock(props: { label: string; code: string }) {
  const [copy, setCopy] = createSignal<CopyState>("idle");
  let reset: ReturnType<typeof setTimeout> | undefined;
  onCleanup(() => clearTimeout(reset));

  async function run() {
    clearTimeout(reset);
    try {
      await navigator.clipboard.writeText(props.code);
      setCopy("copied");
    } catch {
      setCopy("failed");
    }
    reset = setTimeout(() => setCopy("idle"), 2500);
  }

  return (
    <figure class={styles.block}>
      <figcaption class={styles.caption}>
        <span>{props.label}</span>
        <Button variant="ghost" size="sm" onClick={run} aria-label={`Copy ${props.label.toLowerCase()}`}>
          <Icon svg={copy() === "copied" ? checkIcon : copyIcon} />
          Copy
        </Button>
      </figcaption>
      <pre class={styles.code}>
        <code>{props.code}</code>
      </pre>
      <span class={copy() === "failed" ? styles.failed : "sr-only"} role="status">
        {ANNOUNCEMENT[copy()]}
      </span>
    </figure>
  );
}
