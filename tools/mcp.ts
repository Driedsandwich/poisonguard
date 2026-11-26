import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { z } from 'zod';

import { checkRecipient, explain, json, listDenied, publicError } from './guard.ts';

const server = new McpServer({ name: 'poisonguard', version: '0.1.0' });
const annotations = {
  readOnlyHint: true,
  destructiveHint: false,
  idempotentHint: true,
  openWorldHint: true,
};
const addressInput = { address: z.string().describe('A full 0x-prefixed EVM recipient address') };

async function output(read: () => Promise<object>) {
  try {
    const text = json(await read());
    return { content: [{ type: 'text' as const, text }], structuredContent: JSON.parse(text) };
  } catch (error) {
    return { content: [{ type: 'text' as const, text: publicError(error) }], isError: true };
  }
}

server.registerTool('check_recipient', {
  description: 'Check all three vaults before a transfer. Review denied or review results with the owner. A result of no_alert_observed is limited to these snapshots.',
  inputSchema: addressInput,
  annotations,
}, ({ address }) => output(() => checkRecipient(address)));

server.registerTool('list_denied', {
  description: 'List currently denied recipients and evidence on each vault, using a zero-based offset per chain.',
  inputSchema: {
    offset: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER).default(0),
    limit: z.number().int().min(1).max(50).default(20),
  },
  annotations,
}, ({ offset, limit }) => output(() => listDenied(offset, limit)));

server.registerTool('explain', {
  description: 'Read the latest denial evidence for a recipient, including the matched address, digit counts, and origin transaction hash.',
  inputSchema: addressInput,
  annotations,
}, ({ address }) => output(() => explain(address)));

await server.connect(new StdioServerTransport());
