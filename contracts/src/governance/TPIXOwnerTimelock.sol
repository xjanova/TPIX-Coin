// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/governance/TimelockController.sol";

/**
 * @title TPIXOwnerTimelock — owner of the TPIX Chain admin contracts (48-hour delay)
 * @author Xman Studio
 * @notice A plain OpenZeppelin TimelockController with its own name, so the explorer
 *         shows what it is. No extra logic, no extra roles.
 *
 *   proposer + canceller — the owner EOA (schedules owner actions)
 *   executor             — the owner EOA (runs them once the delay has passed)
 *   canceller            — a backup wallet (can only cancel a scheduled action)
 *   admin                — the timelock itself (role changes also wait the delay)
 *
 * Guardian pause on TPIXBridgeMinter / TPIXBridgeVault does NOT go through here —
 * guardians call pause() on those contracts directly, instantly.
 *
 * See docs/OWNER-TIMELOCK.md and scripts/handover-to-timelock.js.
 */
contract TPIXOwnerTimelock is TimelockController {
    constructor(uint256 minDelay, address[] memory proposers, address[] memory executors, address admin)
        TimelockController(minDelay, proposers, executors, admin)
    {}
}
