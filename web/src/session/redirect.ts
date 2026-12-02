import { createEffect, createMemo } from "solid-js";
import { useNavigate } from "@solidjs/router";

export function useRedirect(target: () => string | null): void {
  const navigate = useNavigate();
  const to = createMemo(target);
  createEffect(to, (path) => {
    if (path !== null) navigate(path, { replace: true });
  });
}
