import { McpServer, ResourceTemplate } from '@modelcontextprotocol/server';
import { z } from 'zod';

export const catalogInfo = { name: 'official-ts-catalog', version: '1.0.0' };
export const badgeBytes = Buffer.from([0x00, 0x01, 0x7f, 0x80, 0xff, 0x53, 0x68, 0x69, 0x70]);
export const readmeText = 'Ahoy, Ship ⚓\nLine 2\t"quoted" \\ 🚀';

export function createCatalogServer() {
  const server = new McpServer(catalogInfo, {
    cacheHints: {
      'resources/list': { ttlMs: 5000, cacheScope: 'public' },
      'resources/templates/list': { ttlMs: 5000, cacheScope: 'public' },
      'prompts/list': { ttlMs: 5000, cacheScope: 'public' },
    },
  });

  server.registerResource(
    'readme',
    'ship://docs/readme',
    { title: 'Ship README', description: 'Plain text with Unicode', mimeType: 'text/plain; charset=utf-8' },
    async uri => ({ contents: [{ uri: uri.href, mimeType: 'text/plain; charset=utf-8', text: readmeText }] }),
  );

  server.registerResource(
    'badge',
    'ship://assets/badge.bin',
    { title: 'Binary Badge', description: 'Opaque binary payload', mimeType: 'application/octet-stream' },
    async uri => ({ contents: [{ uri: uri.href, mimeType: 'application/octet-stream', blob: badgeBytes.toString('base64') }] }),
  );

  server.registerResource(
    'note',
    new ResourceTemplate('ship://notes/{slug}', {
      list: async () => ({
        resources: [{ uri: 'ship://notes/welcome', name: 'welcome-note', title: 'Welcome Note', mimeType: 'text/markdown' }],
      }),
    }),
    { title: 'Note Template', description: 'Dynamic note by slug', mimeType: 'text/markdown' },
    async (uri, { slug }) => {
      const decoded = decodeURIComponent(String(slug));
      if (decoded === 'bundle') {
        return {
          contents: [
            { uri: uri.href, mimeType: 'text/markdown', text: '# Bundle ⚓' },
            { uri: `${uri.href}#raw`, mimeType: 'application/octet-stream', blob: badgeBytes.toString('base64') },
          ],
        };
      }
      return { contents: [{ uri: uri.href, mimeType: 'text/markdown', text: `# Note: ${decoded}` }] };
    },
  );

  server.registerPrompt(
    'status-check',
    { title: 'Status Check', description: 'Prompt with no arguments' },
    () => ({
      description: 'Check server status',
      messages: [{ role: 'user', content: { type: 'text', text: 'Report status ⚓' } }],
    }),
  );

  server.registerPrompt(
    'review-note',
    {
      title: 'Review Note',
      description: 'Review a topic with optional tone',
      argsSchema: z.object({ topic: z.string(), tone: z.string().optional() }),
    },
    ({ topic, tone }) => ({
      description: `Review ${topic}`,
      messages: [
        { role: 'user', content: { type: 'text', text: `Review ${topic} (${tone ?? 'neutral'})` } },
        {
          role: 'assistant',
          content: {
            type: 'resource',
            resource: { uri: 'ship://docs/readme', mimeType: 'text/plain; charset=utf-8', text: 'Embedded ⚓' },
          },
        },
      ],
    }),
  );

  server.registerPrompt(
    'salut ⚓',
    { title: 'Unicode Prompt', description: 'Prompt with space and Unicode in name', argsSchema: z.object({ who: z.string() }) },
    ({ who }) => ({ messages: [{ role: 'user', content: { type: 'text', text: `Salut, ${who}!` } }] }),
  );

  return server;
}
