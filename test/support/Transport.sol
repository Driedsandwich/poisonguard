// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {IPayer} from "@reactive/src/interfaces/IPayer.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";

abstract contract MockBilling {
    error OutstandingDebt(address beneficiary);

    mapping(address => uint256) public debt;
    mapping(address => uint256) public repaid;
    mapping(address => uint256) public reserves;

    function setDebt(address beneficiary, uint256 amount) external {
        debt[beneficiary] = amount;
    }

    function depositTo(address beneficiary) external payable {
        uint256 paid = _repay(beneficiary, msg.value);
        reserves[beneficiary] += msg.value - paid;
    }

    function _repay(address beneficiary, uint256 available) internal returns (uint256 paid) {
        uint256 owed = debt[beneficiary];
        paid = available < owed ? available : owed;
        debt[beneficiary] -= paid;
        repaid[beneficiary] += paid;
    }

    function _requirePaid(address beneficiary) internal view {
        if (debt[beneficiary] != 0) revert OutstandingDebt(beneficiary);
    }
}

contract MockSystem is MockBilling {
    event CallbackRequest(
        address indexed requester, uint256 indexed chainId, address indexed recipient, uint64 gasLimit, bytes payload
    );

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

    function unsubscribe(uint256 chainId, address emitter, uint256 topic0, uint256 t1, uint256 t2, uint256 t3)
        external
    {
        Subscription[] storage filters = subscriptions[msg.sender];
        for (uint256 i; i < filters.length; ++i) {
            Subscription storage filter = filters[i];
            if (
                filter.chainId == chainId && filter.emitter == emitter && filter.topic0 == topic0 && filter.topic1 == t1
                    && filter.topic2 == t2 && filter.topic3 == t3
            ) {
                filters[i] = filters[filters.length - 1];
                filters.pop();
                return;
            }
        }
    }

    function subscriptionCount(address account) external view returns (uint256) {
        return subscriptions[account].length;
    }

    function dispatch(IReactive reactive, IReactive.LogRecord calldata log) external {
        _requirePaid(address(reactive));
        reactive.react(log);
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 calldata config) external {
        emit CallbackRequest(msg.sender, config.chainId, config.recipient, config.gasLimit, config.payload);
    }

    receive() external payable {
        _repay(msg.sender, msg.value);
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

    function deliver(address target, uint64 gasLimit, bytes memory payload, address reactive) external {
        _requirePaid(target);
        uint64 overhead = overheadOverride == 0 ? DEFAULT_OVERHEAD : overheadOverride;
        if (gasLimit <= overhead) revert CallbackBudgetExhausted();
        require(payload.length >= 36, "callback first argument");
        assembly ("memory-safe") {
            mstore(add(payload, 36), and(reactive, 0xffffffffffffffffffffffffffffffffffffffff))
        }
        (bool success, bytes memory result) = target.call{gas: gasLimit - overhead}(payload);
        if (!success) {
            assembly ("memory-safe") {
                revert(add(result, 32), mload(result))
            }
        }

        // A fixed test fee exercises pay() and debt without assuming a live gas price.
        debt[target] = CALLBACK_FEE;
        try IPayer(payable(target)).pay(CALLBACK_FEE) {}
        catch {
            reserves[target] -= _repay(target, reserves[target]);
        }
    }

    receive() external payable {
        _repay(msg.sender, msg.value);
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
