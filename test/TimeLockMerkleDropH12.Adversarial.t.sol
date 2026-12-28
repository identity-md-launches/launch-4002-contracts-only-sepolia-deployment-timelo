// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {TimeLockMerkleDropH12} from "src/TimeLockMerkleDropH12.sol";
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

    TimeLockMerkleDropH12 private drop;
    address private alice;
    address payable private recipient;

    function setUp() public {
        vm.chainId(11_155_111);
        vm.warp(OPEN - 1);
        drop = new TimeLockMerkleDropH12();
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
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        drop.claim(index, ROOT, new bytes32[](0));
        _assertUnused(index);
        assertFalse(drop.isWindowOpen());
    }

    function testFuzzEveryExpiredTimeRejectsWithoutTruncatingTimestamp(uint256 timestamp, uint256 index) public {
        vm.warp(OPEN);
        vm.prank(alice);
        drop.claim(index, ROOT, new bytes32[](0));
        vm.warp(bound(timestamp, CLOSE, type(uint256).max));
        vm.expectRevert(TimeLockMerkleDropH12.DropExpired.selector);
        drop.claim(index, bytes32(0), new bytes32[](0));
        vm.expectRevert(TimeLockMerkleDropH12.DropExpired.selector);
        drop.claim(index ^ 1, ROOT, new bytes32[](0));
        _assertRecord(index, alice, OPEN);
        _assertUnused(index ^ 1);
        assertFalse(drop.isWindowOpen());
    }

    function testZeroTimestampDeploymentAndClosedWindow() public {
        vm.warp(0);
        TimeLockMerkleDropH12 deployed = new TimeLockMerkleDropH12();
        assertFalse(deployed.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        deployed.claim(0, ROOT, new bytes32[](0));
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
        _fund(1 ether);
        vm.warp(OPEN);
        vm.prank(alice, alice);
        relay.claim(drop, 0, ROOT);
        _assertRecord(0, address(relay), OPEN);
        assertEq(address(relay).balance, 0);
        assertEq(address(drop).balance, 1 ether);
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
        _assertUnused(513);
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
        }
        vm.stopPrank();
        assertEq(drop.owner(), OWNER);
        assertEq(drop.MERKLE_ROOT(), ROOT);
        assertEq(drop.totalSupply(), 0);
        assertTrue(drop.isWindowOpen());
        vm.prank(alice);
        drop.claim(0, ROOT, new bytes32[](0));
        _assertRecord(0, alice, OPEN);
    }

    function testFuzzProofVerifierAgreesWithOpenZeppelin(bytes32 leaf, bytes32[] memory proof) public {
        // The fixed tree's original siblings are not supplied. This checks arbitrary input
        // compatibility with the required library; it does not invent a different root.
        bool expected = MerkleProof.verify(proof, ROOT, leaf);
        assertEq(drop.verifyLeaf(leaf, proof), expected);
        vm.warp(OPEN);
        if (!expected) vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        drop.claim(0, leaf, proof);
        if (!expected) {
            _assertUnused(0);
        } else {
            assertTrue(drop.isClaimed(0));
            (address claimant, bytes32 savedLeaf, uint64 at) = drop.claimRecord(0);
            assertEq(claimant, address(this));
            assertEq(savedLeaf, leaf);
            assertEq(at, OPEN);
        }
    }

    function testVerifyLeafIgnoresTimeAndClaimHistory() public {
        bytes32[] memory proof = new bytes32[](0);
        assertTrue(drop.verifyLeaf(ROOT, proof));
        vm.warp(OPEN);
        drop.claim(0, ROOT, proof);
        assertTrue(drop.verifyLeaf(ROOT, proof));
        vm.warp(CLOSE);
        assertTrue(drop.verifyLeaf(ROOT, proof));
        assertFalse(drop.verifyLeaf(bytes32(0), proof));
        _assertRecord(0, address(this), OPEN);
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
        assertSameAtWalletGas(alice, address(drop), abi.encodeCall(drop.claim, (255, ROOT, new bytes32[](0))));
        assertFalse(drop.isClaimed(255));
        drop.claim(254, ROOT, new bytes32[](0));
        assertSameAtWalletGas(alice, address(drop), abi.encodeCall(drop.claim, (255, ROOT, new bytes32[](0))));
        _assertRecord(254, address(this), OPEN);
        _assertUnused(255);
    }

    function _fillBitmapWord(uint256 base) private {
        vm.warp(OPEN);
        for (uint256 i; i < 256; ++i) {
            // Odd multiplier permutes all 256 bits, instead of setting them in order.
            uint256 index = base + ((i * 73) % 256);
            _assertUnused(index);
            vm.prank(alice);
            drop.claim(index, ROOT, new bytes32[](0));
        }
        for (uint256 i; i < 256; ++i) {
            _assertRecord(base + i, alice, OPEN);
            vm.expectRevert(TimeLockMerkleDropH12.AlreadyClaimed.selector);
            drop.claim(base + i, ROOT, new bytes32[](0));
        }
    }

    function _assertUnused(uint256 index) private view {
        assertFalse(drop.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 at) = drop.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(at, 0);
    }

    function _assertRecord(uint256 index, address expectedClaimant, uint256 expectedAt) private view {
        assertTrue(drop.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 at) = drop.claimRecord(index);
        assertEq(claimant, expectedClaimant);
        assertEq(leaf, ROOT);
        assertEq(at, expectedAt);
    }

    function _fund(uint256 amount) private {
        vm.deal(address(this), amount);
        (bool ok,) = address(drop).call{value: amount}("");
        assertTrue(ok);
    }
}
