import pino, { type Logger } from "pino";
export { log as publicLog } from "./log";
export const STARTED = "checkout started";
const Messages = { saved: "saved" };
const logger = pino();

export class Checkout {
  complete(id: string, message = "ready") {
    logger.info({ id }, `order ${id} paid`);
    logger.info(STARTED);
    log.info`saved ${id}`;
    logger.info(message);
  }
}

const notify = (enabled = true) => console.warn(enabled ? "yes" : "no");
