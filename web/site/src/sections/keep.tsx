import { Icon } from "#design";
import check from "lucide-static/icons/check.svg?raw";
import folder from "lucide-static/icons/folder.svg?raw";
import { bars } from "../art/chart.ts";
import { Mark } from "../art/marks.tsx";
import { fieldsOf, isField, ORDER_PAID, ORDERS, PARSER, PROJECT, PULL, render, USAGE } from "../sample.ts";
import { Section } from "./section.tsx";
import art from "./art.module.css";
import styles from "./keep.module.css";

const FIELDS = fieldsOf(ORDER_PAID);
const TESTED = ORDERS[0];
const yamlValue = (v: string | number | undefined) => (typeof v === "number" ? String(v) : JSON.stringify(v));

const SPEC = [
  ["event", `: ${ORDER_PAID.event}`],
  ["source", `: { path: ${ORDER_PAID.file}, line: ${ORDER_PAID.line} }`],
  ["match", ":"],
  ["  kind", ": text"],
  ["  segments", `: [${ORDER_PAID.segments.map((s) => (isField(s) ? s.name : JSON.stringify(s))).join(", ")}]`],
  ["fields", ":"],
  ...FIELDS.map((f) => ["  - ", `{ name: ${f.name}, type: ${f.type}, ${f.unit ? `unit: ${f.unit}, ` : ""}expr: ${f.expr} }`]),
  ["tests", ":"],
  ["  - line", `: ${JSON.stringify(render(ORDER_PAID, TESTED))}`],
  ["    expect", `: { ${FIELDS.map((f) => `${f.name}: ${yamlValue(TESTED[f.name])}`).join(", ")} }`],
];

const PULLED = [`wrote ${PULL.specs} specs to ${PULL.dir}/`, `wrote ${PULL.dir}/${PULL.ts}`, `wrote ${PULL.dir}/${PULL.swift}`];

const typeName = ORDER_PAID.event.replace(/(?:^|[._])([a-z])/g, (_, c: string) => c.toUpperCase());
const TYPES = [`export interface ${typeName} {`, ...FIELDS.map((f) => `  ${f.name}: ${f.type === "int" ? "number" : "string"};`), "}"];

// Named in text: of these, only GitHub's guidelines allow its logo here (site/CREDITS.md).
const STACK = [
  ["Node.js, Bun and Deno", "Node SDK"],
  ["Swift", "Swift SDK"],
  ["OpenTelemetry", "OTLP endpoint"],
  ["GitHub", "App, read-only"],
  ["Slack", "Alerts"],
] as const;

const DAILY = { w: 300, h: 48 };

const PRICE = [
  ["Meter", "GB ingested"],
  ["AI use", "Included"],
  ["Seats", "Unlimited"],
];

const TREE = [
  [`${ORDER_PAID.event}.yaml`, `spec, ${PARSER.tests} tests`],
  [PULL.ts, "TypeScript"],
  [PULL.swift, "Swift"],
] as const;

function Pulled() {
  return (
    <div class={[styles.pulled, art.phoneOnly]} data-mock="pulled" aria-hidden="true">
      <p class={styles.command}>$ {PULL.command}</p>
      <span class={styles.stem} />
      <div class={[art.card, styles.repo]}>
        <p class={[art.cardHead, styles.repoHead]}>
          <Mark name="github" class={styles.mark} />
          {PROJECT.slug}
        </p>
        <p class={styles.dir}>
          <Icon svg={folder} />
          <code>{PULL.dir}/</code>
          <span>{PULL.specs} specs</span>
        </p>
        <ul class={styles.tree}>
          {TREE.map(([file, what]) => (
            <li>
              <code>{file}</code>
              <span>{what}</span>
            </li>
          ))}
        </ul>
      </div>
    </div>
  );
}

export function Keep() {
  return (
    <Section
      id="keep"
      eyebrow="Parsers"
      title="The parser is yours to read and keep."
      lede="Each parser is a spec with tests. The CLI pulls specs into your repo as YAML plus TypeScript and Swift types."
    >
      <Pulled />
      <div class={styles.bento}>
        <div class={[styles.cell, styles.bare, styles.spec, art.wideOnly]}>
          <div class={[styles.fig, styles.files]} data-mock="files" aria-hidden="true">
            <div class={[art.card, styles.yaml]}>
              <p class={styles.tabs}>
                <span class={styles.on}>{ORDER_PAID.event}.yaml</span>
                <span>{PULL.ts}</span>
                <span>{PULL.swift}</span>
              </p>
              <pre class={styles.code}>
                {SPEC.map(([k, v]) => (
                  <span class={styles.ln}>
                    <span class={styles.key}>{k}</span>
                    {v}
                    {"\n"}
                  </span>
                ))}
              </pre>
            </div>
            <div class={[art.card, styles.ts]}>
              <p class={styles.tabs}>
                <span class={styles.on}>{PULL.ts}</span>
                <span class={styles.gen}>generated</span>
              </p>
              <pre class={styles.code}>{TYPES.join("\n")}</pre>
            </div>
          </div>
        </div>
        <div class={[styles.cell, styles.bare, art.wideOnly]}>
          <div class={styles.fig} data-mock="pull" aria-hidden="true">
            <p class={styles.tabs}>
              <span class={styles.on}>{PROJECT.slug}</span>
            </p>
            <pre class={styles.code}>
              <span class={styles.key}>$ {PULL.command}</span>
              {`\n${PULLED.join("\n")}`}
            </pre>
          </div>
        </div>
        <article class={styles.cell}>
          <ul class={[styles.fig, styles.stack]} data-mock="" aria-hidden="true">
            {STACK.map(([name, detail]) => (
              <li>
                <b>{name}</b>
                <span>{detail}</span>
              </li>
            ))}
          </ul>
          <h3>Bring your stack.</h3>
          <p>A Node SDK that runs on Node.js, Bun and Deno, a Swift SDK, and an OpenTelemetry endpoint.</p>
        </article>
      </div>
    </Section>
  );
}

export function Pricing() {
  return (
    <Section id="pricing" split eyebrow="Pricing" title="One price per GB ingested." lede="AI included. Unlimited seats.">
      <article class={styles.cell}>
        <div class={[styles.fig, styles.price]} data-mock="" aria-hidden="true">
          <div class={styles.meter}>
            <p>
              <span>{USAGE.label}</span>
              <b>{Math.round(USAGE.gbPerDay.reduce((a, b) => a + b, 0))} GB</b>
            </p>
            <svg class={styles.daily} data-chart="usage" viewBox={`0 0 ${DAILY.w} ${DAILY.h}`} preserveAspectRatio="none">
              {bars(USAGE.gbPerDay, DAILY, 3).map((b) => (
                <rect x={b.x} y={b.y} width={b.w} height={b.h} rx="1.5" />
              ))}
            </svg>
            <p class={styles.dailyAxis}>
              <span>GB per day</span>
              <span>today</span>
            </p>
          </div>
          <dl class={styles.terms}>
            {PRICE.map(([k, v]) => (
              <div>
                <dt>{k}</dt>
                <dd>
                  <Icon svg={check} />
                  {v}
                </dd>
              </div>
            ))}
          </dl>
        </div>
        <h3>
          AI use has a <span class={styles.word}>fair-use</span> allowance.
        </h3>
      </article>
    </Section>
  );
}
