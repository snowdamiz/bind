import { Logo } from "#design";
import type { JSX } from "@solidjs/web";
import { appSignIn } from "../domain.ts";
import { ctaClass, drawLinkClass } from "./links.ts";
import { NAV } from "./nav.ts";
import section from "./section.module.css";
import styles from "./site-header.module.css";
import { ThemeToggle } from "./theme-toggle.tsx";

export function SiteHeader(props: { children?: JSX.Element }) {
  return (
    <header class={styles.header}>
      <div class={[section.wrap, styles.row]}>
        <a class={styles.home} href="/">
          <Logo />
        </a>
        <nav class={styles.nav} aria-label="Main">
          <ul>
            {NAV.map(([label, href]) => (
              <li>
                <a class={[drawLinkClass, styles.link]} href={href}>
                  {label}
                </a>
              </li>
            ))}
          </ul>
        </nav>
        <div class={styles.actions}>
          <ThemeToggle class={styles.wide} />
          <a class={[ctaClass({ variant: "ghost", size: "md" }), styles.wide]} href={appSignIn}>
            Sign in
          </a>
          <a class={ctaClass({ variant: "primary", size: "md" })} href={appSignIn}>
            Get started
          </a>
          {props.children}
        </div>
      </div>
    </header>
  );
}
