import chains from '../config/chains.json' with { type: 'json' };
import {
  addressOf, denialRequestsEvent, deniedEvents, endpoints, env, hashOf, InputError, json, publicError, rpcClient,
} from '../tools/guard.ts';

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
  return { client, receipt, summary };
}

type DeniedArgs = ReturnType<typeof deniedEvents>[number]['args'];
type DenialMatch = Pick<DeniedArgs, 'recipient' | 'matched' | 'reason' | 'originLogIndex'>;

function sameDenial(a: DenialMatch, b: DenialMatch) {
  return a.recipient.toLowerCase() === b.recipient.toLowerCase()
    && a.matched.toLowerCase() === b.matched.toLowerCase()
    && a.reason === b.reason && a.originLogIndex === b.originLogIndex;
}

async function readReaction(destinations: { vault: string }[], denial: DeniedArgs) {
  if (!process.env.LASNA_REACTION_TX_HASH || !process.env.LASNA_RPC_URL || !process.env.REACTIVE_ADDRESS) {
    return { summary: null, gasLimit: null, status: 'not_configured' };
  }
  let reaction: Awaited<ReturnType<typeof transaction>>;
  try {
    reaction = await transaction('LASNA_RPC_URL', chains.reactive.chainId, 'LASNA_REACTION_TX_HASH');
  } catch {
    return { summary: null, gasLimit: null, status: 'receipt_unavailable' };
  }

  try {
    const address = addressOf(env('REACTIVE_ADDRESS'));
    const requests = await reaction.client.getLogs({
      address,
      event: denialRequestsEvent,
      args: { originTxHash: denial.originTxHash },
      blockHash: reaction.receipt.blockHash,
      strict: true,
    });
    const request = requests.find(({ address: emitter, transactionHash, args }) =>
      emitter.toLowerCase() === address.toLowerCase()
      && transactionHash === reaction.summary.hash
      && args.originTxHash.toLowerCase() === denial.originTxHash.toLowerCase()
      && args.originChainId === denial.originChainId && sameDenial(args, denial)
      && destinations.every(({ vault }, i) => args.vaults[i].toLowerCase() === vault.toLowerCase()));
    if (request) return { summary: reaction.summary, gasLimit: request.args.gasLimit, status: 'receipt_read' };
    return { summary: null, gasLimit: null, status: 'request_mismatch' };
  } catch {
    return { summary: null, gasLimit: null, status: 'logs_unavailable' };
  }
}

async function proof() {
  const originId = Number(env('ORIGIN_CHAIN_ID'));
  const originEndpoint = endpoints.find((endpoint) => endpoint.chainId === originId);
  if (!originEndpoint) throw new InputError('ORIGIN_CHAIN_ID must be one of the three configured testnets.');

  const [origin, ...delivered] = await Promise.all([
    transaction(originEndpoint.rpcEnv, originId, 'ORIGIN_TX_HASH'),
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

  const reaction = await readReaction(destinations, denial);
  const callbacks = destinations.map(({ denials, ...delivery }) => {
    const match = denials.find((event) => sameDenial(event, denial))!;
    return {
      ...delivery,
      callbackGasLimit: reaction.gasLimit,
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
    evidenceSource: reaction.summary ? 'lasna_and_destination_events' : 'destination_events',
    reactionStatus: reaction.status,
    reaction: reaction.summary,
    callbacks,
  };
}

try {
  console.log(json(await proof()));
} catch (error) {
  console.error(publicError(error));
  process.exitCode = 1;
}
