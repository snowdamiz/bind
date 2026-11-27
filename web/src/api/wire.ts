import * as v from "valibot";

export const U64_MAX = 18_446_744_073_709_551_615n;
export const I64_MAX = 9_223_372_036_854_775_807n;

export function decimal(max: bigint, what: string) {
  const limit = String(max);
  return v.pipe(
    v.string(),
    v.regex(/^(0|[1-9]\d{0,19})$/, `must be a decimal string`),
    v.check((text) => text.length < limit.length || (text.length === limit.length && text <= limit), `must fit in ${what}`),
  );
}

const RFC3339 = /^(\d{4}-\d{2}-\d{2})T(\d{2}:\d{2}:\d{2})(?:\.(\d{1,9}))?(Z|[+-]\d{2}:\d{2})$/;

// Postgres's default text form, "2026-11-26 15:20:01.123+00", is refused, because browsers do not all parse it.
export const Instant = v.pipe(
  v.string(),
  v.regex(RFC3339, "must be an RFC 3339 time such as 2026-11-26T15:20:01.123Z"),
  v.transform((text) => {
    const [, date, time, fraction = "", zone] = RFC3339.exec(text) ?? [];
    return new Date(`${date}T${time}.${fraction.padEnd(3, "0").slice(0, 3)}${zone}`);
  }),
  v.check((date) => !Number.isNaN(date.getTime()), "must be a real date"),
);
