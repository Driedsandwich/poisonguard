// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IPayable} from "reactive-lib/interfaces/IPayable.sol";
import {PoisonGuardVault} from "../src/PoisonGuardVault.sol";
import {TestnetDeployment} from "./Deploy.s.sol";

interface IBillable {
    function coverDebt() external;
}

contract FundAndCoverDebt is TestnetDeployment {
    error FundingFailed();
    error MissingTarget(address target);

    function run() external {
        string memory config = VM.readFile("config/chains.json");
        (address target, address vendor, uint256 topUp) = _billingTarget(config);
        if (target.code.length == 0) revert MissingTarget(target);
        if (vendor.code.length == 0) revert MissingTarget(vendor);

        VM.startBroadcast(VM.envUint("DEPLOYER_PRIVATE_KEY"));
        if (topUp != 0) {
            (bool ok,) = payable(target).call{value: topUp}("");
            if (!ok) revert FundingFailed();
        }
        if (IPayable(payable(vendor)).debt(target) != 0) IBillable(target).coverDebt();
        VM.stopBroadcast();
    }

    function _billingTarget(string memory config) private view returns (address, address, uint256) {
        if (block.chainid == VM.parseJsonUint(config, ".reactive.chainId")) {
            return (
                VM.envAddress("REACTIVE_ADDRESS"),
                0x0000000000000000000000000000000000fffFfF,
                VM.envOr("REACTIVE_TOPUP", uint256(0))
            );
        }

        string memory key = _chainKey(config);
        string memory envPrefix = _vaultEnvPrefix(key);
        address vault = VM.envAddress(string.concat(envPrefix, "_VAULT_ADDRESS"));
        address vendor = VM.parseJsonAddress(config, string.concat(".destinations.", key, ".callbackProxy"));
        if (vault.code.length == 0) revert MissingTarget(vault);
        if (PoisonGuardVault(payable(vault)).callbackProxy() != vendor) revert InvalidSetting();
        return (vault, vendor, VM.envOr("VAULT_TOPUP", uint256(0)));
    }

    function _vaultEnvPrefix(string memory key) private pure returns (string memory) {
        bytes32 id = keccak256(bytes(key));
        if (id == keccak256("baseSepolia")) return "BASE";
        if (id == keccak256("ethereumSepolia")) return "ETHEREUM";
        return "UNICHAIN";
    }
}
