// A focus that a component moves rings after a key, a screen reader or a script, and not after a
// pointer. Their clicks carry detail 0, and a pointer's carry its click count. A move with no click
// behind it keeps the ring of the focus it replaces. Pass the answer to every such focus(), since
// WebKit rings a script focus even after a tap.
export function focusVisibleAfter(click?: MouseEvent): boolean {
  if (click) return click.detail === 0;
  return document.activeElement?.matches(":focus-visible") ?? false;
}
