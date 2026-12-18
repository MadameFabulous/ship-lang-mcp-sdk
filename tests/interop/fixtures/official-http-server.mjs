import http from 'node:http';
import {
  McpServer,
  createMcpHandler,
  hostHeaderValidationResponse,
  localhostAllowedHostnames,
  localhostAllowedOrigins,
  originValidationResponse,
} from '@modelcontextprotocol/server';
import { z } from 'zod';

export const officialInfo = { name: 'official-ts-greeter', version: '1.0.0' };

const silentLogger = { warn() {}, error() {}, info() {}, debug() {} };

export function createServer() {
  const server = new McpServer(officialInfo);
  server.registerTool(
    'greet',
    {
      description: 'Greet someone by name',
      inputSchema: z.object({ name: z.string() }),
    },
    ({ name }) => ({
      content: [{ type: 'text', text: `Hello, ${name}!` }],
    }),
  );
  return server;
}

function toHeaders(raw) {
  const headers = new Headers();
  for (const [key, value] of Object.entries(raw)) {
    if (Array.isArray(value)) {
      for (const item of value) headers.append(key, item);
    } else if (value !== undefined) {
      headers.set(key, value);
    }
  }
  return headers;
}

async function readBody(req) {
  if (req.method === 'GET' || req.method === 'HEAD') return undefined;
  const chunks = [];
  for await (const chunk of req) chunks.push(chunk);
  return chunks.length > 0 ? Buffer.concat(chunks) : undefined;
}

export async function startOfficialHttpServer({ responseMode = 'json', path = '/mcp', factory = createServer, port = 0, record = true } = {}) {
  const seen = [];
  const handler = createMcpHandler(factory, {
    legacy: 'reject',
    responseMode,
    keepAliveMs: 0,
    logger: silentLogger,
  });

  let boundPort = 0;
  const server = http.createServer((req, res) => {
    void (async () => {
      const ac = new AbortController();
      res.on('close', () => {
        if (!res.writableEnded) ac.abort();
      });

      const host = req.headers.host ?? `127.0.0.1:${boundPort}`;
      const url = new URL(req.url ?? '/', `http://${host}`);
      if (url.pathname !== path) {
        res.statusCode = 404;
        res.end();
        return;
      }

      const headers = toHeaders(req.headers);
      const body = await readBody(req);
      const webRequest = new Request(url, {
        method: req.method,
        headers,
        body,
        signal: ac.signal,
      });

      const rejected =
        hostHeaderValidationResponse(webRequest, localhostAllowedHostnames()) ??
        originValidationResponse(webRequest, localhostAllowedOrigins());
      const webResponse = rejected ?? await handler.fetch(webRequest);

      if (record) seen.push({
        method: req.method,
        path: url.pathname,
        headers: Object.fromEntries(headers.entries()),
        status: webResponse.status,
        contentType: webResponse.headers.get('content-type'),
      });

      if (res.destroyed || res.writableEnded) {
        await webResponse.body?.cancel().catch(() => {});
        return;
      }

      res.statusCode = webResponse.status;
      for (const [key, value] of webResponse.headers) res.setHeader(key, value);
      if (!webResponse.body) {
        res.end();
        return;
      }

      res.flushHeaders();
      const reader = webResponse.body.getReader();
      try {
        while (true) {
          const { value, done } = await reader.read();
          if (done || res.destroyed || res.writableEnded) break;
          res.write(value);
        }
      } finally {
        reader.releaseLock();
        if (!res.writableEnded) res.end();
      }
    })().catch(() => {
      if (!res.headersSent) res.statusCode = 500;
      if (!res.writableEnded) res.end();
    });
  });

  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(port, '127.0.0.1', resolve);
  });
  const address = server.address();
  boundPort = typeof address === 'object' && address ? address.port : 0;

  return {
    url: `http://127.0.0.1:${boundPort}${path}`,
    seen,
    notify: handler.notify,
    async close() {
      await handler.close();
      server.closeAllConnections();
      await new Promise(resolve => server.close(resolve));
    },
  };
}
