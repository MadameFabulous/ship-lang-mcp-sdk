import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { McpServer } from '@modelcontextprotocol/server';
import { serveStdio } from '@modelcontextprotocol/server/stdio';
import { z } from 'zod';

export const eventsServerInfo = { name: 'official-ts-events', version: '1.0.0' };

export function createOfficialEventsServer() {
  const server = new McpServer(eventsServerInfo, { capabilities: { logging: {} } });

  server.registerTool(
    'work',
    {
      description: 'Emit request-scoped logs and progress',
      inputSchema: z.object({ label: z.string() }),
    },
    async ({ label }, ctx) => {
      const logLevel = ctx.mcpReq.envelope?.['io.modelcontextprotocol/logLevel'];
      const progressToken = ctx.mcpReq._meta?.progressToken;

      await ctx.mcpReq.log('debug', { step: 1, label, values: ['a', 1, true, null] }, 'worker.trace');
      await ctx.mcpReq.log('info', `starting ${label}`);
      if (progressToken !== undefined) {
        await ctx.mcpReq.notify({
          method: 'notifications/progress',
          params: { progressToken, progress: 0.25, total: 1, message: `init ${label}` },
        });
      }
      await ctx.mcpReq.log('warning', { step: 2, label, nested: { ok: false, count: 2 } }, 'worker.warn');
      if (progressToken !== undefined) {
        await ctx.mcpReq.notify({
          method: 'notifications/progress',
          params: { progressToken, progress: 0.75, total: 1 },
        });
      }
      await ctx.mcpReq.log('error', { step: 3, code: 'E_SOFT', items: [1, 'two', { mark: '⚓' }] }, 'worker.err');
      if (progressToken !== undefined) {
        await ctx.mcpReq.notify({
          method: 'notifications/progress',
          params: { progressToken, progress: 1, total: 1, message: `done ${label}` },
        });
      }

      return {
        content: [{
          type: 'text',
          text: JSON.stringify({
            label,
            logLevel: logLevel ?? null,
            progressToken: progressToken ?? null,
            progressTokenType: typeof progressToken,
          }),
        }],
      };
    },
  );

  return server;
}

const isMain = process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1]);
if (isMain) {
  setTimeout(() => process.exit(1), 10000).unref();
  serveStdio(() => createOfficialEventsServer(), { legacy: 'reject' });
}
