import styles from "./icon.module.css";

export function Icon(props: { svg: string; class?: string | undefined }) {
  return <span class={[styles.icon, props.class]} aria-hidden="true" innerHTML={props.svg} />;
}
