const { info } = require("./logger");
const TITLE = `checkpoint`;
exports.title = TITLE;
export { TITLE as title };
import("./audit");

function update(id, message = "ready") {
  console.info("%s updated", id);
  send(message);
  info({ message: "object log", id });
  format(`order ${id}`);
}
