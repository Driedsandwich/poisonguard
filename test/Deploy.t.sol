// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {AddressBook} from "../src/AddressBook.sol";
import {PoisonGuardReactive} from "../src/PoisonGuardReactive.sol";
import {PoisonGuardVault} from "../src/PoisonGuardVault.sol";
import {FundAndCoverDebt} from "../script/Billing.s.sol";
import {DemoToken, PrepareDemo, TriggerDemo} from "../script/Demo.s.sol";
import {DeployEndpoints, DeployReactive, TestnetDeployment} from "../script/Deploy.s.sol";
import {MockProxy, MockService} from "./support/Transport.sol";

contract DeploymentScriptsTest is Test {
    address private constant SERVICE = 0x0000000000000000000000000000000000fffFfF;
    uint256 private constant DEPLOYER_KEY = 0xB0B;
    uint256 private constant OWNER_KEY = 0xA11CE;
    address private constant KNOWN = address(bytes20(hex"123456000000000000000000000000000000aa55"));
    address private constant SIMILAR = address(bytes20(hex"127654000000000000000000000000000000bb55"));

    uint256[3] private chains = [uint256(84532), 11155111, 1301];
    string[3] private keys = ["baseSepolia", "ethereumSepolia", "unichainSepolia"];
    string[3] private prefixes = ["BASE", "ETHEREUM", "UNICHAIN"];
    address private deployer;
    address private owner;
    DeployEndpoints private endpoints;

    function setUp() public {
        deployer = vm.addr(DEPLOYER_KEY);
        owner = vm.addr(OWNER_KEY);
        vm.deal(deployer, 1 ether);
        vm.deal(owner, 1 ether);
        vm.setEnv("DEPLOYER_PRIVATE_KEY", vm.toString(DEPLOYER_KEY));
        vm.setEnv("OWNER_PRIVATE_KEY", vm.toString(OWNER_KEY));
        vm.setEnv("OWNER_ADDRESS", vm.toString(owner));
        vm.setEnv("PREFIX_DIGITS", "2");
        vm.setEnv("SUFFIX_DIGITS", "2");
        vm.setEnv("DENIAL_DELAY_SECONDS", "120");
        vm.setEnv("VAULT_INITIAL_FUNDING", "11");
        vm.setEnv("REACTIVE_INITIAL_FUNDING", "13");
        vm.setEnv("VAULT_TOPUP", "7");
        vm.setEnv("REACTIVE_TOPUP", "9");
        endpoints = new DeployEndpoints();
    }

    function testDeployBillingAndDemoScripts() public {
        // Script environment variables are process-wide. Exercise both paths in one test.
        _deployAndRunBillingOnAllFourChains();
        _demoRequiresTwoByTwoAndMirroredTrustThenEmitsZeroTransfer();
    }

    function _deployAndRunBillingOnAllFourChains() private {
        FundAndCoverDebt billing = new FundAndCoverDebt();
        for (uint256 i; i < chains.length; ++i) {
            (AddressBook book, PoisonGuardVault vault, MockProxy proxy) = _deployEndpoint(i);
            vm.setEnv(string.concat(prefixes[i], "_BOOK_ADDRESS"), vm.toString(address(book)));
            vm.setEnv(string.concat(prefixes[i], "_VAULT_ADDRESS"), vm.toString(address(vault)));
            vm.setEnv(string.concat(prefixes[i], "_LEARN_ABOVE"), "10");
            assertEq(book.owner(), owner);
            assertEq(vault.owner(), owner);
            assertEq(vault.callbackProxy(), address(proxy));
            assertEq(vault.reactiveDeployer(), deployer);
            assertEq(vault.prefixDigits(), 2);
            assertEq(vault.suffixDigits(), 2);
            assertEq(vault.denialDelay(), 120);
            assertEq(address(vault).balance, 11);
            proxy.setDebt(address(vault), 3);
            billing.run();
            assertEq(proxy.debt(address(vault)), 0);
            assertEq(proxy.repaid(address(vault)), 3);
            assertEq(address(vault).balance, 15);
        }

        vm.chainId(5318007);
        vm.etch(SERVICE, address(new MockService()).code);
        MockService service = MockService(payable(SERVICE));
        PoisonGuardReactive reactive = (new DeployReactive()).run();
        assertEq(service.subscriptionCount(address(reactive)), 18);
        assertEq(reactive.owner(), owner);
        assertEq(reactive.prefixDigits(), 2);
        assertEq(reactive.suffixDigits(), 2);
        assertEq(address(reactive).balance, 13);
        vm.setEnv("REACTIVE_ADDRESS", vm.toString(address(reactive)));
        service.setDebt(address(reactive), 4);
        billing.run();
        assertEq(service.debt(address(reactive)), 0);
        assertEq(service.repaid(address(reactive)), 4);
        assertEq(address(reactive).balance, 18);
    }

    function _demoRequiresTwoByTwoAndMirroredTrustThenEmitsZeroTransfer() private {
        PrepareDemo prepare = new PrepareDemo();
        TriggerDemo trigger = new TriggerDemo();
        vm.setEnv("PREFIX_DIGITS", "4");
        (AddressBook book, PoisonGuardVault vault,) = _deployEndpoint(0);
        _demoAliases(book, vault);
        vm.expectRevert(TestnetDeployment.InvalidSetting.selector);
        prepare.run();

        vm.setEnv("PREFIX_DIGITS", "2");
        MockProxy proxy;
        (book, vault, proxy) = _deployEndpoint(0);
        _demoAliases(book, vault);
        vm.recordLogs();
        DemoToken token = prepare.run();
        Vm.Log[] memory events = vm.getRecordedLogs();
        assertEq(events.length, 2);
        assertEq(events[1].emitter, address(book));
        assertEq(events[1].topics[0], keccak256("Trusted(address)"));
        assertEq(events[1].topics[1], bytes32(uint256(uint160(KNOWN))));
        vm.setEnv("DEMO_TOKEN_ADDRESS", vm.toString(address(token)));

        vm.expectRevert(TestnetDeployment.InvalidSetting.selector);
        trigger.run();
        vm.prank(address(proxy));
        vault.syncTrust(deployer, KNOWN, true, 1);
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

    function _deployEndpoint(uint256 index)
        private
        returns (AddressBook book, PoisonGuardVault vault, MockProxy proxy)
    {
        vm.chainId(chains[index]);
        string memory config = vm.readFile("config/chains.json");
        address proxyAddress =
            vm.parseJsonAddress(config, string.concat(".destinations.", keys[index], ".callbackProxy"));
        vm.etch(proxyAddress, address(new MockProxy()).code);
        proxy = MockProxy(payable(proxyAddress));
        (book, vault) = endpoints.run();
    }

    function _demoAliases(AddressBook book, PoisonGuardVault vault) private {
        vm.setEnv("DEMO_BOOK_ADDRESS", vm.toString(address(book)));
        vm.setEnv("DEMO_VAULT_ADDRESS", vm.toString(address(vault)));
    }
}
