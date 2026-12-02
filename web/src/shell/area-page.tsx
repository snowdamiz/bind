import { createMemo, Show, useContext } from "solid-js";
import { useParams } from "@solidjs/router";
import { findArea } from "../lib/areas.ts";
import { useDocumentTitle } from "../lib/title.ts";
import { displayClass, Icon } from "#design";
import { ProjectContext } from "./project-context.ts";
import styles from "./area-page.module.css";

export function AreaPage() {
  const project = useContext(ProjectContext);
  const params = useParams();
  const area = createMemo(() => findArea(params.area));
  useDocumentTitle(() => `${area()?.label ?? "Not found"} · ${project().name}`);

  return (
    <Show when={area()}>
      {(a) => (
        <section class={styles.area} aria-labelledby="area-title">
          <header class={styles.header}>
            <p class={styles.eyebrow}>
              {project().org.name} / {project().name}
            </p>
            <h1 class={displayClass("xs")} id="area-title">{a().label}</h1>
          </header>
          <div class={styles.empty}>
            <Icon svg={a().icon} class={styles.emptyIcon} />
            <p class={styles.emptyTitle}>Nothing to show yet</p>
            <p class={styles.emptyText}>{a().summary}</p>
          </div>
        </section>
      )}
    </Show>
  );
}
