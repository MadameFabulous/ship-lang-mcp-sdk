import { McpServer, ResourceTemplate, completable } from '@modelcontextprotocol/server';
import { z } from 'zod';

export const officialFeaturesInfo = { name: 'official-ts-features', version: '1.0.0' };

export function createOfficialFeaturesServer() {
  const server = new McpServer(officialFeaturesInfo);

  server.registerPrompt(
    'code_review',
    {
      title: 'Code Review',
      description: 'Review code with language and framework completions',
      argsSchema: {
        language: completable(z.string(), value =>
          ['python', 'pytorch', 'rust'].filter(v => v.startsWith(value)),
        ),
        framework: completable(z.string(), (value, ctx) => {
          const lang = ctx?.arguments?.language;
          const items = lang === 'python' ? ['flask', 'fastapi', 'django'] : ['axum', 'actix'];
          return items.filter(v => v.startsWith(value));
        }),
      },
    },
    ({ language, framework }) => ({
      messages: [{ role: 'user', content: { type: 'text', text: `${language}/${framework}` } }],
    }),
  );

  server.registerResource(
    'doc',
    new ResourceTemplate('ship://docs/{lang}/{topic}', {
      list: undefined,
      complete: {
        lang: value => ['en', 'es', 'fr'].filter(v => v.startsWith(value)),
        topic: (value, ctx) => {
          const lang = ctx?.arguments?.lang;
          const items = lang === 'fr' ? ['café-⚓', 'glossaire'] : ['guide', 'getting-started'];
          return items.filter(v => v.startsWith(value));
        },
      },
    }),
    { title: 'Doc Template', mimeType: 'text/plain; charset=utf-8' },
    async (uri, { lang, topic }) => ({
      contents: [{ uri: uri.href, mimeType: 'text/plain; charset=utf-8', text: `${lang}:${topic}` }],
    }),
  );

  return server;
}
