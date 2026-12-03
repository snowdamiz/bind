import { displayClass } from "#design";
import section from "./section.module.css";
import styles from "./credits.module.css";

// lucide: the text of lucide-static's LICENSE file, which the ISC and MIT licenses ask to keep with the icons.
export function Credits(props: { lucide: string }) {
  return (
    <div class={[section.wrap, styles.credits]}>
      <h1 class={displayClass("sm")}>Credits</h1>
      <section aria-labelledby="credits-marks">
        <h2 id="credits-marks">Names and marks</h2>
        <p>GitHub and the GitHub logo are trademarks of GitHub, Inc. Node.js is a trademark of the OpenJS Foundation.</p>
        <p>OpenTelemetry is a trademark of The Linux Foundation. Bun, Deno, Swift and Slack are trademarks of their owners.</p>
        <p>The site names them to say what dipper works with. None of them endorses dipper.</p>
      </section>
      <section aria-labelledby="credits-fonts">
        <h2 id="credits-fonts">Fonts</h2>
        <p>Geist and Geist Mono are by The Geist Project Authors, under the SIL Open Font License 1.1.</p>
      </section>
      <section aria-labelledby="credits-icons">
        <h2 id="credits-icons">Icons</h2>
        <p>The interface icons are Lucide icons. Some of them come from Feather. Their licenses follow in full.</p>
        <pre class={styles.license}>{props.lucide.trim()}</pre>
      </section>
    </div>
  );
}
