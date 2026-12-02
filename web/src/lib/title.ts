import { createEffect } from "solid-js";

export function useDocumentTitle(title: () => string): void {
  createEffect(title, (text) => {
    document.title = `${text} · Logturn`;
  });
}
