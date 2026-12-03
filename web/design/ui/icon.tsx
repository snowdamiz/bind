import styles from "./icon.module.css";

// Each lucide-static file opens with a license comment. The products credit Lucide once instead.
const bare = (svg: string) => svg.replace(/<!--[\s\S]*?-->\s*/g, "");

export function Icon(props: { svg: string; class?: string | undefined }) {
  return <span class={[styles.icon, props.class]} aria-hidden="true" innerHTML={bare(props.svg)} />;
}
