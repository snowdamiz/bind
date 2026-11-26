import type { IngestKeys } from "../api/onboarding.ts";

export type FreshInstall = { service: string; env: string; keys: IngestKeys };

// Bind shows a key once. Holding it in memory, and nowhere else, means a reload forgets it.
const fresh = new Map<string, FreshInstall>();

export function keepFreshInstall(projectId: string, install: FreshInstall): void {
  fresh.set(projectId, install);
}

export function freshInstall(projectId: string): FreshInstall | undefined {
  return fresh.get(projectId);
}

export function forgetFreshInstall(projectId: string): void {
  fresh.delete(projectId);
}
