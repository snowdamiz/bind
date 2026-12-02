import { displayClass, raisedClass } from "#design";
import section from "./section.module.css";
import styles from "./read-only.module.css";

const PERMISSIONS = ["Contents", "Pull requests", "Deployments", "Metadata"];

const NEVER = [
  ["Write permission", "None"],
  ["Opens pull requests", "Never"],
  ["Commits to your repo", "Never"],
];

export function ReadOnly() {
  return (
    <section id="read-only" class={section.section} aria-labelledby="read-only-title">
      <div class={[section.wrap, section.split]}>
        <div>
          <h2 id="read-only-title" class={[displayClass("md"), section.title]}>
            The GitHub install can only read your repo.
          </h2>
          <div class={section.prose}>
            <p>
              The GitHub App holds four read permissions and no write permission. dipper never opens pull requests or
              commits to your repo.
            </p>
            <p>
              It reads the code to index each logging statement, and it reads pull requests to find log changes before
              they ship.
            </p>
          </div>
        </div>
        <div class={[raisedClass, styles.sheet]}>
          <table class={styles.table}>
            <caption class="sr-only">The permissions the dipper GitHub App holds</caption>
            <thead>
              <tr>
                <th scope="col">Repository permission</th>
                <th scope="col">Access</th>
              </tr>
            </thead>
            <tbody>
              {PERMISSIONS.map((name) => (
                <tr>
                  <th scope="row">{name}</th>
                  <td>
                    <span class={styles.read}>Read</span>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
          <dl class={styles.never}>
            {NEVER.map(([term, value]) => (
              <div>
                <dt>{term}</dt>
                <dd>{value}</dd>
              </div>
            ))}
          </dl>
        </div>
      </div>
    </section>
  );
}
