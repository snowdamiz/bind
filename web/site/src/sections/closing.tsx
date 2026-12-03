import { displayClass, Icon, Logo } from "#design";
import check from "lucide-static/icons/check.svg?raw";
import lock from "lucide-static/icons/lock.svg?raw";
import { Mark } from "../art/marks.tsx";
import { listText, Slot, Template } from "../art/template.tsx";
import { appSignIn } from "../domain.ts";
import { FIRST_ORDER, ORDER_PAID, PERMISSIONS, PROJECT, REPO } from "../sample.ts";
import art from "./art.module.css";
import { ctaClass, drawLinkClass } from "./links.ts";
import { NAV } from "./nav.ts";
import section from "./section.module.css";
import styles from "./closing.module.css";

const BUILD_YEAR = new Date().getFullYear();

const STRANDS = ["ink", "ember", "amber"] as const;

export function Closing() {
  return (
    <section class={styles.closing} aria-labelledby="closing-title">
      <div class={section.wrap}>
        <div class={styles.panel}>
          <svg class={styles.strands} viewBox="0 0 1200 420" preserveAspectRatio="xMaxYMax slice" aria-hidden="true">
            {STRANDS.map((tone, i) => (
              <path
                class={[styles.strand, styles[tone]]}
                d={`M${660 + i * 40} 440 C ${780 + i * 30} 320, ${880 + i * 20} ${150 + i * 24}, 1220 ${96 + i * 30}`}
              />
            ))}
          </svg>
          <p class="sr-only">
            Connecting {PROJECT.slug} grants dipper {PERMISSIONS.length} read permissions. dipper indexes {REPO.statements} logging statements
            before any line arrives, then parses the first {ORDER_PAID.event} line.
          </p>
          <ol class={styles.steps} aria-hidden="true">
            <li class={[art.card, styles.step]} data-mock="">
              <p class={art.cardHead}>
                <Icon svg={check} class={styles.done} />
                Repo connected
              </p>
              <div class={styles.stepBody}>
                <p class={styles.repo}>
                  <Mark name="github" class={styles.mark} />
                  {PROJECT.slug}
                  <span class={art.pill}>
                    <Icon svg={lock} />
                    Read-only
                  </span>
                </p>
                <p class={styles.meta}>{listText(PERMISSIONS)}</p>
              </div>
            </li>
            <li class={[art.card, styles.step]} data-mock="">
              <p class={art.cardHead}>
                <Icon svg={check} class={styles.done} />
                Source indexed
              </p>
              <div class={styles.stepBody}>
                <p class={styles.count}>
                  <b>{REPO.statements}</b> logging statements
                </p>
                <p class={styles.meta}>0 lines received</p>
              </div>
            </li>
            <li class={[art.card, styles.step, styles.live]} data-mock="">
              <p class={art.cardHead}>
                <span class={styles.liveDot} />
                First line
                <code class={styles.event}>{ORDER_PAID.event}</code>
              </p>
              <div class={styles.stepBody}>
                <p class={styles.line}>
                  <Template statement={ORDER_PAID} hole={(f) => <Slot field={f}>{FIRST_ORDER[f.name]}</Slot>} />
                </p>
                <p class={styles.meta}>Parsed by code, no model call</p>
              </div>
            </li>
          </ol>
          <div class={styles.copy}>
            <h2 id="closing-title" class={[displayClass("lg"), styles.title]}>
              Connect a repo, then send your first line.
            </h2>
            <div class={styles.ctas}>
              <a class={[ctaClass({ variant: "secondary", size: "lg" }), styles.primary]} href={appSignIn}>
                Get started
              </a>
              <a class={[ctaClass({ variant: "ghost", size: "lg" }), styles.signIn]} href={appSignIn}>
                Sign in
              </a>
            </div>
            <p class={styles.note}>The GitHub install can only read. Signing in creates your account.</p>
          </div>
        </div>
      </div>
    </section>
  );
}

export function SiteFooter() {
  return (
    <footer class={styles.footer}>
      <div class={[section.wrap, styles.foot]}>
        <a class={styles.home} href="/">
          <Logo />
        </a>
        <nav aria-label="Sections">
          <ul class={styles.links}>
            {NAV.map(([label, href]) => (
              <li>
                <a class={drawLinkClass} href={href}>
                  {label}
                </a>
              </li>
            ))}
          </ul>
        </nav>
        <p class={styles.fine}>
          {`© ${BUILD_YEAR} dipper`}
          <a class={drawLinkClass} href="/credits/">
            Credits
          </a>
        </p>
      </div>
    </footer>
  );
}
