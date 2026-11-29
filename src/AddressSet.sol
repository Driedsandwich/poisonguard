// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

library AddressSet {
    uint256 internal constant MAX_TRUSTED = 64;

    struct Set {
        address[] entries;
        mapping(address => uint256) indexPlusOne;
    }

    function contains(Set storage set, address account) internal view returns (bool) {
        return set.indexPlusOne[account] != 0;
    }

    function similarityMask(uint8 prefix, uint8 suffix) internal pure returns (uint160) {
        uint256 leading = uint256(type(uint160).max) << (160 - 4 * uint256(prefix));
        uint256 trailing = (uint256(1) << (4 * uint256(suffix))) - 1;
        // Keep only the address-width portion of the shifted leading mask.
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint160(leading | trailing);
    }

    function findSimilar(Set storage set, address recipient, uint160 mask) internal view returns (address) {
        uint160 masked = uint160(recipient) & mask;
        uint256 size = set.entries.length;
        for (uint256 i; i < size; ++i) {
            address candidate = set.entries[i];
            if (uint160(candidate) & mask == masked) return candidate;
        }
        return address(0);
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
        if (size > MAX_TRUSTED) size = MAX_TRUSTED;

        result = new address[](size);
        for (uint256 i; i < size; ++i) {
            result[i] = set.entries[start + i];
        }
    }
}
