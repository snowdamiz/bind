import styles from "./spinner.module.css";

export function Spinner(props: { label?: string }) {
  return (
    <span class={styles.wrap} role="status">
      <span class={styles.ring} aria-hidden="true" />
      <span class={props.label ? styles.label : "sr-only"}>{props.label ?? "Loading"}</span>
    </span>
  );
}
