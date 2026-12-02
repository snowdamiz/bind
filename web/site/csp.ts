import { createHash } from "node:crypto";
import { generateHydrationScript } from "@solidjs/web";

// Astro 7.4.14 hashes its own island scripts but not a renderer's hydration script, so a
// strict CSP blocks Solid's bootstrap and every island stays unhydrated.
export function solidHydrationScriptHash(): `sha256-${string}` {
  const scripts = [...generateHydrationScript().matchAll(/<script[^>]*>([\s\S]*?)<\/script>/g)];
  const body = scripts.length === 1 ? scripts[0]?.[1] : undefined;
  if (body === undefined) throw new Error("generateHydrationScript() no longer returns exactly one <script> element.");
  return `sha256-${createHash("sha256").update(body).digest("base64")}`;
}
