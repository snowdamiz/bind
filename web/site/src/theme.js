// A classic script in <head>, so a chosen theme applies before first paint and never flashes
// the other one.
const KEY = "theme";
const root = document.documentElement;
const system = matchMedia("(prefers-color-scheme: dark)");
const systemTheme = () => (system.matches ? "dark" : "light");

function chosen() {
  try {
    const theme = localStorage.getItem(KEY);
    return theme === "light" || theme === "dark" ? theme : undefined;
  } catch {
    return undefined;
  }
}

function apply(theme) {
  root.dataset.theme = theme;
  for (const toggle of document.querySelectorAll("[data-theme-toggle]")) toggle.setAttribute("aria-pressed", String(theme === "dark"));
}

const follow = () => apply(chosen() ?? systemTheme());

follow();
document.addEventListener("DOMContentLoaded", follow);
system.addEventListener("change", follow);
// Another open tab stored a choice, or forgot one.
addEventListener("storage", follow);

document.addEventListener("click", ({ target }) => {
  if (!(target instanceof Element) || !target.closest("[data-theme-toggle]")) return;
  const next = root.dataset.theme === "dark" ? "light" : "dark";
  // Picking the system's theme again forgets the choice, so the page follows the system once more.
  try {
    if (next === systemTheme()) localStorage.removeItem(KEY);
    else localStorage.setItem(KEY, next);
  } catch {
    // Storage is off: the choice holds until the page reloads.
  }
  apply(next);
});

// The phone menu is a popover, so the platform opens it from its button, closes it on a tap
// outside and on Escape, and gives focus back to the button.
const closeMenus = (keep) => {
  for (const menu of document.querySelectorAll(":popover-open")) if (!keep?.(menu)) menu.hidePopover();
};
addEventListener("scroll", () => closeMenus(), { passive: true });
document.addEventListener("focusin", ({ target }) => closeMenus((menu) => menu.contains(target) || target.popoverTargetElement === menu));
// Hidden by the wide layout, an open menu would show again on narrowing.
addEventListener("resize", () => closeMenus((menu) => menu.checkVisibility()));

document.addEventListener("click", ({ target, detail }) => {
  if (!(target instanceof Element)) return;
  if (target.closest("[popover] a")) closeMenus();
  // WebKit focuses no button on a click or tap, so Tab would start from the top of the page and
  // close the menu. Focused before the button opens the menu, it also gets focus back on Escape.
  if (detail > 0) target.closest("[popovertarget]")?.focus({ focusVisible: false });
});
