// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {AddressBook} from "../src/AddressBook.sol";
import {PoisonGuardReactive} from "../src/PoisonGuardReactive.sol";
import {PoisonGuardVault} from "../src/PoisonGuardVault.sol";
import {FalseReturnToken, FixtureToken, MockBilling, MockProxy, MockSystem} from "./support/Transport.sol";

contract PoisonGuardTest is Test {
    address private constant SYSTEM = 0x8888888888888888888888888888888888888888;
    uint256 private constant IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;
    address private constant OWNER = address(0xA11CE);
    address private constant DEPLOYER = address(0xB0B);
    address private constant KNOWN = address(bytes20(hex"abcd111100000000000000000000000000005678"));
    address private constant SIMILAR = address(bytes20(hex"abcd222200000000000000000000000000005678"));
    address private constant HEAD_SHORT = address(bytes20(hex"abce222200000000000000000000000000005678"));
    address private constant TAIL_SHORT = address(bytes20(hex"abcd222200000000000000000000000000006678"));
    address private constant NEW = address(0xCAFE);
    address private constant UNKNOWN_TOKEN = address(0xF001);
    uint64 private constant DELAY = 1 days;
    uint256 private constant THRESHOLD = 10;
    bytes32 private constant TRANSFER = keccak256("Transfer(address,address,uint256)");
    bytes32 private constant TRUSTED = keccak256("Trusted(address)");
    bytes32 private constant UNTRUSTED = keccak256("Untrusted(address)");
    bytes32 private constant SENT = keccak256("Sent(address,address,uint256)");
    bytes32 private constant DENIAL_LIFTED = keccak256("DenialLifted(address,uint64)");
    bytes32 private constant DENIAL_SUPPRESSED = keccak256("DenialSuppressed(uint256,uint256,bytes32)");
    bytes32 private constant CALLBACK = keccak256("CallbackRequest(address,uint256,address,uint64,bytes)");

    uint64[3] private chains = [uint64(84532), uint64(11155111), uint64(1301)];
    PoisonGuardReactive.Origin[3] private origins;
    AddressBook[3] private books;
    PoisonGuardVault[3] private vaults;
    MockProxy[3] private proxies;
    PoisonGuardReactive private reactive;
    MockSystem private system;
    FixtureToken private token;
    uint256 private nextHash = 1;

    function setUp() public {
        vm.warp(1_700_000_000);
        for (uint256 i; i < chains.length; ++i) {
            books[i] = new AddressBook(OWNER);
            proxies[i] = new MockProxy();
            origins[i] = PoisonGuardReactive.Origin(chains[i], address(books[i]), THRESHOLD);
        }
        vm.etch(SYSTEM, address(new MockSystem()).code);
        system = MockSystem(payable(SYSTEM));
        vm.prank(DEPLOYER);
        reactive = new PoisonGuardReactive(OWNER, 4, 4, origins);
        vaults = _deployVaults(reactive, 4);
        for (uint256 i; i < vaults.length; ++i) vm.deal(address(vaults[i]), 1 ether);
        token = new FixtureToken();
        token.mint(address(vaults[0]), 100);
    }

    function _deployVaults(PoisonGuardReactive detector, uint8 digits)
        private
        returns (PoisonGuardVault[3] memory deployed)
    {
        address[3] memory recipients;
        for (uint256 i; i < chains.length; ++i) {
            vm.prank(DEPLOYER);
            deployed[i] = new PoisonGuardVault(
                OWNER, IPayable(payable(address(proxies[i]))), address(detector), DELAY, digits, digits
            );
            recipients[i] = address(deployed[i]);
        }
        vm.prank(OWNER);
        detector.setVaults(recipients);
    }

    function testOmniRegistersEighteenExactAndWildcardFilters() public view {
        assertEq(system.subscriptionCount(address(reactive)), 18);
        for (uint256 i; i < chains.length; ++i) {
            _assertFilter(i * 4, chains[i], address(0), TRANSFER, uint160(OWNER), IGNORE);
            _assertFilter(i * 4 + 1, chains[i], address(0), TRANSFER, IGNORE, uint160(OWNER));
            _assertFilter(i * 4 + 2, chains[i], address(books[i]), TRUSTED, IGNORE, IGNORE);
            _assertFilter(i * 4 + 3, chains[i], address(books[i]), UNTRUSTED, IGNORE, IGNORE);
            _assertFilter(12 + i * 2, chains[i], address(vaults[i]), SENT, IGNORE, IGNORE);
            _assertFilter(13 + i * 2, chains[i], address(vaults[i]), DENIAL_LIFTED, IGNORE, IGNORE);
        }
    }

    function testUnsubscribeRequiresAllSixFilterFieldsToMatch() public {
        uint64 chain = chains[0];
        uint256 watched = uint160(OWNER);
        vm.prank(address(reactive));
        system.unsubscribe(chain, address(0), uint256(TRANSFER), watched, IGNORE, 0);
        assertEq(system.subscriptionCount(address(reactive)), 18);
        vm.prank(address(reactive));
        system.unsubscribe(chain, address(0), uint256(TRANSFER), watched, IGNORE, IGNORE);
        assertEq(system.subscriptionCount(address(reactive)), 17);
        _assertFilter(0, chains[2], address(vaults[2]), DENIAL_LIFTED, IGNORE, IGNORE);
        _assertFilter(1, chain, address(0), TRANSFER, IGNORE, watched);
    }

    function testReactRejectsCallerOtherThanSystem() public {
        IReactive.LogRecord memory log = _transfer(0, UNKNOWN_TOKEN, OWNER, SIMILAR, 0);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), SYSTEM));
        reactive.react(log);
    }

    function testBookOwnerEventsAndThreeMirrors() public {
        vm.expectRevert(AddressBook.OwnerOnly.selector);
        books[0].setTrusted(KNOWN, true);
        _seedKnown();
        assertTrue(reactive.isTrusted(KNOWN));
        assertEq(reactive.trustVersion(), 1);
        assertEq(reactive.trustedCount(), 1);
        for (uint256 i; i < vaults.length; ++i) {
            assertEq(vaults[i].trustedPage(0, 1)[0], KNOWN);
            assertEq(vaults[i].latestTrustVersion(), 1);
            assertEq(vaults[i].receivedTrustUpdates(), 1);
        }

        vm.recordLogs();
        vm.prank(OWNER);
        books[0].setTrusted(KNOWN, false);
        IReactive.LogRecord memory update = _recordedLog(0);
        assertEq(update.topic0, uint256(UNTRUSTED));
        _deliverAll(_react(update), PoisonGuardVault.syncTrust.selector);
        assertFalse(reactive.isTrusted(KNOWN));
        assertTrue(reactive.manuallyUntrusted(KNOWN));
        assertEq(reactive.trustVersion(), 2);
        assertEq(vaults[2].trustedPage(0, 64).length, 0);
    }

    function testStaleBookUpdateDoesNotUndoOwnerRemoval() public {
        IReactive.LogRecord memory add = _bookLog(0, KNOWN, true);
        _dispatch(add);
        IReactive.LogRecord memory remove = _bookLog(0, KNOWN, false);
        _dispatch(remove);
        _dispatch(add);
        assertFalse(reactive.isTrusted(KNOWN));
        assertTrue(reactive.manuallyUntrusted(KNOWN));
    }

    function testPrefixAndSuffixRequireAllConfiguredDigits() public {
        _seedKnown();
        assertEq(_react(_transfer(0, UNKNOWN_TOKEN, HEAD_SHORT, OWNER, 1)).length, 0);
        assertEq(_react(_transfer(0, UNKNOWN_TOKEN, TAIL_SHORT, OWNER, 1)).length, 0);
        assertEq(_react(_transfer(0, UNKNOWN_TOKEN, KNOWN, OWNER, 1)).length, 0);
        Vm.Log[] memory logs = _react(_transfer(0, UNKNOWN_TOKEN, SIMILAR, OWNER, 1));
        _deliverAll(logs, PoisonGuardVault.deny.selector);
        assertEq(_denial(0, SIMILAR).matched, KNOWN);
    }

    function testHexLetterCaseHasSameAddressAndMatchingResult() public {
        address checksummed = vm.parseAddress("0xabCd222200000000000000000000000000005678");
        assertEq(checksummed, SIMILAR);
        _seedKnown();
        _deliverAll(_react(_transfer(1, UNKNOWN_TOKEN, OWNER, checksummed, 0)), PoisonGuardVault.deny.selector);
        assertEq(_denial(1, SIMILAR).reason, reactive.ZERO_OUTBOUND());
    }

    function testConfiguredTwoAndTwoMatchesOnlyAtThatWidth() public {
        PoisonGuardReactive twoDigits = new PoisonGuardReactive(OWNER, 2, 2, origins);
        _deployVaults(twoDigits, 2);
        system.dispatch(twoDigits, _bookLog(0, KNOWN, true));
        vm.recordLogs();
        system.dispatch(twoDigits, _transfer(0, UNKNOWN_TOKEN, HEAD_SHORT, OWNER, 1));
        assertEq(vm.getRecordedLogs().length, 5);

        address secondLeadingDigitDiffers = address(bytes20(hex"accd222200000000000000000000000000005678"));
        address secondTrailingDigitDiffers = address(bytes20(hex"abcd222200000000000000000000000000005668"));
        vm.recordLogs();
        system.dispatch(twoDigits, _transfer(0, UNKNOWN_TOKEN, secondLeadingDigitDiffers, OWNER, 1));
        system.dispatch(twoDigits, _transfer(0, UNKNOWN_TOKEN, secondTrailingDigitDiffers, OWNER, 1));
        assertEq(vm.getRecordedLogs().length, 0);
    }

    function testZeroTransferFromFansOutAndStopsOneUnitInAllThreeVaults() public {
        _seedKnown();
        vm.recordLogs();
        vm.prank(address(0x888));
        token.transferFrom(OWNER, SIMILAR, 0);
        IReactive.LogRecord memory observed = _recordedLog(0);
        bytes32 originHash = bytes32(observed.txHash);
        assertEq(observed.topic0, uint256(TRANSFER));
        assertEq(token.balanceOf(SIMILAR), 0);
        assertEq(token.allowance(OWNER, address(0x888)), 0);

        uint8 reason = reactive.ZERO_OUTBOUND();
        uint64 gasLimit = reactive.CALLBACK_GAS();
        vm.expectEmit(true, true, true, true, address(reactive));
        emit PoisonGuardReactive.DenialCallbacksRequested(
            SIMILAR,
            KNOWN,
            originHash,
            chains[0],
            observed.logIndex,
            reason,
            gasLimit,
            [address(vaults[0]), address(vaults[1]), address(vaults[2])]
        );
        _deliverAll(_react(observed), PoisonGuardVault.deny.selector);
        for (uint256 i; i < vaults.length; ++i) {
            PoisonGuardVault.Denial memory detail = _denial(i, SIMILAR);
            assertEq(detail.reason, reactive.ZERO_OUTBOUND());
            assertEq(detail.origin.txHash, originHash);
            assertEq(detail.origin.chainId, chains[0]);
            assertEq(detail.origin.logIndex, observed.logIndex);
            assertEq(detail.origin.token, address(token));
            assertEq(detail.origin.amount, 0);
            token.mint(address(vaults[i]), 1);
            uint256 before = token.balanceOf(address(vaults[i]));
            vm.expectRevert(abi.encodeWithSelector(PoisonGuardVault.DeniedRecipient.selector, SIMILAR));
            vm.prank(OWNER);
            vaults[i].send(address(token), SIMILAR, 1);
            assertEq(token.balanceOf(address(vaults[i])), before);
        }
        assertEq(token.balanceOf(SIMILAR), 0);
    }

    function testInboundDustFromSimilarAddress() public {
        _seedKnown();
        token.mint(SIMILAR, 1);
        vm.recordLogs();
        vm.prank(SIMILAR);
        token.transfer(OWNER, 1);
        IReactive.LogRecord memory observed = _recordedLog(2);
        _deliverAll(_react(observed), PoisonGuardVault.deny.selector);
        PoisonGuardVault.Denial memory detail = _denial(0, SIMILAR);
        assertEq(detail.reason, reactive.INBOUND());
        assertEq(detail.origin.chainId, chains[2]);
        assertEq(detail.origin.amount, 1);
    }

    function testForgedTokenLogFlagsLookalikeButCannotTeachAnyRecipient() public {
        _seedKnown();
        assertEq(_react(_transfer(1, UNKNOWN_TOKEN, OWNER, NEW, type(uint256).max)).length, 0);
        assertFalse(reactive.isTrusted(NEW));
        _deliverAll(
            _react(_transfer(1, UNKNOWN_TOKEN, OWNER, SIMILAR, type(uint256).max)), PoisonGuardVault.deny.selector
        );
        assertFalse(reactive.isTrusted(SIMILAR));
        assertEq(_denial(0, SIMILAR).reason, reactive.OTHER_OUTBOUND());
        assertEq(_denial(0, SIMILAR).origin.token, UNKNOWN_TOKEN);
    }

    function testMalformedAndUnrelatedLogsDoNotMutateTrustOrEmitCallbacks() public {
        _seedKnown();
        IReactive.LogRecord memory log = _transfer(0, UNKNOWN_TOKEN, OWNER, SIMILAR, 1);
        log.chainId = 1;
        assertEq(_react(log).length, 0);
        log.chainId = chains[0];
        log.opCode = 4;
        assertEq(_react(log).length, 0);
        log.opCode = 3;
        log.data = hex"1234";
        assertEq(_react(log).length, 0);
        log.data = abi.encode(1);
        log.topic2 |= 1 << 160;
        assertEq(_react(log).length, 0);
        log.topic1 = uint160(NEW);
        log.topic2 = uint160(SIMILAR);
        assertEq(_react(log).length, 0);
        log = _bookLog(0, SIMILAR, true);
        log.contractAddress = address(books[1]);
        assertEq(_react(log).length, 0);
        log = _vaultLog(0, SIMILAR, THRESHOLD + 1);
        log.contractAddress = UNKNOWN_TOKEN;
        assertEq(_react(log).length, 0);
        assertEq(reactive.trustedCount(), 1);
    }

    function testOwnerVaultSendLearnsNewRecipientStrictlyAboveThreshold() public {
        _seedKnown();
        vm.recordLogs();
        vm.prank(OWNER);
        vaults[0].send(address(token), NEW, THRESHOLD);
        IReactive.LogRecord memory exactThreshold = _recordedLog(0, SENT);
        assertEq(exactThreshold.topic0, uint256(SENT));
        assertEq(_react(exactThreshold).length, 0);
        assertFalse(reactive.isTrusted(NEW));

        vm.recordLogs();
        vm.prank(OWNER);
        vaults[0].send(address(token), NEW, THRESHOLD + 1);
        _deliverAll(_react(_recordedLog(0, SENT)), PoisonGuardVault.syncTrust.selector);
        assertTrue(reactive.isTrusted(NEW));
        assertEq(token.balanceOf(NEW), 2 * THRESHOLD + 1);
        assertEq(vaults[2].trustedPage(0, 64)[1], NEW);
    }

    function testVaultLookalikeIsFlaggedBeforeLearningEvenAboveThreshold() public {
        _seedKnown();
        _deliverAll(_react(_vaultLog(0, SIMILAR, THRESHOLD + 1)), PoisonGuardVault.deny.selector);
        assertFalse(reactive.isTrusted(SIMILAR));
        assertEq(_denial(0, SIMILAR).reason, reactive.VAULT_OUTBOUND());
    }

    function testManualUntrustPreventsLearningUntilExplicitRetrust() public {
        _dispatch(_bookLog(2, NEW, false));
        _dispatch(_vaultLog(0, NEW, THRESHOLD + 1));
        assertFalse(reactive.isTrusted(NEW));
        _dispatch(_bookLog(2, NEW, true));
        assertTrue(reactive.isTrusted(NEW));
        assertFalse(reactive.manuallyUntrusted(NEW));
    }

    function testTrustedSetCapAndRemovalReusesSlot() public {
        _fillTrustList();
        _dispatch(_bookLog(0, NEW, true));
        assertEq(reactive.trustedCount(), reactive.MAX_TRUSTED());
        assertFalse(reactive.isTrusted(NEW));

        _dispatch(_bookLog(0, address(1), false));
        _dispatch(_bookLog(0, NEW, true));
        assertEq(reactive.trustedCount(), reactive.MAX_TRUSTED());
        assertTrue(reactive.isTrusted(NEW));
        assertFalse(reactive.isTrusted(address(1)));
    }

    function testUnrelatedRecipientNeverDeniedWithFullTrustList() public {
        _fillTrustList();
        assertEq(_react(_transfer(2, UNKNOWN_TOKEN, OWNER, NEW, 0)).length, 0);
    }

    function testOnlyOneDenialPerOriginTransactionAndRecipientAcrossChains() public {
        _seedKnown();
        IReactive.LogRecord memory log = _transfer(0, UNKNOWN_TOKEN, OWNER, SIMILAR, 0);
        assertEq(_react(log).length, 5);
        assertEq(_react(log).length, 0);
        log.chainId = chains[1];
        assertEq(_react(log).length, 0);
        log.chainId = chains[0];
        ++log.logIndex;
        log.topic2 = uint160(_lookalike(1));
        assertEq(_react(log).length, 0);
        log.chainId = chains[1];
        assertEq(_react(log).length, 5);
        assertEq(_react(_transfer(2, UNKNOWN_TOKEN, SIMILAR, OWNER, 1)).length, 0);
    }

    function testDenialCapAppliesPerOriginChainAndBlock() public {
        _seedKnown();
        uint256 cap = reactive.MAX_DENIALS_PER_ORIGIN_BLOCK();
        for (uint256 i; i < cap; ++i) {
            assertEq(_react(_transfer(0, UNKNOWN_TOKEN, OWNER, _lookalike(i), 0)).length, 5);
        }
        IReactive.LogRecord memory overflow = _transfer(0, UNKNOWN_TOKEN, OWNER, _lookalike(cap), 0);
        Vm.Log[] memory logs = _react(overflow);
        assertEq(logs.length, 1);
        assertEq(logs[0].topics[0], DENIAL_SUPPRESSED);
        assertEq(uint256(logs[0].topics[1]), chains[0]);
        assertEq(uint256(logs[0].topics[2]), overflow.blockNumber);
        assertEq(uint256(logs[0].topics[3]), overflow.txHash);
        assertEq(_react(_transfer(0, UNKNOWN_TOKEN, OWNER, _lookalike(cap + 1), 0)).length, 0);

        ++overflow.blockNumber;
        overflow.txHash += 1000;
        assertEq(_react(overflow).length, 5);
        assertEq(_react(_transfer(1, UNKNOWN_TOKEN, OWNER, _lookalike(cap + 1), 0)).length, 5);
        assertEq(_react(_transfer(0, UNKNOWN_TOKEN, OWNER, _lookalike(cap + 2), 0)).length, 0);
    }

    function testOnlyCurrentLiftFromConfiguredVaultRearmsAndPreservesActiveEvidence() public {
        _seedKnown();
        IReactive.LogRecord memory first = _transfer(0, UNKNOWN_TOKEN, OWNER, SIMILAR, 0);
        _deliverAll(_react(first), PoisonGuardVault.deny.selector);
        uint64 firstLiftAfter = _denial(2, SIMILAR).liftAfter;
        vm.warp(firstLiftAfter);
        IReactive.LogRecord memory lift = _liftLog(0, SIMILAR);
        IReactive.LogRecord memory lateLift = _liftLog(1, SIMILAR);

        lift.contractAddress = address(vaults[1]);
        assertEq(_react(lift).length, 0);
        assertEq(_react(_transfer(0, UNKNOWN_TOKEN, OWNER, SIMILAR, 0)).length, 0);
        lift.contractAddress = address(vaults[0]);
        assertEq(_react(lift).length, 0);
        assertEq(_react(first).length, 0);

        IReactive.LogRecord memory second = _transfer(0, UNKNOWN_TOKEN, OWNER, SIMILAR, 0);
        _deliverAll(_react(second), PoisonGuardVault.deny.selector);
        assertEq(_denial(0, SIMILAR).origin.txHash, bytes32(second.txHash));
        assertEq(_denial(2, SIMILAR).origin.txHash, bytes32(first.txHash));
        assertEq(_denial(2, SIMILAR).liftAfter, firstLiftAfter);
        assertEq(_react(lateLift).length, 0);
        assertEq(_react(_transfer(0, UNKNOWN_TOKEN, OWNER, SIMILAR, 0)).length, 0);
        assertEq(_react(_liftLog(2, SIMILAR)).length, 0);
        _deliverAll(_react(_transfer(0, UNKNOWN_TOKEN, OWNER, SIMILAR, 0)), PoisonGuardVault.deny.selector);
        assertEq(_denial(2, SIMILAR).liftAfter, firstLiftAfter + DELAY);
    }

    function testVaultBlocksUntrustedLookalikeBeforeCallbackAndAllowsExplicitTrust() public {
        _seedKnown();
        vm.expectRevert(abi.encodeWithSelector(PoisonGuardVault.LookalikeRecipient.selector, SIMILAR, KNOWN));
        vm.prank(OWNER);
        vaults[0].send(address(token), SIMILAR, 1);
        assertEq(token.balanceOf(SIMILAR), 0);
        assertEq(token.balanceOf(address(vaults[0])), 100);

        _deliverAll(_react(_bookLog(0, SIMILAR, true)), PoisonGuardVault.syncTrust.selector);
        vm.prank(OWNER);
        vaults[0].send(address(token), SIMILAR, 1);
        assertEq(token.balanceOf(SIMILAR), 1);
    }

    function testOverCapacityMirrorBlocksUnknownRecipientUntilItCanBeChecked() public {
        vm.startPrank(address(proxies[0]));
        for (uint64 i = 1; i <= 65; ++i) vaults[0].syncTrust(address(reactive), address(uint160(i)), true, i);
        vm.stopPrank();
        vm.expectRevert(PoisonGuardVault.TrustMirrorOverCapacity.selector);
        vm.prank(OWNER);
        vaults[0].send(address(token), NEW, 1);
        // A delayed removal can restore the mirror to its normal size.
        vm.prank(address(proxies[0]));
        vaults[0].syncTrust(address(reactive), address(1), false, 66);
        vm.prank(OWNER);
        vaults[0].send(address(token), NEW, 1);
        assertEq(token.balanceOf(NEW), 1);
    }

    function testDenyAndTrustRejectUnapprovedProxyAndWrongReactiveContract() public {
        PoisonGuardVault.Observation memory origin = _origin(99);
        address proxy = address(proxies[0]);
        bytes memory wrongSender =
            abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, DEPLOYER, address(reactive));

        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, OWNER, proxy));
        vm.prank(OWNER);
        vaults[0].deny(address(reactive), SIMILAR, KNOWN, 1, origin, 1);
        vm.expectRevert(wrongSender);
        vm.prank(proxy);
        vaults[0].deny(DEPLOYER, SIMILAR, KNOWN, 1, origin, 1);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), proxy));
        vaults[0].syncTrust(address(reactive), SIMILAR, true, 1);
        vm.expectRevert(wrongSender);
        vm.prank(proxy);
        vaults[0].syncTrust(DEPLOYER, SIMILAR, true, 1);
        assertEq(vaults[0].deniedPage(0, 64).length, 0);
        assertEq(vaults[0].trustedPage(0, 64).length, 0);
    }

    function testVaultRejectsOtherSendersAndFalseReturnOrNoCodeToken() public {
        vm.expectRevert(PoisonGuardVault.OwnerOnly.selector);
        vaults[0].send(address(token), NEW, 1);
        FalseReturnToken falseToken = new FalseReturnToken();
        vm.expectRevert(PoisonGuardVault.TokenTransferFailed.selector);
        vm.prank(OWNER);
        vaults[0].send(address(falseToken), NEW, 1);
        assertFalse(falseToken.called());
        vm.expectRevert(PoisonGuardVault.TokenTransferFailed.selector);
        vm.prank(OWNER);
        vaults[0].send(UNKNOWN_TOKEN, NEW, 1);
    }

    function testLiftUsesTimestampAndReplayCannotReapplyIt() public {
        _directDeny(1);
        uint64 start = _denial(0, SIMILAR).liftAfter - DELAY;
        vm.warp(start + DELAY - 1);
        vm.roll(block.number + 900_000);
        vm.expectRevert(abi.encodeWithSelector(PoisonGuardVault.DelayPending.selector, start + DELAY));
        vm.prank(OWNER);
        vaults[0].lift(SIMILAR);

        _directDeny(2);
        assertEq(_denial(0, SIMILAR).liftAfter, start + DELAY);
        vm.warp(start + DELAY);
        vm.expectRevert(PoisonGuardVault.OwnerOnly.selector);
        vaults[0].lift(SIMILAR);
        vm.prank(OWNER);
        vaults[0].lift(SIMILAR);
        (bool active, PoisonGuardVault.Denial memory previous) = vaults[0].denial(SIMILAR);
        assertFalse(active);
        assertEq(previous.origin.txHash, bytes32(uint256(1)));

        _directDeny(1);
        _directDeny(2);
        assertEq(vaults[0].deniedPage(0, 64).length, 0);
        vm.prank(OWNER);
        vaults[0].send(address(token), SIMILAR, 1);
        assertEq(token.balanceOf(SIMILAR), 1);
        _directDeny(3);
        assertEq(_denial(0, SIMILAR).liftAfter, start + 2 * DELAY);
    }

    function testRepeatedUntrustReachesVaultThatMissedTheFirstUpdate() public {
        _seedKnown();
        Vm.Log[] memory missed = _react(_bookLog(0, KNOWN, false));
        _deliverExcept(missed, PoisonGuardVault.syncTrust.selector, 1);
        assertEq(vaults[1].trustedPage(0, 1)[0], KNOWN);

        _deliverAll(_react(_bookLog(0, KNOWN, false)), PoisonGuardVault.syncTrust.selector);
        assertFalse(reactive.isTrusted(KNOWN));
        for (uint256 i; i < vaults.length; ++i) assertEq(vaults[i].trustedPage(0, 64).length, 0);
    }

    function testOwnerCanRequestDenialAgainAfterAVaultMissedIt() public {
        _seedKnown();
        Vm.Log[] memory missed = _react(_transfer(0, UNKNOWN_TOKEN, OWNER, SIMILAR, 0));
        _deliverExcept(missed, PoisonGuardVault.deny.selector, 1);
        assertEq(_react(_transfer(0, UNKNOWN_TOKEN, OWNER, SIMILAR, 0)).length, 0);

        vm.expectRevert(PoisonGuardReactive.OwnerOnly.selector);
        reactive.rearmDenial(SIMILAR);
        vm.prank(OWNER);
        reactive.rearmDenial(SIMILAR);
        _deliverAll(_react(_transfer(0, UNKNOWN_TOKEN, OWNER, SIMILAR, 0)), PoisonGuardVault.deny.selector);
        token.mint(address(vaults[1]), 1);
        vm.expectRevert(abi.encodeWithSelector(PoisonGuardVault.DeniedRecipient.selector, SIMILAR));
        vm.prank(OWNER);
        vaults[1].send(address(token), SIMILAR, 1);
    }

    function testCallbackGasCoversTheRecordedEthereumSepoliaDenial() public view {
        // The 2026-11-29 run needed 1,026,857 gas on Ethereum Sepolia.
        assertGt(reactive.CALLBACK_GAS(), 1_026_857);
    }

    function testTrustMirrorExposesGapAndRejectsOlderStateForSameRecipient() public {
        vm.startPrank(address(proxies[0]));
        vaults[0].syncTrust(address(reactive), KNOWN, false, 2);
        assertEq(vaults[0].latestTrustVersion(), 2);
        assertEq(vaults[0].receivedTrustUpdates(), 1);
        vaults[0].syncTrust(address(reactive), KNOWN, true, 1);
        vaults[0].syncTrust(address(reactive), KNOWN, true, 1);
        vm.stopPrank();
        assertEq(vaults[0].trustedPage(0, 64).length, 0);
        assertEq(vaults[0].latestTrustVersion(), vaults[0].receivedTrustUpdates());
    }

    function testOutstandingDebtStopsReactionAndDeliveryUntilOfficialCoverDebt() public {
        _seedKnown();
        IReactive.LogRecord memory log = _transfer(0, UNKNOWN_TOKEN, OWNER, SIMILAR, 0);
        system.setDebt(address(reactive), 3);
        vm.deal(address(reactive), 2);
        vm.expectRevert(PoisonGuardReactive.OwnerOnly.selector);
        reactive.coverDebt();
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.InsufficientFunds.selector, 3, 2));
        vm.prank(OWNER);
        reactive.coverDebt();
        vm.expectRevert(abi.encodeWithSelector(MockBilling.OutstandingDebt.selector, address(reactive)));
        system.dispatch(reactive, log);

        vm.deal(address(reactive), 3);
        vm.prank(OWNER);
        reactive.coverDebt();
        assertEq(system.debt(address(reactive)), 0);
        assertEq(system.repaid(address(reactive)), 3);
        Vm.Log[] memory logs = _react(log);
        (uint64 budget, bytes memory payload) = _callback(logs[1], 0, PoisonGuardVault.deny.selector);

        uint256 priorRepaid = proxies[0].repaid(address(vaults[0]));
        proxies[0].setDebt(address(vaults[0]), 2);
        vm.expectRevert(abi.encodeWithSelector(MockBilling.OutstandingDebt.selector, address(vaults[0])));
        proxies[0].deliver(address(vaults[0]), budget, payload, address(reactive));
        assertEq(vaults[0].deniedPage(0, 64).length, 0);

        vm.deal(address(vaults[0]), 2 + proxies[0].CALLBACK_FEE());
        vm.expectRevert(PoisonGuardVault.OwnerOnly.selector);
        vaults[0].coverDebt();
        vm.prank(OWNER);
        vaults[0].coverDebt();
        assertEq(proxies[0].debt(address(vaults[0])), 0);
        assertEq(proxies[0].repaid(address(vaults[0])), priorRepaid + 2);
        proxies[0].deliver(address(vaults[0]), budget, payload, address(reactive));
        assertEq(_denial(0, SIMILAR).origin.txHash, bytes32(log.txHash));
    }

    function testProxySubtractsOverheadAndPaysOnlyAfterSuccessfulDelivery() public {
        _seedKnown();
        Vm.Log[] memory logs = _react(_transfer(0, UNKNOWN_TOKEN, OWNER, SIMILAR, 0));
        (uint64 budget, bytes memory payload) = _callback(logs[1], 0, PoisonGuardVault.deny.selector);
        address target = address(vaults[0]);
        uint256 before = target.balance;
        uint256 repaid = proxies[0].repaid(target);

        proxies[0].setOverhead(budget);
        vm.expectRevert(MockProxy.CallbackBudgetExhausted.selector);
        proxies[0].deliver(target, budget, payload, address(reactive));
        proxies[0].setOverhead(budget - 100_000);
        vm.expectRevert();
        proxies[0].deliver(target, budget, payload, address(reactive));
        (bool active,) = vaults[0].denial(SIMILAR);
        assertFalse(active);
        assertEq(target.balance, before);
        assertEq(proxies[0].repaid(target), repaid);

        proxies[0].setOverhead(proxies[0].DEFAULT_OVERHEAD());
        proxies[0].deliver(target, budget, payload, address(reactive));
        _denial(0, SIMILAR);
        uint256 fee = proxies[0].CALLBACK_FEE();
        assertEq(target.balance, before - fee);
        assertEq(proxies[0].repaid(target), repaid + fee);
        assertEq(proxies[0].debt(target), 0);
    }

    function testGasReactMaxListLastMatchAndDenialCallback() public {
        _fillTrustList();
        IReactive.LogRecord memory log = _transfer(0, UNKNOWN_TOKEN, OWNER, SIMILAR, 0);
        vm.recordLogs();
        vm.prank(SYSTEM);
        reactive.react(log);
        uint256 reactGas = vm.snapshotGasLastCall("react-cap-match");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 5);
        assertLt(reactGas, 900_000);
        console2.log("react at cap, last match, three callbacks", reactGas);

        _callback(logs[1], 0, PoisonGuardVault.deny.selector);
        PoisonGuardVault.Observation memory observation = _origin(log.txHash);
        observation.amount = 1;
        vm.prank(address(proxies[0]));
        vaults[0].deny(address(reactive), SIMILAR, KNOWN, 1, observation, 1);
        uint256 firstDenyGas = vm.snapshotGasLastCall("deny-first");
        assertLt(firstDenyGas, reactive.CALLBACK_GAS());
        console2.log("deny, first active entry (nonzero amount)", firstDenyGas);

        vm.prank(address(proxies[0]));
        vaults[0].deny(address(reactive), SIMILAR, KNOWN, 1, observation, 1);
        console2.log("deny, exact replay", vm.snapshotGasLastCall("deny-replay"));
    }

    function testGasReactAtCapWithoutMatchAndTrustCallback() public {
        _fillTrustList();
        IReactive.LogRecord memory log = _transfer(0, UNKNOWN_TOKEN, OWNER, NEW, 0);
        vm.prank(SYSTEM);
        reactive.react(log);
        uint256 reactGas = vm.snapshotGasLastCall("react-cap-miss");
        assertLt(reactGas, 900_000);
        console2.log("react at cap, no match", reactGas);

        vm.prank(address(proxies[0]));
        vaults[0].syncTrust(address(reactive), KNOWN, true, 1);
        uint256 trustGas = vm.snapshotGasLastCall("sync-trust-first");
        assertLt(trustGas, reactive.CALLBACK_GAS());
        console2.log("syncTrust, first active entry", trustGas);
    }

    function _assertFilter(uint256 position, uint64 chain, address emitter, bytes32 topic, uint256 t1, uint256 t2)
        private
        view
    {
        (uint256 actualChain, address actualEmitter, uint256 topic0, uint256 topic1, uint256 topic2, uint256 topic3) =
            system.subscriptions(address(reactive), position);
        assertEq(actualChain, chain);
        assertEq(actualEmitter, emitter);
        assertEq(topic0, uint256(topic));
        assertEq(topic1, t1);
        assertEq(topic2, t2);
        assertEq(topic3, IGNORE);
    }

    function _seedKnown() private {
        vm.recordLogs();
        vm.prank(OWNER);
        books[0].setTrusted(KNOWN, true);
        IReactive.LogRecord memory eventLog = _recordedLog(0);
        assertEq(eventLog.topic0, uint256(TRUSTED));
        _deliverAll(_react(eventLog), PoisonGuardVault.syncTrust.selector);
    }

    function _fillTrustList() private {
        for (uint256 i = 1; i < reactive.MAX_TRUSTED(); ++i) {
            _dispatch(_bookLog(0, address(uint160(i)), true));
        }
        _dispatch(_bookLog(0, KNOWN, true));
    }

    function _recordedLog(uint256 route) private returns (IReactive.LogRecord memory log) {
        Vm.Log[] memory events = vm.getRecordedLogs();
        assertEq(events.length, 1);
        return _logRecord(route, events[0]);
    }

    function _recordedLog(uint256 route, bytes32 topic) private returns (IReactive.LogRecord memory) {
        Vm.Log[] memory events = vm.getRecordedLogs();
        for (uint256 i; i < events.length; ++i) {
            if (events[i].topics[0] == topic) return _logRecord(route, events[i]);
        }
        revert("expected event missing");
    }

    function _logRecord(uint256 route, Vm.Log memory entry) private returns (IReactive.LogRecord memory log) {
        log = _newLog(route, entry.emitter, entry.topics[0]);
        if (entry.topics.length > 1) log.topic1 = uint256(entry.topics[1]);
        if (entry.topics.length > 2) log.topic2 = uint256(entry.topics[2]);
        if (entry.topics.length > 3) log.topic3 = uint256(entry.topics[3]);
        log.opCode = entry.topics.length;
        log.data = entry.data;
    }

    function _newLog(uint256 route, address emitter, bytes32 topic) private returns (IReactive.LogRecord memory log) {
        log.chainId = chains[route];
        log.contractAddress = emitter;
        log.topic0 = uint256(topic);
        log.blockNumber = 100;
        log.txHash = nextHash++;
        log.logIndex = log.txHash;
    }

    function _bookLog(uint256 route, address recipient, bool trusted) private returns (IReactive.LogRecord memory log) {
        log = _newLog(route, address(books[route]), trusted ? TRUSTED : UNTRUSTED);
        log.opCode = 2;
        log.topic1 = uint160(recipient);
    }

    function _vaultLog(uint256 route, address recipient, uint256 amount)
        private
        returns (IReactive.LogRecord memory log)
    {
        log = _newLog(route, address(vaults[route]), SENT);
        log.opCode = 3;
        log.topic1 = uint160(address(token));
        log.topic2 = uint160(recipient);
        log.data = abi.encode(amount);
    }

    function _transfer(uint256 route, address emitter, address from, address to, uint256 amount)
        private
        returns (IReactive.LogRecord memory log)
    {
        log = _newLog(route, emitter, TRANSFER);
        log.opCode = 3;
        log.topic1 = uint160(from);
        log.topic2 = uint160(to);
        log.data = abi.encode(amount);
    }

    function _react(IReactive.LogRecord memory log) private returns (Vm.Log[] memory) {
        vm.recordLogs();
        _dispatch(log);
        return vm.getRecordedLogs();
    }

    function _dispatch(IReactive.LogRecord memory log) private {
        system.dispatch(reactive, log);
    }

    function _deliverAll(Vm.Log[] memory logs, bytes4 selector) private {
        assertEq(logs.length, selector == PoisonGuardVault.deny.selector ? 5 : 4);
        for (uint256 i; i < chains.length; ++i) {
            (uint64 budget, bytes memory payload) = _callback(logs[i + 1], i, selector);
            proxies[i].deliver(address(vaults[i]), budget, payload, address(reactive));
        }
    }

    function _deliverExcept(Vm.Log[] memory logs, bytes4 selector, uint256 lost) private {
        for (uint256 i; i < chains.length; ++i) {
            if (i == lost) continue;
            (uint64 budget, bytes memory payload) = _callback(logs[i + 1], i, selector);
            proxies[i].deliver(address(vaults[i]), budget, payload, address(reactive));
        }
    }

    function _callback(Vm.Log memory log, uint256 index, bytes4 selector)
        private
        view
        returns (uint64 limit, bytes memory payload)
    {
        assertEq(log.emitter, SYSTEM);
        assertEq(log.topics[0], CALLBACK);
        assertEq(uint256(log.topics[1]), uint160(address(reactive)));
        assertEq(uint256(log.topics[2]), chains[index]);
        assertEq(uint256(log.topics[3]), uint160(address(vaults[index])));
        (limit, payload) = abi.decode(log.data, (uint64, bytes));
        assertGe(limit, 100_000);
        assertEq(limit, reactive.CALLBACK_GAS());
        assertEq(bytes4(payload), selector);
        bytes32 senderWord;
        assembly ("memory-safe") {
            senderWord := mload(add(payload, 36))
        }
        assertEq(senderWord, bytes32(0));
    }

    function _origin(uint256 hash) private view returns (PoisonGuardVault.Observation memory) {
        return PoisonGuardVault.Observation(bytes32(hash), hash, 0, address(token), chains[0]);
    }

    function _lookalike(uint256 index) private pure returns (address) {
        // Test indices occupy the interior four hex digits directly above the suffix.
        // forge-lint: disable-next-line(unsafe-typecast)
        return address(uint160(SIMILAR) + (uint160(index) << 16));
    }

    function _liftLog(uint256 route, address recipient) private returns (IReactive.LogRecord memory) {
        vm.recordLogs();
        vm.prank(OWNER);
        vaults[route].lift(recipient);
        IReactive.LogRecord memory log = _recordedLog(route);
        assertEq(log.topic0, uint256(DENIAL_LIFTED));
        return log;
    }

    function _directDeny(uint256 hash) private {
        PoisonGuardVault.Observation memory origin = _origin(hash);
        vm.prank(address(proxies[0]));
        // Test hashes also provide the monotonically increasing generation.
        // forge-lint: disable-next-line(unsafe-typecast)
        vaults[0].deny(address(reactive), SIMILAR, KNOWN, 1, origin, uint64(hash));
    }

    function _denial(uint256 index, address recipient) private view returns (PoisonGuardVault.Denial memory detail) {
        bool active;
        (active, detail) = vaults[index].denial(recipient);
        assertTrue(active);
    }
}
