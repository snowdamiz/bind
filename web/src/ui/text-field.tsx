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
  error?: string | null;
};

export function TextField(props: TextFieldProps) {
  const id = createUniqueId();
  const errorId = `${id}-error`;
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
        aria-invalid={props.error ? "true" : undefined}
        aria-describedby={props.error ? errorId : undefined}
      />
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
