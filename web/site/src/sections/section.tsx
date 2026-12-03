import { displayClass } from "#design";
import type { JSX } from "@solidjs/web";
import section from "./section.module.css";

export function Section(props: { id: string; eyebrow: string; title: string; lede: string; class?: string | undefined; inverse?: boolean; split?: boolean; children: JSX.Element }) {
  return (
    <section id={props.id} class={[section.section, props.inverse && section.inverse, props.class]} aria-labelledby={`${props.id}-title`}>
      <div class={[section.wrap, props.split && section.split]}>
        <div class={section.head}>
          <p class={section.eyebrow}>{props.eyebrow}</p>
          <h2 id={`${props.id}-title`} class={[displayClass("sm"), section.title]}>
            {props.title}
          </h2>
          <p class={section.lede}>{props.lede}</p>
        </div>
        {props.children}
      </div>
    </section>
  );
}
