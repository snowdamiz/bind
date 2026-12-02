import { createSignal, Show, useContext } from "solid-js";
import { useNavigate } from "@solidjs/router";
import logOutIcon from "lucide-static/icons/log-out.svg?raw";
import { signOut } from "../api/auth.ts";
import { SessionContext } from "../session/session.tsx";
import { Button } from "../ui/button.tsx";
import { Icon } from "../ui/icon.tsx";
import styles from "./sign-out-button.module.css";

export function SignOutButton() {
  const { reload } = useContext(SessionContext);
  const navigate = useNavigate();
  const [status, setStatus] = createSignal<"idle" | "pending" | "failed">("idle");

  async function run() {
    setStatus("pending");
    try {
      await signOut();
    } catch {
      setStatus("failed");
      return;
    }
    reload();
    navigate("/login", { replace: true });
  }

  return (
    <div class={styles.wrap}>
      <Button variant="ghost" size="sm" onClick={run} disabled={status() === "pending"}>
        <Icon svg={logOutIcon} />
        Sign out
      </Button>
      <Show when={status() === "failed"}>
        <p class={styles.error} role="alert">
          Sign out failed. Try again.
        </p>
      </Show>
    </div>
  );
}
