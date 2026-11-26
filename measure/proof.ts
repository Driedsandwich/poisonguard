import { decodeFunctionData, isHex, parseEventLogs, parseAbi, type Hex } from 'viem';

import chains from '../config/chains.json' with { type: 'json' };
import { addressOf, endpoints, env, InputError, json, publicError, rpcClient, vaultAbi } from '../tools/guard.ts';

const callbackAbi = parseAbi([
  'event Callback(uint256 indexed chainId, address indexed target, uint64 indexed gasLimit, bytes payload)',
]);
const callbackHashEnvs = ['BASE_CALLBACK_TX_HASH', 'ETHEREUM_CALLBACK_TX_HASH', 'UNICHAIN_CALLBACK_TX_HASH'];

function hashOf(name: string): Hex {
  const value = env(name);
  if (value.length !== 66 || !isHex(value)) throw new InputError(`Use a 32-byte hash in ${name}.`);
  return value;
}

async function transaction(rpcEnv: string, chainId: number, hashEnv: string) {
  const client = await rpcClient(rpcEnv, chainId);
  const receipt = await client.getTransactionReceipt({ hash: hashOf(hashEnv) });
  if (receipt.status !== 'success') throw new InputError(`${hashEnv} reverted.`);
  const block = await client.getBlock({ blockHash: receipt.blockHash });
  const summary = {
    chainId,
    hash: receipt.transactionHash,
    gasUsed: receipt.gasUsed,
    blockNumber: receipt.blockNumber,
    timestamp: block.timestamp,
  };
  return { receipt, summary };
}

async function proof() {
  const originId = Number(env('ORIGIN_CHAIN_ID'));
  const originEndpoint = endpoints.find((endpoint) => endpoint.chainId === originId);
  if (!originEndpoint) throw new InputError('ORIGIN_CHAIN_ID must be one of the three configured testnets.');

  const [origin, reaction, ...delivered] = await Promise.all([
    transaction(originEndpoint.rpcEnv, originId, 'ORIGIN_TX_HASH'),
    transaction('LASNA_RPC_URL', chains.reactive.chainId, 'LASNA_REACTION_TX_HASH'),
    ...endpoints.map((endpoint, i) => transaction(endpoint.rpcEnv, endpoint.chainId, callbackHashEnvs[i])),
  ]);
  const callbacks = parseEventLogs({ abi: callbackAbi, logs: reaction.receipt.logs, eventName: 'Callback' });
  const originHash = origin.summary.hash.toLowerCase();

  const results = endpoints.map((endpoint, i) => {
    const vault = addressOf(env(endpoint.vaultEnv)).toLowerCase();
    const delivery = delivered[i];
    const matches = callbacks.filter(({ args }) => args.chainId === BigInt(endpoint.chainId)
      && args.target.toLowerCase() === vault);
    const denials = parseEventLogs({ abi: vaultAbi, logs: delivery.receipt.logs, eventName: 'Denied' })
      .filter(({ address, args }) => address.toLowerCase() === vault
        && args.originTxHash.toLowerCase() === originHash && args.originChainId === BigInt(originId));

    for (const callback of matches) {
      const decoded = decodeFunctionData({ abi: vaultAbi, data: callback.args.payload });
      if (decoded.functionName !== 'deny') continue;
      const [, recipient, matched, reason, observation] = decoded.args;
      if (observation.txHash.toLowerCase() !== originHash || observation.chainId !== BigInt(originId)) continue;

      const event = denials.find(({ args }) => args.recipient.toLowerCase() === recipient.toLowerCase()
        && args.matched.toLowerCase() === matched.toLowerCase() && args.reason === reason
        && args.originLogIndex === observation.logIndex);
      if (event) {
        return {
          ...delivery.summary,
          vault,
          callbackGasLimit: callback.args.gasLimit,
          originToDeliverySeconds: delivery.summary.timestamp - origin.summary.timestamp,
          recipient,
          matched,
          reason,
          originLogIndex: observation.logIndex,
          liftAfter: event.args.liftAfter,
        };
      }
    }
    throw new InputError(`Could not correlate the reaction and Denied event for chain ${endpoint.chainId}.`);
  });

  return { origin: origin.summary, reaction: reaction.summary, callbacks: results };
}

try {
  console.log(json(await proof()));
} catch (error) {
  console.error(publicError(error));
  process.exitCode = 1;
}
