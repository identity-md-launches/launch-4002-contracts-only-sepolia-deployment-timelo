// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH12} from "src/TimeLockMerkleDropH12.sol";

/// @dev Uses storage so a successful sweep must forward more than a transfer stipend.
contract H12RecordingReceiver {
    uint256 public received;
    uint256 public calls;
    address public lastSender;

    receive() external payable {
        received += msg.value;
        ++calls;
        lastSender = msg.sender;
    }
}

contract H12RejectingReceiver {
    bool public rejecting = true;
    uint256 public received;

    error RecipientRejected();

    function allowPayments() external {
        rejecting = false;
    }

    receive() external payable {
        if (rejecting) revert RecipientRejected();
        received += msg.value;
    }
}

/// @dev Refunds one wei during each nonzero sweep, exercising receive during a guarded call.
contract H12RefundingReceiver {
    uint256 public calls;

    receive() external payable {
        ++calls;
        (bool ok,) = msg.sender.call{value: 1}("");
        require(ok, "refund failed");
    }
}

contract H12Relay {
    function claim(TimeLockMerkleDropH12 drop, uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        drop.claim(index, leaf, proof);
    }

    function sweep(TimeLockMerkleDropH12 drop, address payable to) external {
        drop.sweepAfterExpiry(to);
    }
}

/// @dev Installed at the actual owner in tests to let the callback pass owner authentication.
contract H12OwnerCallback {
    uint256 public calls;
    bool public nestedSweepSucceeded;
    bytes4 public nestedSweepError;
    bool public nestedClaimSucceeded;
    bytes4 public nestedClaimError;

    receive() external payable {
        ++calls;
        // A missing guard must fail the test, not cause an unbounded recursive test receiver.
        if (calls != 1) return;
        TimeLockMerkleDropH12 drop = TimeLockMerkleDropH12(payable(msg.sender));
        bytes memory reason;
        (nestedSweepSucceeded, reason) = msg.sender.call(abi.encodeCall(drop.sweepAfterExpiry, (payable(this))));
        nestedSweepError = bytes4(reason);
        (nestedClaimSucceeded, reason) =
            msg.sender.call(abi.encodeCall(drop.claim, (513, drop.MERKLE_ROOT(), new bytes32[](0))));
        nestedClaimError = bytes4(reason);
    }
}
