// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH12} from "src/TimeLockMerkleDropH12.sol";
import {H12Handler} from "./helpers/H12Handler.sol";
import {H12Tree} from "./helpers/H12Tree.sol";

/// forge-config: default.invariant.runs = 256
/// forge-config: default.invariant.depth = 64
contract TimeLockMerkleDropH12InvariantTest is Test {
    uint256 private constant OPEN = 1_798_693_200;
    uint256 private constant CLOSE = 1_798_779_600;
    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    /// @dev The shipped runtime with only the root replaced (see H12Tree): no leaf of the shipped tree
    /// is known, and against that root every claim in a sequence would fail.
    TimeLockMerkleDropH12 private drop;
    H12Handler private handler;

    function setUp() public {
        vm.warp(OPEN - 1);
        drop = H12Tree.deploy();
        handler = new H12Handler(drop);
        // Every sequence begins with funds and a record, so conservation and record persistence
        // are exercised even when the first randomized time change jumps straight to expiry.
        handler.donate(0, 1 ether);
        handler.claim(0, 0, 0); // Closed window: must fail without consuming index zero.
        handler.advanceTime(1, 0);
        handler.claim(0, 0, 0);

        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = H12Handler.donate.selector;
        selectors[1] = H12Handler.claim.selector;
        selectors[2] = H12Handler.invalidClaim.selector;
        selectors[3] = H12Handler.ownerSweep.selector;
        selectors[4] = H12Handler.unauthorizedSweep.selector;
        selectors[5] = H12Handler.rejectingSweep.selector;
        selectors[6] = H12Handler.invalidRecipientSweep.selector;
        selectors[7] = H12Handler.advanceTime.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    function invariant_callsRespectErrorsEventsAndBalancePostconditions() public view {
        assertEq(handler.failure(), bytes32(0), "handler recorded a violated postcondition");
    }

    function invariant_allDonatedEthIsHeldOrDeliveredExactlyOnce() public view {
        assertEq(address(drop).balance + handler.swept(), handler.donated());
        assertEq(handler.recipient().balance + address(handler.receiver()).balance, handler.swept());
        assertEq(handler.receiver().received(), address(handler.receiver()).balance);
        assertEq(address(handler.rejector()).balance, 0);
        if (block.timestamp < CLOSE) assertEq(handler.swept(), 0, "funds escaped before expiry");
        for (uint256 i; i < 3; ++i) {
            assertEq(handler.actors(i).balance, 0, "claims must pay no ETH");
        }
    }

    function invariant_bitmapAndRecordsMatchTheFirstSuccessfulClaim() public view {
        uint256 count;
        for (uint256 slot; slot < 18; ++slot) {
            uint256 index = handler.indices(slot);
            (address expectedCaller, bytes32 expectedLeaf, uint64 expectedAt) = handler.expectedRecords(slot);
            (address claimant, bytes32 leaf, uint64 at) = drop.claimRecord(index);
            bool claimed = expectedCaller != address(0);
            assertEq(drop.isClaimed(index), claimed, "bitmap disagrees with action history");
            assertEq(claimant, expectedCaller, "claimant changed or was not recorded");
            assertEq(leaf, expectedLeaf, "leaf changed or was not recorded");
            assertEq(at, expectedAt, "timestamp changed or was not recorded");
            if (claimed) {
                ++count;
                assertGe(at, OPEN);
                assertLt(at, CLOSE);
            }
        }
        assertEq(count, handler.successfulClaims());
        // These bits border tracked words but are never submitted to claim.
        assertFalse(drop.isClaimed(3));
        assertFalse(drop.isClaimed(253));
        assertFalse(drop.isClaimed(258));
        assertFalse(drop.isClaimed(514));
        assertFalse(drop.isClaimed(type(uint256).max - 2));
    }

    function invariant_constantsStayFixedAndAnExpiredWindowNeverReopens() public view {
        assertEq(drop.owner(), OWNER);
        assertEq(drop.DROP_HOUR(), 12);
        assertEq(drop.UNLOCK_AT(), OPEN);
        assertEq(drop.EXPIRES_AT(), CLOSE);
        assertEq(drop.EXPIRES_AT() - drop.UNLOCK_AT(), 1 days);
        assertEq(drop.MERKLE_ROOT(), H12Tree.root());
        assertEq(drop.symbol(), "TLMD12");
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.isWindowOpen(), block.timestamp >= OPEN && block.timestamp < CLOSE);
        assertEq(block.timestamp, handler.lastTimestamp());
        if (handler.expired()) assertFalse(drop.isWindowOpen());
        for (uint256 i; i < H12Tree.LEAVES; ++i) {
            assertTrue(drop.verifyLeaf(H12Tree.leaf(i), H12Tree.proof(i)));
            assertFalse(drop.verifyLeaf(bytes32(0), H12Tree.proof(i)));
        }
    }

    /// @dev Every random sequence must still allow the owner to recover all ETH at expiry.
    function afterInvariant() public {
        handler.advanceTime(4, 0);
        handler.ownerSweep(false);
        assertEq(address(drop).balance, 0);
        invariant_callsRespectErrorsEventsAndBalancePostconditions();
        invariant_allDonatedEthIsHeldOrDeliveredExactlyOnce();
        invariant_bitmapAndRecordsMatchTheFirstSuccessfulClaim();
        invariant_constantsStayFixedAndAnExpiredWindowNeverReopens();
    }

    /// @dev Deterministic handler smoke test ensures success and failure branches are reachable.
    function testHandlerTraversesEveryPhaseAndRecoversAfterRejectedSweeps() public {
        assertEq(handler.successfulClaims(), 1);
        assertEq(handler.rejectedClaims(), 1);
        for (uint8 mode; mode < 6; ++mode) {
            handler.invalidClaim(1, 1, mode, bytes32(uint256(mode)));
        }
        assertEq(handler.rejectedProofs(), 6);
        handler.claim(1, 1, 1);
        handler.claim(1, 2, 2);
        assertEq(handler.rejectedProofs(), 6, "a duplicate must not be reported as a bad proof");
        handler.ownerSweep(false);
        handler.unauthorizedSweep(2, true);
        handler.invalidRecipientSweep(false);
        handler.rejectingSweep();
        invariant_callsRespectErrorsEventsAndBalancePostconditions();
        invariant_bitmapAndRecordsMatchTheFirstSuccessfulClaim();

        handler.advanceTime(3, 0);
        handler.claim(17, 2, 2);
        assertEq(handler.successfulClaims(), 3);
        handler.advanceTime(4, 0);
        handler.claim(2, 2, 0);
        handler.unauthorizedSweep(1, false);
        handler.invalidRecipientSweep(true);
        handler.rejectingSweep();
        assertEq(address(drop).balance, 1 ether);
        handler.ownerSweep(true);
        assertEq(handler.receiver().received(), 1 ether);
        handler.rejectingSweep(); // Empty balance: no recipient callback.
        handler.donate(2, 1);
        handler.ownerSweep(false);
        assertEq(handler.recipient().balance, 1);
        assertEq(handler.successfulSweeps(), 3);
        assertEq(handler.rejectedSweeps(), 7);
        assertEq(handler.rejectedClaims(), 9);
        afterInvariant();
    }
}
