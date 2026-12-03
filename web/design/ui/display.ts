import type { JSX } from "@solidjs/web";
import styles from "./display.module.css";

export type DisplaySize = "2xs" | "xs" | "sm" | "md" | "lg" | "xl";

export function displayClass(size: DisplaySize): JSX.ClassValue {
  return [styles.display, styles[`size-${size}`]];
}
