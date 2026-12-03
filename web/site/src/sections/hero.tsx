import { displayClass } from "#design";
import { InstallPlate, Pipeline } from "../art/pipeline.tsx";
import { listText } from "../art/template.tsx";
import { PERMISSIONS } from "../sample.ts";
import { WAITLIST_HREF } from "../waitlist.ts";
import { ctaClass } from "./links.ts";
import section from "./section.module.css";
import styles from "./hero.module.css";
import { waitlistCta } from "./waitlist.tsx";

export function Hero() {
  return (
    <section class={styles.hero} aria-labelledby="hero-title">
      <div class={styles.band} aria-hidden="true" />
      <div class={section.wrap}>
        <Pipeline
          copy={
            <>
              <h1 id="hero-title" class={[displayClass("xl"), styles.title]}>
                Your source code is the schema.
              </h1>
              <p class={styles.lede}>
                <strong>Coming soon.</strong> dipper reads your repo, then agents turn log shapes into typed events and build dashboards.
              </p>
              <div class={styles.ctas}>
                <a class={ctaClass({ variant: "primary", size: "lg" })} href={WAITLIST_HREF}>
                  {waitlistCta}
                </a>
                <a class={ctaClass({ variant: "secondary", size: "lg" })} href="#source">
                  See how it works
                </a>
              </div>
              <InstallPlate />
              <p class="sr-only">The dipper GitHub App is read-only. It sees {listText(PERMISSIONS)}.</p>
            </>
          }
        />
      </div>
    </section>
  );
}
