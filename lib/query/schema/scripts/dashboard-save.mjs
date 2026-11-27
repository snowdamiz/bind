import { createValidator } from "./validate.mjs";

// The Mesh save validator passes the exact ItemSpecs it will validate and store.
export function createDashboardShapeCheck() {
  const { validateItemSpec } = createValidator();
  return function checkDashboardShape(encodedItems) {
    const items = JSON.parse(encodedItems);
    if (!Array.isArray(items)) return "expected an array of dashboard items";
    for (const [index, item] of items.entries()) {
      const result = validateItemSpec(item);
      if (!result.valid) {
        return `items[${index}]: ${result.formattedErrors.join("; ")}`;
      }
    }
    return null;
  };
}
