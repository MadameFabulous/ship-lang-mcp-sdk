import { once } from 'node:events';
import { createServer } from 'node:http';
import { text } from 'node:stream/consumers';

export const cacheBase = { resultType: 'complete', ttlMs: 0, cacheScope: 'private' };

export const encodeHeader = value => '=?base64?' + Buffer.from(value).toString('base64') + '?=';

export const envelope = (id, result) => ({ jsonrpc: '2.0', id, result });

export const rpcError = (id, code, message, data) => ({
  jsonrpc: '2.0',
  id,
  error: data === undefined ? { code, message } : { code, message, data },
});

export function sendJson(res, payload, status = 200) {
  res.writeHead(status, { 'content-type': 'application/json; charset=utf-8' });
  res.end(JSON.stringify(payload));
}

export async function startScriptedCatalogHttpServer(t, respond) {
  const requests = [];
  const server = createServer((req, res) => {
    void (async () => {
      const body = JSON.parse(await text(req));
      const entry = { method: req.method, headers: req.headers, body };
      requests.push(entry);
      await respond(entry, res);
    })().catch(() => {
      if (!res.headersSent) res.statusCode = 500;
      if (!res.writableEnded) res.end();
    });
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => {
    server.close();
    server.closeAllConnections();
  });
  return {
    url: `http://127.0.0.1:${server.address().port}/mcp`,
    requests,
  };
}
