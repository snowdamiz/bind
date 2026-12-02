import { displayClass, Icon } from "#design";
import type { JSX } from "@solidjs/web";
import lockIcon from "lucide-static/icons/lock.svg?raw";
import { appSignIn } from "../domain.ts";
import { ctaClass } from "./links.ts";
import section from "./section.module.css";
import styles from "./hero.module.css";

export function Hero(props: { children?: JSX.Element }) {
  return (
    <section class={styles.hero} aria-labelledby="hero-title">
      <div class={[section.wrap, styles.grid]}>
        <div class={styles.copy}>
          <h1 id="hero-title" class={[displayClass("lg"), styles.title]}>
            Logging with a schema from your source code.
          </h1>
          <p class={styles.lede}>
            Connect a GitHub repo through an install that can only read. dipper is logging and analytics run by agents.
            It indexes every logging statement before the first line arrives, then builds typed events and dashboards
            without a prompt.
          </p>
          <div class={styles.ctas}>
            <a class={ctaClass({ variant: "accent", size: "lg" })} href={appSignIn}>
              Get started
            </a>
            <a class={ctaClass({ variant: "secondary", size: "lg" })} href="#how">
              See how it works
            </a>
          </div>
          <p class={styles.plate}>
            <Icon svg={lockIcon} class={styles.lock} />
            <span>
              <strong>The GitHub install can only read.</strong> It holds four read permissions and no write permission.
            </span>
          </p>
        </div>
        <div class={styles.figure}>{props.children}</div>
      </div>
    </section>
  );
}
