// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {TimeLockMerkleDropH12} from "src/TimeLockMerkleDropH12.sol";
import {H12Tree} from "./helpers/H12Tree.sol";
import {WalletGas} from "./helpers/WalletGas.sol";
import {
    H12RecordingReceiver,
    H12RejectingReceiver,
    H12RefundingReceiver,
    H12Relay,
    H12OwnerCallback
} from "./helpers/H12Receivers.sol";

/// forge-config: default.fuzz.runs = 1000
contract TimeLockMerkleDropH12AdversarialTest is WalletGas {
    uint256 private constant OPEN = 1_798_693_200;
    uint256 private constant CLOSE = 1_798_779_600;
    bytes32 private constant ROOT = 0x5d8f7097e33001feaf93a78fb4b128e1ef8ae1e1dbe6a888103edf38e09b4394;
    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    /// @dev The shipped deployment. No leaf of its tree is known, so it can never accept a claim here.
    TimeLockMerkleDropH12 private drop;
    /// @dev The same runtime with only the root replaced, so claims succeed with real sibling proofs.
    TimeLockMerkleDropH12 private mirror;
    address private alice;
    address payable private recipient;

    function setUp() public {
        vm.chainId(11_155_111);
        vm.warp(OPEN - 1);
        drop = new TimeLockMerkleDropH12();
        mirror = H12Tree.deploy();
        alice = makeAddr("H12 claimant");
        recipient = payable(makeAddr("H12 sweep recipient"));
    }

    function testFuzzDeploymentAndWindowAcrossFullTimestampDomain(uint256 timestamp) public {
        vm.warp(timestamp);
        TimeLockMerkleDropH12 deployed = new TimeLockMerkleDropH12();
        assertEq(deployed.owner(), OWNER);
        assertEq(deployed.UNLOCK_AT(), OPEN);
        assertEq(deployed.EXPIRES_AT(), CLOSE);
        assertEq(deployed.MERKLE_ROOT(), ROOT);
        assertEq(deployed.DROP_HOUR(), 12);
        assertEq(deployed.symbol(), "TLMD12");
        assertEq(deployed.totalSupply(), 0);
        assertEq(address(deployed).balance, 0);
        assertEq(deployed.isWindowOpen(), timestamp >= OPEN && timestamp < CLOSE);
        assertFalse(deployed.isClaimed(type(uint256).max));
    }

    function testFuzzEveryPreUnlockTimeRejectsAndPreservesState(uint256 timestamp, uint256 index) public {
        vm.warp(bound(timestamp, 0, OPEN - 1));
        uint256 i = index % H12Tree.LEAVES;
        assertTrue(mirror.verifyLeaf(H12Tree.leaf(i), H12Tree.proof(i)));
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        mirror.claim(index, H12Tree.leaf(i), H12Tree.proof(i));
        _assertUnused(index);
        assertFalse(mirror.isWindowOpen());
    }

    function testFuzzEveryExpiredTimeRejectsWithoutTruncatingTimestamp(uint256 timestamp, uint256 index) public {
        vm.warp(OPEN);
        vm.prank(alice);
        mirror.claim(index, H12Tree.leaf(0), H12Tree.proof(0));
        vm.warp(bound(timestamp, CLOSE, type(uint256).max));
        vm.expectRevert(TimeLockMerkleDropH12.DropExpired.selector);
        mirror.claim(index, bytes32(0), new bytes32[](0));
        vm.expectRevert(TimeLockMerkleDropH12.DropExpired.selector);
        mirror.claim(index ^ 1, H12Tree.leaf(2), H12Tree.proof(2));
        _assertRecord(index, alice, H12Tree.leaf(0), OPEN);
        _assertUnused(index ^ 1);
        assertFalse(mirror.isWindowOpen());
    }

    function testZeroTimestampDeploymentAndClosedWindow() public {
        vm.warp(0);
        TimeLockMerkleDropH12 deployed = new TimeLockMerkleDropH12();
        assertFalse(deployed.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        deployed.claim(0, H12Tree.leaf(0), H12Tree.proof(0));
    }

    function testFullBitmapWordDoesNotAlterAdjacentWords() public {
        _fillBitmapWord(256);
        _assertUnused(255);
        _assertUnused(512);
    }

    function testFullFinalBitmapWordSupportsMaximumIndex() public {
        uint256 base = type(uint256).max - 255;
        _fillBitmapWord(base);
        _assertUnused(base - 1);
        _assertUnused(0);
    }

    function testContractClaimantIsImmediateSenderAndReceivesNoPayout() public {
        H12Relay relay = new H12Relay();
        vm.deal(address(mirror), 1 ether);
        vm.warp(OPEN);
        vm.prank(alice, alice);
        relay.claim(mirror, 0, H12Tree.leaf(2), H12Tree.proof(2));
        _assertRecord(0, address(relay), H12Tree.leaf(2), OPEN);
        assertEq(address(relay).balance, 0);
        assertEq(address(mirror).balance, 1 ether);
    }

    function testOwnerOriginDoesNotAuthorizeIntermediateContract() public {
        H12Relay relay = new H12Relay();
        _fund(1 ether);
        vm.warp(CLOSE);
        vm.prank(OWNER, OWNER);
        vm.expectRevert(TimeLockMerkleDropH12.NotOwner.selector);
        relay.sweep(drop, recipient);
        assertEq(address(drop).balance, 1 ether);
        assertEq(recipient.balance, 0);
    }

    function testFuzzNonOwnerCannotSweepAtAnyTime(address sender, uint256 timestamp, uint96 amount) public {
        if (sender == OWNER) sender = alice;
        _fund(amount);
        vm.warp(timestamp);
        vm.prank(sender);
        vm.expectRevert(TimeLockMerkleDropH12.NotOwner.selector);
        drop.sweepAfterExpiry(recipient);
        assertEq(address(drop).balance, amount);
        assertEq(recipient.balance, 0);
    }

    function testFuzzOwnerCannotSweepBeforeExpiryEvenWithEmptyBalance(uint256 timestamp, uint96 amount) public {
        _fund(amount);
        vm.warp(bound(timestamp, 0, CLOSE - 1));
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH12.NotExpired.selector);
        drop.sweepAfterExpiry(recipient);
        assertEq(address(drop).balance, amount);
        assertEq(recipient.balance, 0);
    }

    function testEmptySweepStillValidatesOwnerTimeAndRecipient() public {
        vm.expectRevert(TimeLockMerkleDropH12.NotOwner.selector);
        drop.sweepAfterExpiry(payable(address(0)));
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH12.NotExpired.selector);
        drop.sweepAfterExpiry(payable(address(0)));
        vm.warp(CLOSE);
        vm.startPrank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH12.InvalidRecipient.selector);
        drop.sweepAfterExpiry(payable(address(0)));
        vm.expectRevert(TimeLockMerkleDropH12.InvalidRecipient.selector);
        drop.sweepAfterExpiry(payable(address(drop)));
        vm.stopPrank();

        H12RecordingReceiver receiver = new H12RecordingReceiver();
        vm.recordLogs();
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(address(receiver)));
        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(receiver.calls(), 0);

        _fund(1);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(address(receiver)));
        assertEq(receiver.calls(), 1, "empty sweep must release the reentrancy guard");
        assertEq(receiver.received(), 1);
    }

    function testRejectingRecipientRollsBackAndCanBeRetried() public {
        H12RejectingReceiver receiver = new H12RejectingReceiver();
        _fund(1 ether);
        vm.warp(CLOSE);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH12.SweepFailed.selector);
        drop.sweepAfterExpiry(payable(address(receiver)));
        assertEq(address(drop).balance, 1 ether);
        assertEq(address(receiver).balance, 0);
        assertEq(receiver.received(), 0);

        receiver.allowPayments();
        vm.expectEmit(true, false, false, true, address(drop));
        emit TimeLockMerkleDropH12.Swept(address(receiver), 1 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(address(receiver)));
        assertEq(address(drop).balance, 0);
        assertEq(address(receiver).balance, 1 ether);
        assertEq(receiver.received(), 1 ether);
    }

    function testDonationDuringSweepRemainsRecoverable() public {
        H12RefundingReceiver receiver = new H12RefundingReceiver();
        _fund(1 ether);
        vm.warp(CLOSE);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(address(receiver)));
        assertEq(address(drop).balance, 1);
        assertEq(address(receiver).balance, 1 ether - 1);
        assertEq(receiver.calls(), 1);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(address(drop).balance, 0);
        assertEq(recipient.balance, 1);
    }

    function testAuthorizedCallbackCannotResweepOrCreateExpiredClaim() public {
        vm.etch(OWNER, type(H12OwnerCallback).runtimeCode);
        _fund(1 ether);
        vm.warp(CLOSE);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(OWNER));
        H12OwnerCallback callback = H12OwnerCallback(payable(OWNER));
        assertEq(callback.calls(), 1);
        assertFalse(callback.nestedSweepSucceeded());
        assertEq(callback.nestedSweepError(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertFalse(callback.nestedClaimSucceeded());
        assertEq(callback.nestedClaimError(), TimeLockMerkleDropH12.DropExpired.selector);
        assertFalse(drop.isClaimed(513));
        (address claimant,,) = drop.claimRecord(513);
        assertEq(claimant, address(0));
        assertEq(address(drop).balance, 0);
        assertEq(OWNER.balance, 1 ether);

        _fund(1);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, 1, "callback must not leave the guard locked");
    }

    function testFuzzSweepTransfersExactFullBalance(uint96 first, uint96 second) public {
        _fund(first);
        _fund(second);
        vm.warp(CLOSE);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, uint256(first) + second);
        assertEq(address(drop).balance, 0);
        assertEq(drop.totalSupply(), 0);
    }

    function testOneWeiSweepAtExpiry() public {
        _fund(1);
        vm.warp(CLOSE);
        vm.expectEmit(true, false, false, true, address(drop));
        emit TimeLockMerkleDropH12.Swept(recipient, 1);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(address(drop).balance, 0);
        assertEq(recipient.balance, 1);
    }

    function testSweepRejectsAttachedEth() public {
        _fund(1 ether);
        vm.deal(OWNER, 1);
        vm.warp(CLOSE);
        vm.prank(OWNER);
        (bool ok,) = address(drop).call{value: 1}(abi.encodeCall(drop.sweepAfterExpiry, (recipient)));
        assertFalse(ok);
        assertEq(address(drop).balance, 1 ether);
        assertEq(OWNER.balance, 1);
        assertEq(recipient.balance, 0);
    }

    function testOwnerHasNoPauseUpgradeMintOrRootMutationEntrypoints() public {
        bytes[] memory calls = new bytes[](10);
        calls[0] = abi.encodeWithSignature("pause()");
        calls[1] = abi.encodeWithSignature("unpause()");
        calls[2] = abi.encodeWithSignature("upgradeTo(address)", alice);
        calls[3] = abi.encodeWithSignature("upgradeToAndCall(address,bytes)", alice, bytes(""));
        calls[4] = abi.encodeWithSignature("mint(address,uint256)", alice, 1);
        calls[5] = abi.encodeWithSignature("transfer(address,uint256)", alice, 1);
        calls[6] = abi.encodeWithSignature("setMerkleRoot(bytes32)", bytes32(uint256(1)));
        calls[7] = abi.encodeWithSignature("setUnlockAt(uint256)", 0);
        calls[8] = abi.encodeWithSignature("setExpiresAt(uint256)", type(uint256).max);
        calls[9] = abi.encodeWithSignature("transferOwnership(address)", alice);
        vm.warp(OPEN);
        vm.startPrank(OWNER);
        for (uint256 i; i < calls.length; ++i) {
            (bool ok,) = address(drop).call(calls[i]);
            assertFalse(ok);
            (ok,) = address(mirror).call(calls[i]);
            assertFalse(ok);
        }
        vm.stopPrank();
        assertEq(drop.owner(), OWNER);
        assertEq(drop.MERKLE_ROOT(), ROOT);
        assertEq(drop.totalSupply(), 0);
        assertTrue(drop.isWindowOpen());
        // None of the probes paused claiming.
        vm.prank(alice);
        mirror.claim(0, H12Tree.leaf(0), H12Tree.proof(0));
        _assertRecord(0, alice, H12Tree.leaf(0), OPEN);
    }

    /// @dev Folds an arbitrary path to a root computed here, so the expected answer is known to be
    /// "accepted" without asking the library. Depth 1 to 8, at any second of the window.
    function testFuzzRealProofOfAnyDepthIsAcceptedAndItsCorruptionsAreNot(
        bytes32 leaf,
        bytes32[8] memory path,
        uint256 depth,
        uint256 index,
        uint256 timestamp,
        uint256 corrupt
    ) public {
        depth = bound(depth, 1, 8);
        bytes32[] memory proof = new bytes32[](depth);
        bytes32 node = leaf;
        for (uint256 i; i < depth; ++i) {
            proof[i] = path[i];
            node = H12Tree.hashPair(node, path[i]);
        }
        mirror = H12Tree.deployWithRoot(node);
        timestamp = bound(timestamp, OPEN, CLOSE - 1);
        vm.warp(timestamp);

        // Damage one sibling, drop the last one, append one, then change the leaf.
        uint256 at = bound(corrupt, 0, depth - 1);
        proof[at] = ~proof[at];
        _assertProofRejected(index, leaf, proof);
        proof[at] = ~proof[at];
        bytes32[] memory other = new bytes32[](depth - 1);
        for (uint256 i; i < other.length; ++i) {
            other[i] = proof[i];
        }
        _assertProofRejected(index, leaf, other);
        other = new bytes32[](depth + 1);
        for (uint256 i; i < depth; ++i) {
            other[i] = proof[i];
        }
        _assertProofRejected(index, leaf, other);
        _assertProofRejected(index, ~leaf, proof);

        assertTrue(mirror.verifyLeaf(leaf, proof));
        vm.prank(alice);
        mirror.claim(index, leaf, proof);
        _assertRecord(index, alice, leaf, timestamp);
        assertFalse(drop.verifyLeaf(leaf, proof));
    }

    /// @dev Swapped siblings, swapped leaf and root, and the two vectors a zero-length proof offers.
    function testSiblingOrderAndArgumentOrderMatter() public {
        vm.warp(OPEN);
        bytes32[] memory proof = H12Tree.proof(0);
        (proof[0], proof[1]) = (proof[1], proof[0]);
        _assertProofRejected(0, H12Tree.leaf(0), proof);
        _assertProofRejected(0, H12Tree.root(), H12Tree.proof(0));
        _assertProofRejected(0, H12Tree.leaf(0), H12Tree.proof(2));
        _assertProofRejected(0, H12Tree.leaf(0), new bytes32[](0));

        // The root matches itself in the view, and claim still refuses it.
        assertTrue(mirror.verifyLeaf(H12Tree.root(), new bytes32[](0)));
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        mirror.claim(0, H12Tree.root(), new bytes32[](0));
        _assertUnused(0);

        for (uint256 i; i < H12Tree.LEAVES; ++i) {
            assertTrue(mirror.verifyLeaf(H12Tree.leaf(i), H12Tree.proof(i)));
            vm.prank(alice);
            mirror.claim(i, H12Tree.leaf(i), H12Tree.proof(i));
            _assertRecord(i, alice, H12Tree.leaf(i), OPEN);
        }
    }

    /// @dev Arbitrary input against the shipped root. Every generated proof is expected to fail; the
    /// accepting side is covered by the patched-root tests above.
    function testFuzzShippedRootAgreesWithOpenZeppelin(bytes32 leaf, bytes32[] memory proof) public {
        bool expected = MerkleProof.verify(proof, ROOT, leaf);
        assertEq(drop.verifyLeaf(leaf, proof), expected);
        vm.warp(OPEN);
        bool accepted = expected && proof.length != 0;
        if (!accepted) vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        drop.claim(0, leaf, proof);
        assertEq(drop.isClaimed(0), accepted);
    }

    function testVerifyLeafIgnoresTimeAndClaimHistory() public {
        bytes32 leaf = H12Tree.leaf(1);
        bytes32[] memory proof = H12Tree.proof(1);
        assertTrue(mirror.verifyLeaf(leaf, proof));
        vm.warp(OPEN);
        mirror.claim(0, leaf, proof);
        assertTrue(mirror.verifyLeaf(leaf, proof));
        vm.warp(CLOSE);
        assertTrue(mirror.verifyLeaf(leaf, proof));
        assertFalse(mirror.verifyLeaf(bytes32(0), proof));
        _assertRecord(0, address(this), leaf, OPEN);
    }

    function testWalletGasSweepToPlainRecipient() public {
        _fund(1 ether);
        vm.warp(CLOSE);
        assertSameAtWalletGas(OWNER, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (recipient)));
        assertEq(address(drop).balance, 1 ether, "helper must restore its snapshot");
        assertEq(recipient.balance, 0);
    }

    function testWalletGasSweepToStorageWritingRecipient() public {
        H12RecordingReceiver receiver = new H12RecordingReceiver();
        _fund(1 ether);
        vm.warp(CLOSE);
        assertSameAtWalletGas(OWNER, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (payable(address(receiver)))));
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(address(receiver)));
        assertEq(receiver.received(), 1 ether);
        assertEq(receiver.calls(), 1);
        assertEq(receiver.lastSender(), address(drop));
        assertEq(address(drop).balance, 0);
    }

    function testWalletGasEmptySweepAndSweepAfterFailedRecipient() public {
        vm.warp(CLOSE);
        assertSameAtWalletGas(OWNER, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (recipient)));
        _fund(1);
        H12RejectingReceiver receiver = new H12RejectingReceiver();
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH12.SweepFailed.selector);
        drop.sweepAfterExpiry(payable(address(receiver)));
        assertSameAtWalletGas(OWNER, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (recipient)));
    }

    function testWalletGasClaimInEmptyAndOccupiedBitmapWord() public {
        vm.warp(OPEN);
        bytes memory data = abi.encodeCall(mirror.claim, (255, H12Tree.leaf(0), H12Tree.proof(0)));
        assertSameAtWalletGas(alice, address(mirror), data);
        assertFalse(mirror.isClaimed(255));
        mirror.claim(254, H12Tree.leaf(2), H12Tree.proof(2));
        assertSameAtWalletGas(alice, address(mirror), data);
        _assertRecord(254, address(this), H12Tree.leaf(2), OPEN);
        _assertUnused(255);
    }

    function _fillBitmapWord(uint256 base) private {
        vm.warp(OPEN);
        for (uint256 i; i < 256; ++i) {
            // Odd multiplier permutes all 256 bits, instead of setting them in order.
            uint256 index = base + ((i * 73) % 256);
            uint256 member = index % H12Tree.LEAVES;
            _assertUnused(index);
            vm.prank(alice);
            mirror.claim(index, H12Tree.leaf(member), H12Tree.proof(member));
        }
        for (uint256 i; i < 256; ++i) {
            uint256 member = (base + i) % H12Tree.LEAVES;
            _assertRecord(base + i, alice, H12Tree.leaf(member), OPEN);
            vm.expectRevert(TimeLockMerkleDropH12.AlreadyClaimed.selector);
            mirror.claim(base + i, H12Tree.leaf(member), H12Tree.proof(member));
        }
    }

    function _assertProofRejected(uint256 index, bytes32 leaf, bytes32[] memory proof) private {
        assertFalse(mirror.verifyLeaf(leaf, proof));
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        mirror.claim(index, leaf, proof);
        _assertUnused(index);
    }

    /// @dev The patched copy is the only deployment that can hold a record in this suite.
    function _assertUnused(uint256 index) private view {
        assertFalse(mirror.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 at) = mirror.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(at, 0);
    }

    function _assertRecord(uint256 index, address expectedClaimant, bytes32 expectedLeaf, uint256 expectedAt)
        private
        view
    {
        assertTrue(mirror.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 at) = mirror.claimRecord(index);
        assertEq(claimant, expectedClaimant);
        assertEq(leaf, expectedLeaf);
        assertEq(at, expectedAt);
    }

    function _fund(uint256 amount) private {
        vm.deal(address(this), amount);
        (bool ok,) = address(drop).call{value: amount}("");
        assertTrue(ok);
    }
}
