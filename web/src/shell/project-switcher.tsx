import { createSignal, createUniqueId, For } from "solid-js";
import { useLocation } from "@solidjs/router";
import checkIcon from "lucide-static/icons/check.svg?raw";
import chevronsIcon from "lucide-static/icons/chevrons-up-down.svg?raw";
import type { Project, Session } from "../api/session.ts";
import { focusVisibleAfter } from "../lib/focus.ts";
import { switchProjectPath } from "../lib/paths.ts";
import { Icon } from "#design";
import styles from "./project-switcher.module.css";

const ITEM_SELECTOR = "a[data-project-link]";

export function ProjectSwitcher(props: { session: Session; current: Project | undefined }) {
  const panelId = createUniqueId();
  const location = useLocation();
  const [open, setOpen] = createSignal(false);
  let trigger!: HTMLButtonElement;
  let panel!: HTMLDivElement;

  const items = () => Array.from(panel.querySelectorAll<HTMLAnchorElement>(ITEM_SELECTOR));

  // Toggled here because WebKit rings popovertarget's autofocus even after a tap. The attribute
  // stays so a press here does not light-dismiss the panel first.
  function toggle(event: MouseEvent) {
    event.preventDefault();
    const focusVisible = focusVisibleAfter(event);
    // A tap focuses no button in WebKit. The panel gives focus back on closing to what had it on
    // opening.
    trigger.focus({ focusVisible });
    panel.togglePopover({ source: trigger });
    if (!panel.matches(":popover-open")) return;
    const list = items();
    (list.find((item) => item.hasAttribute("aria-current")) ?? list[0])?.focus({ focusVisible });
  }

  function onToggle(event: ToggleEvent) {
    setOpen(event.newState === "open");
  }

  function onKeyDown(event: KeyboardEvent) {
    const list = items();
    const index = list.findIndex((item) => item === document.activeElement);
    const next: Record<string, number> = { ArrowDown: index + 1, ArrowUp: index - 1, Home: 0, End: list.length - 1 };
    const target = next[event.key];
    if (target === undefined || list.length === 0) return;
    event.preventDefault();
    list[(target + list.length) % list.length]?.focus();
  }

  const isCurrent = (project: Project) =>
    props.current?.org.slug === project.org.slug && props.current.slug === project.slug;

  return (
    <div class={styles.switcher}>
      <button
        ref={(el) => (trigger = el)}
        type="button"
        class={styles.trigger}
        popovertarget={panelId}
        aria-expanded={open() ? "true" : "false"}
        aria-controls={panelId}
        onClick={toggle}
      >
        <span class={styles.triggerText}>
          <span class={styles.orgName}>{props.current?.org.name ?? "No project selected"}</span>
          <span class={styles.projectName}>{props.current?.name ?? "Choose a project"}</span>
        </span>
        <span class="sr-only">, switch project</span>
        <Icon svg={chevronsIcon} class={styles.chevron} />
      </button>
      <div
        ref={(el) => (panel = el)}
        id={panelId}
        popover="auto"
        class={styles.panel}
        role="region"
        aria-label="Switch project"
        onToggle={onToggle}
        onKeyDown={onKeyDown}
      >
        <For each={props.session.orgs}>
          {(org) => {
            const headingId = `${panelId}-${org.slug}`;
            return (
              <section class={styles.group} aria-labelledby={headingId}>
                <h2 id={headingId} class={styles.groupHeading}>
                  {org.name}
                </h2>
                <ul class={styles.list}>
                  <For each={org.projects}>
                    {(project) => (
                      <li>
                        <a
                          data-project-link
                          class={styles.item}
                          href={switchProjectPath(location.pathname, project)}
                          aria-current={isCurrent(project) ? "true" : undefined}
                          onClick={(event) => {
                            // Before hidePopover(), which would give focus back with the ring of the link it
                            // leaves, or not at all in WebKit, where a tap or click focuses no link.
                            trigger.focus({ focusVisible: focusVisibleAfter(event) });
                            panel.hidePopover();
                          }}
                        >
                          <span class={styles.itemName}>{project.name}</span>
                          <Icon svg={checkIcon} class={styles.check} />
                        </a>
                      </li>
                    )}
                  </For>
                </ul>
              </section>
            );
          }}
        </For>
      </div>
    </div>
  );
}
