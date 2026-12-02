import { Logo } from "#design";
import { appSignIn } from "../domain.ts";
import { ctaClass } from "./links.ts";
import section from "./section.module.css";
import styles from "./site-header.module.css";

export function SiteHeader() {
  return (
    <header class={styles.header}>
      <div class={[section.wrap, styles.row]}>
        <a class={styles.home} href="/">
          <Logo />
        </a>
        <a class={ctaClass({ variant: "secondary" })} href={appSignIn}>
          Sign in
        </a>
      </div>
    </header>
  );
}
