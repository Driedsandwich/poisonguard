// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

library AddressSet {
    struct Set {
        address[] entries;
        mapping(address => uint256) indexPlusOne;
    }

    function contains(Set storage set, address account) internal view returns (bool) {
        return set.indexPlusOne[account] != 0;
    }

    function add(Set storage set, address account) internal {
        if (contains(set, account)) return;
        set.entries.push(account);
        set.indexPlusOne[account] = set.entries.length;
    }

    function remove(Set storage set, address account) internal {
        uint256 position = set.indexPlusOne[account];
        if (position == 0) return;

        uint256 last = set.entries.length;
        if (position != last) {
            address moved = set.entries[last - 1];
            set.entries[position - 1] = moved;
            set.indexPlusOne[moved] = position;
        }
        set.entries.pop();
        delete set.indexPlusOne[account];
    }

    function page(Set storage set, uint256 start, uint256 limit) internal view returns (address[] memory result) {
        uint256 length = set.entries.length;
        if (start >= length) return new address[](0);

        uint256 size = length - start;
        if (limit < size) size = limit;
        if (size > 64) size = 64;

        result = new address[](size);
        for (uint256 i; i < size; ++i) {
            result[i] = set.entries[start + i];
        }
    }
}
