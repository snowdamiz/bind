import { Icon } from "#design";
import shapesIcon from "lucide-static/icons/shapes.svg?raw";
import sparkles from "lucide-static/icons/sparkles.svg?raw";
import clock from "lucide-static/icons/clock.svg?raw";
import chevron from "lucide-static/icons/chevron-down.svg?raw";
import lockIcon from "lucide-static/icons/lock.svg?raw";
import check from "lucide-static/icons/check.svg?raw";
import fileCode from "lucide-static/icons/file-code.svg?raw";
import type { JSX } from "@solidjs/web";
import { CENTS, CHECKOUT, DASHBOARD, fieldsOf, HOURLY, isField, MS, ORDER_ID, ORDER_PAID, ORDERS, REPO, type Field } from "../sample.ts";
import art from "../sections/art.module.css";
import { areaPath, bars, linePath } from "./chart.ts";
import { Frame, Panel, Side } from "./frame.tsx";
import { Mark } from "./marks.tsx";
import { Call, CALL_OPEN, holeText, listText, ShapeSlot, Template } from "./template.tsx";
import frame from "./frame.module.css";
import styles from "./pipeline.module.css";

const FIELDS = fieldsOf(ORDER_PAID);
const TILES = [
  { title: DASHBOARD.items.orders, query: `count(${ORDER_PAID.event})` },
  { title: DASHBOARD.items.revenue, query: `sum(${CENTS.name}) / 100` },
  { title: DASHBOARD.items.p95, query: `p95(${MS.name})` },
];
const tone = (f: Field) => art[f.tone];

// A measure from pipeline.module.css or frame.module.css, which own the layout: "640px" or "2ch".
function measure(values: CSSModuleClasses, name: string): number {
  const value = parseFloat(values[name] ?? "");
  if (Number.isNaN(value)) throw new Error(`The stylesheet has no @value ${name}.`);
  return value;
}
const m = (name: string) => measure(styles, name);

// Geist Mono sets every character 0.6em wide, which is also what 1ch measures in it.
const ADVANCE = 0.6;

// On a phone the logging line breaks before this field and goes on after this indent.
const BREAK = { before: CENTS, indent: "    " };

type Hole = { from: number; to: number; row: number };

// Each field's hole as the character columns it spans and the row it sits on, and the column where the
// last row ends, after the call's closing backtick and the semicolon. Wide, the line is one row holding
// the line number, the indent and the whole call; on a phone it holds the call alone and breaks before
// BREAK.before.
function holes(phone: boolean) {
  const start = (phone ? 0 : m("lnWidth") + m("lnGap") + CHECKOUT.indent.length) + CALL_OPEN.length;
  const line = ORDER_PAID.segments.reduce<{ column: number; row: number; holes: Map<string, Hole> }>(
    ({ column, row, holes }, s) => {
      const broken = phone && s === BREAK.before;
      const at = broken ? BREAK.indent.length : column;
      const on = broken ? row + 1 : row;
      if (!isField(s)) return { column: at + s.length, row: on, holes };
      const to = at + holeText(s).length;
      return { column: to, row: on, holes: holes.set(s.name, { from: at, to, row: on }) };
    },
    { column: start, row: 0, holes: new Map() },
  );
  return { ...line, end: line.column + "`;".length };
}
const WIDE = new Map([...holes(false).holes].map(([name, h]) => [name, (h.from + h.to) / 2]));
// On a phone each strand leaves the middle of its hole and drops through the rows under it. A hole on
// an upper row leaves from its part past the last row's end, so its strand passes no other hole.
const BROKEN = holes(true);
const PHONE = new Map(
  [...BROKEN.holes].map(([name, h]) => {
    const under = BROKEN.row - h.row;
    const from = under ? Math.max(h.from, BROKEN.end) : h.from;
    if (h.to - from < 1) throw new Error(`On a phone the hole of ${name} has no column past the end of the row under it, so its strand would cross that row.`);
    return [name, { column: (from + h.to) / 2, under }];
  }),
);
// The order of the strands along the phone's broken line, which the cells and tiles take on a phone.
const PHONE_RANK = new Map([...PHONE].sort((a, b) => a[1].column - b[1].column).map(([name], rank) => [name, rank]));

// The wide layout, in the stage's pixels: where each wire leaves a hole, meets the event card and
// lands on the dashboard's first row.
const CODE = { textX: m("codeLeft") + m("codePad"), char: ADVANCE * m("codeSize"), holeY: m("tabHeight") + m("linePad") + (CHECKOUT.before.length + 1) * m("lineHeight") };
const EVENT = { left: m("eventLeft"), width: m("eventWidth"), top: m("eventTop"), bottom: m("eventTop") + m("eventHeadHeight") + m("shapeHeight") + m("cellsHeight") };
const TILES_LEFT = measure(frame, "sideWidth") + measure(frame, "panelPadInline");
const TILE = (m("stageWidth") - TILES_LEFT - measure(frame, "panelInset") - measure(frame, "panelPadInline") - 2 * m("tileGap")) / 3;
const FRAME_TOP = m("frameTop");

const holeX = (f: Field) => CODE.textX + CODE.char * (WIDE.get(f.name) ?? 0);
const cellX = (i: number) => EVENT.left + (EVENT.width * (i + 0.5)) / 3;
const tileX = (i: number) => TILES_LEFT + (TILE + m("tileGap")) * i + TILE / 2;
// A third of a narrow column, for the straight strands below the wide layout.
const third = (i: number) => `${((i + 0.5) / 3) * 100}%`;

function Description() {
  return (
    <p class="sr-only">
      The logging call <Call statement={ORDER_PAID} /> in {ORDER_PAID.file} becomes the event {ORDER_PAID.event}, with{" "}
      {listText(FIELDS.map((f) => `${f.type === "int" ? "an int" : "a string"} ${f.name}`))}. The dashboard agent charts{" "}
      {listText(TILES.map((t) => `${t.title} as ${t.query}`))} on a dashboard page named {DASHBOARD.name}.
    </p>
  );
}

const curve = (x1: number, y1: number, x2: number, y2: number) => {
  const mid = (y1 + y2) / 2;
  return `M${x1} ${y1} C${x1} ${mid} ${x2} ${mid} ${x2} ${y2}`;
};

function LogCall() {
  return (
    <Call
      statement={ORDER_PAID}
      fn={styles.fn}
      hole={(f) => (
        <>
          {f === BREAK.before && <span class={styles.brk}>{`\n${BREAK.indent}`}</span>}
          <span class={[styles.hole, tone(f)]} data-f={f.name}>
            {holeText(f)}
          </span>
        </>
      )}
    />
  );
}

function CodeCard() {
  const first = ORDER_PAID.line - CHECKOUT.before.length;
  return (
    <div class={[styles.card, styles.code]} data-mock="" aria-hidden="true">
      <p class={styles.tab}>
        <Icon svg={fileCode} class={styles.mark} />
        {ORDER_PAID.file}
        <span class={styles.indexed}>
          <Icon svg={check} />
          {REPO.statements} logging statements indexed
        </span>
      </p>
      <div class={styles.lines}>
        {CHECKOUT.before.map((text, i) => (
          <p class={styles.ctx}>
            <span class={styles.ln}>{first + i}</span>
            {text}
          </p>
        ))}
        <p class={styles.focus}>
          <span class={styles.ln}>{ORDER_PAID.line}</span>
          <span class={styles.indent}>{CHECKOUT.indent}</span>
          <LogCall />;
        </p>
        {CHECKOUT.after.map((text, i) => (
          <p class={styles.ctx}>
            <span class={styles.ln}>{ORDER_PAID.line + 1 + i}</span>
            {text}
          </p>
        ))}
      </div>
    </div>
  );
}

function EventCard() {
  return (
    <div class={[styles.card, styles.event]} data-mock="" aria-hidden="true">
      <p class={styles.eventHead}>
        <Icon svg={shapesIcon} class={styles.eventIcon} />
        <span class={styles.eventName}>{ORDER_PAID.event}</span>
        <span class={styles.tag}>event</span>
      </p>
      <p class={styles.shape}>
        <Template statement={ORDER_PAID} hole={(f) => <ShapeSlot field={f} />} />
      </p>
      <div class={styles.cells}>
        {FIELDS.map((f) => (
          <p class={[styles.cell, tone(f), styles[`rank${PHONE_RANK.get(f.name)}`]]} data-f={f.name}>
            <span class={styles.cellName}>{f.name}</span>
            <span class={styles.cellType}>{f.type}</span>
          </p>
        ))}
      </div>
    </div>
  );
}

export function InstallPlate() {
  return (
    <p class={styles.plate} data-mock="" aria-hidden="true">
      <Mark name="github" class={styles.plateMark} />
      dipper GitHub App
      <span class={styles.readOnly}>
        <Icon svg={lockIcon} />
        Read-only
      </span>
    </p>
  );
}

const MINI = { w: 120, h: 44, pad: 2 };
const BIG = { w: 560, h: 120, pad: 2 };

const number = (n: number) => n.toLocaleString("en-US");

// A metric tile as the app draws one: its title, the value, the change against the period before and a sparkline.
function Metric(props: { field: Field; title: string; value: string; now: number; before: number; better: "up" | "down"; children: JSX.Element }) {
  const change = Math.round((props.now / props.before - 1) * 100);
  return (
    <div class={[styles.tile, tone(props.field), styles[`rank${PHONE_RANK.get(props.field.name)}`]]} data-f={props.field.name}>
      <p class={styles.tileHead}>
        <span>{props.title}</span>
        <span class={[styles.change, change >= 0 === (props.better === "up") ? styles.better : styles.worse]}>
          {change >= 0 ? "+" : "\u2212"}
          {Math.abs(change)}%
        </span>
      </p>
      <p class={styles.kpi}>{props.value}</p>
      {props.children}
    </div>
  );
}

function Dashboard() {
  return (
    <Frame path={`dashboards/${DASHBOARD.name.toLowerCase()}`} class={styles.frame}>
      <Side active="dashboards" />
      <Panel
        area="dashboards"
        tabs={DASHBOARD.pages}
        controls={
          <span class={styles.range}>
            <Icon svg={clock} />
            {DASHBOARD.range}
            <Icon svg={chevron} />
          </span>
        }
        aside={
          <p class={styles.built}>
            <Icon svg={sparkles} />
            Built by the dashboard agent
          </p>
        }
      >
        <div class={styles.tiles}>
          <Metric field={ORDER_ID} title={DASHBOARD.items.orders} value={number(DASHBOARD.count)} now={DASHBOARD.count} before={DASHBOARD.previous.count} better="up">
            <svg class={styles.mini} viewBox={`0 0 ${MINI.w} ${MINI.h}`} preserveAspectRatio="none">
              {bars(HOURLY.orders, MINI, 3).map((b) => (
                <rect class={styles.bar} x={b.x} y={b.y} width={b.w} height={b.h} />
              ))}
            </svg>
          </Metric>
          <Metric field={CENTS} title={DASHBOARD.items.revenue} value={`$${number(DASHBOARD.dollars)}`} now={DASHBOARD.dollars} before={DASHBOARD.previous.dollars} better="up">
            <svg class={styles.mini} viewBox={`0 0 ${MINI.w} ${MINI.h}`} preserveAspectRatio="none">
              <path class={styles.area} d={areaPath(HOURLY.cents, MINI)} />
              <path class={styles.stroke} d={linePath(HOURLY.cents, MINI)} pathLength="1" />
            </svg>
          </Metric>
          <Metric field={MS} title={DASHBOARD.items.p95} value={`${DASHBOARD.p95} ms`} now={DASHBOARD.p95} before={DASHBOARD.previous.p95} better="down">
            <svg class={styles.mini} viewBox={`0 0 ${MINI.w} ${MINI.h}`} preserveAspectRatio="none">
              <path class={styles.stroke} d={linePath(HOURLY.p95, MINI, 340)} pathLength="1" />
            </svg>
          </Metric>
        </div>
        <div class={styles.row2}>
          <div class={[styles.tile, styles.wide, tone(CENTS)]}>
            <p class={styles.tileHead}>{DASHBOARD.items.revenueByHour}</p>
            <svg class={styles.big} viewBox={`0 0 ${BIG.w} ${BIG.h}`} preserveAspectRatio="none">
              <path class={styles.area} d={areaPath(HOURLY.cents, BIG)} />
              {[0.25, 0.5, 0.75].map((t) => (
                <line class={styles.grid} x1="0" x2={BIG.w} y1={BIG.h * t} y2={BIG.h * t} />
              ))}
              <path class={styles.stroke} d={linePath(HOURLY.cents, BIG)} pathLength="1" />
            </svg>
            <p class={styles.axis}>
              <span>{HOURLY.from}</span>
              <span>{HOURLY.to}</span>
            </p>
          </div>
          <div class={[styles.tile, styles.table]}>
            <p class={styles.tileHead}>{DASHBOARD.items.latest}</p>
            <table>
              <thead>
                <tr>
                  {FIELDS.map((f) => (
                    <th class={f.type === "int" ? styles.num : undefined}>{f.name}</th>
                  ))}
                </tr>
              </thead>
              <tbody>
                {ORDERS.map((order) => (
                  <tr>
                    {FIELDS.map((f) => (
                      <td class={f.type === "int" ? styles.num : undefined}>{order[f.name]}</td>
                    ))}
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </div>
      </Panel>
    </Frame>
  );
}

// The straight strands below the wide layout. Into the event, each leaves its hole's column, as the
// wide line or the phone's broken line has it, and lands on its cell's third. On a phone a strand from
// an upper row starts that many rows up, under its hole. Out of it, each drops from its cell to the
// tile under it, in the order the cells take. Ports mark where they meet a card, as in the wide layout.
function Drops(props: { drop: "into" | "out" }) {
  return (
    <svg class={[styles.drops, styles[props.drop]]} aria-hidden="true">
      {FIELDS.map((f, i) => {
        const phone = third(PHONE_RANK.get(f.name) ?? i);
        const hole = PHONE.get(f.name)!;
        return (
          <g class={[styles.strand, tone(f)]} data-f={f.name}>
            {props.drop === "into" ? (
              <>
                <line class={[styles.wire, art.wideOnly]} data-drop="into" x1={`${WIDE.get(f.name)}ch`} y1="0" x2={third(i)} y2="100%" pathLength="1" />
                <line class={[styles.wire, art.phoneOnly]} data-drop="into" x1={`${hole.column}ch`} y1={`${-hole.under * m("phoneLineHeight")}em`} x2={phone} y2="100%" pathLength="1" />
                <circle class={[styles.port, art.wideOnly]} cx={third(i)} cy="100%" r="3.5" />
                <circle class={[styles.port, art.phoneOnly]} cx={phone} cy="100%" r="3.5" />
              </>
            ) : (
              <>
                <line class={[styles.wire, styles.late, art.wideOnly]} data-drop="out" x1={third(i)} y1="0" x2={third(i)} y2="100%" pathLength="1" />
                <line class={[styles.wire, styles.late, art.phoneOnly]} data-drop="out" x1={phone} y1="0" x2={phone} y2="100%" pathLength="1" />
                <circle class={[styles.port, art.wideOnly]} cx={third(i)} cy="0" r="3.5" />
                <circle class={[styles.port, art.phoneOnly]} cx={phone} cy="0" r="3.5" />
                <circle class={[styles.port, styles.late, art.wideOnly]} cx={third(i)} cy="100%" r="4" />
                <circle class={[styles.port, styles.late, art.phoneOnly]} cx={phone} cy="100%" r="4" />
              </>
            )}
          </g>
        );
      })}
    </svg>
  );
}

export function Pipeline(props: { copy: JSX.Element }) {
  return (
    <div class={styles.stage}>
      <div class={styles.copy}>{props.copy}</div>
      <Description />
      <svg class={styles.wires} viewBox={`0 0 ${m("stageWidth")} ${FRAME_TOP}`} aria-hidden="true">
        {FIELDS.map((field, i) => {
          const into = curve(holeX(field), CODE.holeY, cellX(i), EVENT.top);
          const out = curve(cellX(i), EVENT.bottom, tileX(i), FRAME_TOP);
          return (
            <g class={[styles.strand, tone(field)]} data-f={field.name}>
              <path class={styles.wire} data-drop="into" d={into} pathLength="1" />
              <path class={[styles.wire, styles.late]} data-drop="out" d={out} pathLength="1" />
              <path class={styles.pulse} d={into} pathLength="1" />
              <path class={[styles.pulse, styles.late]} d={out} pathLength="1" />
              <circle class={styles.port} cx={cellX(i)} cy={EVENT.top} r="3.5" />
              <circle class={styles.port} cx={cellX(i)} cy={EVENT.bottom} r="3.5" />
              <circle class={[styles.port, styles.late]} cx={tileX(i)} cy={FRAME_TOP} r="4" />
            </g>
          );
        })}
      </svg>
      <CodeCard />
      <Drops drop="into" />
      <EventCard />
      <Drops drop="out" />
      <Dashboard />
    </div>
  );
}
