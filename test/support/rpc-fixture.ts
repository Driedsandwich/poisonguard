import {
  decodeFunctionData,
  encodeAbiParameters,
  encodeEventTopics,
  encodeFunctionResult,
  zeroAddress,
  type Address,
  type Hex,
} from 'viem';

import { denialRequestsEvent, endpoints, vaultAbi } from '../../tools/guard.ts';
import config from '../../config/chains.json' with { type: 'json' };

export const known = '0x123456000000000000000000000000000000aa55' as const;
export const similar = '0x127654000000000000000000000000000000bb55' as const;
export const unrelated = '0x9999990000000000000000000000000000000099' as const;
export const hash = `0x${'ab'.repeat(32)}` as Hex;
const owner = '0x0000000000000000000000000000000000000022' as const;
const reactive = '0x0000000000000000000000000000000000000033' as const;
const vault = '0x0000000000000000000000000000000000000066' as const;
const reaction = `0x${'cd'.repeat(32)}` as Hex;
const callbackHashes = ['12', '34', '56'].map((byte) => `0x${byte.repeat(32)}` as Hex);
const blockHash = `0x${'ef'.repeat(32)}` as Hex;

type RpcFilter = { data?: Hex; address?: Address; blockHash?: Hex; topics?: (Hex | null)[] };
type RpcRequest = { id: number; method: string; params?: [RpcFilter | Hex, string?] };

export const rpcEnvironment = Object.fromEntries(endpoints.flatMap((endpoint) => [
  [endpoint.rpcEnv, `https://fixture.invalid/${endpoint.chainId}`],
  [endpoint.vaultEnv, vault],
]));

export const proofEnvironment = {
  LASNA_RPC_URL: `https://fixture.invalid/${config.reactive.chainId}`,
  ORIGIN_CHAIN_ID: '84532',
  ORIGIN_TX_HASH: hash,
  LASNA_REACTION_TX_HASH: reaction,
  REACTIVE_ADDRESS: reactive,
  BASE_CALLBACK_TX_HASH: callbackHashes[0],
  ETHEREUM_CALLBACK_TX_HASH: callbackHashes[1],
  UNICHAIN_CALLBACK_TX_HASH: callbackHashes[2],
};

function receipt(transactionHash: Hex, chainId: number) {
  const summary = { transactionHash, blockHash, blockNumber: '0x42', gasUsed: '0x100', status: '0x1' };
  if (transactionHash === hash && chainId === 84532) return { ...summary, logs: [] };

  if (transactionHash === reaction && chainId === config.reactive.chainId) {
    return process.env.FIXTURE_REACTION === 'unavailable' ? null : { ...summary, logs: [] };
  }

  const index = endpoints.findIndex((endpoint) => endpoint.chainId === chainId);
  if (index < 0 || transactionHash !== callbackHashes[index]) throw new Error('Unexpected fixture hash');
  const topics = encodeEventTopics({
    abi: vaultAbi, eventName: 'Denied', args: { recipient: similar, matched: known, originTxHash: hash },
  });
  const data = encodeAbiParameters(
    [{ type: 'uint64' }, { type: 'uint256' }, { type: 'uint8' }, { type: 'uint64' }],
    [84532n, process.env.FIXTURE_DIVERGENT_DENIAL === String(chainId) ? 4n : 3n, 2, 1_700_086_400n],
  );
  return { ...summary, logs: [{ address: vault, topics, data }] };
}

function reactionLogs(filter: RpcFilter) {
  const topics = encodeEventTopics({
    abi: [denialRequestsEvent], eventName: 'DenialCallbacksRequested', args: { originTxHash: hash },
  });
  if (filter.address?.toLowerCase() !== reactive || filter.blockHash !== blockHash
    || JSON.stringify(filter.topics) !== JSON.stringify(topics)) {
    throw new Error('Expected a block and source filtered Lasna log request');
  }
  if (process.env.FIXTURE_REACTION === 'logs_unavailable') throw new Error('Lasna log RPC unavailable');
  if (process.env.FIXTURE_REACTION === 'empty') return [];
  const data = encodeAbiParameters(
    [{ type: 'uint256' }, { type: 'uint256' }, { type: 'uint8' }, { type: 'uint64' }, { type: 'address[3]' }],
    [84532n, 3n, 2, 1_000_000n, [vault, vault, process.env.FIXTURE_REACTION === 'wrong_vault' ? owner : vault]],
  );
  return [{
    address: reactive,
    blockHash,
    blockNumber: '0x42',
    transactionHash: reaction,
    transactionIndex: '0x0',
    logIndex: '0x0',
    removed: false,
    topics: encodeEventTopics({
      abi: [denialRequestsEvent], eventName: 'DenialCallbacksRequested',
      args: { recipient: similar, matched: known, originTxHash: hash },
    }),
    data,
  }];
}

function handle(request: RpcRequest, chainId: number) {
  if (request.method === 'eth_chainId') return `0x${chainId.toString(16)}`;
  if (request.method === 'eth_blockNumber') return '0x42';
  const params = request.params;
  if (request.method === 'eth_getTransactionReceipt' && typeof params?.[0] === 'string') {
    return receipt(params[0], chainId);
  }
  if (request.method === 'eth_getBlockByHash' && params?.[0] === blockHash) {
    return { timestamp: '0x6553f100', number: '0x42', hash: blockHash, transactions: [] };
  }
  if (request.method === 'eth_getLogs' && chainId === config.reactive.chainId && typeof params?.[0] === 'object') {
    return reactionLogs(params[0]);
  }
  if (request.method !== 'eth_call' || params?.[1] !== '0x42' || typeof params[0] === 'string' || !params[0].data) {
    throw new Error('Unexpected unpinned fixture RPC call');
  }

  const endpoint = endpoints.find((entry) => entry.chainId === chainId);
  if (!endpoint) throw new Error('Unknown fixture chain');
  const { functionName, args } = decodeFunctionData({ abi: vaultAbi, data: params[0].data });
  const encode = (result: unknown) => encodeFunctionResult({ abi: vaultAbi, functionName, result } as never);
  switch (functionName) {
    case 'owner': return encode(owner);
    case '_CALLBACK_SENDER': return encode(reactive);
    case 'callbackProxy': return encode(endpoint.callbackProxy as Address);
    case 'prefixDigits':
    case 'suffixDigits': return encode(2);
    case 'latestTrustVersion': return encode(2n);
    case 'receivedTrustUpdates': return encode(process.env.FIXTURE_GAP === String(chainId) ? 1n : 2n);
    case 'trustedPage': return encode([known]);
    case 'deniedPage': return encode(chainId === 84532 && args[0] === 0n ? [similar] : []);
    case 'denial': {
      const observed = args[0].toLowerCase() === similar;
      const active = chainId === 84532 && observed;
      return encode([active, {
        origin: { txHash: hash, logIndex: 3n, amount: 1n, token: owner, chainId: 84532n },
        matched: observed ? known : zeroAddress,
        liftAfter: observed ? 1_700_086_400n : 0n,
        reason: observed ? 2 : 0,
      }]);
    }
    default: throw new Error(`Unexpected fixture call ${functionName}`);
  }
}

export function useFixture() {
  globalThis.fetch = async (input, init) => {
    const url = new URL(input instanceof Request ? input.url : input.toString());
    if (url.hostname !== 'fixture.invalid') throw new Error('Fixture expects a local mock URL');
    const chainId = Number(url.pathname.slice(1));
    const request = JSON.parse(String(init?.body)) as RpcRequest;
    return Response.json({ jsonrpc: '2.0', id: request.id, result: handle(request, chainId) });
  };
}

if (process.env.POISONGUARD_RPC_FIXTURE === '1') useFixture();
