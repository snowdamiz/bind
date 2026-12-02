import { displayClass, raisedClass } from "#design";
import { drawLinkClass } from "./links.ts";
import section from "./section.module.css";
import styles from "./claims.module.css";

const CLAIMS = [
  {
    title: "The schema comes from your source.",
    text: "dipper indexes every logging statement in the connected repo before the first line arrives. Field names come from the expression text in the code.",
    link: "See how it works",
    href: "#how",
  },
  {
    title: "The install is read-only.",
    text: "The GitHub App holds four read permissions and no write permission. It never opens pull requests or commits to your repo.",
    link: "See the permissions",
    href: "#read-only",
  },
  {
    title: "Dashboards appear without a prompt.",
    text: "The dashboard agent builds the first dashboard from your events and keeps it current.",
    link: "See when it builds",
    href: "#dashboards",
  },
  {
    title: "AI is in the price.",
    text: "One price per GB ingested. AI included. Unlimited seats.",
    link: "See the meter",
    href: "#price",
  },
  {
    title: "The parser is yours to read and keep.",
    text: "Each parser is a declarative spec with tests. The CLI pulls every spec into your repo.",
    link: "Read a spec",
    href: "#spec",
  },
];

export function Claims() {
  return (
    <section id="claims" class={section.section} aria-labelledby="claims-title">
      <div class={section.wrap}>
        <h2 id="claims-title" class={[displayClass("md"), section.title]}>
          What is different about dipper
        </h2>
        <ul class={styles.claims}>
          {CLAIMS.map((claim) => (
            <li class={[raisedClass, styles.claim]}>
              <h3 class={styles.title}>{claim.title}</h3>
              <p class={styles.text}>{claim.text}</p>
              <a class={[drawLinkClass, styles.link]} href={claim.href}>
                {claim.link}
              </a>
            </li>
          ))}
        </ul>
        <p class={styles.note}>
          We found no vendor that generates parsers from source code. Other parser generators take log samples as input.
        </p>
      </div>
    </section>
  );
}
