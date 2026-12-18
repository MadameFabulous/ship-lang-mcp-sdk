import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { McpServer, acceptedContent, inputRequired, inputResponse } from '@modelcontextprotocol/server';
import { serveStdio } from '@modelcontextprotocol/server/stdio';
import { z } from 'zod';

export const inputsServerInfo = { name: 'official-ts-inputs', version: '1.0.0' };
const actorSchema = z.object({ actor: z.string(), ok: z.boolean() });

export function createOfficialInputsServer(consentUrl = 'https://consent.example.invalid/approve') {
  const server = new McpServer(inputsServerInfo);

  server.registerTool(
    'review',
    { description: 'Multi-round input tool', inputSchema: z.object({ topic: z.string() }) },
    ({ topic }, ctx) => {
      const state = ctx.mcpReq.requestState();
      const responses = ctx.mcpReq.inputResponses;
      if (state === undefined) {
        return inputRequired({
          inputRequests: {
            form: inputRequired.elicit({ message: `Actor for ${topic}`, requestedSchema: actorSchema }),
            ws: inputRequired.listRoots(),
          },
          requestState: 'step1+/=⚓',
        });
      }
      if (state === 'step1+/=⚓') {
        const form = inputResponse(responses, 'form');
        if (form.kind === 'elicit' && form.action !== 'accept') {
          return { content: [{ type: 'text', text: `aborted:${form.action}` }] };
        }
        const actor = acceptedContent(responses, 'form', actorSchema);
        const ws = inputResponse(responses, 'ws');
        if (!actor || ws.kind !== 'roots') throw new Error('Missing round-1 inputs');
        const roots = ws.roots.map(r => r.uri).join(',');
        return inputRequired({
          inputRequests: {
            draft: inputRequired.createMessage({
              messages: [{ role: 'user', content: { type: 'text', text: `Draft ${topic} for ${actor.actor}` } }],
              maxTokens: 32,
            }),
          },
          requestState: `step2|${actor.actor}|${actor.ok}|${roots}`,
        });
      }
      if (typeof state === 'string' && state.startsWith('step2|')) {
        if (responses && ('form' in responses || 'ws' in responses)) throw new Error('Stale round-1 keys');
        const draft = inputResponse(responses, 'draft');
        if (draft.kind !== 'sampling') throw new Error('Missing sampling result');
        return { content: [{ type: 'text', text: `${topic}|${state}|${draft.result.content.text}` }] };
      }
      throw new Error(`Unexpected state: ${state}`);
    },
  );

  server.registerResource(
    'report',
    'ship://inputs/report',
    { title: 'Input Report', mimeType: 'text/plain; charset=utf-8' },
    (uri, ctx) => {
      const draft = inputResponse(ctx.mcpReq.inputResponses, 'draft');
      if (draft.kind !== 'sampling') {
        return inputRequired({
          inputRequests: {
            draft: inputRequired.createMessage({
              messages: [{ role: 'user', content: { type: 'text', text: 'Summarize report' } }],
              maxTokens: 24,
            }),
          },
          requestState: 'res-state-⚓',
        });
      }
      if (ctx.mcpReq.requestState() !== 'res-state-⚓') throw new Error('Mismatched resource state');
      return {
        contents: [{ uri: uri.href, mimeType: 'text/plain; charset=utf-8', text: `${draft.result.content.text}:${ctx.mcpReq.requestState()}` }],
      };
    },
  );

  server.registerPrompt(
    'authorize',
    { description: 'URL elicitation prompt', argsSchema: { scope: z.string() } },
    ({ scope }, ctx) => {
      const auth = inputResponse(ctx.mcpReq.inputResponses, 'auth');
      if (auth.kind !== 'elicit') {
        return inputRequired({
          inputRequests: { auth: inputRequired.elicitUrl({ url: consentUrl, message: `Authorize ${scope}` }) },
        });
      }
      if (ctx.mcpReq.requestState() !== undefined) throw new Error('Unexpected prompt requestState');
      return { messages: [{ role: 'user', content: { type: 'text', text: `${scope}:${auth.action}` } }] };
    },
  );

  return server;
}

const isMain = process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1]);
if (isMain) {
  setTimeout(() => process.exit(1), 10000).unref();
  serveStdio(() => createOfficialInputsServer(process.argv[2]), { legacy: 'reject' });
}
