import styles from "./logo.module.css";

// The approved logo from public/brand (docs/brand.md). The current surfaces follow
// the user's color scheme, so the variant is chosen by the same preference.
export function Logo(props: { size?: "md" | "lg" }) {
  return (
    <picture class={[styles.logo, styles[props.size ?? "md"]]}>
      <source srcset="/brand/logo-inverse.svg" media="(prefers-color-scheme: dark)" />
      <img src="/brand/logo.svg" alt="Logturn" width="540" height="112" />
    </picture>
  );
}
