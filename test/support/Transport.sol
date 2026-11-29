// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IReactive} from "reactive-lib/interfaces/IReactive.sol";
import {IPayer} from "reactive-lib/interfaces/IPayer.sol";

abstract contract MockBilling {
    error OutstandingDebt(address beneficiary);

    mapping(address => uint256) public debt;
    mapping(address => uint256) public repaid;

    function setDebt(address beneficiary, uint256 amount) external {
        debt[beneficiary] = amount;
    }

    function _acceptPayment() internal {
        debt[msg.sender] -= msg.value;
        repaid[msg.sender] += msg.value;
    }

    function _requirePaid(address beneficiary) internal view {
        if (debt[beneficiary] != 0) revert OutstandingDebt(beneficiary);
    }
}

contract MockService is MockBilling {
    struct Subscription {
        uint256 chainId;
        address emitter;
        uint256 topic0;
        uint256 topic1;
        uint256 topic2;
        uint256 topic3;
    }

    mapping(address => Subscription[]) public subscriptions;

    function subscribe(uint256 chainId, address emitter, uint256 topic0, uint256 t1, uint256 t2, uint256 t3) external {
        subscriptions[msg.sender].push(Subscription(chainId, emitter, topic0, t1, t2, t3));
    }

    function subscriptionCount(address account) external view returns (uint256) {
        return subscriptions[account].length;
    }

    function dispatch(address subscriber, IReactive reactive, IReactive.LogRecord calldata log) external {
        _requirePaid(subscriber);
        reactive.react(log);
    }

    receive() external payable {
        _acceptPayment();
    }
}

contract MockProxy is MockBilling {
    error CallbackBudgetExhausted();

    uint64 public constant DEFAULT_OVERHEAD = 50_000;
    uint256 public constant CALLBACK_FEE = 1;
    uint64 private overheadOverride;

    function setOverhead(uint64 overhead) external {
        overheadOverride = overhead;
    }

    function deliver(address target, uint64 gasLimit, bytes memory payload, address deployer) external {
        _requirePaid(target);
        uint64 overhead = overheadOverride == 0 ? DEFAULT_OVERHEAD : overheadOverride;
        if (gasLimit <= overhead) revert CallbackBudgetExhausted();
        require(payload.length >= 36, "callback first argument");
        assembly ("memory-safe") {
            mstore(add(payload, 36), deployer)
        }
        (bool success, bytes memory result) = target.call{gas: gasLimit - overhead}(payload);
        if (!success) {
            assembly ("memory-safe") {
                revert(add(result, 32), mload(result))
            }
        }

        // A fixed test fee exercises pay() and debt without assuming a live gas price.
        debt[target] = CALLBACK_FEE;
        try IPayer(payable(target)).pay(CALLBACK_FEE) {} catch {}
    }

    receive() external payable {
        _acceptPayment();
    }
}

contract FixtureToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    event Transfer(address indexed from, address indexed to, uint256 amount);

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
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

contract FalseReturnToken {
    bool public called;

    function transfer(address, uint256) external returns (bool) {
        called = true;
        return false;
    }
}
