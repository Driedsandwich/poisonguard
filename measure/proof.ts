import { decodeFunctionData, parseEventLogs, parseAbi } from 'viem';

import chains from '../config/chains.json' with { type: 'json' };
import {
  addressOf, deniedEvents, endpoints, env, hashOf, InputError, json, publicError, rpcClient, vaultAbi,
} from '../tools/guard.ts';

const callbackAbi = parseAbi([
  'event Callback(uint256 indexed chainId, address indexed target, uint64 indexed gasLimit, bytes payload)',
]);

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

type DeniedArgs = ReturnType<typeof deniedEvents>[number]['args'];
type Reaction = Awaited<ReturnType<typeof transaction>>;

function sameDenial(a: DeniedArgs, b: DeniedArgs) {
  return a.recipient.toLowerCase() === b.recipient.toLowerCase()
    && a.matched.toLowerCase() === b.matched.toLowerCase()
    && a.reason === b.reason && a.originLogIndex === b.originLogIndex;
}

function callbackGasLimits(reaction: Reaction, destinations: { chainId: number; vault: string }[], denial: DeniedArgs) {
  const callbacks = parseEventLogs({ abi: callbackAbi, logs: reaction.receipt.logs, eventName: 'Callback' });
  return destinations.map(({ chainId, vault }) => {
    const matches = callbacks.filter(({ args }) => args.chainId === BigInt(chainId)
      && args.target.toLowerCase() === vault.toLowerCase());
    for (const { args } of matches) {
      try {
        const decoded = decodeFunctionData({ abi: vaultAbi, data: args.payload });
        if (decoded.functionName !== 'deny') continue;
        const [, recipient, matched, reason, origin] = decoded.args;
        if (origin.txHash.toLowerCase() === denial.originTxHash.toLowerCase()
          && origin.chainId === denial.originChainId
          && sameDenial({ ...denial, recipient, matched, reason, originLogIndex: origin.logIndex }, denial)) {
          return args.gasLimit;
        }
      } catch {
        continue;
      }
    }
    return null;
  });
}

async function readReaction() {
  if (!process.env.LASNA_REACTION_TX_HASH || !process.env.LASNA_RPC_URL) {
    return { reaction: null, status: 'not_configured' };
  }
  try {
    const reaction = await transaction('LASNA_RPC_URL', chains.reactive.chainId, 'LASNA_REACTION_TX_HASH');
    return { reaction, status: 'receipt_read' };
  } catch {
    return { reaction: null, status: 'receipt_unavailable' };
  }
}

async function proof() {
  const originId = Number(env('ORIGIN_CHAIN_ID'));
  const originEndpoint = endpoints.find((endpoint) => endpoint.chainId === originId);
  if (!originEndpoint) throw new InputError('ORIGIN_CHAIN_ID must be one of the three configured testnets.');

  const [origin, reactionRead, ...delivered] = await Promise.all([
    transaction(originEndpoint.rpcEnv, originId, 'ORIGIN_TX_HASH'),
    readReaction(),
    ...endpoints.map((endpoint) => transaction(endpoint.rpcEnv, endpoint.chainId, endpoint.callbackEnv)),
  ]);
  const originHash = origin.summary.hash.toLowerCase();

  const destinations = endpoints.map((endpoint, i) => {
    const vault = addressOf(env(endpoint.vaultEnv));
    const delivery = delivered[i];
    const denials = deniedEvents(delivery.receipt.logs, vault)
      .map(({ args }) => args)
      .filter((args) => args.originTxHash.toLowerCase() === originHash && args.originChainId === BigInt(originId));
    if (denials.length === 0) throw new InputError(`No Denied event for the origin on chain ${endpoint.chainId}.`);
    return { ...delivery.summary, vault, denials };
  });

  const [first, ...others] = destinations;
  const common = first.denials.filter((denial) =>
    others.every(({ denials }) => denials.some((event) => sameDenial(event, denial))));
  if (common.length !== 1) throw new InputError('Destination Denied events do not identify one common observation.');
  const denial = common[0];

  const limits = reactionRead.reaction ? callbackGasLimits(reactionRead.reaction, destinations, denial) : [];
  const reaction = limits.length === endpoints.length && limits.every((limit) => limit !== null)
    ? reactionRead.reaction : null;
  const callbacks = destinations.map(({ denials, ...delivery }, i) => {
    const match = denials.find((event) => sameDenial(event, denial))!;
    return {
      ...delivery,
      callbackGasLimit: reaction ? limits[i] : null,
      originToDeliverySeconds: delivery.timestamp - origin.summary.timestamp,
      recipient: match.recipient,
      matched: match.matched,
      reason: match.reason,
      originLogIndex: match.originLogIndex,
      liftAfter: match.liftAfter,
    };
  });

  return {
    origin: origin.summary,
    evidenceSource: reaction ? 'reactvm_and_destination_events' : 'destination_events',
    reactionStatus: reactionRead.reaction && !reaction ? 'callback_mismatch' : reactionRead.status,
    reaction: reaction?.summary ?? null,
    callbacks,
  };
}

try {
  console.log(json(await proof()));
} catch (error) {
  console.error(publicError(error));
  process.exitCode = 1;
}
