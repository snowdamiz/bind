function record(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/**
 * The editor projects a subset of the saved spec into form controls. Apply
 * changes against that projection so untouched controls keep their saved values.
 * The form validates the resulting spec before accepting it.
 */
export function applyFormValues(saved: unknown, initial: unknown, edited: unknown): unknown {
  if (JSON.stringify(initial) === JSON.stringify(edited)) return saved;
  if (!record(saved) || !record(initial) || !record(edited)) return edited;

  const result = { ...saved };
  for (const key of Object.keys(initial)) {
    if (!Object.hasOwn(edited, key)) delete result[key];
  }
  for (const [key, value] of Object.entries(edited)) {
    const before = initial[key];
    if (JSON.stringify(before) === JSON.stringify(value)) continue;

    const current = saved[key];
    if (key === "source") {
      result[key] = value;
    } else if (key === "measures" && Array.isArray(current) && record(current[0])
      && Object.hasOwn(current[0], "agg") && Array.isArray(before) && before.length === 1
      && Array.isArray(value) && value.length === 1) {
      result[key] = [applyFormValues(current[0], before[0], value[0]), ...current.slice(1)];
    } else {
      result[key] = applyFormValues(current, before, value);
    }
  }
  // Switching the relative time selector replaces any saved absolute bounds.
  if (Object.hasOwn(edited, "range") && edited.range !== initial.range) {
    delete result.from;
    delete result.until;
    delete result.from_ns;
    delete result.until_ns;
  }
  return result;
}
