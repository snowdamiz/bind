import { Icon } from "#design";
import compare from "lucide-static/icons/git-compare.svg?raw";
import pr from "lucide-static/icons/git-pull-request.svg?raw";
import x from "lucide-static/icons/x.svg?raw";
import check from "lucide-static/icons/check.svg?raw";
import chart from "lucide-static/icons/chart-line.svg?raw";
import bell from "lucide-static/icons/bell.svg?raw";
import lock from "lucide-static/icons/lock.svg?raw";
import corner from "lucide-static/icons/corner-down-right.svg?raw";
import type { JSX } from "@solidjs/web";
import { Mark } from "../art/marks.tsx";
import { Call, holeText, Slot } from "../art/template.tsx";
import { CHECKOUT, DASHBOARD, DRIFT_PR, ORDER_PAID, PARSER, PROJECT, REPO, SLOW_ALERT } from "../sample.ts";
import { Section } from "./section.tsx";
import art from "./art.module.css";
import styles from "./drift.module.css";

const CHART = DASHBOARD.items.p95;
const job = (name: string) => `${DRIFT_PR.workflow} / ${name}`;
const FAILED = DRIFT_PR.checks.find((c) => !c.passed)!;
const FINDING = `${DRIFT_PR.finding} is breaking. ${DRIFT_PR.removed.name} feeds ${CHART} on ${DASHBOARD.name} and the alert ${SLOW_ALERT.name}.`;

function Breaking(props: { class?: JSX.ClassValue }) {
  return (
    <span class={[art.pill, art.hot, props.class]}>
      <Icon svg={x} />
      breaking
    </span>
  );
}

const NextParser = () => (
  <>
    <code>{ORDER_PAID.event}</code> parser v{PARSER.version + 1}
  </>
);

function Line(props: { a?: number; b?: number; kind?: "del" | "add"; children: JSX.Element }) {
  return (
    <p class={[styles.line, props.kind && styles[props.kind]]}>
      <span class={styles.n}>{props.a ?? ""}</span>
      <span class={styles.n}>{props.b ?? ""}</span>
      <span class={styles.sign}>{props.kind === "del" ? "-" : props.kind === "add" ? "+" : ""}</span>
      <span class={styles.code}>{props.children}</span>
    </p>
  );
}

function Breaks() {
  return (
    <div class={[styles.breaks, art.phoneOnly]} data-mock="breaks" aria-hidden="true">
      <div class={[art.card, styles.breaking]}>
        <p class={[art.cardHead, styles.breakingHead]}>
          <Icon svg={pr} />
          PR #{DRIFT_PR.number}
          <code>{job(FAILED.job)}</code>
        </p>
        <Breaking class={styles.verdict} />
        <code class={styles.removed}>
          <span class={styles.gone}>{DRIFT_PR.removed.name}</span>
        </code>
        <code class={styles.why}>{DRIFT_PR.finding}</code>
      </div>
      <svg class={styles.fork} viewBox="0 0 100 40" preserveAspectRatio="none">
        <path d="M50 0 V20 M25 40 V20 H75 V40" />
      </svg>
      <div class={styles.hits}>
        <p class={art.card}>
          <Icon svg={chart} />
          <b>{CHART}</b>
          Chart
        </p>
        <p class={art.card}>
          <Icon svg={bell} />
          <b>{SLOW_ALERT.name}</b>
          Alert
        </p>
      </div>
      <p class={styles.staged}>
        <Icon svg={check} />
        <NextParser /> staged
      </p>
    </div>
  );
}

export function Drift() {
  return (
    <Section
      id="drift"
      class={styles.band}
      inverse
      eyebrow="Drift"
      title="Catch logging changes before they ship."
      lede="When a pull request changes a logging statement, dipper lists the fields, charts and alerts it affects and prepares the new parser."
    >
      <div class={styles.stage}>
        <p class="sr-only">
          A pull request removes {DRIFT_PR.removed.name} from the {ORDER_PAID.event} logging call. The team's own CI job runs{" "}
          {DRIFT_PR.command} and fails with one breaking finding, because {DRIFT_PR.removed.name} feeds the {CHART} chart on{" "}
          {DASHBOARD.name} and the {SLOW_ALERT.name} alert. dipper staged version {PARSER.version + 1} of the parser, and it writes nothing to the pull request.
        </p>
        <div class={[styles.pr, art.wideOnly]} data-mock="pull-request" aria-hidden="true">
          <div class={styles.prHead}>
            <p class={styles.repo}>
              <Mark name="github" class={styles.mark} />
              {PROJECT.slug}
            </p>
            <p class={styles.prTitle}>
              {DRIFT_PR.title} <span class={styles.num}>#{DRIFT_PR.number}</span>
            </p>
            <p class={styles.prMeta}>
              <span class={styles.state}>
                <Icon svg={pr} />
                Open
              </span>
              {DRIFT_PR.commits} commit into <code>{REPO.base}</code> from <code>{DRIFT_PR.branch}</code>
            </p>
            <p class={styles.tabs}>
              <span>Conversation</span>
              <span>Commits {DRIFT_PR.commits}</span>
              <span>Checks {DRIFT_PR.checks.length}</span>
              <span class={styles.tabOn}>Files changed {DRIFT_PR.files.length}</span>
            </p>
          </div>
          <div class={styles.file}>
            <p class={styles.fileHead}>
              <span class={styles.delta}>
                <b class={styles.plus}>+1</b> <b class={styles.minus}>-1</b>
              </span>
              <span>{ORDER_PAID.file}</span>
            </p>
            <div class={styles.diff}>
              {CHECKOUT.before.slice(-2).map((text, i) => {
                const n = ORDER_PAID.line - 2 + i;
                return (
                  <Line a={n} b={n}>
                    {text}
                  </Line>
                );
              })}
              <Line a={ORDER_PAID.line} kind="del">
                {CHECKOUT.indent}
                <Call statement={ORDER_PAID} hole={(f) => (f === DRIFT_PR.removed ? <span class={styles.gone}>{holeText(f)}</span> : holeText(f))} />;
              </Line>
              <Line b={ORDER_PAID.line} kind="add">
                {CHECKOUT.indent}
                <Call statement={DRIFT_PR.after} />;
              </Line>
              <div class={styles.note}>
                <p class={styles.noteHead}>
                  <Icon svg={x} />
                  Check failure on line {ORDER_PAID.line} <span>{job(FAILED.job)}</span>
                </p>
                <p class={styles.output}>
                  {DRIFT_PR.command}: {FINDING}
                </p>
              </div>
              {CHECKOUT.after.map((text, i) => {
                const n = ORDER_PAID.line + 1 + i;
                return (
                  <Line a={n} b={n}>
                    {text}
                  </Line>
                );
              })}
            </div>
          </div>
          <ul class={styles.checks}>
            {DRIFT_PR.checks.map((c) => (
              <li class={c.passed ? undefined : styles.fail}>
                <Icon svg={c.passed ? check : x} />
                <b>{job(c.job)}</b>{" "}
                {c.passed ? (
                  "passed"
                ) : (
                  <>
                    <code class={styles.run}>$ {DRIFT_PR.command}</code> 1 breaking finding
                  </>
                )}
              </li>
            ))}
          </ul>
        </div>

        <div class={[art.card, styles.inbox, art.wideOnly]} data-mock="inbox" aria-hidden="true">
          <p class={art.cardHead}>
            <Icon svg={compare} />
            Drift <span class={styles.inboxPr}>PR #{DRIFT_PR.number}</span>
          </p>
          <div class={styles.finding}>
            <p class={styles.findingHead}>
              <Breaking />
              <code>{DRIFT_PR.finding}</code>
              <code>
                <Slot field={DRIFT_PR.removed}>{DRIFT_PR.removed.name}</Slot>
              </code>
            </p>
            <p class={styles.hit}>
              <Icon svg={corner} />
              <Icon svg={chart} class={styles.hitIcon} />
              {DASHBOARD.name} <span>{CHART}</span>
            </p>
            <p class={styles.hit}>
              <Icon svg={corner} />
              <Icon svg={bell} class={styles.hitIcon} />
              Alert <span>{SLOW_ALERT.name}</span>
            </p>
          </div>
          <div class={styles.finding}>
            <p class={styles.findingHead}>
              <span class={art.pill}>
                <Icon svg={check} />
                staged
              </span>
              <NextParser />
            </p>
            <p class={styles.hitNote}>Goes live when the commit lands.</p>
          </div>
          <p class={styles.readOnly}>
            <Icon svg={lock} />
            Writes nothing to the pull request
          </p>
        </div>
        <Breaks />
      </div>
    </Section>
  );
}
