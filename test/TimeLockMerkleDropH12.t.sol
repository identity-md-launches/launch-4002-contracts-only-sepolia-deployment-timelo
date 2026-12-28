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

    TimeLockMerkleDropH12 private drop;
    address payable private recipient;

    function setUp() public {
        drop = new TimeLockMerkleDropH12();
        recipient = payable(makeAddr("recipient"));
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
        _assertUnused(0);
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
        assertFalse(drop.isWindowOpen());
        assertTrue(drop.verifyLeaf(ROOT, new bytes32[](0)));
        vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        drop.claim(7, ROOT, new bytes32[](0));
        vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        drop.claim(7, bytes32(0), new bytes32[](0));
        _assertUnused(7);
    }

    function testClaimAtUnlockEmitsRecordAndLeavesEthUntouched() public {
        _fund(1 ether);
        vm.warp(OPEN);
        assertTrue(drop.isWindowOpen());
        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH12.DropClaimed(12, 0, recipient, ROOT, OPEN);
        vm.prank(recipient);
        drop.claim(0, ROOT, new bytes32[](0));
        _assertRecord(0, recipient, OPEN);
        assertEq(address(drop).balance, 1 ether);
        assertEq(recipient.balance, 0);
        assertEq(drop.totalSupply(), 0);
    }

    function testClaimRejectsAttachedEth() public {
        vm.warp(OPEN);
        vm.deal(address(this), 1 ether);
        (bool accepted,) = address(drop).call{value: 1 ether}(abi.encodeCall(drop.claim, (12, ROOT, new bytes32[](0))));
        assertFalse(accepted);
        assertEq(address(drop).balance, 0);
        _assertUnused(12);
    }

    function testLastSecondClaimAndExpiryTakesPrecedenceOverDuplicateAndProof() public {
        vm.warp(CLOSE - 1);
        assertTrue(drop.isWindowOpen());
        drop.claim(255, ROOT, new bytes32[](0));
        _assertRecord(255, address(this), CLOSE - 1);

        vm.warp(CLOSE);
        assertFalse(drop.isWindowOpen());
        assertTrue(drop.verifyLeaf(ROOT, new bytes32[](0)));
        vm.expectRevert(TimeLockMerkleDropH12.DropExpired.selector);
        drop.claim(256, ROOT, new bytes32[](0));
        vm.expectRevert(TimeLockMerkleDropH12.DropExpired.selector);
        drop.claim(255, bytes32(0), new bytes32[](0));
        _assertUnused(256);
        _assertRecord(255, address(this), CLOSE - 1);
    }

    function testDuplicateCannotReplaceRecordEvenWithAnotherCallerOrBadProof() public {
        vm.warp(OPEN);
        drop.claim(12, ROOT, new bytes32[](0));
        vm.warp(OPEN + 1);
        vm.startPrank(recipient);
        vm.expectRevert(TimeLockMerkleDropH12.AlreadyClaimed.selector);
        drop.claim(12, ROOT, new bytes32[](0));
        vm.expectRevert(TimeLockMerkleDropH12.AlreadyClaimed.selector);
        drop.claim(12, bytes32(0), new bytes32[](0));
        vm.stopPrank();
        _assertRecord(12, address(this), OPEN);
    }

    function testExtraSiblingInvalidatesRootAndDoesNotConsumeIndex() public {
        vm.warp(OPEN);
        bytes32[] memory proof = new bytes32[](1);
        proof[0] = keccak256("unexpected sibling");
        assertFalse(drop.verifyLeaf(ROOT, proof));
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        drop.claim(7, ROOT, proof);
        _assertUnused(7);
        drop.claim(7, ROOT, new bytes32[](0));
        _assertRecord(7, address(this), OPEN);
    }

    function testPublicRootWithEmptyProofIsReusableAcrossBitmapBoundary() public {
        vm.warp(OPEN);
        bytes32[] memory proof = new bytes32[](0);
        drop.claim(255, ROOT, proof);
        _assertUnused(254);
        _assertUnused(256);
        vm.prank(recipient);
        drop.claim(256, ROOT, proof);
        drop.claim(type(uint256).max, ROOT, proof);
        _assertRecord(255, address(this), OPEN);
        _assertRecord(256, recipient, OPEN);
        _assertRecord(type(uint256).max, address(this), OPEN);
        _assertUnused(257);
        _assertUnused(type(uint256).max - 1);
    }

    function testFuzzWrongLeafNeverConsumesIndex(uint256 index, bytes32 leaf) public {
        vm.assume(leaf != ROOT);
        vm.warp(OPEN);
        assertFalse(drop.verifyLeaf(leaf, new bytes32[](0)));
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        drop.claim(index, leaf, new bytes32[](0));
        _assertUnused(index);
    }

    function testFuzzIndependentBitsAndRecords(uint256 index, uint64 offset, address caller) public {
        vm.assume(caller != address(0));
        uint64 at = OPEN + (offset % 1 days);
        vm.warp(at);
        assertTrue(drop.isWindowOpen());
        vm.prank(caller);
        drop.claim(index, ROOT, new bytes32[](0));

        // Toggle one bit within the bucket, then one in the bucket number.
        uint256 sameWord = index ^ 1;
        uint256 otherWord = index ^ 256;
        _assertUnused(sameWord);
        _assertUnused(otherWord);
        drop.claim(sameWord, ROOT, new bytes32[](0));
        drop.claim(otherWord, ROOT, new bytes32[](0));
        _assertRecord(index, caller, at);
        _assertRecord(sameWord, address(this), at);
        _assertRecord(otherWord, address(this), at);
        vm.expectRevert(TimeLockMerkleDropH12.AlreadyClaimed.selector);
        drop.claim(index, ROOT, new bytes32[](0));
    }

    function testSweepOnlyOwnerAndOnlyFromExpiry() public {
        _fund(2 ether);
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
        _fund(1 ether);
        bool canClaim = at >= OPEN && at < CLOSE;
        assertEq(drop.isWindowOpen(), canClaim);
        if (at < OPEN) vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        if (at >= CLOSE) vm.expectRevert(TimeLockMerkleDropH12.DropExpired.selector);
        drop.claim(12, ROOT, new bytes32[](0));
        assertEq(drop.isClaimed(12), canClaim);

        vm.prank(OWNER);
        if (at < CLOSE) vm.expectRevert(TimeLockMerkleDropH12.NotExpired.selector);
        drop.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, at < CLOSE ? 0 : 1 ether);
        assertEq(address(drop).balance + recipient.balance, 1 ether);
    }

    function testSweepFailurePreservesBalanceForRetry() public {
        _fund(1 ether);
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
        _fund(1 ether);
        vm.warp(CLOSE);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(OWNER));
        assertEq(ReenteringOwner(payable(OWNER)).nestedError(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(OWNER.balance, 1 ether);
        assertEq(address(drop).balance, 0);
    }

    function testFuzzLaterDepositsCanBeSweptAgain(uint96 amount) public {
        vm.warp(CLOSE + 1);
        _fund(1 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(address(this))); // No balance, so no callback.
        _fund(amount);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, 1 ether + uint256(amount));
        assertEq(address(drop).balance, 0);
    }

    function _assertUnused(uint256 index) private view {
        assertFalse(drop.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
    }

    function _assertRecord(uint256 index, address expectedClaimant, uint64 expectedTime) private view {
        assertTrue(drop.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, expectedClaimant);
        assertEq(leaf, ROOT);
        assertEq(claimedAt, expectedTime);
    }

    function _fund(uint256 amount) private {
        vm.deal(address(this), amount);
        (bool ok,) = address(drop).call{value: amount}("");
        assertTrue(ok);
    }
}
