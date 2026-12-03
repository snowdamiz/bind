import { ctaClass } from "./links.ts";
import styles from "./waitlist.module.css";

const WAITLIST = __WAITLIST__;

export const waitlistCta = WAITLIST.open ? "Join the waitlist" : "Waitlist opens soon";

export const waitlistIntro = WAITLIST.open
  ? "dipper is in development. Leave your email and we'll tell you when it opens."
  : "dipper is in development and not open yet.";

// A plain form that the browser posts to Formspree, which stores the address and shows its own
// thank-you page. It needs no script.
export function WaitlistForm() {
  if (!WAITLIST.open) return <p class={styles.soon}>The waitlist opens soon.</p>;
  return (
    <form class={styles.form} action={WAITLIST.action} method="post">
      <label class={styles.label} for="waitlist-email">
        Email
      </label>
      <div class={styles.row}>
        <input
          id="waitlist-email"
          class={styles.input}
          type="email"
          name="email"
          required
          autocomplete="email"
          placeholder="you@company.com"
          aria-describedby="waitlist-note"
        />
        <button type="submit" class={[ctaClass({ variant: "secondary", size: "lg" }), styles.join]}>
          Join the waitlist
        </button>
      </div>
      <p id="waitlist-note" class={styles.note}>
        Launch updates only. You'll finish on Formspree, which stores your email.
      </p>
    </form>
  );
}
