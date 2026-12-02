import { buttonClass } from "#design";
import styles from "./hero.module.css";

export function Hero() {
  return (
    <section class={styles.hero} aria-labelledby="hero-title">
      <h1 id="hero-title" class={styles.title}>
        Every log line, turned into fields.
      </h1>
      <p class={styles.lede}>dipper reads your code to learn the shape of your logs.</p>
      <a class={buttonClass({ variant: "secondary", size: "lg" })} href="#demo">
        See a line turn
      </a>
    </section>
  );
}
