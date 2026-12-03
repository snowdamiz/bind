import { buttonClass, Icon } from "#design";
import moon from "lucide-static/icons/moon.svg?raw";
import sun from "lucide-static/icons/sun.svg?raw";
import styles from "./theme-toggle.module.css";

// theme.js handles the click and keeps aria-pressed in step with the page, so neither toggle needs hydration.

export function ThemeToggle(props: { class: string | undefined }) {
  return (
    <button type="button" class={[buttonClass({ variant: "ghost", size: "md" }), styles.icon, props.class]} data-theme-toggle="" aria-pressed="false" aria-label="Dark theme">
      <Icon svg={moon} class={styles.moon} />
      <Icon svg={sun} class={styles.sun} />
    </button>
  );
}

export function ThemeSwitch(props: { class: string | undefined }) {
  return (
    <button type="button" class={[styles.row, props.class]} data-theme-toggle="" aria-pressed="false">
      Dark theme
      <span class={styles.track} />
    </button>
  );
}
