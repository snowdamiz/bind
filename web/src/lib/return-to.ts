const PROBE_ORIGIN = "http://return-to.invalid";

export function safeReturnTo(raw: string | null | undefined): string {
  if (!raw?.startsWith("/")) return "/";
  let url: URL;
  try {
    url = new URL(raw, PROBE_ORIGIN);
  } catch {
    return "/";
  }
  if (url.origin !== PROBE_ORIGIN) return "/";
  if (url.pathname === "/login" || url.pathname.startsWith("/login/")) return "/";
  return url.pathname + url.search + url.hash;
}
