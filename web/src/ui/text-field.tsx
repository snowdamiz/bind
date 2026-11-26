import { createUniqueId, Show } from "solid-js";
import styles from "./text-field.module.css";

type TextFieldProps = {
  label: string;
  name: string;
  type?: "text" | "email";
  autocomplete?: string;
  placeholder?: string;
  required?: boolean;
  defaultValue?: string;
  value?: string;
  onInput?: (value: string) => void;
  hint?: string;
  error?: string | null;
  spellcheck?: boolean;
};

export function TextField(props: TextFieldProps) {
  const id = createUniqueId();
  const hintId = `${id}-hint`;
  const errorId = `${id}-error`;
  const describedBy = () => [props.hint && hintId, props.error && errorId].filter(Boolean).join(" ") || undefined;
  return (
    <div class={styles.field}>
      <label class={styles.label} for={id}>
        {props.label}
      </label>
      <input
        id={id}
        class={styles.input}
        name={props.name}
        type={props.type ?? "text"}
        autocomplete={props.autocomplete}
        placeholder={props.placeholder}
        required={props.required}
        defaultValue={props.defaultValue}
        value={props.value}
        spellcheck={props.spellcheck === false ? "false" : undefined}
        onInput={(event) => props.onInput?.(event.currentTarget.value)}
        aria-invalid={props.error ? "true" : undefined}
        aria-describedby={describedBy()}
      />
      <Show when={props.hint}>
        {(hint) => (
          <p id={hintId} class={styles.hint}>
            {hint()}
          </p>
        )}
      </Show>
      <Show when={props.error}>
        {(error) => (
          <p id={errorId} class={styles.error}>
            {error()}
          </p>
        )}
      </Show>
    </div>
  );
}
