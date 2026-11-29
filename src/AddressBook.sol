// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

contract AddressBook {
    error OwnerOnly();
    error InvalidRecipient();

    event Trusted(address indexed recipient);
    event Untrusted(address indexed recipient);

    address public immutable owner;

    constructor(address owner_) {
        if (owner_ == address(0)) revert InvalidRecipient();
        owner = owner_;
    }

    function setTrusted(address recipient, bool trusted) external {
        if (msg.sender != owner) revert OwnerOnly();
        if (recipient == address(0) || recipient == owner) revert InvalidRecipient();
        if (trusted) emit Trusted(recipient);
        else emit Untrusted(recipient);
    }
}
