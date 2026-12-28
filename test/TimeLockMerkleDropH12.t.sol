// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH12} from "../src/TimeLockMerkleDropH12.sol";

contract ReenteringOwner {
    bytes4 public nestedError;

    receive() external payable {
        try TimeLockMerkleDropH12(payable(msg.sender)).sweepAfterExpiry(payable(this)) {}
        catch (bytes memory reason) {
            nestedError = bytes4(reason);
        }
    }
}

contract TimeLockMerkleDropH12Test is Test {
    uint64 private constant OPEN = 1_798_693_200;
    uint64 private constant CLOSE = 1_798_779_600;
    bytes32 private constant ROOT = 0x5d8f7097e33001feaf93a78fb4b128e1ef8ae1e1dbe6a888103edf38e09b4394;
    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    /// @dev The deployment under test, carrying the root from the brief. No leaf of that tree is known here.
    TimeLockMerkleDropH12 private drop;
    /// @dev The same compiled runtime with only the 32-byte root replaced by the root of the four-leaf
    /// tree built in setUp, so that claims can be exercised with a real, nonempty proof.
    TimeLockMerkleDropH12 private mirror;
    address payable private recipient;

    bytes32[4] private leaves;
    bytes32 private node01;
    bytes32 private node23;
    bytes32 private treeRoot;

    function setUp() public {
        drop = new TimeLockMerkleDropH12();
        recipient = payable(makeAddr("recipient"));

        for (uint256 i; i < 4; ++i) {
            leaves[i] = keccak256(bytes.concat(keccak256(abi.encode(i, address(uint160(0xA11CE + i))))));
        }
        node01 = _hashPair(leaves[0], leaves[1]);
        node23 = _hashPair(leaves[2], leaves[3]);
        treeRoot = _hashPair(node01, node23);
        mirror = _deployWithRoot(treeRoot);
    }

    function testMirrorIsTheShippedRuntimeWithOnlyTheRootReplaced() public view {
        bytes memory shipped = address(drop).code;
        bytes memory patched = address(mirror).code;
        assertEq(patched.length, shipped.length);
        uint256 roots;
        uint256 i;
        while (i < shipped.length) {
            if (i + 32 <= shipped.length && _wordAt(shipped, i) == ROOT) {
                assertEq(_wordAt(patched, i), treeRoot);
                ++roots;
                i += 32;
            } else {
                assertEq(patched[i], shipped[i]);
                ++i;
            }
        }
        assertGt(roots, 0);
        assertEq(mirror.MERKLE_ROOT(), treeRoot);
        assertEq(mirror.owner(), OWNER);
        assertEq(mirror.UNLOCK_AT(), OPEN);
        assertEq(mirror.EXPIRES_AT(), CLOSE);
        assertEq(mirror.DROP_HOUR(), 12);
        for (uint256 j; j < 4; ++j) {
            assertTrue(mirror.verifyLeaf(leaves[j], _proof(j)));
            assertFalse(drop.verifyLeaf(leaves[j], _proof(j)));
            assertFalse(mirror.verifyLeaf(leaves[j], _proof(j ^ 1)));
        }
        assertFalse(mirror.verifyLeaf(ROOT, new bytes32[](0)));
    }

    function testDeploymentParameters() public view {
        assertEq(drop.symbol(), "TLMD12");
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.DROP_HOUR(), 12);
        assertEq(drop.UNLOCK_AT(), OPEN);
        assertEq(drop.EXPIRES_AT(), CLOSE);
        assertEq(drop.EXPIRES_AT() - drop.UNLOCK_AT(), 1 days);
        assertEq(drop.MERKLE_ROOT(), ROOT);
        assertEq(drop.owner(), OWNER);
        assertNotEq(drop.owner(), address(this));
        _assertUnused(drop, 0);
    }

    function testDeploymentAtBothBoundariesAndAfterExpiry() public {
        uint256[4] memory times = [uint256(OPEN - 1), OPEN, CLOSE, type(uint256).max];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            TimeLockMerkleDropH12 deployed = new TimeLockMerkleDropH12{salt: bytes32(i)}();
            assertEq(deployed.owner(), OWNER);
            assertEq(deployed.isWindowOpen(), times[i] == OPEN);
        }
    }

    function testOneSecondBeforeUnlockRejectsEvenValidProof() public {
        vm.warp(OPEN - 1);
        assertFalse(mirror.isWindowOpen());
        assertTrue(mirror.verifyLeaf(leaves[0], _proof(0)));
        vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        mirror.claim(7, leaves[0], _proof(0));
        vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        mirror.claim(7, bytes32(0), new bytes32[](0));
        _assertUnused(mirror, 7);

        // The shipped root reports the lock ahead of any proof defect.
        assertFalse(drop.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        drop.claim(7, ROOT, new bytes32[](0));
        vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        drop.claim(7, leaves[0], _proof(0));
        _assertUnused(drop, 7);
    }

    function testEveryLeafClaimsWithItsOwnProofAtUnlock() public {
        vm.warp(OPEN);
        for (uint256 i; i < 4; ++i) {
            address account = address(uint160(0xA11CE + i));
            vm.expectEmit(true, true, true, true, address(mirror));
            emit TimeLockMerkleDropH12.DropClaimed(12, i, account, leaves[i], OPEN);
            vm.prank(account);
            mirror.claim(i, leaves[i], _proof(i));
            _assertRecord(mirror, i, account, leaves[i], OPEN);
        }
        _assertUnused(mirror, 4);
    }

    function testFuzzPublicRootWithEmptyProofNeverClaims(uint256 index, address caller, uint64 offset) public {
        vm.warp(OPEN + (offset % 1 days));
        // The view still reports the vacuous match. Only claim refuses it.
        assertTrue(drop.verifyLeaf(ROOT, new bytes32[](0)));
        assertTrue(mirror.verifyLeaf(treeRoot, new bytes32[](0)));
        vm.startPrank(caller);
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        drop.claim(index, ROOT, new bytes32[](0));
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        mirror.claim(index, treeRoot, new bytes32[](0));
        vm.stopPrank();
        _assertUnused(drop, index);
        _assertUnused(mirror, index);
    }

    function testFuzzArbitraryProofNeverClaimsShippedRoot(uint256 index, bytes32 leaf, bytes32[] calldata proof)
        public
    {
        vm.warp(OPEN);
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        drop.claim(index, leaf, proof);
        _assertUnused(drop, index);
    }

    function testClaimAtUnlockEmitsRecordAndLeavesEthUntouched() public {
        _fund(mirror, 1 ether);
        vm.warp(OPEN);
        assertTrue(mirror.isWindowOpen());
        vm.expectEmit(true, true, true, true, address(mirror));
        emit TimeLockMerkleDropH12.DropClaimed(12, 0, recipient, leaves[0], OPEN);
        vm.prank(recipient);
        mirror.claim(0, leaves[0], _proof(0));
        _assertRecord(mirror, 0, recipient, leaves[0], OPEN);
        assertEq(address(mirror).balance, 1 ether);
        assertEq(recipient.balance, 0);
        assertEq(mirror.totalSupply(), 0);
    }

    function testClaimRejectsAttachedEth() public {
        vm.warp(OPEN);
        vm.deal(address(this), 1 ether);
        (bool accepted,) =
            address(mirror).call{value: 1 ether}(abi.encodeCall(mirror.claim, (12, leaves[0], _proof(0))));
        assertFalse(accepted);
        assertEq(address(mirror).balance, 0);
        _assertUnused(mirror, 12);
        mirror.claim(12, leaves[0], _proof(0));
        _assertRecord(mirror, 12, address(this), leaves[0], OPEN);
    }

    function testLastSecondClaimAndExpiryTakesPrecedenceOverDuplicateAndProof() public {
        vm.warp(CLOSE - 1);
        assertTrue(mirror.isWindowOpen());
        mirror.claim(255, leaves[3], _proof(3));
        _assertRecord(mirror, 255, address(this), leaves[3], CLOSE - 1);

        vm.warp(CLOSE);
        assertFalse(mirror.isWindowOpen());
        assertTrue(mirror.verifyLeaf(leaves[2], _proof(2)));
        vm.expectRevert(TimeLockMerkleDropH12.DropExpired.selector);
        mirror.claim(256, leaves[2], _proof(2));
        vm.expectRevert(TimeLockMerkleDropH12.DropExpired.selector);
        mirror.claim(255, bytes32(0), new bytes32[](0));
        _assertUnused(mirror, 256);
        _assertRecord(mirror, 255, address(this), leaves[3], CLOSE - 1);

        assertFalse(drop.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH12.DropExpired.selector);
        drop.claim(256, ROOT, new bytes32[](0));
        _assertUnused(drop, 256);
    }

    function testDuplicateCannotReplaceRecordEvenWithAnotherCallerOrBadProof() public {
        vm.warp(OPEN);
        mirror.claim(12, leaves[0], _proof(0));
        vm.expectRevert(TimeLockMerkleDropH12.AlreadyClaimed.selector);
        mirror.claim(12, leaves[0], _proof(0));
        vm.warp(OPEN + 1);
        vm.startPrank(recipient);
        vm.expectRevert(TimeLockMerkleDropH12.AlreadyClaimed.selector);
        mirror.claim(12, leaves[0], _proof(0));
        vm.expectRevert(TimeLockMerkleDropH12.AlreadyClaimed.selector);
        mirror.claim(12, leaves[1], _proof(1));
        vm.expectRevert(TimeLockMerkleDropH12.AlreadyClaimed.selector);
        mirror.claim(12, bytes32(0), new bytes32[](0));
        vm.stopPrank();
        _assertRecord(mirror, 12, address(this), leaves[0], OPEN);
    }

    function testExtraSiblingInvalidatesRootAndDoesNotConsumeIndex() public {
        vm.warp(OPEN);
        bytes32[] memory proof = new bytes32[](1);
        proof[0] = keccak256("unexpected sibling");
        assertFalse(drop.verifyLeaf(ROOT, proof));
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        drop.claim(7, ROOT, proof);
        _assertUnused(drop, 7);
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        mirror.claim(7, treeRoot, proof);
        _assertUnused(mirror, 7);
    }

    function testWrongTruncatedOrExtendedProofDoesNotConsumeIndex() public {
        vm.warp(OPEN);
        // Another leaf's siblings.
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        mirror.claim(7, leaves[0], _proof(2));

        // One sibling short.
        bytes32[] memory short = new bytes32[](1);
        short[0] = leaves[1];
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        mirror.claim(7, leaves[0], short);

        // One sibling too many.
        bytes32[] memory long = new bytes32[](3);
        long[0] = leaves[1];
        long[1] = node23;
        long[2] = keccak256("unexpected sibling");
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        mirror.claim(7, leaves[0], long);

        _assertUnused(mirror, 7);
        mirror.claim(7, leaves[0], _proof(0));
        _assertRecord(mirror, 7, address(this), leaves[0], OPEN);
    }

    /// @dev Documented limit: the leaf encoding is not part of the brief, so a real proof binds neither
    /// the index nor the caller.
    function testKnownLimitRealProofIsReusableAcrossBitmapBoundary() public {
        vm.warp(OPEN);
        bytes32[] memory proof = _proof(0);
        mirror.claim(255, leaves[0], proof);
        _assertUnused(mirror, 254);
        _assertUnused(mirror, 256);
        vm.prank(recipient);
        mirror.claim(256, leaves[0], proof);
        mirror.claim(type(uint256).max, leaves[0], proof);
        _assertRecord(mirror, 255, address(this), leaves[0], OPEN);
        _assertRecord(mirror, 256, recipient, leaves[0], OPEN);
        _assertRecord(mirror, type(uint256).max, address(this), leaves[0], OPEN);
        _assertUnused(mirror, 257);
        _assertUnused(mirror, type(uint256).max - 1);
    }

    /// @dev Documented limit: an interior node with the rest of its path verifies like a leaf.
    function testKnownLimitInteriorNodeWithRemainingPathIsAccepted() public {
        vm.warp(OPEN);
        bytes32[] memory proof = new bytes32[](1);
        proof[0] = node23;
        assertTrue(mirror.verifyLeaf(node01, proof));
        vm.prank(recipient);
        mirror.claim(1, node01, proof);
        _assertRecord(mirror, 1, recipient, node01, OPEN);
    }

    function testFuzzWrongLeafNeverConsumesIndex(uint256 index, bytes32 leaf) public {
        vm.assume(leaf != leaves[0]);
        vm.warp(OPEN);
        assertEq(drop.verifyLeaf(leaf, new bytes32[](0)), leaf == ROOT);
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        drop.claim(index, leaf, new bytes32[](0));
        _assertUnused(drop, index);

        assertFalse(mirror.verifyLeaf(leaf, _proof(0)));
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        mirror.claim(index, leaf, _proof(0));
        _assertUnused(mirror, index);
    }

    function testFuzzIndependentBitsAndRecords(uint256 index, uint64 offset, address caller) public {
        vm.assume(caller != address(0));
        uint64 at = OPEN + (offset % 1 days);
        vm.warp(at);
        assertTrue(mirror.isWindowOpen());
        vm.prank(caller);
        mirror.claim(index, leaves[0], _proof(0));

        // Toggle one bit within the bucket, then one in the bucket number.
        uint256 sameWord = index ^ 1;
        uint256 otherWord = index ^ 256;
        _assertUnused(mirror, sameWord);
        _assertUnused(mirror, otherWord);
        mirror.claim(sameWord, leaves[1], _proof(1));
        mirror.claim(otherWord, leaves[2], _proof(2));
        _assertRecord(mirror, index, caller, leaves[0], at);
        _assertRecord(mirror, sameWord, address(this), leaves[1], at);
        _assertRecord(mirror, otherWord, address(this), leaves[2], at);
        vm.expectRevert(TimeLockMerkleDropH12.AlreadyClaimed.selector);
        mirror.claim(index, leaves[0], _proof(0));
        // The shipped deployment shares no state with the copy.
        _assertUnused(drop, index);
    }

    function testSweepOnlyOwnerAndOnlyFromExpiry() public {
        _fund(drop, 2 ether);
        vm.warp(CLOSE - 1);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH12.NotExpired.selector);
        drop.sweepAfterExpiry(recipient);

        vm.warp(CLOSE);
        vm.expectRevert(TimeLockMerkleDropH12.NotOwner.selector);
        drop.sweepAfterExpiry(recipient);
        assertEq(address(drop).balance, 2 ether);
        assertEq(recipient.balance, 0);

        vm.expectEmit(true, false, false, true, address(drop));
        emit TimeLockMerkleDropH12.Swept(recipient, 2 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(address(drop).balance, 0);
        assertEq(recipient.balance, 2 ether);
    }

    function testFuzzClaimAndSweepWindowsNeverOverlap(uint64 offset) public {
        // Cover the full day before, during and after the window.
        uint64 at = OPEN - 1 days + (offset % 3 days);
        vm.warp(at);
        _fund(mirror, 1 ether);
        bool canClaim = at >= OPEN && at < CLOSE;
        assertEq(mirror.isWindowOpen(), canClaim);
        assertEq(drop.isWindowOpen(), canClaim);
        if (at < OPEN) vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        if (at >= CLOSE) vm.expectRevert(TimeLockMerkleDropH12.DropExpired.selector);
        mirror.claim(12, leaves[0], _proof(0));
        assertEq(mirror.isClaimed(12), canClaim);

        vm.prank(OWNER);
        if (at < CLOSE) vm.expectRevert(TimeLockMerkleDropH12.NotExpired.selector);
        mirror.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, at < CLOSE ? 0 : 1 ether);
        assertEq(address(mirror).balance + recipient.balance, 1 ether);
    }

    function testSweepFailurePreservesBalanceForRetry() public {
        _fund(drop, 1 ether);
        vm.warp(CLOSE);
        vm.startPrank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH12.InvalidRecipient.selector);
        drop.sweepAfterExpiry(payable(address(0)));
        vm.expectRevert(TimeLockMerkleDropH12.InvalidRecipient.selector);
        drop.sweepAfterExpiry(payable(address(drop)));
        // The test contract has no payable receive or fallback function.
        vm.expectRevert(TimeLockMerkleDropH12.SweepFailed.selector);
        drop.sweepAfterExpiry(payable(address(this)));
        assertEq(address(drop).balance, 1 ether);
        drop.sweepAfterExpiry(recipient);
        vm.stopPrank();
        assertEq(address(drop).balance, 0);
        assertEq(recipient.balance, 1 ether);
    }

    function testSweepGuardRejectsEvenAuthorizedCallback() public {
        // Give the owner a callback so a nested call passes the caller check.
        vm.etch(OWNER, type(ReenteringOwner).runtimeCode);
        _fund(drop, 1 ether);
        vm.warp(CLOSE);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(OWNER));
        assertEq(ReenteringOwner(payable(OWNER)).nestedError(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(OWNER.balance, 1 ether);
        assertEq(address(drop).balance, 0);
    }

    function testFuzzLaterDepositsCanBeSweptAgain(uint96 amount) public {
        vm.warp(CLOSE + 1);
        _fund(drop, 1 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(address(this))); // No balance, so no callback.
        _fund(drop, amount);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, 1 ether + uint256(amount));
        assertEq(address(drop).balance, 0);
    }

    function _assertUnused(TimeLockMerkleDropH12 target, uint256 index) private view {
        assertFalse(target.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = target.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
    }

    function _assertRecord(
        TimeLockMerkleDropH12 target,
        uint256 index,
        address expectedClaimant,
        bytes32 expectedLeaf,
        uint64 expectedTime
    ) private view {
        assertTrue(target.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = target.claimRecord(index);
        assertEq(claimant, expectedClaimant);
        assertEq(leaf, expectedLeaf);
        assertEq(claimedAt, expectedTime);
    }

    function _fund(TimeLockMerkleDropH12 target, uint256 amount) private {
        vm.deal(address(this), amount);
        (bool ok,) = address(target).call{value: amount}("");
        assertTrue(ok);
    }

    /// @dev Sibling of the leaf first, then the other half of the tree.
    function _proof(uint256 i) private view returns (bytes32[] memory proof) {
        proof = new bytes32[](2);
        proof[0] = leaves[i ^ 1];
        proof[1] = i < 2 ? node23 : node01;
    }

    /// @dev Sorted pair, as OpenZeppelin MerkleProof hashes it.
    function _hashPair(bytes32 a, bytes32 b) private pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    function _wordAt(bytes memory code, uint256 offset) private pure returns (bytes32 word) {
        assembly ("memory-safe") {
            word := mload(add(add(code, 32), offset))
        }
    }

    /// @dev Deploys the contract normally, then swaps each embedded copy of the brief's root for newRoot.
    /// The constructor's storage is kept and nothing else in the runtime changes.
    function _deployWithRoot(bytes32 newRoot) private returns (TimeLockMerkleDropH12 copy) {
        copy = new TimeLockMerkleDropH12();
        bytes memory code = address(copy).code;
        uint256 replaced;
        uint256 i;
        while (i + 32 <= code.length) {
            if (_wordAt(code, i) == ROOT) {
                assembly ("memory-safe") {
                    mstore(add(add(code, 32), i), newRoot)
                }
                ++replaced;
                i += 32;
            } else {
                ++i;
            }
        }
        assertGt(replaced, 0);
        vm.etch(address(copy), code);
        assertEq(copy.MERKLE_ROOT(), newRoot);
    }
}
