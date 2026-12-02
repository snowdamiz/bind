import { displayClass } from "#design";
import { appSignIn } from "../domain.ts";
import { ctaClass, drawLinkClass } from "./links.ts";
import section from "./section.module.css";
import styles from "./closing.module.css";

const BUILD_YEAR = new Date().getFullYear();

const LINKS = [
  ["How it works", "#how"],
  ["Read-only install", "#read-only"],
  ["Drift", "#drift"],
  ["The spec", "#spec"],
  ["Price", "#price"],
];

export function Closing() {
  return (
    <section class={styles.band} aria-labelledby="closing-title">
      <div class={[section.wrap, styles.closing]}>
        <h2 id="closing-title" class={displayClass("xl")}>
          dipper reads your repo before your first log line arrives.
        </h2>
        <div class={styles.body}>
          <p>dipper indexes your logging statements first, so the first line you send already has a shape.</p>
          <div class={styles.ctas}>
            <a class={ctaClass({ variant: "accent", size: "lg" })} href={appSignIn}>
              Get started
            </a>
            <a class={[ctaClass({ variant: "ghost", size: "lg" }), styles.signIn]} href={appSignIn}>
              Sign in
            </a>
          </div>
          <p class={styles.note}>The GitHub install can only read. Signing in creates your account.</p>
        </div>
      </div>
    </section>
  );
}

export function SiteFooter() {
  return (
    <footer class={styles.band}>
      <div class={section.wrap}>
        <div class={styles.foot}>
          <nav aria-label="Sections">
            <ul class={styles.links}>
              {LINKS.map(([label, href]) => (
                <li>
                  <a class={[drawLinkClass, styles.link]} href={href}>
                    {label}
                  </a>
                </li>
              ))}
            </ul>
          </nav>
          <p class={styles.fine}>{`© ${BUILD_YEAR} dipper`}</p>
        </div>
      </div>
    </footer>
  );
}
