import { logger } from "./log";

export function Checkout({ order }: { order: string }) {
  return <button onClick={() => logger?.info?.("order " + order)}>Pay</button>;
}
