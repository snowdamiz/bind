import { Icon } from "#design";
import menuIcon from "lucide-static/icons/menu.svg?raw";
import { WAITLIST_HREF } from "../waitlist.ts";
import { NAV } from "./nav.ts";
import { ThemeSwitch } from "./theme-toggle.tsx";
import styles from "./menu.module.css";

// The phone menu is a popover, so the platform opens it from its button and closes it on a tap
// outside or Escape, then returns focus. theme.js closes it on a link press, a scroll, focus moving
// on past it and a widening that hides it. It also focuses the button on a press, which WebKit does not.
export function Menu() {
  return (
    <>
      <button type="button" class={styles.toggle} popovertarget="site-menu">
        <Icon svg={menuIcon} />
        <span class="sr-only">Menu</span>
      </button>
      <nav id="site-menu" class={styles.panel} popover="auto" aria-label="Menu">
        <ul>
          {NAV.map(([label, href]) => (
            <li>
              <a class={styles.item} href={href}>
                {label}
              </a>
            </li>
          ))}
          <li class={styles.waitlist}>
            <a class={styles.item} href={WAITLIST_HREF}>
              Waitlist
            </a>
          </li>
          <li>
            <ThemeSwitch class={styles.item} />
          </li>
        </ul>
      </nav>
    </>
  );
}
