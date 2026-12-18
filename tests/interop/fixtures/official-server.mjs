import { McpServer } from '@modelcontextprotocol/server';
import { serveStdio } from '@modelcontextprotocol/server/stdio';
import { z } from 'zod';

serveStdio(() => {
  const server = new McpServer({ name: 'official-ts-greeter', version: '1.0.0' });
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
}, { legacy: 'reject' });
