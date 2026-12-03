import { Icon } from "#design";
import sparkles from "lucide-static/icons/sparkles.svg?raw";
import check from "lucide-static/icons/check.svg?raw";
import arrow from "lucide-static/icons/arrow-right.svg?raw";
import { bars, linePath } from "../art/chart.ts";
import { Frame, Panel, Side } from "../art/frame.tsx";
import { Slot } from "../art/template.tsx";
import { CHANGELOG, DASHBOARD, FIRST_DASHBOARD, HOURLY, MS } from "../sample.ts";
import { Section } from "./section.tsx";
import art from "./art.module.css";
import styles from "./agent.module.css";

const T = { w: 84, h: 30, pad: 2 };

function Thumbs() {
  return (
    <span class={styles.thumbs}>
      <svg viewBox={`0 0 ${T.w} ${T.h}`} class={art.ink}>
        {bars(HOURLY.orders.slice(4), T, 2).map((b) => (
          <rect x={b.x} y={b.y} width={b.w} height={b.h} />
        ))}
      </svg>
      <svg viewBox={`0 0 ${T.w} ${T.h}`} class={art.ember}>
        <path d={linePath(HOURLY.cents, T)} />
      </svg>
      <svg viewBox={`0 0 ${T.w} ${T.h}`} class={art.amber}>
        <path d={linePath(HOURLY.p95, T, 340)} />
      </svg>
    </span>
  );
}

const OLD_MS = { ...MS, name: CHANGELOG.repaired.from };

// The agent builds the first dashboard once both hold.
const METERS = [
  { label: "Event types with a parser", had: FIRST_DASHBOARD.had.types, need: FIRST_DASHBOARD.need.types, chart: "parsers" },
  { label: "Events", had: FIRST_DASHBOARD.had.events, need: FIRST_DASHBOARD.need.events, chart: "events" },
];

const ENTRIES = [
  {
    time: CHANGELOG.built,
    title: `Built the ${DASHBOARD.name} dashboard`,
    note: `${FIRST_DASHBOARD.had.types} event types have parsers and ${FIRST_DASHBOARD.had.events} events exist.`,
    extra: () => <Thumbs />,
  },
  {
    time: CHANGELOG.added.at,
    title: `Added refunds by ${CHANGELOG.added.field}`,
    note: `${CHANGELOG.added.event} has a new field, ${CHANGELOG.added.field}.`,
    extra: undefined,
  },
  {
    time: CHANGELOG.repaired.at,
    title: `Repaired ${DASHBOARD.items.p95} on ${DASHBOARD.name}`,
    note: `Release ${CHANGELOG.repaired.release} renamed ${OLD_MS.name} to ${MS.name}. Fixed ${CHANGELOG.repaired.minutes} minutes after the first new line.`,
    extra: () => (
      <span class={styles.rename}>
        <code>
          <Slot field={OLD_MS}>{OLD_MS.name}</Slot>
        </code>
        <Icon svg={arrow} />
        <code>
          <Slot field={MS}>{MS.name}</Slot>
        </code>
      </span>
    ),
  },
  {
    time: CHANGELOG.reviewed.at,
    title: `Weekly review of ${DASHBOARD.name}`,
    note: `Checked its ${Object.keys(DASHBOARD.items).length} charts and tables against the last ${CHANGELOG.reviewed.days} days. Each still has data.`,
    extra: undefined,
  },
];

const [BUILT] = ENTRIES;

// The phone's outcome of the meters: the agent, then the dashboard it built.
function Built() {
  return (
    <div class={styles.built} data-mock="" aria-hidden="true">
      <span class={styles.stem} />
      <span class={styles.who}>
        <Icon svg={sparkles} />
      </span>
      <span class={styles.stem} />
      <div class={styles.result}>
        <p class={styles.line}>
          <b>{BUILT.title}</b>
          <span class={styles.time}>{BUILT.time}</span>
        </p>
        <Thumbs />
        <p class={styles.note}>Built from event types, fields and statistics, never from log text.</p>
      </div>
    </div>
  );
}

export function Agent() {
  return (
    <Section
      id="agent"
      eyebrow="Dashboards"
      title="Dashboards appear without a prompt."
      lede="The agent builds the first one from your events and reviews each dashboard weekly. Within five minutes it repairs a chart whose field went away."
    >
      <div class={styles.ground}>
        <p class="sr-only">
          The changelog shows the dashboard agent building the Checkout dashboard, adding a chart, repairing a chart after a
          field was renamed, and running its weekly review.
        </p>
        <Frame path="changelog" class={styles.frame}>
          <Side active="changelog" />
          <Panel area="changelog">
            <ol class={styles.log}>
              {ENTRIES.map((e) => (
                <li>
                  <span class={styles.who}>
                    <Icon svg={sparkles} />
                  </span>
                  <div class={styles.body}>
                    <p class={styles.line}>
                      <b>{e.title}</b>
                      <span class={styles.time}>{e.time}</span>
                    </p>
                    <p class={styles.note}>
                      <span class={styles.by}>Dashboard agent</span> {e.note}
                    </p>
                    {e.extra?.()}
                  </div>
                </li>
              ))}
            </ol>
          </Panel>
        </Frame>
        <div class={[art.card, styles.trigger]} data-mock="" aria-hidden="true">
          <p class={art.cardHead}>
            <Icon svg={sparkles} />
            First dashboard
          </p>
          <div class={styles.meters}>
            {METERS.map((m) => (
              <div class={styles.meter}>
                <span>{m.label}</span>
                <small>needs {m.need.toLocaleString("en-US")}</small>
                <b>{m.had.toLocaleString("en-US")}</b>
                <svg data-chart={m.chart} viewBox="0 0 100 6" preserveAspectRatio="none">
                  <rect class={styles.track} width="100" height="6" rx="3" />
                  <rect width={Math.min(1, m.had / m.need) * 100} height="6" rx="3" />
                </svg>
              </div>
            ))}
          </div>
          <p class={styles.ready}>
            <Icon svg={check} />
            Built from event types, fields and statistics, never from log text.
          </p>
        </div>
        <Built />
      </div>
    </Section>
  );
}
