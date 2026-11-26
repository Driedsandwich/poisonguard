// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AddressBook} from "../src/AddressBook.sol";
import {PoisonGuardVault} from "../src/PoisonGuardVault.sol";
import {TestnetDeployment} from "./Deploy.s.sol";

contract DemoToken {
    string public constant name = "PoisonGuard Test Token";
    string public constant symbol = "PGTEST";
    uint8 public constant decimals = 0;
    uint256 public constant totalSupply = 100;

    mapping(address => uint256) public balanceOf;
    event Transfer(address indexed from, address indexed to, uint256 value);

    constructor(address vault) {
        balanceOf[vault] = totalSupply;
        emit Transfer(address(0), vault, totalSupply);
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }
}

abstract contract DemoFixture is TestnetDeployment {
    address internal constant KNOWN = address(bytes20(hex"123456000000000000000000000000000000aa55"));
    address internal constant SIMILAR = address(bytes20(hex"127654000000000000000000000000000000bb55"));

    function _vault() internal view returns (PoisonGuardVault vault) {
        _chainKey(VM.readFile("config/chains.json"));
        vault = PoisonGuardVault(payable(VM.envAddress("DEMO_VAULT_ADDRESS")));
        if (vault.prefixDigits() != 2 || vault.suffixDigits() != 2) revert InvalidSetting();
    }
}

contract PrepareDemo is DemoFixture {
    function run() external returns (DemoToken token) {
        PoisonGuardVault vault = _vault();
        AddressBook book = AddressBook(VM.envAddress("DEMO_BOOK_ADDRESS"));
        VM.startBroadcast(VM.envUint("OWNER_PRIVATE_KEY"));
        token = new DemoToken(address(vault));
        book.setTrusted(KNOWN, true);
        VM.stopBroadcast();
    }
}

contract TriggerDemo is DemoFixture {
    function run() external {
        PoisonGuardVault vault = _vault();
        DemoToken token = DemoToken(VM.envAddress("DEMO_TOKEN_ADDRESS"));
        address[] memory trusted = vault.trustedPage(0, 64);
        bool ready;
        for (uint256 i; i < trusted.length; ++i) {
            if (trusted[i] == KNOWN) ready = true;
        }
        if (!ready || token.totalSupply() != 100 || token.balanceOf(address(vault)) < 1) revert InvalidSetting();

        VM.startBroadcast(VM.envUint("OWNER_PRIVATE_KEY"));
        vault.send(address(token), SIMILAR, 1);
        VM.stopBroadcast();
    }
}
