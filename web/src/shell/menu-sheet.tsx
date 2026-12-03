import { createEffect, createSignal, createUniqueId, onSettled, Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import { useLocation } from "@solidjs/router";
import menuIcon from "lucide-static/icons/menu.svg?raw";
import closeIcon from "lucide-static/icons/x.svg?raw";
import type { Project } from "../api/session.ts";
import { focusVisibleAfter } from "../lib/focus.ts";
import { Button, Icon, Logo } from "#design";
import styles from "./menu-sheet.module.css";

// Animations stop in a hidden tab, and the sheet must close there too.
const EXIT_LIMIT_MS = 1000;

export function MenuSheet(props: { project: Project | undefined; children: JSX.Element }) {
  const sheetId = createUniqueId();
  const location = useLocation();
  const [open, setOpen] = createSignal(false);
  let sheet!: HTMLDialogElement;
  let opener!: HTMLButtonElement;
  let returnRing = false;

  // Even after a tap, WebKit rings what showModal() focuses, so focus moves on at once.
  function show(event: MouseEvent) {
    const ring = focusVisibleAfter(event);
    // Else close() focuses the opener itself, before onClose can.
    opener.blur();
    sheet.showModal();
    setOpen(true);
    const current = ring ? sheet.querySelector<HTMLElement>("nav a[data-active]") : null;
    (current ?? sheet).focus({ focusVisible: ring });
  }

  // WebKit takes a closed dialog out of the top layer at once, so the sheet slides out while open.
  function hide(ring: boolean) {
    if (!sheet.open || sheet.hasAttribute("data-closing")) return;
    returnRing = ring;
    for (const panel of sheet.querySelectorAll<HTMLElement>(":popover-open")) panel.hidePopover();
    sheet.toggleAttribute("data-closing", true);
    const slid = Promise.allSettled(sheet.getAnimations().map((animation) => animation.finished));
    const limit = new Promise((resolve) => setTimeout(resolve, EXIT_LIMIT_MS));
    Promise.race([slid, limit]).then(() => {
      if (sheet.hasAttribute("data-closing")) sheet.close();
    });
  }

  function onCancel(event: Event) {
    event.preventDefault();
    hide(true);
  }

  function onClose() {
    sheet.removeAttribute("data-closing");
    setOpen(false);
    (opener.checkVisibility() ? opener : document.getElementById("main"))?.focus({ focusVisible: returnRing });
  }

  // A press on the backdrop targets the dialog itself, since its children fill its box.
  function onClick(event: MouseEvent) {
    const target = event.target as Element;
    if (target === sheet || target.closest("a[href]")) hide(focusVisibleAfter(event));
  }

  createEffect(() => location.pathname, () => hide(focusVisibleAfter()));
  // The Menu button hides with the bar once the sidebar shows.
  onSettled(() => {
    const observer = new ResizeObserver(() => {
      if (!opener.checkVisibility()) hide(focusVisibleAfter());
    });
    observer.observe(opener);
    return () => observer.disconnect();
  });

  return (
    <>
      <header class={styles.bar}>
        <Logo kind="icon" size="sm" />
        <span class={styles.title}>
          <Show when={props.project}>
            {(p) => (
              <>
                <span class={styles.org}>{p().org.name}</span>
                <span class={styles.slash}> / </span>
                <span class={styles.project}>{p().name}</span>
              </>
            )}
          </Show>
        </span>
        <Button
          ref={(el: HTMLButtonElement) => (opener = el)}
          variant="ghost"
          class={styles.iconButton}
          aria-label="Menu"
          aria-haspopup="dialog"
          aria-expanded={open() ? "true" : "false"}
          aria-controls={sheetId}
          onClick={show}
        >
          <Icon svg={menuIcon} class={styles.icon} />
        </Button>
      </header>
      <dialog ref={(el) => (sheet = el)} id={sheetId} class={styles.sheet} aria-label="Menu" onCancel={onCancel} onClose={onClose} onClick={onClick}>
        <div class={styles.head}>
          <Logo />
          <Button variant="ghost" class={styles.iconButton} aria-label="Close menu" onClick={(event: MouseEvent) => hide(focusVisibleAfter(event))}>
            <Icon svg={closeIcon} class={styles.icon} />
          </Button>
        </div>
        <div class={styles.body}>{props.children}</div>
      </dialog>
    </>
  );
}
