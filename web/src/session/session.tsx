import { createContext, createMemo, refresh, type Accessor } from "solid-js";
import type { JSX } from "@solidjs/web";
import { fetchSession, type Session, type SessionState } from "../api/session.ts";

type SessionApi = {
  state: Accessor<SessionState>;
  reload: () => Promise<unknown>;
};

export const SessionContext = createContext<SessionApi>();

export function SessionProvider(props: { children: JSX.Element }) {
  const state = createMemo(() => fetchSession());
  return <SessionContext value={{ state, reload: () => refresh(state) }}>{props.children}</SessionContext>;
}

export function signedIn(state: SessionState): Session | null {
  return state.kind === "signed_in" ? state.session : null;
}
