import { createServer } from "node:http";
import { createDashboardShapeCheck } from "../../../../lib/query/schema/scripts/dashboard-save.mjs";

const checkShape = createDashboardShapeCheck();
const server = createServer(async (request, response) => {
  let body = "";
  for await (const chunk of request.setEncoding("utf8")) body += chunk;
  const reason = checkShape(body);
  response.writeHead(reason === null ? 200 : 422);
  response.end(reason ?? "");
});

server.listen(0, "127.0.0.1", () => {
  console.log(`http://127.0.0.1:${server.address().port}`);
});
