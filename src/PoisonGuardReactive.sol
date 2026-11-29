// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AbstractReactive} from "reactive-lib/abstract-base/AbstractReactive.sol";
import {AddressSet} from "./AddressSet.sol";
import {PoisonGuardVault} from "./PoisonGuardVault.sol";

uint64 constant POISON_GUARD_CALLBACK_GAS = 1_000_000;

contract PoisonGuardReactive is AbstractReactive {
    using AddressSet for AddressSet.Set;

    error InvalidConfiguration();

    uint64 public constant BASE_SEPOLIA = 84532;
    uint64 public constant ETHEREUM_SEPOLIA = 11155111;
    uint64 public constant UNICHAIN_SEPOLIA = 1301;
    uint256 public constant MAX_TRUSTED = AddressSet.MAX_TRUSTED;
    uint64 public constant CALLBACK_GAS = POISON_GUARD_CALLBACK_GAS;
    uint8 public constant MAX_DENIALS_PER_ORIGIN_BLOCK = 4;

    uint256 private constant TRANSFER = uint256(keccak256("Transfer(address,address,uint256)"));
    uint256 private constant TRUSTED = uint256(keccak256("Trusted(address)"));
    uint256 private constant UNTRUSTED = uint256(keccak256("Untrusted(address)"));
    uint256 private constant SENT = uint256(keccak256("Sent(address,address,uint256)"));
    uint256 private constant DENIAL_LIFTED = uint256(keccak256("DenialLifted(address,uint64)"));

    uint8 public constant ZERO_OUTBOUND = 1;
    uint8 public constant INBOUND = 2;
    uint8 public constant OTHER_OUTBOUND = 3;
    uint8 public constant VAULT_OUTBOUND = 4;

    struct Route {
        uint64 chainId;
        address book;
        address vault;
        uint256 learnAbove;
    }

    struct LogPosition {
        uint256 blockNumber;
        uint256 logIndex;
        bool seen;
    }

    struct DenialState {
        uint64 generation;
        bool pendingOrActive;
    }

    event TrustChanged(address indexed recipient, bool trusted, uint64 version);
    event TrustCapacityReached(address indexed recipient);
    event Suspected(address indexed recipient, address indexed matched, bytes32 indexed originTxHash, uint8 reason);
    event DenialSuppressed(uint256 indexed originChainId, uint256 indexed originBlock, bytes32 indexed originTxHash);

    address public immutable owner;
    uint8 public immutable prefixDigits;
    uint8 public immutable suffixDigits;
    uint160 private immutable similarityMask;
    Route[3] private routes;
    mapping(uint256 => uint256) private routeIndex;
    AddressSet.Set private trustedRecipients;
    mapping(address => bool) public manuallyUntrusted;
    mapping(uint256 => mapping(address => LogPosition)) private lastBookPosition;
    mapping(address => DenialState) private denialStates;
    mapping(uint256 => mapping(uint256 => bool)) private reportedTransactions;
    mapping(uint256 => mapping(uint256 => uint8)) private blockDenialCounts;
    uint64 public trustVersion;

    constructor(address owner_, uint8 prefix, uint8 suffix, Route[3] memory routes_) payable {
        if (owner_ == address(0) || prefix == 0 || suffix == 0 || uint256(prefix) + suffix >= 40) {
            revert InvalidConfiguration();
        }
        owner = owner_;
        prefixDigits = prefix;
        suffixDigits = suffix;
        similarityMask = AddressSet.similarityMask(prefix, suffix);

        _registerRoute(0, BASE_SEPOLIA, routes_[0]);
        _registerRoute(1, ETHEREUM_SEPOLIA, routes_[1]);
        _registerRoute(2, UNICHAIN_SEPOLIA, routes_[2]);
    }

    function _registerRoute(uint256 index, uint64 chainId, Route memory route) private {
        if (
            route.chainId != chainId || route.book == address(0) || route.vault == address(0)
                || route.book == route.vault
        ) revert InvalidConfiguration();
        routes[index] = route;
        routeIndex[chainId] = index + 1;
        if (vm) return;

        uint256 watched = uint160(owner);
        service.subscribe(chainId, address(0), TRANSFER, watched, REACTIVE_IGNORE, REACTIVE_IGNORE);
        service.subscribe(chainId, address(0), TRANSFER, REACTIVE_IGNORE, watched, REACTIVE_IGNORE);
        service.subscribe(chainId, route.book, TRUSTED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        service.subscribe(chainId, route.book, UNTRUSTED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        service.subscribe(chainId, route.vault, SENT, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        service.subscribe(chainId, route.vault, DENIAL_LIFTED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function isTrusted(address recipient) external view returns (bool) {
        return trustedRecipients.contains(recipient);
    }

    function trustedCount() external view returns (uint256) {
        return trustedRecipients.entries.length;
    }

    function react(LogRecord calldata log) external vmOnly {
        uint256 index = routeIndex[log.chain_id];
        if (index == 0) return;
        Route storage route = routes[index - 1];
        uint256 topic = log.topic_0;
        if (topic == TRANSFER) {
            _checkTransfer(log);
        } else if ((topic == TRUSTED || topic == UNTRUSTED) && log._contract == route.book) {
            _applyBook(log, topic == TRUSTED);
        } else if (topic == SENT && log._contract == route.vault) {
            _checkVaultSend(log, route.learnAbove);
        } else if (topic == DENIAL_LIFTED && log._contract == route.vault) {
            _applyLift(log);
        }
    }

    function _applyLift(LogRecord calldata log) private {
        if (log.data.length != 0 || log.topic_1 > type(uint160).max || log.topic_2 == 0) return;
        // forge-lint: disable-next-line(unsafe-typecast)
        DenialState storage state = denialStates[address(uint160(log.topic_1))];
        // Another vault can report a lift for the previous generation after a new denial is sent.
        if (state.generation == log.topic_2) state.pendingOrActive = false;
    }

    function _checkTransfer(LogRecord calldata log) private {
        if (
            log.data.length != 32 || log._contract == address(0) || log.topic_1 > type(uint160).max
                || log.topic_2 > type(uint160).max
                || blockDenialCounts[log.chain_id][log.block_number] > MAX_DENIALS_PER_ORIGIN_BLOCK
        ) return;

        // Both topic words are checked for zero padding above.
        // forge-lint: disable-next-item(unsafe-typecast)
        (address from, address to) = (address(uint160(log.topic_1)), address(uint160(log.topic_2)));
        uint256 amount = abi.decode(log.data, (uint256));
        if (from == owner) {
            _checkRecipient(log, to, log._contract, amount, amount == 0 ? ZERO_OUTBOUND : OTHER_OUTBOUND);
        } else if (to == owner) {
            _checkRecipient(log, from, log._contract, amount, INBOUND);
        }
    }

    function _checkVaultSend(LogRecord calldata log, uint256 learnAbove) private {
        if (
            log.data.length != 32 || log.topic_1 == 0 || log.topic_1 > type(uint160).max
                || log.topic_2 > type(uint160).max
        ) return;

        // Both topic words are checked for zero padding above.
        // forge-lint: disable-next-item(unsafe-typecast)
        (address token, address recipient) = (address(uint160(log.topic_1)), address(uint160(log.topic_2)));
        uint256 amount = abi.decode(log.data, (uint256));
        bool flagged = _checkRecipient(log, recipient, token, amount, VAULT_OUTBOUND);
        if (
            !flagged && amount > learnAbove && recipient != address(0) && recipient != owner
                && !manuallyUntrusted[recipient]
        ) {
            _changeTrust(recipient, true);
        }
    }

    function _applyBook(LogRecord calldata log, bool trusted) private {
        if (log.topic_1 > type(uint160).max || log.data.length != 0) return;
        // The topic word is checked for zero padding above.
        // forge-lint: disable-next-line(unsafe-typecast)
        address recipient = address(uint160(log.topic_1));
        if (recipient == address(0) || recipient == owner) return;

        LogPosition storage previous = lastBookPosition[log.chain_id][recipient];
        if (
            previous.seen
                && (log.block_number < previous.blockNumber
                    || (log.block_number == previous.blockNumber && log.log_index <= previous.logIndex))
        ) return;
        previous.blockNumber = log.block_number;
        previous.logIndex = log.log_index;
        previous.seen = true;

        manuallyUntrusted[recipient] = !trusted;
        _changeTrust(recipient, trusted);
    }

    function _changeTrust(address recipient, bool trusted) private {
        if (trustedRecipients.contains(recipient) == trusted) return;
        if (trusted) {
            if (trustedRecipients.entries.length == MAX_TRUSTED) {
                emit TrustCapacityReached(recipient);
                return;
            }
            trustedRecipients.add(recipient);
        } else {
            trustedRecipients.remove(recipient);
        }

        uint64 version = ++trustVersion;
        emit TrustChanged(recipient, trusted, version);
        _fanOut(abi.encodeCall(PoisonGuardVault.syncTrust, (address(0), recipient, trusted, version)));
    }

    function _checkRecipient(LogRecord calldata log, address recipient, address token, uint256 amount, uint8 reason)
        private
        returns (bool)
    {
        if (recipient == address(0) || recipient == owner || trustedRecipients.contains(recipient)) return false;

        DenialState storage state = denialStates[recipient];
        // Still check the pattern on a vault send so stale denial state does not prevent learning.
        if (reason != VAULT_OUTBOUND && (state.pendingOrActive || reportedTransactions[log.chain_id][log.tx_hash])) {
            return true;
        }

        address matched = trustedRecipients.findSimilar(recipient, similarityMask);
        if (matched == address(0)) return false;

        if (state.pendingOrActive || !_reserveDenial(log)) return true;

        state.pendingOrActive = true;
        uint64 generation = ++state.generation;
        bytes32 txHash = bytes32(log.tx_hash);
        emit Suspected(recipient, matched, txHash, reason);
        // react() accepts only the three configured testnet chain IDs.
        // forge-lint: disable-next-item(unsafe-typecast)
        PoisonGuardVault.Observation memory observation =
            PoisonGuardVault.Observation(txHash, log.log_index, amount, token, uint64(log.chain_id));
        _fanOut(
            abi.encodeCall(PoisonGuardVault.deny, (address(0), recipient, matched, reason, observation, generation))
        );
        return true;
    }

    function _reserveDenial(LogRecord calldata log) private returns (bool) {
        if (reportedTransactions[log.chain_id][log.tx_hash]) return false;
        uint8 count = blockDenialCounts[log.chain_id][log.block_number];
        if (count >= MAX_DENIALS_PER_ORIGIN_BLOCK) {
            if (count == MAX_DENIALS_PER_ORIGIN_BLOCK) {
                blockDenialCounts[log.chain_id][log.block_number] = count + 1;
                emit DenialSuppressed(log.chain_id, log.block_number, bytes32(log.tx_hash));
            }
            return false;
        }
        blockDenialCounts[log.chain_id][log.block_number] = count + 1;
        reportedTransactions[log.chain_id][log.tx_hash] = true;
        return true;
    }

    function _fanOut(bytes memory payload) private {
        uint256 count = routes.length;
        for (uint256 i; i < count; ++i) {
            Route storage route = routes[i];
            emit Callback(route.chainId, route.vault, CALLBACK_GAS, payload);
        }
    }
}
