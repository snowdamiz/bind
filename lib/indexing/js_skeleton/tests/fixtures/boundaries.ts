const MSG = "outer";
function wrapped(MSG: string) { logger.info(MSG); }
{ const INNER = "inside"; logger.info(INNER); }
logger.info(INNER);
try { maybe(); } catch (MSG) { logger.info(MSG); }
const MUTABLE = { MESSAGE: "old" };
MUTABLE.MESSAGE = "new";
logger.info(MUTABLE.MESSAGE);
logger.info("sum " + (a + b));
logger.info(`x${error}`);
logger.info("");
const LOOP = { KEY: "old" };
for (LOOP.KEY of values) { logger.info(LOOP.KEY); }
function notOneReturn() {
  return "first"
  discarded + "unreachable";
}
logger.info(notOneReturn());
const COUNT = 3;
logger.info(`count ${COUNT}`);
