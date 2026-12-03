import { Icon } from "#design";
import arrow from "lucide-static/icons/arrow-right.svg?raw";
import check from "lucide-static/icons/circle-check.svg?raw";
import { Frame, Panel, Side } from "../art/frame.tsx";
import { holeText, ShapeSlot, Slot, Template } from "../art/template.tsx";
import { fieldsOf, ORDER_PAID, PARSER, RENAMED, REGISTRY, REPO, type RegistryEntry } from "../sample.ts";
import { Section } from "./section.tsx";
import art from "./art.module.css";
import styles from "./source.module.css";

const COLUMNS = 22;
const PITCH = 10;

// Every indexed statement as a dot, the ones sending lines filled first.
function Index() {
  return (
    <svg class={styles.dots} viewBox={`0 0 ${COLUMNS * PITCH} ${Math.ceil(REPO.statements / COLUMNS) * PITCH}`}>
      {Array.from({ length: REPO.statements }, (_, i) => (
        <circle class={i < REPO.sending ? styles.sending : undefined} cx={(i % COLUMNS) * PITCH + PITCH / 2} cy={Math.floor(i / COLUMNS) * PITCH + PITCH / 2} r="3" />
      ))}
    </svg>
  );
}

function Poster() {
  return (
    <div class={styles.poster} data-mock="" aria-hidden="true">
      <p class={styles.count}>
        <b>{REPO.statements}</b>
        <span>logging statements indexed</span>
      </p>
      <Index />
      <p class={styles.legend}>
        <span class={styles.sending}>{REPO.sending} send lines</span>
        <span>{REPO.statements - REPO.sending} have sent none yet</span>
      </p>
      <div class={styles.names}>
        <p class={styles.namesHead}>Name from the expression</p>
        {RENAMED.map((f) => (
          <p>
            <code>{f.expr}</code>
            <Icon svg={arrow} class={styles.arrow} />
            <code>{f.name}</code>
          </p>
        ))}
      </div>
    </div>
  );
}

const rate = (perHour: number) => (perHour >= 1000 ? `${(perHour / 1000).toFixed(1)}k/h` : `${perHour}/h`);

function Event(props: { entry: RegistryEntry }) {
  if (props.entry.spec === "none") {
    return (
      <span class={styles.event}>
        <span class={styles.status}>dormant</span>
      </span>
    );
  }
  const staged = props.entry.spec === "staged";
  return (
    <span class={[styles.event, staged && styles.proposed]}>
      {props.entry.statement.event}
      {staged && <span class={styles.status}>staged</span>}
    </span>
  );
}

export function Source() {
  return (
    <Section
      id="source"
      eyebrow="Source first"
      title="dipper knows your logs before they arrive."
      lede="It indexes every logging statement in your repo and names each field after the expression in the code."
    >
      <div class={styles.stage}>
        <p class="sr-only">
          The registry lists each logging statement dipper found in the repo, with its shape and event. Statements that
          have not sent a line yet are already listed with their fields: one has a parser staged under a proposed
          event name, and one is dormant, with no parser yet. The field order_id comes from the expression order.id.
        </p>
        <Frame path="registry">
          <Side active="registry" />
          <Panel
            area="registry"
            tabs={["Templates", "Parser specs", "Review"]}
            aside={
              <p class={art.meta}>
                <b>{REPO.statements}</b> indexed <i /> <b>{REPO.sending}</b> sending lines
              </p>
            }
          >
            <div class={styles.split}>
              <ul class={styles.list}>
                {REGISTRY.map((entry) => (
                  <li class={entry.statement === ORDER_PAID ? styles.selected : undefined}>
                    <span class={[styles.dot, entry.spec === "published" ? styles.live : styles.known]} />
                    <span class={styles.shape}>
                      <Template statement={entry.statement} hole={(f) => <ShapeSlot field={f} />} />
                    </span>
                    <span class={styles.where}>
                      {entry.statement.file}:{entry.statement.line}
                    </span>
                    <Event entry={entry} />
                    <span class={styles.rate}>{entry.spec === "published" ? rate(entry.perHour) : "no lines yet"}</span>
                  </li>
                ))}
              </ul>
              <div class={styles.detail}>
                <p class={styles.detailHead}>
                  <span>{ORDER_PAID.event}</span>
                  <span class={art.pill}>
                    <Icon svg={check} />
                    Parser tested
                  </span>
                </p>
                <p class={styles.detailWhere}>
                  {ORDER_PAID.file}:{ORDER_PAID.line}
                </p>
                <div class={styles.map}>
                  {fieldsOf(ORDER_PAID).map((f) => (
                    <p class={styles.mapRow}>
                      <code class={styles.expr}>{holeText(f)}</code>
                      <Icon svg={arrow} class={styles.arrow} />
                      <code class={styles.name}>
                        <Slot field={f}>{f.name}</Slot>
                      </code>
                      <span class={styles.type}>{f.type}</span>
                    </p>
                  ))}
                </div>
                <dl class={styles.facts}>
                  <div>
                    <dt>Spec</dt>
                    <dd>
                      v{PARSER.version}, {PARSER.tests} tests pass
                    </dd>
                  </div>
                  <div>
                    <dt>First seen</dt>
                    <dd>In the repo, before traffic</dd>
                  </div>
                </dl>
              </div>
            </div>
          </Panel>
        </Frame>
        <div class={[art.card, styles.float]} data-mock="" aria-hidden="true">
          <p class={art.cardHead}>Name from the expression</p>
          {RENAMED.map((f) => (
            <p class={styles.rename}>
              <code>{f.expr}</code>
              <Icon svg={arrow} class={styles.arrow} />
              <code>{f.name}</code>
            </p>
          ))}
        </div>
        <Poster />
      </div>
    </Section>
  );
}
