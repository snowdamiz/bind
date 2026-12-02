import { createSignal } from "solid-js";
import { Button, Icon, raisedClass } from "#design";
import replayIcon from "lucide-static/icons/rotate-ccw.svg?raw";
import section from "../sections/section.module.css";
import styles from "./trace-figure.module.css";

type Field = "order_id" | "cents" | "ms";

const FIELDS: { name: Field; type: "string" | "int"; from: string; chart: string | null; at: string | undefined }[] = [
  { name: "order_id", type: "string", from: "order.id", chart: null, at: styles.atOrderId },
  { name: "cents", type: "int", from: "cents", chart: "sum(cents)", at: styles.atCents },
  { name: "ms", type: "int", from: "ms", chart: "p95(ms)", at: styles.atMs },
];


function Label(props: { stage: string; name: string; meta: string }) {
  return (
    <p class={styles.label} aria-hidden="true">
      <span class={styles.stage}>{props.stage}</span>
      <span class={styles.name}>{props.name}</span>
      <span class={styles.meta}>{props.meta}</span>
    </p>
  );
}

const open = "${";

const SPOKEN_TYPE = { string: "a string", int: "an int" } as const;

const fieldNamed = (name: string | null | undefined) => FIELDS.find((field) => field.name === name);

const fieldOf = (target: Element) => fieldNamed(target.closest("[data-f]")?.getAttribute("data-f"))?.name ?? null;

const pinnedAnnouncement = (field: (typeof FIELDS)[number]) =>
  `${field.name}: from ${open}${field.from}} in the source, ${SPOKEN_TYPE[field.type]} field, ${field.chart ? `charted as ${field.chart}` : "not charted"}.`;

const DESCRIPTION =
  "dipper indexes the call log.info`order ${order.id} paid ${cents} in ${ms}ms` as one shape with three holes. " +
  "The holes become the fields order_id, a string, cents, an int, and ms, an int, of the event order.paid, " +
  "and the agent charts count(order.paid), sum(cents) and p95(ms).";

const Wrap = () => <span class={styles.wrap}>{"\n"}</span>;

export default function TraceFigure() {
  let figure!: HTMLElement;
  const [pinned, setPinned] = createSignal<Field | null>(null);
  const [preview, setPreview] = createSignal<Field | null>(null);
  const announcement = () => {
    const field = fieldNamed(pinned());
    return field ? pinnedAnnouncement(field) : "";
  };
  const replay = () => {
    figure.removeAttribute("data-draw");
    void figure.offsetWidth;
    figure.setAttribute("data-draw", "");
  };

  return (
    <figure
      ref={(el) => (figure = el)}
      class={[raisedClass, styles.trace]}
      data-draw=""
      aria-label="One logging statement, from source to dashboard"
      data-focus={preview() ?? pinned() ?? undefined}
      onPointerOver={(e) => {
        if (e.pointerType === "mouse") setPreview(fieldOf(e.target));
      }}
      onPointerLeave={() => setPreview(null)}
      onFocusIn={(e) => setPreview(e.target.matches(":focus-visible") ? fieldOf(e.target) : null)}
      onFocusOut={() => setPreview(null)}
    >
      <p class="sr-only">{DESCRIPTION}</p>
      <p class="sr-only" role="status">
        {announcement()}
      </p>

      <div class={styles.row} aria-hidden="true">
        <Label stage="A" name="Source" meta="src/orders/checkout.ts" />
        <div class={styles.line}>
          <span class={styles.fn}>log.info</span>
          <span class={styles.punct}>`</span>
          <span class={styles.str}>{"order "}</span>
          <span class={[section.hole, styles.hole]} data-f="order_id">
            <span class={styles.punct}>{open}</span>order.id<span class={styles.punct}>{"}"}</span>
          </span>
          <span class={styles.str}>{" paid "}</span>
          <Wrap />
          <span class={[section.hole, styles.hole]} data-f="cents">
            <span class={styles.punct}>{open}</span>cents<span class={styles.punct}>{"}"}</span>
          </span>
          <span class={styles.str}>{" in "}</span>
          <span class={[section.hole, styles.hole]} data-f="ms">
            <span class={styles.punct}>{open}</span>ms<span class={styles.punct}>{"}"}</span>
          </span>
          <span class={styles.str}>ms</span>
          <span class={styles.punct}>`;</span>
        </div>
      </div>

      <div class={styles.row} aria-hidden="true">
        <Label stage="B" name="Shape" meta="indexed from the repo" />
        <div class={[styles.line, styles.shape]}>
          {"         order "}
          <span class={[section.chip, styles.chip, styles.w11]} data-f="order_id">
            order_id
          </span>
          {" paid "}
          <Wrap />
          <span class={[section.chip, styles.chip, styles.w8]} data-f="cents">
            cents
          </span>
          {" in "}
          <span class={[section.chip, styles.chip, styles.w5]} data-f="ms">
            ms
          </span>
          ms
        </div>
      </div>

      <div class={styles.row}>
        <Label stage="C" name="Fields" meta="event order.paid" />
        <div class={[styles.line, styles.fields]}>
          {FIELDS.map((field) => (
            <button
              type="button"
              class={[styles.lead, field.at]}
              data-f={field.name}
              aria-pressed={pinned() === field.name ? "true" : "false"}
              onClick={() => setPinned((current) => (current === field.name ? null : field.name))}
            >
              <span class={styles.leadName}>{field.name}</span>
              <span class={styles.leadType}>{field.type}</span>
              <span class={styles.leadFrom}>from {field.from}</span>
            </button>
          ))}
        </div>
      </div>

      <div class={[styles.row, styles.boardRow]}>
        <div class={styles.boardHead}>
          <Label stage="D" name="Dashboard" meta="built by the agent" />
          <Button variant="ghost" size="sm" class={styles.replay} onClick={replay}>
            <Icon svg={replayIcon} />
            Replay
          </Button>
        </div>
        <div class={styles.board} aria-hidden="true">
          <div class={styles.tile}>
            <p class={styles.query}>count(order.paid)</p>
            <svg class={[styles.chart, styles.bars]} viewBox="0 0 240 72" preserveAspectRatio="none">
              <rect x="2" y="40" width="14" height="32" />
              <rect x="22" y="30" width="14" height="42" />
              <rect x="42" y="36" width="14" height="36" />
              <rect x="62" y="22" width="14" height="50" />
              <rect x="82" y="28" width="14" height="44" />
              <rect x="102" y="18" width="14" height="54" />
              <rect x="122" y="24" width="14" height="48" />
              <rect x="142" y="12" width="14" height="60" />
              <rect x="162" y="20" width="14" height="52" />
              <rect x="182" y="8" width="14" height="64" />
              <rect x="202" y="16" width="14" height="56" />
              <rect x="222" y="6" width="14" height="66" />
            </svg>
          </div>
          <div class={styles.tile} data-f="cents">
            <p class={styles.query}>{fieldNamed("cents")?.chart}</p>
            <svg class={styles.chart} viewBox="0 0 240 72" preserveAspectRatio="none">
              <path class={styles.area} d="M0 58 L20 52 L40 55 L60 44 L80 47 L100 36 L120 40 L140 28 L160 31 L180 20 L200 24 L220 13 L240 10 L240 72 L0 72 Z" />
              <path class={styles.stroke} pathLength="1" d="M0 58 L20 52 L40 55 L60 44 L80 47 L100 36 L120 40 L140 28 L160 31 L180 20 L200 24 L220 13 L240 10" />
            </svg>
          </div>
          <div class={styles.tile} data-f="ms">
            <p class={styles.query}>{fieldNamed("ms")?.chart}</p>
            <svg class={styles.chart} viewBox="0 0 240 72" preserveAspectRatio="none">
              <path class={styles.stroke} pathLength="1" d="M0 30 L20 26 L40 33 L60 22 L80 28 L100 18 L120 30 L140 24 L160 16 L180 27 L200 21 L220 25 L240 19" />
            </svg>
          </div>
        </div>
      </div>
    </figure>
  );
}
