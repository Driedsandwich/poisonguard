import {
  createPublicClient,
  getAddress,
  http,
  isAddress,
  parseAbi,
  parseEventLogs,
  zeroAddress,
  type Address,
  type Hex,
  type Log,
} from 'viem';

import chains from '../config/chains.json' with { type: 'json' };

export const endpoints = [
  { ...chains.destinations.baseSepolia, name: 'Base Sepolia', vaultEnv: 'BASE_VAULT_ADDRESS', rpcEnv: 'BASE_SEPOLIA_RPC_URL', callbackEnv: 'BASE_CALLBACK_TX_HASH' },
  { ...chains.destinations.ethereumSepolia, name: 'Ethereum Sepolia', vaultEnv: 'ETHEREUM_VAULT_ADDRESS', rpcEnv: 'ETHEREUM_SEPOLIA_RPC_URL', callbackEnv: 'ETHEREUM_CALLBACK_TX_HASH' },
  { ...chains.destinations.unichainSepolia, name: 'Unichain Sepolia', vaultEnv: 'UNICHAIN_VAULT_ADDRESS', rpcEnv: 'UNICHAIN_SEPOLIA_RPC_URL', callbackEnv: 'UNICHAIN_CALLBACK_TX_HASH' },
] as const;

export const vaultAbi = parseAbi([
  'struct Observation { bytes32 txHash; uint256 logIndex; uint256 amount; address token; uint64 chainId; }',
  'struct Denial { Observation origin; address matched; uint64 liftAfter; uint8 reason; }',
  'function owner() view returns (address)',
  'function _CALLBACK_SENDER() view returns (address)',
  'function callbackProxy() view returns (address)',
  'function prefixDigits() view returns (uint8)',
  'function suffixDigits() view returns (uint8)',
  'function latestTrustVersion() view returns (uint64)',
  'function receivedTrustUpdates() view returns (uint64)',
  'function trustedPage(uint256 start, uint256 limit) view returns (address[])',
  'function deniedPage(uint256 start, uint256 limit) view returns (address[])',
  'function denial(address recipient) view returns (bool active, Denial detail)',
  'event Denied(address indexed recipient, address indexed matched, bytes32 indexed originTxHash, uint64 originChainId, uint256 originLogIndex, uint8 reason, uint64 liftAfter)',
]);

export const [denialRequestsEvent] = parseAbi([
  'event DenialCallbacksRequested(address indexed recipient, address indexed matched, bytes32 indexed originTxHash, uint256 originChainId, uint256 originLogIndex, uint8 reason, uint64 gasLimit, address[3] vaults)',
]);

const reasons: Record<number, string> = {
  1: 'A zero-value Transfer named the monitored owner as sender.',
  2: 'A Transfer named a similar address as sender and the monitored owner as recipient.',
  3: 'A positive-value Transfer named the monitored owner as sender. The log does not establish authorization.',
  4: 'An owner-authorized vault send named a recipient similar to a trusted address.',
};

type Endpoint = (typeof endpoints)[number];

export class InputError extends Error {}

export function env(name: string): string {
  const value = process.env[name];
  if (!value) throw new InputError(`Set ${name} in the environment.`);
  return value;
}

export function hashOf(name: string): Hex {
  const value = env(name);
  if (!/^0x[0-9a-fA-F]{64}$/.test(value)) throw new InputError(`Use a 32-byte hash in ${name}.`);
  return value as Hex;
}

export function deniedEvents(logs: Log[], vault: Address) {
  return parseEventLogs({ abi: vaultAbi, logs, eventName: 'Denied' })
    .filter(({ address }) => address.toLowerCase() === vault.toLowerCase());
}

export function addressOf(value: string): Address {
  if (!/^0x[0-9a-fA-F]{40}$/.test(value)) throw new InputError('Use a 20-byte 0x-prefixed address.');
  const digits = value.slice(2);
  const uniformCase = digits === digits.toLowerCase() || digits === digits.toUpperCase();
  if (!uniformCase && !isAddress(value, { strict: true })) throw new InputError('Invalid address checksum.');
  const address = getAddress(value.toLowerCase());
  if (address === zeroAddress) throw new InputError('Use a nonzero address.');
  return address;
}

export function overlap(address: Address, candidate: Address) {
  const a = address.slice(2).toLowerCase();
  const b = candidate.slice(2).toLowerCase();
  let prefix = 0;
  let suffix = 0;
  while (prefix < a.length && a[prefix] === b[prefix]) ++prefix;
  while (suffix < a.length && a.at(-1 - suffix) === b.at(-1 - suffix)) ++suffix;
  return { prefix, suffix };
}

export function json(value: unknown): string {
  return JSON.stringify(value, (_, entry: unknown) => typeof entry === 'bigint' ? entry.toString() : entry, 2);
}

export function publicError(error: unknown) {
  return error instanceof InputError ? error.message : 'The request could not be completed.';
}

export async function rpcClient(rpcEnv: string, expectedChainId: number) {
  const client = createPublicClient({
    transport: http(env(rpcEnv), { timeout: 10_000, retryCount: 0 }),
    cacheTime: 0,
  });
  if (await client.getChainId() !== expectedChainId) {
    throw new InputError(`${rpcEnv} must serve chain ${expectedChainId}.`);
  }
  return client;
}

async function vaultAt(endpoint: Endpoint) {
  let vault: Address;
  try {
    vault = addressOf(env(endpoint.vaultEnv));
  } catch {
    throw new InputError(`Set ${endpoint.vaultEnv} to the vault address.`);
  }
  const client = await rpcClient(endpoint.rpcEnv, endpoint.chainId);
  const blockNumber = await client.getBlockNumber();
  return { client, endpoint, vault, contract: { abi: vaultAbi, address: vault, blockNumber } as const };
}

type VaultSnapshot = Awaited<ReturnType<typeof vaultAt>>;

async function metadata({ client, contract }: VaultSnapshot) {
  const [owner, reactive, proxy, prefix, suffix] = await Promise.all([
    client.readContract({ ...contract, functionName: 'owner' }),
    client.readContract({ ...contract, functionName: '_CALLBACK_SENDER' }),
    client.readContract({ ...contract, functionName: 'callbackProxy' }),
    client.readContract({ ...contract, functionName: 'prefixDigits' }),
    client.readContract({ ...contract, functionName: 'suffixDigits' }),
  ]);
  return { owner, reactive, proxy, prefix, suffix };
}

async function detailFor({ client, contract }: VaultSnapshot, recipient: Address) {
  const [active, detail] = await client.readContract({ ...contract, functionName: 'denial', args: [recipient] });
  return {
    active,
    evidence: detail.reason === 0 ? null : {
      matched: detail.matched,
      ...overlap(recipient, detail.matched),
      reason: detail.reason,
      explanation: reasons[detail.reason] ?? 'Unrecognized reason code.',
      origin: detail.origin,
      liftAfter: detail.liftAfter,
    },
  };
}

async function eachVault<T>(read: (snapshot: VaultSnapshot) => Promise<T>) {
  return Promise.all(endpoints.map(async (endpoint) => {
    const chain = { chainId: endpoint.chainId, network: endpoint.name };
    try {
      const snapshot = await vaultAt(endpoint);
      return {
        ...chain,
        available: true as const,
        vault: snapshot.vault,
        blockNumber: snapshot.contract.blockNumber,
        ...await read(snapshot),
      };
    } catch (error) {
      return {
        ...chain,
        available: false as const,
        error: error instanceof InputError ? error.message : `Unable to read the vault through ${endpoint.rpcEnv}.`,
      };
    }
  }));
}

export async function checkRecipient(input: string) {
  const recipient = addressOf(input);
  const observations = await eachVault(async (snapshot) => {
    const { client, contract } = snapshot;
    const [denial, config, version, received, entries] = await Promise.all([
      detailFor(snapshot, recipient),
      metadata(snapshot),
      client.readContract({ ...contract, functionName: 'latestTrustVersion' }),
      client.readContract({ ...contract, functionName: 'receivedTrustUpdates' }),
      client.readContract({ ...contract, functionName: 'trustedPage', args: [0n, 64n] }),
    ]);
    // A mirror with missing revisions can briefly contain more than 64 recipients.
    const mirrorCompleteThroughVersion = received === version;
    const known = entries.some((entry) => entry.toLowerCase() === recipient.toLowerCase());
    const closest = entries
      .filter((entry) => entry.toLowerCase() !== recipient.toLowerCase())
      .map((entry) => {
        const digits = overlap(recipient, entry);
        return {
          address: entry,
          ...digits,
          matchesRule: digits.prefix >= config.prefix && digits.suffix >= config.suffix,
        };
      })
      .sort((a, b) => Number(b.matchesRule) - Number(a.matchesRule)
        || b.prefix + b.suffix - a.prefix - a.suffix || a.address.localeCompare(b.address))
      .slice(0, 3);
    return { ...denial, config, version, received, mirrorCompleteThroughVersion, known, closest };
  });

  const available = observations.filter((entry) => entry.available);
  const reference = available[0];
  const consistent = available.length === endpoints.length && available.every((entry) => {
    const endpoint = endpoints.find(({ chainId }) => chainId === entry.chainId);
    return endpoint?.callbackProxy.toLowerCase() === entry.config.proxy.toLowerCase()
      && entry.mirrorCompleteThroughVersion
      && entry.version === reference.version
      && entry.config.owner === reference.config.owner
      && entry.config.reactive === reference.config.reactive
      && entry.config.prefix === reference.config.prefix
      && entry.config.suffix === reference.config.suffix;
  });

  const denied = available.some((entry) => entry.active);
  const similar = available.some((entry) => !entry.known && entry.closest.some((match) => match.matchesRule));
  const decision = denied ? 'denied' : (!consistent || similar ? 'review' : 'no_alert_observed');
  return { recipient, decision, trustMirrorsAgree: consistent, observations };
}

export async function explain(input: string, includeReceipts = false) {
  const recipient = addressOf(input);
  const observations = await eachVault(async (snapshot) => {
    const detail = await detailFor(snapshot, recipient);
    const { client, endpoint, vault } = snapshot;
    if (!includeReceipts || !process.env[endpoint.callbackEnv]) return detail;

    try {
      const receipt = await client.getTransactionReceipt({ hash: hashOf(endpoint.callbackEnv) });
      if (receipt.status !== 'success') throw new InputError(`${endpoint.callbackEnv} reverted.`);
      const events = deniedEvents(receipt.logs, vault)
        .filter(({ args }) => args.recipient.toLowerCase() === recipient.toLowerCase())
        .map(({ args }) => ({
          ...args,
          ...overlap(recipient, args.matched),
          explanation: reasons[args.reason] ?? 'Unrecognized reason code.',
        }));
      if (events.length === 0) throw new InputError(`${endpoint.callbackEnv} has no matching Denied event.`);
      return { ...detail, deniedReceipt: { available: true, hash: receipt.transactionHash, events } };
    } catch (error) {
      const message = error instanceof InputError ? error.message : `Unable to read ${endpoint.callbackEnv}.`;
      return { ...detail, deniedReceipt: { available: false, error: message } };
    }
  });
  return { recipient, observations };
}

export async function listDenied(offset: number, limit: number) {
  if (!Number.isSafeInteger(offset) || offset < 0 || !Number.isInteger(limit) || limit < 1 || limit > 50) {
    throw new InputError('Use a nonnegative integer offset and a limit from 1 to 50.');
  }
  const observations = await eachVault(async (snapshot) => {
    const { client, contract } = snapshot;
    const entries = await client.readContract({
      ...contract, functionName: 'deniedPage', args: [BigInt(offset), BigInt(limit + 1)],
    });
    const denied = await Promise.all(entries.slice(0, limit).map(async (recipient) => ({
      recipient,
      ...await detailFor(snapshot, recipient),
    })));
    return { denied, nextOffset: entries.length > limit ? BigInt(offset) + BigInt(limit) : null };
  });
  return { offset, limit, observations };
}
