// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {AddressSet} from "./AddressSet.sol";
import {PoisonGuardVault} from "./PoisonGuardVault.sol";

// Ethereum Sepolia needed 1,026,857 gas for deny() in the 2026-11-29 run.
uint64 constant POISON_GUARD_CALLBACK_GAS = 2_000_000;

contract PoisonGuardReactive is AbstractReactive {
    using AddressSet for AddressSet.Set;

    error InvalidConfiguration();
    error OwnerOnly();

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

    struct Origin {
        uint64 chainId;
        address book;
        uint256 learnAbove;
    }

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
    event DenialCallbacksRequested(
        address indexed recipient,
        address indexed matched,
        bytes32 indexed originTxHash,
        uint256 originChainId,
        uint256 originLogIndex,
        uint8 reason,
        uint64 gasLimit,
        address[3] vaults
    );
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
    bool public routesConfigured;

    constructor(address owner_, uint8 prefix, uint8 suffix, Origin[3] memory origins) payable {
        if (owner_ == address(0) || prefix == 0 || suffix == 0 || uint256(prefix) + suffix >= 40) {
            revert InvalidConfiguration();
        }
        owner = owner_;
        prefixDigits = prefix;
        suffixDigits = suffix;
        similarityMask = AddressSet.similarityMask(prefix, suffix);

        _registerOrigin(0, BASE_SEPOLIA, origins[0]);
        _registerOrigin(1, ETHEREUM_SEPOLIA, origins[1]);
        _registerOrigin(2, UNICHAIN_SEPOLIA, origins[2]);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert OwnerOnly();
        _;
    }

    function _registerOrigin(uint256 index, uint64 chainId, Origin memory origin) private {
        if (origin.chainId != chainId || origin.book == address(0)) revert InvalidConfiguration();
        routes[index] = Route(chainId, origin.book, address(0), origin.learnAbove);
        routeIndex[chainId] = index + 1;

        uint256 watched = uint160(owner);
        SYSTEM.subscribe(chainId, address(0), TRANSFER, watched, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId, address(0), TRANSFER, REACTIVE_IGNORE, watched, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId, origin.book, TRUSTED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId, origin.book, UNTRUSTED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    /// @notice Registers the Base, Ethereum and Unichain vaults after their deployment.
    function setVaults(address[3] calldata vaults) external onlyOwner {
        if (routesConfigured) revert InvalidConfiguration();
        for (uint256 i; i < vaults.length; ++i) {
            Route storage route = routes[i];
            address vault = vaults[i];
            if (vault == address(0) || vault == route.book) revert InvalidConfiguration();
            route.vault = vault;
            SYSTEM.subscribe(route.chainId, vault, SENT, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            SYSTEM.subscribe(route.chainId, vault, DENIAL_LIFTED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        }
        routesConfigured = true;
    }

    function coverDebt() external onlyOwner {
        _coverDebt();
    }

    /// @notice Lets the next observation request denials again after a vault missed the first ones.
    function rearmDenial(address recipient) external onlyOwner {
        denialStates[recipient].pendingOrActive = false;
    }

    function isTrusted(address recipient) external view returns (bool) {
        return trustedRecipients.contains(recipient);
    }

    function trustedCount() external view returns (uint256) {
        return trustedRecipients.entries.length;
    }

    function react(LogRecord calldata log_) external onlySystem {
        uint256 index = routeIndex[log_.chainId];
        if (index == 0 || !routesConfigured) return;
        Route storage route = routes[index - 1];
        uint256 topic = log_.topic0;
        if (topic == TRANSFER && log_.opCode == 3) {
            _checkTransfer(log_);
        } else if ((topic == TRUSTED || topic == UNTRUSTED) && log_.opCode == 2 && log_.contractAddress == route.book) {
            _applyBook(log_, topic == TRUSTED);
        } else if (log_.contractAddress == route.vault && log_.opCode == 3) {
            if (topic == SENT) _checkVaultSend(log_, route.learnAbove);
            else if (topic == DENIAL_LIFTED) _applyLift(log_);
        }
    }

    function _applyLift(LogRecord calldata log) private {
        if (log.data.length != 0 || log.topic1 > type(uint160).max || log.topic2 == 0) return;
        // forge-lint: disable-next-line(unsafe-typecast)
        DenialState storage state = denialStates[address(uint160(log.topic1))];
        // Another vault can report a lift for the previous generation after a new denial is sent.
        if (state.generation == log.topic2) state.pendingOrActive = false;
    }

    function _checkTransfer(LogRecord calldata log) private {
        if (
            log.data.length != 32 || log.contractAddress == address(0) || log.topic1 > type(uint160).max
                || log.topic2 > type(uint160).max
                || blockDenialCounts[log.chainId][log.blockNumber] > MAX_DENIALS_PER_ORIGIN_BLOCK
        ) return;

        // Both topic words are checked for zero padding above.
        // forge-lint: disable-next-item(unsafe-typecast)
        (address from, address to) = (address(uint160(log.topic1)), address(uint160(log.topic2)));
        uint256 amount = abi.decode(log.data, (uint256));
        if (from == owner) {
            _checkRecipient(log, to, log.contractAddress, amount, amount == 0 ? ZERO_OUTBOUND : OTHER_OUTBOUND);
        } else if (to == owner) {
            _checkRecipient(log, from, log.contractAddress, amount, INBOUND);
        }
    }

    function _checkVaultSend(LogRecord calldata log, uint256 learnAbove) private {
        if (
            log.data.length != 32 || log.topic1 == 0 || log.topic1 > type(uint160).max || log.topic2 > type(uint160).max
        ) return;

        // Both topic words are checked for zero padding above.
        // forge-lint: disable-next-item(unsafe-typecast)
        (address token, address recipient) = (address(uint160(log.topic1)), address(uint160(log.topic2)));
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
        if (log.topic1 > type(uint160).max || log.data.length != 0) return;
        // The topic word is checked for zero padding above.
        // forge-lint: disable-next-line(unsafe-typecast)
        address recipient = address(uint160(log.topic1));
        if (recipient == address(0) || recipient == owner) return;

        LogPosition storage previous = lastBookPosition[log.chainId][recipient];
        if (
            previous.seen
                && (log.blockNumber < previous.blockNumber
                    || (log.blockNumber == previous.blockNumber && log.logIndex <= previous.logIndex))
        ) return;
        previous.blockNumber = log.blockNumber;
        previous.logIndex = log.logIndex;
        previous.seen = true;

        bool known = trustedRecipients.contains(recipient) == trusted;
        manuallyUntrusted[recipient] = !trusted;
        // Repeating an explicit owner instruction resends it to vaults that missed the first callback.
        if (known) _publishTrust(recipient, trusted);
        else _changeTrust(recipient, trusted);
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
        _publishTrust(recipient, trusted);
    }

    function _publishTrust(address recipient, bool trusted) private {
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
        if (reason != VAULT_OUTBOUND && (state.pendingOrActive || reportedTransactions[log.chainId][log.txHash])) {
            return true;
        }

        address matched = trustedRecipients.findSimilar(recipient, similarityMask);
        if (matched == address(0)) return false;

        if (state.pendingOrActive || !_reserveDenial(log)) return true;

        state.pendingOrActive = true;
        uint64 generation = ++state.generation;
        // react() accepts only the three configured testnet chain IDs.
        // forge-lint: disable-next-item(unsafe-typecast)
        PoisonGuardVault.Observation memory observation =
            PoisonGuardVault.Observation(bytes32(log.txHash), log.logIndex, amount, token, uint64(log.chainId));
        _requestDenial(recipient, matched, reason, observation, generation);
        return true;
    }

    function _requestDenial(
        address recipient,
        address matched,
        uint8 reason,
        PoisonGuardVault.Observation memory observation,
        uint64 generation
    ) private {
        emit Suspected(recipient, matched, observation.txHash, reason);
        address[3] memory vaults = _fanOut(
            abi.encodeCall(PoisonGuardVault.deny, (address(0), recipient, matched, reason, observation, generation))
        );
        emit DenialCallbacksRequested(
            recipient,
            matched,
            observation.txHash,
            observation.chainId,
            observation.logIndex,
            reason,
            CALLBACK_GAS,
            vaults
        );
    }

    function _reserveDenial(LogRecord calldata log) private returns (bool) {
        if (reportedTransactions[log.chainId][log.txHash]) return false;
        uint8 count = blockDenialCounts[log.chainId][log.blockNumber];
        if (count >= MAX_DENIALS_PER_ORIGIN_BLOCK) {
            if (count == MAX_DENIALS_PER_ORIGIN_BLOCK) {
                blockDenialCounts[log.chainId][log.blockNumber] = count + 1;
                emit DenialSuppressed(log.chainId, log.blockNumber, bytes32(log.txHash));
            }
            return false;
        }
        blockDenialCounts[log.chainId][log.blockNumber] = count + 1;
        reportedTransactions[log.chainId][log.txHash] = true;
        return true;
    }

    function _fanOut(bytes memory payload) private returns (address[3] memory vaults) {
        uint256 count = routes.length;
        for (uint256 i; i < count; ++i) {
            Route storage route = routes[i];
            vaults[i] = route.vault;
            SYSTEM.requestCallbackV_1_0(
                ISystemContract.CallbackConfiguration_V_1_0({
                    chainId: route.chainId, recipient: route.vault, gasLimit: CALLBACK_GAS, payload: payload
                })
            );
        }
    }
}
