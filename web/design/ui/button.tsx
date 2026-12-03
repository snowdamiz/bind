import { omit } from "solid-js";
import type { JSX } from "@solidjs/web";
import styles from "./button.module.css";

type ButtonVariant = "primary" | "accent" | "secondary" | "ghost";
type ButtonSize = "sm" | "md" | "lg";

type Look = { variant?: ButtonVariant; size?: ButtonSize; block?: boolean };

export function buttonClass(look: Look): JSX.ClassValue {
  return [styles.button, styles[look.variant ?? "secondary"], styles[look.size ?? "md"], look.block && styles.block];
}

export function Button(props: JSX.ButtonHTMLAttributes<HTMLButtonElement> & Look) {
  const rest = omit(props, "variant", "size", "block", "class", "type");
  return <button {...rest} type={props.type ?? "button"} class={[buttonClass(props), props.class]} />;
}
