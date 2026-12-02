import { displayClass, raisedClass } from "#design";
import type { JSX } from "@solidjs/web";
import section from "./section.module.css";
import styles from "./spec.module.css";

type Part = string | [kind: "key" | "string" | "type", text: string];

const YAML: Part[][] = [
  [["key", "event:"], " order.paid"],
  [["key", "match:"]],
  ["  ", ["key", "kind:"], " text"],
  ["  ", ["key", "segments:"]],
  ["    - ", ["key", "lit:"], " ", ["string", '"order "']],
  ["    - { ", ["key", "hole:"], " order_id, ", ["key", "class:"], " word }"],
  ["    - ", ["key", "lit:"], " ", ["string", '" paid "']],
  ["    - { ", ["key", "hole:"], " cents, ", ["key", "class:"], " int }"],
  ["    - ", ["key", "lit:"], " ", ["string", '" in "']],
  ["    - { ", ["key", "hole:"], " ms, ", ["key", "class:"], " int }"],
  ["    - ", ["key", "lit:"], " ", ["string", '"ms"']],
  [["key", "fields:"]],
  ["  - ", ["key", "name:"], " order_id"],
  ["    ", ["key", "type:"], " ", ["type", "string"]],
  ["    ", ["key", "from:"], " { ", ["key", "hole:"], " order_id }"],
  ["  - ", ["key", "name:"], " cents"],
  ["    ", ["key", "type:"], " ", ["type", "int"]],
  ["    ", ["key", "from:"], " { ", ["key", "hole:"], " cents }"],
  ["  - ", ["key", "name:"], " ms"],
  ["    ", ["key", "type:"], " ", ["type", "int"]],
  ["    ", ["key", "from:"], " { ", ["key", "hole:"], " ms }"],
  [["key", "tests:"]],
  ["  - ", ["key", "line:"], " ", ["string", '"order 8f2a91 paid 1299 in 41ms"']],
  ["    ", ["key", "expect:"], " { order_id: ", ["string", '"8f2a91"'], ", cents: 1299, ms: 41 }"],
];

const TYPESCRIPT: Part[][] = [
  [["key", "export interface"], " OrderPaid {"],
  ["  order_id: ", ["type", "string"], ";"],
  ["  cents: ", ["type", "number"], ";"],
  ["  ms: ", ["type", "number"], ";"],
  ["}"],
];

const SWIFT: Part[][] = [
  [["key", "public struct"], " OrderPaid: ", ["type", "Codable"], " {"],
  ["  ", ["key", "public let"], " order_id: ", ["type", "String"]],
  ["  ", ["key", "public let"], " cents: ", ["type", "Int"]],
  ["  ", ["key", "public let"], " ms: ", ["type", "Int"]],
  ["}"],
];

function Listing(props: { name: string; lines: Part[][] }): JSX.Element {
  return (
    <div class={styles.file}>
      <p class={styles.name}>{props.name}</p>
      <pre class={[raisedClass, styles.listing]}>
        <code>
          {props.lines.map((parts) => (
            <span class={styles.line}>
              {parts.length === 0
                ? " "
                : parts.map((part) => (typeof part === "string" ? part : <span class={styles[part[0]]}>{part[1]}</span>))}
            </span>
          ))}
        </code>
      </pre>
    </div>
  );
}

export function Spec() {
  return (
    <section id="spec" class={section.section} aria-labelledby="spec-title">
      <div class={section.wrap}>
        <h2 id="spec-title" class={[displayClass("md"), section.title]}>
          The parser is yours to read and keep.
        </h2>
        <div class={[section.prose, section.twoUp]}>
          <p>
            Each parser is a declarative spec with tests. The spec lists each field and its type, and its test shows a
            sample line going in and typed fields coming out.
          </p>
          <p>
            The CLI pulls every spec into your repo as YAML, plus generated <code>events.d.ts</code> and{" "}
            <code>Events.swift</code> types. You commit them like any other file.
          </p>
        </div>
        <div class={styles.files}>
          <Listing name="order.paid.yaml, excerpt" lines={YAML} />
          <div class={styles.types}>
            <Listing name="events.d.ts" lines={TYPESCRIPT} />
            <Listing name="Events.swift" lines={SWIFT} />
          </div>
        </div>
      </div>
    </section>
  );
}
