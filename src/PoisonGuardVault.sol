// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {AddressSet} from "./AddressSet.sol";

interface IERC20Transfer {
    function transfer(address to, uint256 amount) external returns (bool);
}

contract PoisonGuardVault is AbstractCallback {
    using AddressSet for AddressSet.Set;

    error InvalidConfiguration();
    error OwnerOnly();
    error DeniedRecipient(address recipient);
    error LookalikeRecipient(address recipient, address matched);
    error TrustMirrorOverCapacity();
    error InvalidRecipient();
    error TokenTransferFailed();
    error RecipientNotDenied(address recipient);
    error DelayPending(uint64 availableAt);

    struct Observation {
        bytes32 txHash;
        uint256 logIndex;
        uint256 amount;
        address token;
        uint64 chainId;
    }

    struct Denial {
        Observation origin;
        address matched;
        uint64 liftAfter;
        uint8 reason;
    }

    event Sent(address indexed token, address indexed recipient, uint256 amount);
    event Denied(
        address indexed recipient,
        address indexed matched,
        bytes32 indexed originTxHash,
        uint64 originChainId,
        uint256 originLogIndex,
        uint8 reason,
        uint64 liftAfter
    );
    event DenialLifted(address indexed recipient, uint64 indexed generation);
    event TrustMirrored(address indexed recipient, bool trusted, uint64 version);

    address public immutable owner;
    address public immutable callbackProxy;
    uint64 public immutable denialDelay;
    uint8 public immutable prefixDigits;
    uint8 public immutable suffixDigits;
    uint160 private immutable similarityMask;

    AddressSet.Set private deniedRecipients;
    AddressSet.Set private trustedRecipients;
    mapping(address => Denial) private denials;
    mapping(bytes32 => bool) private processedAlerts;
    mapping(address => uint64) private latestDenialGeneration;

    uint64 public latestTrustVersion;
    uint64 public receivedTrustUpdates;
    mapping(uint64 => bool) private seenTrustUpdate;
    mapping(address => uint64) private recipientTrustVersion;

    constructor(address owner_, IPayable proxy, address reactive_, uint64 delay, uint8 prefix, uint8 suffix)
        payable
        AbstractCallback(proxy, reactive_)
    {
        if (
            owner_ == address(0) || address(proxy) == address(0) || reactive_ == address(0) || delay == 0
                || delay > type(uint64).max - block.timestamp || prefix == 0 || suffix == 0
                || uint256(prefix) + suffix >= 40
        ) revert InvalidConfiguration();
        owner = owner_;
        callbackProxy = address(proxy);
        denialDelay = delay;
        prefixDigits = prefix;
        suffixDigits = suffix;
        similarityMask = AddressSet.similarityMask(prefix, suffix);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert OwnerOnly();
        _;
    }

    function coverDebt() external onlyOwner {
        _coverDebt();
    }

    function send(address token, address to, uint256 amount) external onlyOwner {
        if (deniedRecipients.contains(to)) revert DeniedRecipient(to);
        if (to == address(0) || to == address(this) || to == owner) revert InvalidRecipient();
        if (!trustedRecipients.contains(to)) {
            if (trustedRecipients.entries.length > AddressSet.MAX_TRUSTED) revert TrustMirrorOverCapacity();
            address matched = trustedRecipients.findSimilar(to, similarityMask);
            if (matched != address(0)) revert LookalikeRecipient(to, matched);
        }
        if (token == address(0) || token.code.length == 0) revert TokenTransferFailed();

        // A failed token call reverts this log with the rest of the send.
        emit Sent(token, to, amount);
        (bool ok, bytes memory result) = token.call(abi.encodeCall(IERC20Transfer.transfer, (to, amount)));
        if (!ok || (result.length != 0 && (result.length != 32 || abi.decode(result, (uint256)) != 1))) {
            revert TokenTransferFailed();
        }
    }

    function deny(
        address reactive_,
        address recipient,
        address matched,
        uint8 reason,
        Observation calldata origin,
        uint64 generation
    ) external onlyServiceProvider onlyCallbackSender(reactive_) {
        if (generation <= latestDenialGeneration[recipient]) return;
        bytes32 alert = keccak256(abi.encode(origin.chainId, origin.txHash, origin.logIndex));
        if (processedAlerts[alert]) return;
        processedAlerts[alert] = true;
        latestDenialGeneration[recipient] = generation;
        if (deniedRecipients.contains(recipient)) return;

        // Unix timestamps fit in uint64 on the supported chains.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 liftAfter = uint64(block.timestamp) + denialDelay;
        denials[recipient] = Denial(origin, matched, liftAfter, reason);
        deniedRecipients.add(recipient);
        emit Denied(recipient, matched, origin.txHash, origin.chainId, origin.logIndex, reason, liftAfter);
    }

    function lift(address recipient) external onlyOwner {
        if (!deniedRecipients.contains(recipient)) revert RecipientNotDenied(recipient);
        uint64 liftAfter = denials[recipient].liftAfter;
        // The lock is expressed in elapsed time across chains with different block times.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < liftAfter) revert DelayPending(liftAfter);

        deniedRecipients.remove(recipient);
        emit DenialLifted(recipient, latestDenialGeneration[recipient]);
    }

    function syncTrust(address reactive_, address recipient, bool trusted, uint64 version)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive_)
    {
        if (version == 0 || seenTrustUpdate[version]) return;
        seenTrustUpdate[version] = true;
        ++receivedTrustUpdates;
        if (version > latestTrustVersion) latestTrustVersion = version;

        if (version <= recipientTrustVersion[recipient]) return;
        recipientTrustVersion[recipient] = version;
        if (trusted) trustedRecipients.add(recipient);
        else trustedRecipients.remove(recipient);
        emit TrustMirrored(recipient, trusted, version);
    }

    function denial(address recipient) external view returns (bool active, Denial memory detail) {
        return (deniedRecipients.contains(recipient), denials[recipient]);
    }

    function deniedPage(uint256 start, uint256 limit) external view returns (address[] memory) {
        return deniedRecipients.page(start, limit);
    }

    function trustedPage(uint256 start, uint256 limit) external view returns (address[] memory) {
        return trustedRecipients.page(start, limit);
    }
}
