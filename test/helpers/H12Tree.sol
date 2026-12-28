// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {TimeLockMerkleDropH12} from "src/TimeLockMerkleDropH12.sol";

/// @dev No leaf of the shipped root's tree is public, so accepted claims need a root built here.
/// `deployWithRoot` runs the real constructor and then replaces only the 32-byte root inside the
/// resulting runtime. Storage, including the reentrancy guard, is what the constructor left.
///
/// The three-leaf tree is deliberately uneven, so valid proofs of one and of two siblings exist:
///
///          root
///         /    \
///     node01   leaf 2
///     /    \
/// leaf 0  leaf 1
library H12Tree {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    bytes32 internal constant SHIPPED_ROOT = 0x5d8f7097e33001feaf93a78fb4b128e1ef8ae1e1dbe6a888103edf38e09b4394;
    uint256 internal constant LEAVES = 3;

    function leaf(uint256 i) internal pure returns (bytes32) {
        require(i < LEAVES, "no such leaf");
        return keccak256(bytes.concat(keccak256(abi.encode("H12 test leaf", i))));
    }

    function node01() internal pure returns (bytes32) {
        return hashPair(leaf(0), leaf(1));
    }

    function root() internal pure returns (bytes32) {
        return hashPair(node01(), leaf(2));
    }

    function proof(uint256 i) internal pure returns (bytes32[] memory siblings) {
        if (i == 2) {
            siblings = new bytes32[](1);
            siblings[0] = node01();
        } else {
            siblings = new bytes32[](2);
            siblings[0] = leaf(i ^ 1);
            siblings[1] = leaf(2);
        }
    }

    /// @dev Written out from the definition of a sorted pair, without the library under test.
    function hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return uint256(a) < uint256(b) ? keccak256(bytes.concat(a, b)) : keccak256(bytes.concat(b, a));
    }

    function deploy() internal returns (TimeLockMerkleDropH12) {
        return deployWithRoot(root());
    }

    function deployWithRoot(bytes32 newRoot) internal returns (TimeLockMerkleDropH12 patched) {
        patched = new TimeLockMerkleDropH12();
        bytes memory code = address(patched).code;
        uint256 replaced;
        for (uint256 i; i + 32 <= code.length; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(code, 32), i))
            }
            if (word != SHIPPED_ROOT) continue;
            assembly ("memory-safe") {
                mstore(add(add(code, 32), i), newRoot)
            }
            ++replaced;
        }
        require(replaced != 0, "root not found in runtime");
        VM.etch(address(patched), code);
        require(patched.MERKLE_ROOT() == newRoot, "root not replaced");
    }
}
