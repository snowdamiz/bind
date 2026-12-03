// Compile-time checks, run by `npm run typecheck`: a value keyed by a name the statement does not
// have, or a statement field left without a value, is a type error.
import { ORDER_PAID, render } from "./sample.ts";

// @ts-expect-error order_ids is not a field of order.paid.
render(ORDER_PAID, { order_ids: "ord_1", cents: 1, ms: 1 });

// @ts-expect-error ms has no value.
render(ORDER_PAID, { order_id: "ord_1", cents: 1 });
