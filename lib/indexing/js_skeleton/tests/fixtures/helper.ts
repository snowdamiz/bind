function describe(order: Order) {
  return `order ${order.id} paid`;
}
const describeId = (id: string) => "order " + id + " paid";
function wrapped(order: Order) { return describe(order); }
function multi(id: string) { bumpCounter(); return `id ${id}`; }
logger.info(describe(pendingOrder));
logger.info(describe(findOrder()));
logger.info(describeId(record.id));
logger.info(wrapped(record));
logger.info(multi(record.id));
function multiline(id: string) {
  return "order " +
    id + " ready";
}
logger.info(multiline(record.id));
const selected = (ok: boolean) => ok ? "saved" : "failed";
logger.info(selected(isReady));
