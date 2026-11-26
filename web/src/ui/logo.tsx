import styles from "./logo.module.css";

export function Logo(props: { size?: "md" | "lg" }) {
  return (
    <span class={[styles.logo, styles[props.size ?? "md"]]}>
      <svg class={styles.mark} viewBox="0 0 32 32" aria-hidden="true">
        <rect width="32" height="32" rx="8" fill="currentColor" />
        <path d="M10 8h7.5a5 5 0 0 1 2.6 9.3A5.2 5.2 0 0 1 18 24h-8z" fill="none" stroke="var(--color-on-accent)" stroke-width="3" stroke-linejoin="round" />
        <path d="M10 16h8" stroke="var(--color-on-accent)" stroke-width="3" />
      </svg>
      <span class={styles.word}>Bind</span>
    </span>
  );
}
