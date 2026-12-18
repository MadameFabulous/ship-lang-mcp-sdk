import { serveStdio } from '@modelcontextprotocol/server/stdio';
import { createCatalogServer } from './catalog-official-server.mjs';

serveStdio(createCatalogServer, { legacy: 'reject' });
