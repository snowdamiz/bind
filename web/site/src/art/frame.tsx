import { Icon, Logo } from "#design";
import type { JSX } from "@solidjs/web";
import chevrons from "lucide-static/icons/chevrons-up-down.svg?raw";
import menu from "lucide-static/icons/menu.svg?raw";
import { appHost } from "../domain.ts";
import { PROJECT, USER } from "../sample.ts";
import { AREAS, type Area } from "./areas.ts";
import styles from "./frame.module.css";

type Slug = Area["slug"];

const labelOf = (slug: Slug) => AREAS.find((area) => area.slug === slug)?.label;

// A browser window on the app. A narrow window, or any window on a narrow screen, gets the app's
// narrow layout: a top bar with the project and the menu button in place of the sidebar.
export function Frame(props: { path: string; narrow?: boolean; class?: JSX.ClassValue; children: JSX.Element }) {
  return (
    <div class={[styles.frame, props.narrow && styles.narrow, props.class]} data-mock={props.path} aria-hidden="true">
      <div class={styles.bar}>
        <span class={styles.url}>
          {appHost}/
          <span>
            {PROJECT.slug}/{props.path}
          </span>
        </span>
      </div>
      <p class={styles.appBar}>
        <Logo kind="icon" size="sm" />
        <span class={styles.appProject}>
          <span>{PROJECT.org} /</span> {PROJECT.name}
        </span>
        <Icon svg={menu} class={styles.menu} />
      </p>
      <div class={styles.body}>{props.children}</div>
    </div>
  );
}

const initials = (name: string) =>
  name
    .split(" ")
    .map((part) => part[0])
    .join("");

export function Side(props: { active: Slug }) {
  return (
    <div class={styles.side}>
      <span class={styles.brand}>
        <Logo />
      </span>
      <span class={styles.project}>
        <span>
          <small>{PROJECT.org}</small>
          {PROJECT.name}
        </span>
        <Icon svg={chevrons} class={styles.chev} />
      </span>
      <ul class={styles.nav}>
        {AREAS.map(({ slug, label, icon }) => (
          <li class={slug === props.active ? styles.current : undefined}>
            <Icon svg={icon} />
            {label}
          </li>
        ))}
      </ul>
      <p class={styles.user}>
        <span class={styles.avatar}>{initials(USER.name)}</span>
        <span class={styles.userText}>
          {USER.name}
          <small>{USER.email}</small>
        </span>
      </p>
    </div>
  );
}

// The app's page head: the org and project above the area's name, then the area's own tabs with
// the page's controls beside them.
export function Panel(props: {
  area: Slug;
  tabs?: readonly string[];
  controls?: JSX.Element;
  aside?: JSX.Element;
  class?: JSX.ClassValue;
  children: JSX.Element;
}) {
  return (
    <div class={[styles.panel, props.class]}>
      <div class={styles.panelHead}>
        <div>
          <p class={styles.crumb}>
            {PROJECT.org} / {PROJECT.name}
          </p>
          <p class={styles.title}>{labelOf(props.area)}</p>
        </div>
        {props.aside}
      </div>
      {props.tabs && (
        <div class={styles.tabRow}>
          <p class={styles.tabs}>
            {props.tabs.map((tab, i) => (
              <span class={i === 0 ? styles.tabOn : undefined}>{tab}</span>
            ))}
          </p>
          {props.controls}
        </div>
      )}
      {props.children}
    </div>
  );
}
