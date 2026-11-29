// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {AddressBook} from "../src/AddressBook.sol";
import {PoisonGuardReactive} from "../src/PoisonGuardReactive.sol";
import {PoisonGuardVault} from "../src/PoisonGuardVault.sol";
import {DemoToken, PrepareDemo, TriggerDemo, TestnetDeployment} from "../script/Demo.s.sol";
import {MockProxy, MockSystem} from "./support/Transport.sol";

contract DeploymentTest is Test {
    address private constant SYSTEM = 0x8888888888888888888888888888888888888888;
    uint256 private constant DEPLOYER_KEY = 0xB0B;
    uint256 private constant OWNER_KEY = 0xA11CE;
    address private constant KNOWN = address(bytes20(hex"123456000000000000000000000000000000aa55"));
    address private constant SIMILAR = address(bytes20(hex"127654000000000000000000000000000000bb55"));

    string[3] private keys = ["baseSepolia", "ethereumSepolia", "unichainSepolia"];
    PoisonGuardReactive.Origin[3] private origins;
    PoisonGuardVault[3] private vaults;
    MockProxy[3] private proxies;
    address private deployer;
    address private owner;
    MockSystem private system;
    PoisonGuardReactive private reactive;

    function setUp() public {
        deployer = vm.addr(DEPLOYER_KEY);
        owner = vm.addr(OWNER_KEY);
        vm.deal(deployer, 1 ether);
        vm.deal(owner, 1 ether);
        vm.etch(SYSTEM, address(new MockSystem()).code);
        system = MockSystem(payable(SYSTEM));

        string memory config = vm.readFile("config/chains.json");
        for (uint256 i; i < keys.length; ++i) {
            string memory path = string.concat(".destinations.", keys[i]);
            uint64 chain = uint64(vm.parseJsonUint(config, string.concat(path, ".chainId")));
            vm.chainId(chain);
            address proxy = vm.parseJsonAddress(config, string.concat(path, ".callbackProxy"));
            vm.etch(proxy, address(new MockProxy()).code);
            proxies[i] = MockProxy(payable(proxy));
            origins[i] = PoisonGuardReactive.Origin(chain, address(new AddressBook(owner)), 10);
        }
        vm.chainId(5318007);
        vm.prank(deployer);
        reactive = new PoisonGuardReactive(owner, 2, 2, origins);
    }

    function testOmniDeploymentOrderAndDepositsOnAllFourChains() public {
        assertFalse(reactive.routesConfigured());
        assertEq(system.subscriptionCount(address(reactive)), 12);
        IReactive.LogRecord memory log;
        log.chainId = origins[0].chainId;
        log.contractAddress = origins[0].book;
        log.topic0 = uint256(keccak256("Trusted(address)"));
        log.topic1 = uint160(KNOWN);
        log.opCode = 2;
        system.dispatch(reactive, log);
        assertEq(reactive.trustVersion(), 0);

        address[3] memory destinations = _deployVaults();
        vm.chainId(5318007);
        vm.expectRevert(PoisonGuardReactive.OwnerOnly.selector);
        vm.prank(deployer);
        reactive.setVaults(destinations);
        address[3] memory invalid = [destinations[0], destinations[1], address(0)];
        vm.expectRevert(PoisonGuardReactive.InvalidConfiguration.selector);
        vm.prank(owner);
        reactive.setVaults(invalid);
        assertEq(system.subscriptionCount(address(reactive)), 12);
        vm.prank(owner);
        reactive.setVaults(destinations);
        assertTrue(reactive.routesConfigured());
        assertEq(system.subscriptionCount(address(reactive)), 18);
        vm.expectRevert(PoisonGuardReactive.InvalidConfiguration.selector);
        vm.prank(owner);
        reactive.setVaults(destinations);

        system.setDebt(address(reactive), 4);
        vm.deal(address(reactive), 13);
        assertEq(system.debt(address(reactive)), 4);
        assertEq(system.reserves(address(reactive)), 0);
        vm.prank(deployer);
        system.depositTo{value: 9}(address(reactive));
        assertEq(system.debt(address(reactive)), 0);
        assertEq(system.repaid(address(reactive)), 4);
        assertEq(system.reserves(address(reactive)), 5);
        assertEq(address(reactive).balance, 13);
        system.dispatch(reactive, log);
        assertTrue(reactive.isTrusted(KNOWN));

        for (uint256 i; i < destinations.length; ++i) {
            vm.chainId(origins[i].chainId);
            assertEq(vaults[i].owner(), owner);
            assertEq(vaults[i].callbackProxy(), address(proxies[i]));
            assertEq(vaults[i]._CALLBACK_SENDER(), address(reactive));
            assertEq(vaults[i].denialDelay(), 120);
            proxies[i].setDebt(destinations[i], 3);
            vm.prank(deployer);
            proxies[i].depositTo{value: 7}(destinations[i]);
            assertEq(proxies[i].debt(destinations[i]), 0);
            assertEq(proxies[i].repaid(destinations[i]), 3);
            assertEq(proxies[i].reserves(destinations[i]), 4);
            assertEq(destinations[i].balance, 0);
        }
    }

    function testDemoRequiresTwoByTwoAndMirroredTrustThenEmitsZeroTransfer() public {
        vm.setEnv("DEPLOYER_PRIVATE_KEY", vm.toString(DEPLOYER_KEY));
        vm.setEnv("OWNER_PRIVATE_KEY", vm.toString(OWNER_KEY));
        vm.setEnv("DEMO_BOOK_ADDRESS", vm.toString(origins[0].book));
        vm.chainId(origins[0].chainId);
        PrepareDemo prepare = new PrepareDemo();
        TriggerDemo trigger = new TriggerDemo();
        IPayable proxy = IPayable(payable(address(proxies[0])));
        PoisonGuardVault incompatible = new PoisonGuardVault(owner, proxy, address(reactive), 120, 4, 4);
        vm.setEnv("DEMO_VAULT_ADDRESS", vm.toString(address(incompatible)));
        vm.expectRevert(TestnetDeployment.InvalidSetting.selector);
        prepare.run();

        PoisonGuardVault vault = new PoisonGuardVault(owner, proxy, address(reactive), 120, 2, 2);
        vm.setEnv("DEMO_VAULT_ADDRESS", vm.toString(address(vault)));
        vm.recordLogs();
        DemoToken token = prepare.run();
        Vm.Log[] memory events = vm.getRecordedLogs();
        assertEq(events.length, 2);
        assertEq(events[1].emitter, origins[0].book);
        assertEq(events[1].topics[0], keccak256("Trusted(address)"));
        assertEq(events[1].topics[1], bytes32(uint256(uint160(KNOWN))));
        vm.setEnv("DEMO_TOKEN_ADDRESS", vm.toString(address(token)));

        vm.expectRevert(TestnetDeployment.InvalidSetting.selector);
        trigger.run();
        vm.prank(address(proxy));
        vault.syncTrust(address(reactive), KNOWN, true, 1);
        vm.setEnv("DEPLOYER_PRIVATE_KEY", vm.toString(OWNER_KEY));
        vm.expectRevert(TestnetDeployment.InvalidSetting.selector);
        trigger.run();
        vm.setEnv("DEPLOYER_PRIVATE_KEY", vm.toString(DEPLOYER_KEY));

        vm.recordLogs();
        trigger.run();
        events = vm.getRecordedLogs();
        assertEq(events.length, 1);
        assertEq(events[0].emitter, address(token));
        assertEq(events[0].topics[0], keccak256("Transfer(address,address,uint256)"));
        assertEq(events[0].topics[1], bytes32(uint256(uint160(owner))));
        assertEq(events[0].topics[2], bytes32(uint256(uint160(SIMILAR))));
        assertEq(abi.decode(events[0].data, (uint256)), 0);
        assertEq(token.balanceOf(SIMILAR), 0);
        assertEq(token.balanceOf(address(vault)), 100);
        assertEq(token.allowance(owner, deployer), 0);
    }

    function _deployVaults() private returns (address[3] memory destinations) {
        for (uint256 i; i < destinations.length; ++i) {
            vm.chainId(origins[i].chainId);
            vm.prank(deployer);
            vaults[i] =
                new PoisonGuardVault(owner, IPayable(payable(address(proxies[i]))), address(reactive), 120, 2, 2);
            destinations[i] = address(vaults[i]);
        }
    }
}
