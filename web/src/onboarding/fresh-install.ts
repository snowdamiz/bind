import type { IngestKeys } from "../api/onboarding.ts";

export type FreshInstall = { service: string; env: string; keys: IngestKeys };
type Caller = { projectId: string; userId: string };

// Bind shows a key once. Holding it in memory, and nowhere else, means a reload forgets it.
const fresh = new Map<string, FreshInstall>();

function key({ projectId, userId }: Caller): string {
  return JSON.stringify([projectId, userId]);
}

export function keepFreshInstall(caller: Caller, install: FreshInstall): void {
  fresh.set(key(caller), install);
}

export function freshInstall(caller: Caller): FreshInstall | undefined {
  return fresh.get(key(caller));
}

export function forgetFreshInstall(caller: Caller): void {
  fresh.delete(key(caller));
}
