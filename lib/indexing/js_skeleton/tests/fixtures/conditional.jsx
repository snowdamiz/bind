logger.info(ok ? "saved" : "failed");
logger.info(a ? b ? "ab" : "a" : c ? "c" : "none");
logger.info(a ? b ? d ? "abd" : "ab" : "a" : c ? "c" : "none");
logger.info("status: " + (ok ? "saved" : "failed"));
