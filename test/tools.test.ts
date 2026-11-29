import { strict as assert } from 'node:assert';
import { spawnSync } from 'node:child_process';
import { test } from 'node:test';

import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import { getAddress } from 'viem';

import { addressOf, checkRecipient, overlap } from '../tools/guard.ts';
import { hash, known, proofEnvironment, rpcEnvironment, similar, unrelated, useFixture } from './support/rpc-fixture.ts';

test('address overlaps count exact hexadecimal digits across case', () => {
  assert.equal(addressOf(`0x${known.slice(2).toUpperCase()}`), getAddress(known));
  assert.deepEqual(overlap(known, similar), { prefix: 2, suffix: 2 });
  assert.deepEqual(overlap(known, known), { prefix: 40, suffix: 40 });
  assert.throws(() => addressOf('0x1234'));
});

test('a missing trust revision requires review, even without a denied match', async () => {
  const originalFetch = globalThis.fetch;
  const saved = Object.fromEntries(Object.keys(rpcEnvironment).map((key) => [key, process.env[key]]));
  try {
    Object.assign(process.env, rpcEnvironment, { FIXTURE_GAP: '1301' });
    useFixture();
    const result = await checkRecipient(unrelated);
    assert.equal(result.decision, 'review');
    assert.equal(result.trustMirrorsAgree, false);
  } finally {
    globalThis.fetch = originalFetch;
    delete process.env.FIXTURE_GAP;
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
});

const childEnv = { ...rpcEnvironment, POISONGUARD_RPC_FIXTURE: '1' };
const preloader = ['./test/support/rpc-fixture.ts'];

test('CLI reads all vaults, preserves provenance and signals denied via exit status', () => {
  const result = spawnSync(process.execPath, [
    '--import', ...preloader, './tools/cli.ts', 'check', similar,
  ], { env: { ...process.env, ...childEnv }, encoding: 'utf8', timeout: 10_000 });
  assert.equal(result.status, 1, result.stderr);
  const response = JSON.parse(result.stdout);
  assert.equal(response.decision, 'denied');
  assert.equal(response.observations.length, 3);
  assert.equal(response.trustMirrorsAgree, true);
  assert.ok(response.observations.every(({ config }: { config: { reactive: string } }) =>
    config.reactive.toLowerCase() === proofEnvironment.REACTIVE_ADDRESS));
  assert.equal(response.observations[0].evidence.origin.txHash, hash);
  assert.equal(response.observations[0].closest[0].prefix, 2);
});

test('CLI explains Denied events from destination receipts without Lasna', () => {
  const result = spawnSync(process.execPath, [
    '--import', ...preloader, './tools/cli.ts', 'explain', similar,
  ], { env: { ...process.env, ...childEnv, ...proofEnvironment, LASNA_RPC_URL: '' }, encoding: 'utf8', timeout: 10_000 });
  assert.equal(result.status, 0, result.stderr);
  const { observations } = JSON.parse(result.stdout);
  for (const observation of observations) {
    assert.equal(observation.deniedReceipt.available, true);
    const [event] = observation.deniedReceipt.events;
    assert.equal(event.originTxHash, hash);
    assert.equal(event.originLogIndex, '3');
    assert.equal(event.prefix, 2);
    assert.match(event.explanation, /Transfer/);
  }
});

test('MCP stdio exposes three read-only tools with structured evidence', async () => {
  const transport = new StdioClientTransport({
    command: process.execPath,
    args: ['--import', ...preloader, './tools/mcp.ts'],
    env: childEnv,
  });
  const client = new Client({ name: 'test-client', version: '0.1.0' });
  await client.connect(transport);
  try {
    const { tools } = await client.listTools();
    assert.deepEqual(tools.map((tool) => tool.name).sort(), ['check_recipient', 'explain', 'list_denied']);
    assert.ok(tools.every((tool) => tool.annotations?.readOnlyHint));

    const check = await client.callTool({ name: 'check_recipient', arguments: { address: unrelated } });
    assert.equal((check.structuredContent as { decision?: string })?.decision, 'no_alert_observed');
    const explanation = await client.callTool({ name: 'explain', arguments: { address: similar } });
    const { observations: evidence } = explanation.structuredContent as {
      observations: { active: boolean; evidence?: { suffix: number; origin: { txHash: string } } }[];
    };
    assert.equal(evidence[0].evidence?.origin.txHash, hash);
    assert.equal(evidence[0].evidence?.suffix, 2);
    assert.equal(evidence[1].active, false);

    const listing = await client.callTool({ name: 'list_denied', arguments: {} });
    const { observations: pages } = listing.structuredContent as {
      observations: { denied: { recipient: string }[] }[];
    };
    assert.equal(pages[0].denied[0].recipient, getAddress(similar));
    assert.equal(pages[1].denied.length, 0);
  } finally {
    await client.close();
  }
});

test('proof report correlates all three delivered denials with the observed source receipt', () => {
  const result = spawnSync(process.execPath, [
    '--import', ...preloader, './measure/proof.ts',
  ], { env: { ...process.env, ...childEnv, ...proofEnvironment }, encoding: 'utf8', timeout: 10_000 });
  assert.equal(result.status, 0, result.stderr);
  const response = JSON.parse(result.stdout);
  assert.equal(response.origin.hash, hash);
  assert.equal(response.evidenceSource, 'lasna_and_destination_events');
  assert.deepEqual(response.callbacks.map((entry: { chainId: number }) => entry.chainId), [84532, 11155111, 1301]);
  assert.ok(response.callbacks.every((entry: { originLogIndex: string }) => entry.originLogIndex === '3'));
  assert.ok(response.callbacks.every((entry: { callbackGasLimit: string }) => entry.callbackGasLimit === '1000000'));
});

test('proof report falls back to the three matching Denied events when the reaction cannot be read', () => {
  for (const [overrides, status] of [
    [{ FIXTURE_REACTION: 'unavailable' }, 'receipt_unavailable'],
    [{ FIXTURE_REACTION: 'empty' }, 'request_mismatch'],
    [{ FIXTURE_REACTION: 'wrong_vault' }, 'request_mismatch'],
    [{ FIXTURE_REACTION: 'logs_unavailable' }, 'logs_unavailable'],
    [{ LASNA_REACTION_TX_HASH: '' }, 'not_configured'],
  ] as const) {
    const result = spawnSync(process.execPath, [
      '--import', ...preloader, './measure/proof.ts',
    ], { env: { ...process.env, ...childEnv, ...proofEnvironment, ...overrides }, encoding: 'utf8', timeout: 10_000 });
    assert.equal(result.status, 0, result.stderr);
    const response = JSON.parse(result.stdout);
    assert.equal(response.origin.hash, hash);
    assert.equal(response.evidenceSource, 'destination_events');
    assert.equal(response.reactionStatus, status);
    assert.equal(response.reaction, null);
    assert.equal(response.callbacks.length, 3);
    assert.ok(response.callbacks.every((entry: { callbackGasLimit: null; originLogIndex: string }) =>
      entry.callbackGasLimit === null && entry.originLogIndex === '3'));
  }
});

test('proof report rejects destination events that disagree about the source log', () => {
  const result = spawnSync(process.execPath, [
    '--import', ...preloader, './measure/proof.ts',
  ], {
    env: { ...process.env, ...childEnv, ...proofEnvironment, FIXTURE_DIVERGENT_DENIAL: '1301' },
    encoding: 'utf8', timeout: 10_000,
  });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /do not identify one common observation/);
});
