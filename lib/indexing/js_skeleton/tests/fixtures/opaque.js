let msg = "starting";
for (const chunk of chunks) msg += chunk;
logger.info(msg);
logger.info(JSON.stringify(x));
logger.info(items.join(", "));
logger.info(err.message);
logger.info(messages[locale]);
logger.info(util.inspect(details));
logger.info(`received ${JSON.stringify(x)}`);
logger.info(`inspect ${util.inspect(details)} ok`);
function ordinary(message) { logger.info(`got ${message}`); }
