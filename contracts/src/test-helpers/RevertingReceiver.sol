// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// Test helper: rejects every native transfer (used to prove fee-transfer failure reverts the whole create).
contract RevertingReceiver {
    receive() external payable {
        revert("no thanks");
    }
}
