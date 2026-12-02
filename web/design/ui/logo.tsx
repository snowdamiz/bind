import styles from "./logo.module.css";

export function Logo(props: { size?: "md" | "lg" }) {
  return (
    <picture class={[styles.logo, styles[props.size ?? "md"]]}>
      <source srcset="/brand/logo-inverse.svg" media="(prefers-color-scheme: dark)" />
      <img src="/brand/logo.svg" alt="dipper" width="466" height="112" />
    </picture>
  );
}
