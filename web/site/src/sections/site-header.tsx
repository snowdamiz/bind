import { buttonClass, Logo } from "#design";
import { appSignIn } from "../domain.ts";
import styles from "./site-header.module.css";

export function SiteHeader() {
  return (
    <header class={styles.header}>
      <a class={styles.home} href="/">
        <Logo />
      </a>
      <nav aria-label="Primary">
        <a class={buttonClass({ variant: "secondary" })} href={appSignIn}>
          Sign in
        </a>
      </nav>
    </header>
  );
}
