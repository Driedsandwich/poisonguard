// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {AddressBook} from "../src/AddressBook.sol";
import {PoisonGuardVault} from "../src/PoisonGuardVault.sol";

interface VmDeploy {
    function envAddress(string calldata name) external view returns (address);
    function envUint(string calldata name) external view returns (uint256);
    function addr(uint256 privateKey) external pure returns (address);
    function readFile(string calldata path) external view returns (string memory);
    function parseJsonUint(string calldata json, string calldata key) external pure returns (uint256);
    function startBroadcast(uint256 privateKey) external;
    function stopBroadcast() external;
}

abstract contract TestnetDeployment {
    VmDeploy internal constant VM = VmDeploy(address(uint160(uint256(keccak256("hevm cheat code")))));

    error WrongChain(uint256 actual);
    error InvalidSetting();

    function _requireDestination(string memory config) internal view {
        if (
            block.chainid == VM.parseJsonUint(config, ".destinations.baseSepolia.chainId")
                || block.chainid == VM.parseJsonUint(config, ".destinations.ethereumSepolia.chainId")
                || block.chainid == VM.parseJsonUint(config, ".destinations.unichainSepolia.chainId")
        ) return;
        revert WrongChain(block.chainid);
    }
}

contract DemoToken {
    string public constant name = "PoisonGuard Test Token";
    string public constant symbol = "PGTEST";
    uint8 public constant decimals = 0;
    uint256 public constant totalSupply = 100;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    constructor(address vault) {
        balanceOf[vault] = totalSupply;
        emit Transfer(address(0), vault, totalSupply);
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        allowance[from][msg.sender] -= amount;
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) private {
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }
}

abstract contract DemoFixture is TestnetDeployment {
    address internal constant KNOWN = address(bytes20(hex"123456000000000000000000000000000000aa55"));
    address internal constant SIMILAR = address(bytes20(hex"127654000000000000000000000000000000bb55"));

    function _vault() internal view returns (PoisonGuardVault vault) {
        _requireDestination(VM.readFile("config/chains.json"));
        vault = PoisonGuardVault(payable(VM.envAddress("DEMO_VAULT_ADDRESS")));
        if (vault.prefixDigits() != 2 || vault.suffixDigits() != 2) revert InvalidSetting();
    }
}

contract PrepareDemo is DemoFixture {
    function run() external returns (DemoToken token) {
        PoisonGuardVault vault = _vault();
        AddressBook book = AddressBook(VM.envAddress("DEMO_BOOK_ADDRESS"));
        uint256 ownerKey = VM.envUint("OWNER_PRIVATE_KEY");
        if (VM.addr(ownerKey) != vault.owner() || book.owner() != vault.owner()) revert InvalidSetting();
        VM.startBroadcast(ownerKey);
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

        uint256 deployerKey = VM.envUint("DEPLOYER_PRIVATE_KEY");
        address owner = vault.owner();
        if (VM.addr(deployerKey) == owner) revert InvalidSetting();
        VM.startBroadcast(deployerKey);
        token.transferFrom(owner, SIMILAR, 0);
        VM.stopBroadcast();
    }
}
