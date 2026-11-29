// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AddressBook} from "../src/AddressBook.sol";
import {PoisonGuardReactive} from "../src/PoisonGuardReactive.sol";
import {PoisonGuardVault} from "../src/PoisonGuardVault.sol";

interface VmDeploy {
    function envAddress(string calldata name) external view returns (address);
    function envUint(string calldata name) external view returns (uint256);
    function envOr(string calldata name, uint256 defaultValue) external view returns (uint256);
    function addr(uint256 privateKey) external pure returns (address);
    function readFile(string calldata path) external view returns (string memory);
    function parseJsonAddress(string calldata json, string calldata key) external pure returns (address);
    function parseJsonUint(string calldata json, string calldata key) external pure returns (uint256);
    function startBroadcast(uint256 privateKey) external;
    function stopBroadcast() external;
}

abstract contract TestnetDeployment {
    VmDeploy internal constant VM = VmDeploy(address(uint160(uint256(keccak256("hevm cheat code")))));

    error WrongChain(uint256 actual);
    error MissingSystemContract();
    error MissingCallbackProxy(address proxy);
    error InvalidSetting();

    function _chainKey(string memory config) internal view returns (string memory) {
        if (block.chainid == VM.parseJsonUint(config, ".destinations.baseSepolia.chainId")) return "baseSepolia";
        if (block.chainid == VM.parseJsonUint(config, ".destinations.ethereumSepolia.chainId")) {
            return "ethereumSepolia";
        }
        if (block.chainid == VM.parseJsonUint(config, ".destinations.unichainSepolia.chainId")) {
            return "unichainSepolia";
        }
        revert WrongChain(block.chainid);
    }

    function _digits() internal view returns (uint8 prefix, uint8 suffix) {
        uint256 p = VM.envOr("PREFIX_DIGITS", uint256(4));
        uint256 s = VM.envOr("SUFFIX_DIGITS", uint256(4));
        if (p == 0 || s == 0 || p >= 40 || s >= 40 || p + s >= 40) revert InvalidSetting();
        return (uint8(p), uint8(s));
    }
}

contract DeployEndpoints is TestnetDeployment {
    function run() external returns (AddressBook book, PoisonGuardVault vault) {
        string memory config = VM.readFile("config/chains.json");
        string memory key = _chainKey(config);
        address proxy = VM.parseJsonAddress(config, string.concat(".destinations.", key, ".callbackProxy"));
        if (proxy.code.length == 0) revert MissingCallbackProxy(proxy);

        (uint8 prefix, uint8 suffix) = _digits();
        uint256 delay = VM.envOr("DENIAL_DELAY_SECONDS", uint256(1 days));
        if (delay == 0 || delay > type(uint64).max - block.timestamp) revert InvalidSetting();
        address owner = VM.envAddress("OWNER_ADDRESS");
        uint256 initialFunding = VM.envOr("VAULT_INITIAL_FUNDING", uint256(0));

        VM.startBroadcast(VM.envUint("DEPLOYER_PRIVATE_KEY"));
        book = new AddressBook(owner);
        vault = new PoisonGuardVault{value: initialFunding}(owner, proxy, uint64(delay), prefix, suffix);
        VM.stopBroadcast();
    }
}

contract DeployReactive is TestnetDeployment {
    function run() external returns (PoisonGuardReactive reactive) {
        string memory config = VM.readFile("config/chains.json");
        if (block.chainid != VM.parseJsonUint(config, ".reactive.chainId")) revert WrongChain(block.chainid);
        if (address(0x0000000000000000000000000000000000fffFfF).code.length == 0) revert MissingSystemContract();

        (uint8 prefix, uint8 suffix) = _digits();
        PoisonGuardReactive.Route[3] memory routes = [
            _route(config, "baseSepolia", "BASE"),
            _route(config, "ethereumSepolia", "ETHEREUM"),
            _route(config, "unichainSepolia", "UNICHAIN")
        ];

        address owner = VM.envAddress("OWNER_ADDRESS");
        uint256 initialFunding = VM.envOr("REACTIVE_INITIAL_FUNDING", uint256(0));
        VM.startBroadcast(VM.envUint("DEPLOYER_PRIVATE_KEY"));
        reactive = new PoisonGuardReactive{value: initialFunding}(owner, prefix, suffix, routes);
        VM.stopBroadcast();
    }

    function _route(string memory config, string memory key, string memory envPrefix)
        private
        view
        returns (PoisonGuardReactive.Route memory)
    {
        return PoisonGuardReactive.Route(
            uint64(VM.parseJsonUint(config, string.concat(".destinations.", key, ".chainId"))),
            VM.envAddress(string.concat(envPrefix, "_BOOK_ADDRESS")),
            VM.envAddress(string.concat(envPrefix, "_VAULT_ADDRESS")),
            VM.envUint(string.concat(envPrefix, "_LEARN_ABOVE"))
        );
    }
}
