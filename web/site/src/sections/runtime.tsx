import { Icon } from "#design";
import sparkles from "lucide-static/icons/sparkles.svg?raw";
import search from "lucide-static/icons/search.svg?raw";
import gitPush from "lucide-static/icons/git-branch.svg?raw";
import message from "lucide-static/icons/message-square.svg?raw";
import shapes from "lucide-static/icons/shapes.svg?raw";
import plus from "lucide-static/icons/plus.svg?raw";
import { bars } from "../art/chart.ts";
import { Frame, Panel, Side } from "../art/frame.tsx";
import { Slot, Template } from "../art/template.tsx";
import { fieldsOf, LINES_PER_MINUTE, PARSER, render, REPARSE, SHAPE_LINES, TAIL, type LogLine } from "../sample.ts";
import { Section } from "./section.tsx";
import art from "./art.module.css";
import styles from "./runtime.module.css";

const OPENED: LogLine = TAIL[0];
// The spec that parses the opened line, as the log viewer and the phone funnel name it.
const Spec = () => (
  <>
    spec {OPENED.statement.event} v{PARSER.version}
  </>
);
const DAYS = { w: 300, h: 72 };

function Json() {
  return (
    <code class={styles.json}>
      {"{ "}
      <span class={styles.k}>"event"</span>: {JSON.stringify(OPENED.statement.event)}
      {fieldsOf(OPENED.statement).map((f) => (
        <>
          {", "}
          <Slot field={f}>{JSON.stringify(f.name)}</Slot>: {JSON.stringify(OPENED.values[f.name])}
        </>
      ))}
      {" }"}
    </code>
  );
}

const SHEAF = [2, 14, 26, 38, 50, 62, 74, 86, 98];

function Funnel() {
  return (
    <div class={[styles.drop, art.phoneOnly]} data-mock="funnel" aria-hidden="true">
      <p class={styles.many}>
        <b>{SHAPE_LINES.toLocaleString("en-US")}</b> lines
      </p>
      <svg class={styles.sheaf} viewBox="0 0 100 100" preserveAspectRatio="none">
        {SHEAF.map((x) => (
          <path d={`M${x} 0 C${x} 55 50 45 50 100`} />
        ))}
      </svg>
      <p class={styles.node}>1 shape</p>
      <span class={styles.stem} />
      <p class={[styles.node, styles.call]}>
        <Icon svg={sparkles} />1 model call
      </p>
      <span class={styles.stem} />
      <p class={styles.node}>
        <Spec />
      </p>
      <span class={styles.stem} />
      <p class={styles.line}>
        <Template statement={OPENED.statement} hole={(f) => <Slot field={f}>{OPENED.values[f.name]}</Slot>} />
      </p>
      <p class={styles.caption}>Parsed by code, no model call</p>
    </div>
  );
}

const WAKES = [
  [shapes, "New log shape"],
  [gitPush, "Code push"],
  [plus, "New field"],
  [message, "Question"],
] as const;

export function Runtime() {
  return (
    <Section
      id="runtime"
      eyebrow="Every line"
      title="Models write parsers, and plain code runs them."
      lede="Code that never calls a model parses each line within seconds."
    >
      <p class="sr-only">
        The log stream shows each line with its fields marked, such as {render(OPENED.statement, OPENED.values)} parsed into{" "}
        {fieldsOf(OPENED.statement)
          .map((f) => f.name)
          .join(", ")}
        .
      </p>
      <Frame path="logs" class={[styles.frame, art.wideOnly]}>
        <Side active="logs" />
        <Panel
          area="logs"
          aside={
            <p class={art.meta}>
              <span class={styles.live} />
              <b>{LINES_PER_MINUTE.toLocaleString("en-US")}</b> lines a minute
            </p>
          }
        >
          <p class={styles.query}>
            <Icon svg={search} />
            <span>service:storefront</span>
            <span class={styles.token}>parsed:true</span>
          </p>
          <div class={styles.stream}>
            {TAIL.map((row) => (
              <>
                <p class={[styles.row, row === OPENED && styles.open]}>
                  <span class={styles.time}>{row.at}</span>
                  <span class={styles.level}>info</span>
                  <span class={styles.msg}>
                    <Template statement={row.statement} hole={(f) => <Slot field={f}>{row.values[f.name]}</Slot>} />
                  </span>
                  <span class={styles.event}>{row.statement.event}</span>
                </p>
                {row === OPENED && (
                  <div class={styles.parsed}>
                    <Json />
                    <span class={styles.by}>
                      <Spec /> · no model call
                    </span>
                  </div>
                )}
              </>
            ))}
          </div>
        </Panel>
      </Frame>

      <div class={styles.bento}>
        <article class={styles.cell}>
          <div class={[styles.fig, art.wideOnly]} data-mock="fan-in" aria-hidden="true">
            <svg class={styles.funnel} viewBox="0 0 320 150">
              {[18, 40, 62, 84, 106, 128].map((y) => (
                <path class={styles.feed} d={`M8 ${y} C120 ${y} 150 75 206 75`} />
              ))}
              <path class={styles.one} d="M206 75 L312 75" />
            </svg>
            <span class={styles.lines}>
              <span>{SHAPE_LINES.toLocaleString("en-US")} lines</span>
            </span>
            <span class={[styles.chip, styles.shapeChip]}>1 shape</span>
            <span class={[styles.chip, styles.callChip]}>
              <Icon svg={sparkles} />1 model call
            </span>
          </div>
          <Funnel />
          <h3>One shape, one model call.</h3>
          <p>However many lines arrive.</p>
        </article>
        <article class={styles.cell}>
          <div class={[styles.fig, styles.wakeFig, art.wideOnly]} data-mock="wake" aria-hidden="true">
            <ul class={styles.wakes}>
              {WAKES.map(([icon, label]) => (
                <li>
                  <Icon svg={icon} />
                  {label}
                </li>
              ))}
            </ul>
            <svg class={styles.wakeLines} viewBox="0 0 120 160" preserveAspectRatio="none">
              {[20, 60, 100, 140].map((y) => (
                <path d={`M0 ${y} C60 ${y} 60 80 120 80`} />
              ))}
            </svg>
            <span class={styles.agent}>
              <Icon svg={sparkles} />
            </span>
          </div>
          <h3>Events wake the agent, not a clock.</h3>
          <p>New log shapes, pushes, new fields and questions.</p>
        </article>
        <article class={styles.cell}>
          <div class={[styles.fig, styles.daysFig]} data-mock="" aria-hidden="true">
            <span class={[styles.chip, styles.sweep]}>reparsed by code</span>
            <svg class={styles.days} data-chart="reparsed" viewBox={`0 0 ${DAYS.w} ${DAYS.h}`} preserveAspectRatio="none">
              {bars(REPARSE.linesPerDay, DAYS, 3).map((b) => (
                <rect x={b.x} y={b.y} width={b.w} height={b.h} rx="1.5" />
              ))}
            </svg>
            <p class={styles.dayAxis}>
              <span>{REPARSE.days} days ago</span>
              <span>now</span>
            </p>
          </div>
          <h3>Stored lines get parsed too.</h3>
          <p>Code reparses them, up to thirty days back.</p>
        </article>
      </div>
    </Section>
  );
}
