import * as v from "valibot";

export const QueryInspection = v.object({
  sql: v.pipe(v.string(), v.nonEmpty()),
  row_count: v.pipe(v.number(), v.safeInteger(), v.minValue(0), v.maxValue(10_000)),
  cache_hit: v.boolean(),
});

export type QueryInspection = v.InferOutput<typeof QueryInspection>;
