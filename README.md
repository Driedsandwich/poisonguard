# PoisonGuard
Reactive Network hackathon entry for **Set It and Forget It**.

PoisonGuard watches ERC-20 transfer logs involving one wallet on Base Sepolia, Ethereum Sepolia and Unichain Sepolia. Address poisoning puts lookalike recipients in a wallet's history through zero-value transfers, dust or fabricated token logs. A vault checks its local copy of the trusted contacts before sending. When the detector on Lasna observes a lookalike, it requests a denial with the observation details for all three vaults. A read-only CLI and MCP server give people and agents the match and transaction evidence before they send.

## Testnet run

One run on 2026-11-29 UTC on Base Sepolia, Ethereum Sepolia, Unichain Sepolia and Reactive Lasna, with a 4+4 vault match. In the first loop the owner trusted a contact on Base Sepolia and the trust synced to all three vaults. In the second loop an unrelated account sent a zero-value `transferFrom` naming the owner and a hand-written look-alike of that contact, and the Lasna detector requested three `deny` callbacks. Two of the three callbacks were recorded as applied. The Ethereum Sepolia callback was delivered but the vault call failed with `CallbackFailure`: replaying the payload with `eth_estimateGas` needs 1,026,857 gas, above the 1,000,000 gas limit the detector requested. The run record lists this as a known issue: the deny callback gas limit must be raised for Ethereum Sepolia. The source now requests 2,000,000 gas. The contracts from that run have not been redeployed, and the new limit has not been tried on a live network.

| Step (loop 2, look-alike block) | Chain | Transaction |
| --- | --- | --- |
| Zero-value `transferFrom` on the demo token | Base Sepolia | `0xc0a20412…c9ba` |
| Detector reaction, three `deny` callbacks requested | Lasna | `0xa011c9e1…121d` |
| `deny` callback, look-alike added to the deny list | Base Sepolia | `0x2e531698…6db6` |
| `deny` callback, look-alike added to the deny list | Unichain Sepolia | `0x56b849e4…24c2` |
| `deny` callback delivered, vault call failed (`CallbackFailure`) | Ethereum Sepolia | `0x94dbeded…e2ed` |

The first loop (trust sync) is recorded the same way: origin `0x08e97a89…169e`, Lasna reaction `0xb2496873…4d49`, and one confirmed trust-sync transaction per vault. The trusted contact is `0x123456000000000000000000000000000000aa55` and the look-alike is `0x1234ff000000000000000000000000000000aa55`. The run does not show protection for direct wallet sends that bypass the vault, or a 4+4 search by a real attacker.

Records: [`deployments/DEMO_RUN_2026-11-30.md`](deployments/DEMO_RUN_2026-11-30.md) (full hashes and contract addresses) and [`deployments/lasna-omni.json`](deployments/lasna-omni.json) (deployment transactions).

Demo video: https://youtu.be/kjzLnZzcmMI

## Why Reactive Network

One `PoisonGuardReactive` contract on Reactive Network Omni keeps the contact list and evaluates logs from three chains. The Lasna system contract at `0x8888888888888888888888888888888888888888` invokes `react()` for matching subscriptions and routes the requested callbacks. The subscriptions, contact state and routing let a funded deployment run continuously without a separately hosted service. Each vault authenticates its local callback proxy and the immutable address of the Lasna detector.

```mermaid
flowchart LR
    A["Base Sepolia<br/>Transfer, AddressBook, Sent, DenialLifted"]
    B["Ethereum Sepolia<br/>Transfer, AddressBook, Sent, DenialLifted"]
    C["Unichain Sepolia<br/>Transfer, AddressBook, Sent, DenialLifted"]
    S["Omni system contract<br/>18 subscriptions and callback routing"]
    R["Lasna detector<br/>Contact set and lookalike detection"]
    A --> S
    B --> S
    C --> S
    S -->|"react()"| R
    R -->|"Callback request"| S
    S -->|"Deny or trust update"| VA["Base Sepolia<br/>Proxy → vault"]
    S -->|"Deny or trust update"| VB["Ethereum Sepolia<br/>Proxy → vault"]
    S -->|"Deny or trust update"| VC["Unichain Sepolia<br/>Proxy → vault"]
    VA --> T["Read-only CLI and MCP"]
    VB --> T
    VC --> T
```

## How the guard works

- Each chain has two `Transfer` filters with a wildcard emitter, one for the owner in topic 1 and one for the owner in topic 2. The designated AddressBook on that chain emits owner-authorized `Trusted` and `Untrusted` events. A successful owner-authorized token call commits a `Sent` event from the designated vault.
- For an unknown address, the Lasna detector looks for a trusted address with the same configured leading and trailing nibble counts. Defaults are 4 and 4. Matching treats the address as 20 bytes, so hex letter case has no effect. At most 64 addresses can be trusted. If an addition is rejected at capacity, remove an entry and submit the addition again.
- Wildcard `Transfer` logs are detection inputs. The Lasna detector learns from successful owner-authorized vault sends to non-lookalike addresses with an amount strictly above the chain's threshold. An arbitrary token can claim a transfer from any owner in its logs, so autonomous trust requires the vault's independent authorization. A direct transfer can be followed by an explicit AddressBook entry. An owner removal also suspends learning for that address until it is explicitly trusted again.
- Before sending, each vault checks active denials, then compares unknown recipients against all contacts in its trust mirror. An address with matching digits reverts with `LookalikeRecipient(recipient, matched)` even before a `deny` arrives. To send to a legitimate lookalike, explicitly trust the full address through the AddressBook and wait for the mirror. Any active denial still needs to be lifted.
- Each admitted observation requests three `deny` callbacks, at most once per recipient until a lift, once per origin chain and transaction, and four times per origin chain and block. The first otherwise eligible observation above the block cap emits `DenialSuppressed`. Vaults authorize the configured callback proxy and detector address. The owner can lift an active denial after the timestamp delay. `DenialLifted` for the latest denial generation makes the recipient eligible again in the Lasna detector. Repeat deliveries preserve the first active denial's evidence and release timestamp. The vault retains that evidence after lifting.
- The Lasna detector also fans out versioned trust updates. Vaults preserve the newest received update for each address and expose the number of revisions received. The detector's `trustVersion()`, `trustedCount()`, `isTrusted()` and `manuallyUntrusted()` getters read the live state used by `react()`. The CLI reads the vault mirrors.

| Reason | Event that matched |
| --- | --- |
| 1 | A zero-value `Transfer` named the owner as sender. |
| 2 | A `Transfer` named the owner as recipient. |
| 3 | A positive-value `Transfer` named the owner as sender. Its amount and named sender come from the emitting contract. |
| 4 | An owner-authorized vault send named a lookalike recipient. |

## Local setup

Put Foundry on `PATH` and use Node.js 22.18 or newer. From the repository root, the bootstrap script installs `reactive-lib-omni` tag `v0.1.0` with its pinned forge-std dependency. Foundry selects Solidity 0.8.29 from `foundry.toml`.

```sh
mkdir -p .tmp
export TMPDIR="$PWD/.tmp"
export FOUNDRY_CACHE_PATH="$PWD/cache"
./script/bootstrap.sh
forge build
forge test --isolate --gas-report --color never -vv
npm ci --cache "$PWD/.tmp/npm-cache"
npm run typecheck
npm run test:tools
```

If the compiler cache is read-only, install a Solidity 0.8.29 binary for your platform in `.tools` and pass `--use "$PWD/.tools/solc-0.8.29"` to Forge. The Linux amd64 solc-bin binary for `0.8.29+commit.ab55807c` has SHA-256 `18d418a40dc04d17656b1b5c8a7b35cfbab8942b51f38d005d5b59e8aa6637e0`.

The Solidity tests etch a mock system contract at the Omni address and use mock destination proxies. They feed recorded origin events through `react()`, verify the requested payloads, and deliver them to the vaults with the detector address injected. They also cover preflight, rate limits, delayed lifts, deployment order, funding and the demo. The mock proxy subtracts a fixed overhead from the callback limit and calls `pay()` after successful delivery. The Node tests mock RPC responses and exercise the CLI, MCP stdio and evidence report. Local validation uses simulated chain IDs and keys.

The pre-migration static analysis findings are recorded in [docs/slither.md](docs/slither.md).

## Gas measurements

Measured locally with Forge 1.10.0 and Solidity 0.8.29, optimizer 200 runs, using independent calls under `--isolate`. The benchmark calls use Forge's last-call gas snapshots. They include local transaction accounting. The matching `react()` path includes the mock system calls and the detector’s evidence log. Live system calls and destination proxy overhead have separate costs.

| Operation | Measured gas |
| --- | ---: |
| `react()` with 64 trusted addresses, last entry matches, three deny callbacks requested | 303,199 |
| `react()` with 64 trusted addresses and no match | 195,404 |
| `deny()` adding the first active entry, positive origin amount | 251,297 |
| `deny()` receiving an exact replay | 26,255 |
| `syncTrust()` adding the first mirrored entry | 159,131 |

```sh
forge test --isolate --color never --match-test testGas -vv
```

Each callback requests a 2,000,000 gas limit. The destination receives the remaining budget after proxy overhead, and billing uses gas consumed. The benchmark checks the 900,000 gas limit for the measured `react()` paths. Live receipt gas and end-to-end latency are unverified.

## Testnet deployment

`config/chains.json` records the network IDs, destination callback proxies, Lasna system contract and Base/Ethereum Sepolia lREACT faucets. This stack deploys the detector on Lasna (5318007) and one AddressBook and vault on each of Base Sepolia (84532), Ethereum Sepolia (11155111) and Unichain Sepolia (1301).

1. Run `./script/bootstrap.sh` from the repo root and put Foundry and `jq` on `PATH`. Export the four RPC URLs and the dedicated `DEPLOYER_PRIVATE_KEY` from `config/env.sample`. Fund that signer with native testnet tokens on all four chains. Before you deploy, also fund the `OWNER_ADDRESS` wallet: it needs lREACT on Lasna, where the script sends `setVaults` from it, and native tokens on each destination chain where it sends transactions. For the demo, the deployer and the owner must be different wallets. Set `OWNER_ADDRESS` to the monitored wallet and `OWNER_PRIVATE_KEY` to its key. Use a throwaway testnet wallet that holds no real assets as the monitored wallet: the deployment script reads this private key from the environment and passes it to `cast` on the command line. The owner sends the route setup transaction on Lasna and runs the later address-book and vault operations on the relevant destination chains.
2. Set `BASE_LEARN_ABOVE`, `ETHEREUM_LEARN_ABOVE` and `UNICHAIN_LEARN_ABOVE` in raw token units. Setting a threshold to zero learns from positive amounts. Set `REACTIVE_INITIAL_FUNDING` in wei of lREACT and `VAULT_INITIAL_FUNDING` in wei of each destination chain's native token. Both funding amounts must be positive. The default similarity rule is 4+4 digits and the default denial delay is 86400 seconds. Set `PREFIX_DIGITS=2` and `SUFFIX_DIGITS=2` for the submission demo.
3. Run the deployment script. For a workspace-local compiler, export `SOLC_PATH="$PWD/.tools/solc-0.8.29"` first. Lasna sends default to `LASNA_GAS_PRICE=100gwei`. Set `REACTIVE_DEPLOY_GAS_LIMIT` if Lasna gas estimation fails and you have a suitable deployment limit.

   ```sh
   # A fresh clone carries the record of the run above. Set it aside before your first deployment.
   mv -n deployments/lasna-omni.json deployments/lasna-omni.recorded.json
   ./script/deploy-omni.sh
   ```

   The script checks all four chain IDs and service addresses. It deploys the three address books, deploys the detector on Lasna, deploys the vaults with the detector address, calls the owner-only `setVaults(address[3])` once, then funds the destination proxies and the Lasna system contract with `depositTo(address)`. `forge create --broadcast` handles deployment and `cast send` handles registration and deposits. `deployments/lasna-omni.json` records the addresses and mined transaction hashes as each stage finishes. On interruption, inspect the saved hashes and the last attempted operation before sending more transactions. The script protects an existing manifest from being overwritten.
4. Export the deployed addresses for the demo and tools.

   ```sh
   manifest=deployments/lasna-omni.json
   export REACTIVE_ADDRESS="$(jq -r '.reactive.address' "$manifest")"
   export BASE_BOOK_ADDRESS="$(jq -r '.destinations.baseSepolia.book' "$manifest")"
   export BASE_VAULT_ADDRESS="$(jq -r '.destinations.baseSepolia.vault' "$manifest")"
   export ETHEREUM_VAULT_ADDRESS="$(jq -r '.destinations.ethereumSepolia.vault' "$manifest")"
   export UNICHAIN_VAULT_ADDRESS="$(jq -r '.destinations.unichainSepolia.vault' "$manifest")"
   ```

   Confirm the 18 filters in Lasna Reactscan and check that the Lasna system and all three callback proxies report zero `debt(address)` for their respective contracts. The constructor adds 12 transfer and address-book filters. `setVaults` adds six vault filters and enables processing. Submit contact changes after deployment and funding complete.
5. Use the owner account to call `AddressBook.setTrusted(contact, true)` or `setTrusted(contact, false)`. Wait for the matching trust revision on all three vaults before using it. The owner can fund a vault by transferring ERC-20 tokens to its address, spend with `send(token, recipient, amount)`, and release an active denial with `lift(recipient)` after the delay.

For later top-ups, send lREACT to `depositTo(address)` on the Lasna system contract with the detector address as the beneficiary. Send native test ETH to the same method on each callback proxy with its vault as beneficiary. Deposits settle debt and credit the remainder to reserves. The owner's `coverDebt()` on the detector or a vault pays existing debt from that contract's native balance.

```sh
system=$(jq -r '.reactive.systemContract' config/chains.json)
base_proxy=$(jq -r '.destinations.baseSepolia.callbackProxy' config/chains.json)
cast send "$system" 'depositTo(address)' "$REACTIVE_ADDRESS" --value 0.1ether \
  --rpc-url "$LASNA_RPC_URL" --gas-price "${LASNA_GAS_PRICE:-100gwei}" --private-key "$DEPLOYER_PRIVATE_KEY"
cast send "$base_proxy" 'depositTo(address)' "$BASE_VAULT_ADDRESS" --value "$VAULT_INITIAL_FUNDING" \
  --rpc-url "$BASE_SEPOLIA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
```

## Demo and evidence

Use the 2+2 stack deployed above. The demo uses two fixed example addresses and a disposable token. Preparation mints a balance to the Base Sepolia vault and marks the first address trusted. The deployer triggers a zero-value `transferFrom` naming the owner as sender and the lookalike as recipient.

1. Set `OWNER_PRIVATE_KEY` for the monitored wallet. Run preparation, save the returned token address as `DEMO_TOKEN_ADDRESS`, and wait for trust updates on all three vaults. The CLI uses the same vault addresses as the deployment scripts.

   ```sh
   export DEMO_VAULT_ADDRESS="$BASE_VAULT_ADDRESS" DEMO_BOOK_ADDRESS="$BASE_BOOK_ADDRESS"
   forge script script/Demo.s.sol:PrepareDemo --rpc-url base_sepolia --broadcast
   npm run --silent check -- 0x127654000000000000000000000000000000bb55
   ```

   Before the trigger, the check should return `review` for the matched 2+2 address.
2. Trigger the zero-value transfer. Record the token `Transfer` transaction hash. The recipient receives zero tokens. Find the three destination receipts with `Denied` events and, when available, the corresponding `DenialCallbacksRequested` log on Lasna.

   ```sh
   forge script script/Demo.s.sol:TriggerDemo --rpc-url base_sepolia --broadcast
   ```
3. Run the check again for the similar address after all three `Denied` events arrive. It should return `denied` and include the origin hash. Show the vault rejecting a one-unit send with a read-only simulation.

   ```sh
   cast call "$DEMO_VAULT_ADDRESS" 'send(address,address,uint256)' \
     "$DEMO_TOKEN_ADDRESS" 0x127654000000000000000000000000000000bb55 1 \
     --from "$OWNER_ADDRESS" --rpc-url "$BASE_SEPOLIA_RPC_URL"
   ```
4. Set `ORIGIN_CHAIN_ID=84532`, `ORIGIN_TX_HASH`, and the three `*_CALLBACK_TX_HASH` variables from `config/env.sample`, then run `npm run --silent proof`. The report matches the configured vaults' `Denied` events by origin, recipient, matched contact, reason and log index. For Lasna evidence, also set `REACTIVE_ADDRESS`, `LASNA_RPC_URL` and `LASNA_REACTION_TX_HASH`. To find that hash, set `LASNA_FROM_BLOCK` and `LASNA_TO_BLOCK` to a range around the demo and query the detector log.

   ```sh
   topic=$(cast keccak 'DenialCallbacksRequested(address,address,bytes32,uint256,uint256,uint8,uint64,address[3])')
   cast logs --rpc-url "$LASNA_RPC_URL" --address "$REACTIVE_ADDRESS" \
     --from-block "$LASNA_FROM_BLOCK" --to-block "$LASNA_TO_BLOCK" --json "$topic" \
     | jq -r --arg tx "$ORIGIN_TX_HASH" '.[] | select((.topics[3] | ascii_downcase) == ($tx | ascii_downcase)) | .transactionHash'
   ```

   The proof report uses `eth_getLogs` on the reaction block and verifies the observation and all three vault addresses. It returns `evidenceSource: "lasna_and_destination_events"` on a match. When the Lasna receipt or matching log is unavailable, `evidenceSource: "destination_events"` includes receipt gas and timestamps from the origin and three destinations. Reaction data and requested callback gas limits are `null` in this mode. Cross-chain timestamp deltas can reflect chain clock differences.

| Video time | Show |
| --- | --- |
| 0:00–0:25 | The two example addresses and the preflight CLI match. |
| 0:25–0:55 | The zero-value `Transfer` and its source transaction hash. |
| 0:55–1:35 | The three destination `Denied` receipts and the Lasna reaction, if available. |
| 1:35–2:15 | The vault simulation reverting and MCP `explain` showing the contact, digit counts and origin hash. |
| 2:15–2:40 | The elapsed-time lift policy, the README instructions and the repo URL. |

The testnet run recorded in [`deployments/DEMO_RUN_2026-11-30.md`](deployments/DEMO_RUN_2026-11-30.md) lists the contract addresses and the origin, reaction and destination transaction hashes (see Testnet run above). It used a 4+4 vault match with a hand-written look-alike, not the 2+2 fixture described here. The 2+2 fixture uses static addresses, so there is no CREATE2 search timing.

## CLI and MCP

Set the three destination RPC variables and vault addresses. The tools need no signing key, trust indexer, or Lasna RPC. They pin the reads on each vault to a single block and show missing RPCs, gaps in trust revisions, and disagreements among the chain snapshots. The CLI reports each vault’s authorized Lasna detector as `config.reactive`.

```sh
npm link
poisonguard check 0x127654000000000000000000000000000000bb55
```

From the repo root, `npm run --silent check -- <address>` also works. The CLI emits JSON and exits with 0 for `no_alert_observed`, 1 for `denied` or `review`, and 2 for invalid input. A match or incomplete/conflicting trust mirrors requires review. `no_alert_observed` describes the returned snapshots.

Run `poisonguard explain <address>` for each vault's latest stored evidence. With `*_CALLBACK_TX_HASH` set, the CLI also reads that chain's receipt and explains the matching `Denied` event without Lasna RPC. From the repo root, use `node tools/cli.ts explain <address>`.

An MCP host can launch Node with the absolute path to `tools/mcp.ts`. Set the six read-only RPC and vault variables in the host environment.

```json
{
  "mcpServers": {
    "poisonguard": {
      "command": "node",
      "args": ["/absolute/path/to/poisonguard/tools/mcp.ts"]
    }
  }
}
```

| Tool | Input | Result |
| --- | --- | --- |
| `check_recipient` | `address` | Denial state, trust revisions and closest contacts on all vaults. |
| `list_denied` | Optional `offset` and `limit` | Active denials and evidence per chain, with per-chain offsets for more results. |
| `explain` | `address` | Latest evidence held by each vault, including the matched address, digit counts, reason, source chain, token, amount, transaction hash and log index. |

Have agents call `check_recipient` with the full recipient address before producing a transaction. For a first transfer, confirm the full address with the recipient through a trusted channel.

## Limits

- Enforcement covers ERC-20 sends through the vaults. Ordinary wallet transfers and spending through other contracts are outside that boundary. A transfer that has already settled cannot be recalled.
- Detection and delivery are asynchronous. The local send check depends on the trust updates that reached that vault. Before its first relevant update, a vault can miss a lookalike until a denial arrives. A vault whose mirror temporarily exceeds 64 entries refuses unknown recipients with `TrustMirrorOverCapacity` until removals arrive. Trust and denials can be at different stages on different chains.
- Visible prefixes and suffixes are a heuristic. Shorter settings increase false positives. A near match may be legitimate, and addresses outside the configured pattern can still be misleading. Exact trusted addresses are exempt.
- Wildcard token logs can be fabricated. Each matching log can still require a `react()` invocation paid in lREACT, including bursts from a single origin transaction. Each admitted observation can produce three callbacks, with one admission per origin transaction and at most four per origin chain and block. Competing lookalikes can exhaust that block's allowance, so a genuine observation can be suppressed. `DenialSuppressed` is emitted once per capped source block when suppression first occurs. The evidence identifies the observed log. The learning threshold is a raw token amount.
- Trust is capped at 64. Updates for a contact from the same chain are ordered by block and log position. Conflicting address-book instructions across chains are applied in Reactive delivery order. Use one address book for conflicting updates to a given contact.
- Contracts need balances for billing. Outstanding Reactive debt can stop reaction, and outstanding vault debt can stop delivery on that chain. The local model verifies resumption after settlement. Live retry behavior and recovery of missed trust revisions remain unverified. Matching trust counters reflect the observed revisions and can miss updates still in flight.
- A denial survives until the owner lifts it on that vault after its release timestamp. Once the Lasna detector receives a lift for the current generation, an eligible observation from a new origin transaction can block the address again. If every denial callback or current lift is missed, the Lasna detector can keep suppressing further denials for that address. The owner can call `rearmDenial(address)` on the detector, and the next eligible observation then requests all three denials again. Use it only when a denial did not arrive. If the denial is still active, a second one can arrive after you lift the first and start another waiting period. For a missed trust update, repeat the same `setTrusted` call on the address book, and the detector resends it to all three vaults. Callback authorization binds each vault to the detector address.
- The local model registers 18 subscriptions. The live Lasna subscription count, per-contract limit and fees remain unverified. Verify all subscriptions in Reactscan after deployment. The local proof fixture verifies the Lasna `eth_getLogs` query. Live Lasna log access remains unverified. The evidence tools can use destination receipts independently.
