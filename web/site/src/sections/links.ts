import { buttonClass } from "#design";
import type { JSX } from "@solidjs/web";
import styles from "./links.module.css";

type Look = Parameters<typeof buttonClass>[0];

export function ctaClass(look: Look): JSX.ClassValue {
  return [buttonClass(look), styles.lift];
}

export const drawLinkClass = styles.draw;
