// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {POISON_GUARD_CALLBACK_GAS} from "../src/PoisonGuardReactive.sol";
import {PoisonGuardVault} from "../src/PoisonGuardVault.sol";
import {FixtureToken, MockProxy} from "./support/Transport.sol";

contract VaultHandler {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    PoisonGuardVault public immutable vault;
    FixtureToken public immutable token;
    MockProxy private immutable proxy;

    uint256 private alertIndex;
    uint256 public violations;
    uint256 public deniedSendAttempts;

    constructor() {
        proxy = new MockProxy();
        vault = new PoisonGuardVault(address(this), IPayable(payable(address(proxy))), address(this), 1 days, 4, 4);
        VM.deal(address(vault), 1 ether);
        token = new FixtureToken();
    }

    function deny(uint8 index) external {
        address recipient = _recipient(index);
        uint256 alert = ++alertIndex;
        PoisonGuardVault.Observation memory origin =
            PoisonGuardVault.Observation(bytes32(alert), alert, 0, address(token), 84532);
        bytes memory payload =
            abi.encodeCall(PoisonGuardVault.deny, (address(0), recipient, address(0xDEAD), 1, origin, uint64(alert)));
        proxy.deliver(address(vault), POISON_GUARD_CALLBACK_GAS, payload, address(this));
    }

    function send(uint8 index, uint8 seed) external {
        address recipient = _recipient(index);
        uint256 amount = 1 + uint256(seed);
        token.mint(address(vault), amount);
        (bool wasDenied,) = vault.denial(recipient);
        uint256 vaultBefore = token.balanceOf(address(vault));
        uint256 recipientBefore = token.balanceOf(recipient);

        (bool ok, bytes memory result) =
            address(vault).call(abi.encodeCall(PoisonGuardVault.send, (address(token), recipient, amount)));
        if (wasDenied) {
            ++deniedSendAttempts;
            if (
                ok || bytes4(result) != PoisonGuardVault.DeniedRecipient.selector
                    || token.balanceOf(address(vault)) != vaultBefore || token.balanceOf(recipient) != recipientBefore
            ) ++violations;
        } else if (!ok || token.balanceOf(recipient) != recipientBefore + amount) {
            ++violations;
        }
    }

    function lift(uint8 index) external {
        address recipient = _recipient(index);
        (bool active, PoisonGuardVault.Denial memory detail) = vault.denial(recipient);
        if (active && block.timestamp >= detail.liftAfter) vault.lift(recipient);
    }

    function advanceTime(uint32 seconds_) external {
        VM.warp(block.timestamp + seconds_ % 2 days);
    }

    function _recipient(uint8 index) private pure returns (address) {
        return address(uint160(100 + uint256(index % 4)));
    }
}

contract VaultInvariantTest is Test {
    VaultHandler private handler;

    function setUp() public {
        handler = new VaultHandler();
        handler.deny(0);
        handler.send(0, 0);
        assertEq(handler.deniedSendAttempts(), 1);

        bytes4[] memory selectors = new bytes4[](4);
        selectors[0] = VaultHandler.deny.selector;
        selectors[1] = VaultHandler.send.selector;
        selectors[2] = VaultHandler.lift.selector;
        selectors[3] = VaultHandler.advanceTime.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    function invariant_DeniedRecipientReceivesNothingFromVault() public view {
        assertEq(handler.violations(), 0);
    }
}
