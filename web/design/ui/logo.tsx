import icon from "../public/brand/icon.svg?raw";
import wordmark from "../public/brand/logo.svg?raw";
import styles from "./logo.module.css";

const ASSETS = { wordmark, icon } as const;

// Astro renders each section of the site apart, so Solid's createUniqueId repeats there.
let copies = 0;

// Inline and filled with --color-logo, so the mark follows the color scheme the page uses, including
// the site's theme toggle, which a picture switched by prefers-color-scheme cannot. A page holds several
// copies, so each scopes the asset's ids to itself, and its <use> elements draw from its own parts.
export function Logo(props: { size?: "sm" | "md" | "lg"; kind?: keyof typeof ASSETS }) {
  const scope = `logo${copies++}-`;
  return <span class={[styles.logo, styles[props.size ?? "md"]]} innerHTML={ASSETS[props.kind ?? "wordmark"].replace(/(\sid="|\shref="#)/g, `$1${scope}`)} />;
}
