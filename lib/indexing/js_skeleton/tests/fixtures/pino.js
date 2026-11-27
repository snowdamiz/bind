logger.info({ orderId, cents, "café": order.total }, "order paid");
logger.info({ orderId }, "took %d ms", ms);
logger.info({ ...unknown }, "order paid");
