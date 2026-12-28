// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TimeLockMerkleDropH12} from "src/TimeLockMerkleDropH12.sol";
import {H12Tree} from "./H12Tree.sol";
import {H12RecordingReceiver, H12RejectingReceiver} from "./H12Receivers.sol";

/// @dev All expected state is derived from submitted actions, not from the vault's getters.
/// Unexpected results set a persistent failure marker: fail_on_revert=false cannot discard them.
contract H12Handler is Test {
    uint256 public constant OPEN = 1_798_693_200;
    uint256 public constant CLOSE = 1_798_779_600;
    address public constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    struct ExpectedRecord {
        address claimant;
        bytes32 leaf;
        uint64 claimedAt;
    }

    TimeLockMerkleDropH12 public immutable drop;
    H12RecordingReceiver public immutable receiver;
    H12RejectingReceiver public immutable rejector;
    address payable public immutable recipient;
    address[3] public actors;
    uint256[18] public indices;
    mapping(uint256 slot => ExpectedRecord) public expectedRecords;

    uint256 public donated;
    uint256 public swept;
    uint256 public successfulClaims;
    uint256 public rejectedClaims;
    uint256 public rejectedProofs;
    uint256 public successfulSweeps;
    uint256 public rejectedSweeps;
    uint256 public lastTimestamp;
    bool public expired;
    bytes32 public failure;

    constructor(TimeLockMerkleDropH12 drop_) {
        drop = drop_;
        receiver = new H12RecordingReceiver();
        rejector = new H12RejectingReceiver();
        recipient = payable(makeAddr("H12 invariant recipient"));
        actors = [makeAddr("H12 actor A"), makeAddr("H12 actor B"), makeAddr("H12 actor C")];
        indices = [
            uint256(0),
            1,
            2,
            127,
            128,
            254,
            255,
            256,
            257,
            511,
            512,
            513,
            65535,
            65536,
            uint256(type(uint128).max),
            uint256(type(uint128).max) + 1,
            type(uint256).max - 1,
            type(uint256).max
        ];
        lastTimestamp = block.timestamp;
    }

    function donate(uint8 actorSeed, uint256 amount) external {
        address actor = actors[bound(actorSeed, 0, actors.length - 1)];
        amount = bound(amount, 0, 100 ether);
        uint256 beforeBalance = address(drop).balance;
        uint256 actorBefore = actor.balance;
        vm.deal(actor, actorBefore + amount);
        vm.prank(actor);
        (bool ok,) = address(drop).call{value: amount}("");
        _check(ok, "donation rejected");
        donated += amount;
        _check(address(drop).balance == beforeBalance + amount, "donation amount");
        _check(actor.balance == actorBefore, "donor balance");
    }

    function claim(uint8 slotSeed, uint8 actorSeed, uint8 leafSeed) external {
        uint256 i = bound(leafSeed, 0, H12Tree.LEAVES - 1);
        _claim(bound(slotSeed, 0, indices.length - 1), actorSeed, H12Tree.leaf(i), H12Tree.proof(i), true);
    }

    /// @dev Each mode spoils a genuine (leaf, proof) pair in one way.
    function invalidClaim(uint8 slotSeed, uint8 actorSeed, uint8 modeSeed, bytes32 noise) external {
        uint256 mode = bound(modeSeed, 0, 5);
        bytes32 leaf = H12Tree.leaf(0);
        bytes32[] memory proof = H12Tree.proof(0);
        if (mode == 0) {
            // Public root, no siblings: verifies in the view, must not claim.
            leaf = H12Tree.root();
            proof = new bytes32[](0);
        } else if (mode == 1) {
            // Unknown leaf.
            leaf = noise == leaf ? bytes32(0) : noise;
        } else if (mode == 2) {
            // Truncated.
            proof = new bytes32[](1);
            proof[0] = H12Tree.leaf(1);
        } else if (mode == 3) {
            // Extended.
            proof = new bytes32[](3);
            proof[0] = H12Tree.leaf(1);
            proof[1] = H12Tree.leaf(2);
            proof[2] = noise;
        } else if (mode == 4) {
            // Siblings in the wrong order.
            (proof[0], proof[1]) = (proof[1], proof[0]);
        } else {
            // Another leaf's proof.
            proof = H12Tree.proof(2);
        }
        _claim(bound(slotSeed, 0, indices.length - 1), actorSeed, leaf, proof, false);
    }

    function ownerSweep(bool toContract) external {
        address payable to = toContract ? payable(address(receiver)) : recipient;
        _sweep(OWNER, to, block.timestamp < CLOSE ? TimeLockMerkleDropH12.NotExpired.selector : bytes4(0));
    }

    function unauthorizedSweep(uint8 actorSeed, bool toContract) external {
        address actor = actors[bound(actorSeed, 0, actors.length - 1)];
        _sweep(actor, toContract ? payable(address(receiver)) : recipient, TimeLockMerkleDropH12.NotOwner.selector);
    }

    function rejectingSweep() external {
        bytes4 error;
        if (block.timestamp < CLOSE) error = TimeLockMerkleDropH12.NotExpired.selector;
        else if (address(drop).balance != 0) error = TimeLockMerkleDropH12.SweepFailed.selector;
        _sweep(OWNER, payable(address(rejector)), error);
    }

    function invalidRecipientSweep(bool self) external {
        bytes4 error = block.timestamp < CLOSE
            ? TimeLockMerkleDropH12.NotExpired.selector
            : TimeLockMerkleDropH12.InvalidRecipient.selector;
        _sweep(OWNER, self ? payable(address(drop)) : payable(address(0)), error);
    }

    /// @dev Move only forwards. Milestones make the exact boundaries frequent in random sequences.
    function advanceTime(uint8 modeSeed, uint32 secondsSeed) external {
        uint256 mode = bound(modeSeed, 0, 5);
        uint256 current = vm.getBlockTimestamp();
        uint256 next;
        if (mode == 0) next = current + bound(secondsSeed, 0, 1 hours);
        else if (mode == 1) next = OPEN;
        else if (mode == 2) next = OPEN + 12 hours;
        else if (mode == 3) next = CLOSE - 1;
        else if (mode == 4) next = CLOSE;
        else next = CLOSE + 1 days;
        if (next < current) next = current;
        _check(next >= lastTimestamp, "time moved backwards");
        vm.warp(next);
        lastTimestamp = next;
        if (next >= CLOSE) expired = true;
    }

    function _claim(uint256 slot, uint8 actorSeed, bytes32 leaf, bytes32[] memory proof, bool valid) private {
        address actor = actors[bound(actorSeed, 0, actors.length - 1)];
        bytes4 error;
        if (block.timestamp < OPEN) error = TimeLockMerkleDropH12.NotYetUnlocked.selector;
        else if (block.timestamp >= CLOSE) error = TimeLockMerkleDropH12.DropExpired.selector;
        else if (expectedRecords[slot].claimant != address(0)) error = TimeLockMerkleDropH12.AlreadyClaimed.selector;
        else if (!valid) error = TimeLockMerkleDropH12.InvalidProof.selector;

        uint256 beforeBalance = address(drop).balance;
        uint256 actorBefore = actor.balance;
        vm.recordLogs();
        vm.prank(actor);
        (bool ok, bytes memory result) = address(drop).call(abi.encodeCall(drop.claim, (indices[slot], leaf, proof)));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        _checkResult(ok, result, error);
        _check(address(drop).balance == beforeBalance, "claim changed ETH balance");
        _check(actor.balance == actorBefore, "claim paid claimant");
        if (error == bytes4(0)) {
            expectedRecords[slot] = ExpectedRecord(actor, leaf, uint64(block.timestamp));
            ++successfulClaims;
            _checkClaimLog(logs, indices[slot], actor, leaf);
        } else {
            ++rejectedClaims;
            if (error == TimeLockMerkleDropH12.InvalidProof.selector) ++rejectedProofs;
        }
    }

    function _sweep(address caller, address payable to, bytes4 error) private {
        uint256 amount = address(drop).balance;
        uint256 recipientBefore = to.balance;
        vm.recordLogs();
        vm.prank(caller);
        (bool ok, bytes memory result) = address(drop).call(abi.encodeCall(drop.sweepAfterExpiry, (to)));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        _checkResult(ok, result, error);
        if (error == bytes4(0)) {
            swept += amount;
            ++successfulSweeps;
            _check(address(drop).balance == 0, "sweep left funds");
            _check(to.balance == recipientBefore + amount, "sweep recipient amount");
            _checkSweepLog(logs, to, amount);
        } else {
            ++rejectedSweeps;
            _check(address(drop).balance == amount, "failed sweep lost funds");
            _check(to.balance == recipientBefore, "failed sweep paid recipient");
        }
    }

    function _checkResult(bool ok, bytes memory result, bytes4 error) private {
        if (error == bytes4(0)) {
            _check(ok, "valid call reverted");
            _check(result.length == 0, "unexpected success data");
        } else {
            _check(!ok, "invalid call succeeded");
            _check(keccak256(result) == keccak256(abi.encodeWithSelector(error)), "wrong revert reason");
        }
    }

    function _checkClaimLog(Vm.Log[] memory logs, uint256 index, address actor, bytes32 leaf) private {
        _check(logs.length == 1, "claim event count");
        if (logs.length != 1) return;
        _check(logs[0].emitter == address(drop), "claim event emitter");
        _check(logs[0].topics.length == 4, "claim event topics");
        if (logs[0].topics.length != 4) return;
        _check(
            logs[0].topics[0] == keccak256("DropClaimed(uint8,uint256,address,bytes32,uint64)"), "claim event signature"
        );
        _check(logs[0].topics[1] == bytes32(uint256(12)), "claim event hour");
        _check(logs[0].topics[2] == bytes32(index), "claim event index");
        _check(logs[0].topics[3] == bytes32(uint256(uint160(actor))), "claim event caller");
        _check(keccak256(logs[0].data) == keccak256(abi.encode(leaf, uint64(block.timestamp))), "claim event data");
    }

    function _checkSweepLog(Vm.Log[] memory logs, address to, uint256 amount) private {
        _check(logs.length == (amount == 0 ? 0 : 1), "sweep event count");
        if (amount == 0 || logs.length != 1) return;
        _check(logs[0].emitter == address(drop), "sweep event emitter");
        _check(logs[0].topics.length == 2, "sweep event topics");
        if (logs[0].topics.length != 2) return;
        _check(logs[0].topics[0] == keccak256("Swept(address,uint256)"), "sweep event signature");
        _check(logs[0].topics[1] == bytes32(uint256(uint160(to))), "sweep event recipient");
        _check(keccak256(logs[0].data) == keccak256(abi.encode(amount)), "sweep event amount");
    }

    function _check(bool condition, bytes32 reason) private {
        if (!condition && failure == bytes32(0)) failure = reason;
    }
}
