// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {BitMaps} from "@openzeppelin/contracts/utils/structs/BitMaps.sol";

/// @title Secret Santa Hour 12 — Halfway Around the Mirror (180°): The Shutter Holds
/// @notice Records the first successful submission per index during a fixed 24-hour window.
/// @dev The supplied leaf is opaque. The proof binds neither the caller nor the index.
/// A claim needs at least one sibling hash, so the public root alone opens nothing.
contract TimeLockMerkleDropH12 is ReentrancyGuard {
    using BitMaps for BitMaps.BitMap;

    uint8 public constant DROP_HOUR = 12;
    uint64 public constant UNLOCK_AT = 1798693200;
    uint64 public constant EXPIRES_AT = 1798779600;
    bytes32 public constant MERKLE_ROOT = 0x5d8f7097e33001feaf93a78fb4b128e1ef8ae1e1dbe6a888103edf38e09b4394;

    struct ClaimRecord {
        address claimant;
        uint64 claimedAt;
        bytes32 leaf;
    }

    BitMaps.BitMap private _claimed;
    mapping(uint256 index => ClaimRecord) private _records;

    error NotYetUnlocked();
    error DropExpired();
    error AlreadyClaimed();
    error InvalidProof();
    error NotOwner();
    error NotExpired();
    error InvalidRecipient();
    error SweepFailed();

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event Swept(address indexed to, uint256 amount);

    /// @dev Deployment is independent of the timestamp and the deploying factory.
    constructor() {}

    /// @notice Optional ETH is recoverable by the owner after expiry. Claims pay out nothing.
    receive() external payable {}

    function owner() public pure returns (address) {
        return 0x293a101C65A367263141E0F354f1c6fCD190CEf3;
    }

    function symbol() external pure returns (string memory) {
        return "TLMD12";
    }

    function totalSupply() external pure returns (uint256) {
        return 0;
    }

    function isWindowOpen() external view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    function isClaimed(uint256 index) public view returns (bool) {
        return _claimed.get(index);
    }

    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt) {
        ClaimRecord storage record = _records[index];
        return (record.claimant, record.leaf, record.claimedAt);
    }

    /// @notice Checks the raw leaf against the root, independently of the window and claim history.
    /// @dev With no siblings, the supplied leaf must equal MERKLE_ROOT.
    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) public pure returns (bool) {
        return MerkleProof.verify(proof, MERKLE_ROOT, leaf);
    }

    /// @dev An empty proof is rejected: it would verify only for leaf == MERKLE_ROOT, a published constant
    /// that every caller holds. verifyLeaf itself is unchanged and still reports that case as true.
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        if (block.timestamp < UNLOCK_AT) revert NotYetUnlocked();
        if (block.timestamp >= EXPIRES_AT) revert DropExpired();
        if (isClaimed(index)) revert AlreadyClaimed();
        if (proof.length == 0 || !verifyLeaf(leaf, proof)) revert InvalidProof();

        // The exclusive upper bound EXPIRES_AT fits in uint64.
        uint64 claimedAt = uint64(block.timestamp);
        _claimed.set(index);
        _records[index] = ClaimRecord({claimant: msg.sender, claimedAt: claimedAt, leaf: leaf});
        emit DropClaimed(DROP_HOUR, index, msg.sender, leaf, claimedAt);
    }

    /// @notice Sends the entire native balance. The owner can sweep again if more ETH arrives.
    function sweepAfterExpiry(address payable to) external nonReentrant {
        if (msg.sender != owner()) revert NotOwner();
        if (block.timestamp < EXPIRES_AT) revert NotExpired();
        if (to == address(0) || to == address(this)) revert InvalidRecipient();

        uint256 amount = address(this).balance;
        if (amount == 0) return;

        emit Swept(to, amount);
        (bool success,) = to.call{value: amount}("");
        if (!success) revert SweepFailed();
    }
}
