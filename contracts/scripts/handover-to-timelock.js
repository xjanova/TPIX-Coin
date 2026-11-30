/**
 * Hand the TPIX Chain (4289) admin contracts from the owner EOA to a 48-hour TimelockController.
 *
 * Usage (PowerShell, from contracts/):
 *   $env:BACKUP_CANCELLER = "0x..."          # backup wallet — may only CANCEL scheduled actions
 *   $env:HANDOVER_MODE    = "plan"           # plan (default, read-only) | deploy | transfer | accept | finalize | verify
 *   npx hardhat run scripts/handover-to-timelock.js --network tpix
 *
 *   Write modes also need $env:DEPLOYER_KEY = the owner EOA key (0xD2eAB07809921fcB36c7AB72D7B5D8D2C12A67d7).
 *   Run deploy → transfer → accept → finalize in that order. Every mode re-reads the chain and skips
 *   what is already done, so re-running any of them is safe.
 *
 * Optional env:
 *   MIN_DELAY          seconds, default 172800 (48 h) — set by `finalize` as the very last step
 *   INCLUDE_KYC        1 = also hand over ValidatorKYC. Off by default: the web admin approves KYC with the
 *                      owner wallet (submit/approve/reject/erase are onlyOwner), so behind the timelock every
 *                      approval would wait 48 h.
 *   CONFIRM_ONE_STEP   required by `transfer` for one-step Ownable targets (transferOwnership is final at
 *                      once): ValidatorKYC when INCLUDE_KYC=1, TPIXTokenFactoryV2/TPIXNFTFactory if one-step.
 *   TIMELOCK           reuse this timelock address (default: deployments/timelock-4289.json — keep a copy of
 *                      that file; it is the only link to the timelock `deploy` made).
 *                      `deploy` and `transfer` both refuse a TIMELOCK that differs from that record unless
 *                      TIMELOCK_OVERRIDE=1, and always check that the address runs the compiled
 *                      TPIXOwnerTimelock code, was built by its constructor with proposer = executor = the
 *                      owner EOA and no admin, and gives no role to anyone but the owner EOA / backup canceller.
 *   TIMELOCK_DEPLOY_TX the tx that created TIMELOCK — needed with TIMELOCK_OVERRIDE (the record keeps it otherwise)
 *   OWNER_EOA          default: NodeRegistryV2.owner in deployed-contracts.json
 *   GUARDIANS          comma list made guardian on TPIXBridgeMinter / TPIXBridgeVault before the
 *                      handover so they can still pause instantly (default: OWNER_EOA; "none" = skip)
 *   INCLUDE_FACTORIES  1 = also TPIXTokenFactoryV2 / TPIXNFTFactory (owned by another key, which
 *                      must sign `transfer` for them). Off by default.
 *
 * Logic lives in scripts/lib/timelock-handover.js (shared with test/TimelockHandover.test.js).
 * Day-to-day use after the handover: docs/OWNER-TIMELOCK.md
 */

const hre = require("hardhat");
const path = require("path");
const handover = require("./lib/timelock-handover");

async function main() {
    const config = handover.configFromEnv({
        ethers: hre.ethers,
        env: process.env,
        registryPath: path.join(__dirname, "..", "deployed-contracts.json"),
        recordDir: path.join(__dirname, "..", "deployments"),
    });

    const [signer] = await hre.ethers.getSigners().catch(() => []);
    const local = hre.network.name === "hardhat" || hre.network.name === "localhost";
    console.log(`network ${hre.network.name}${local ? " (LOCAL — nothing here touches TPIX Chain)" : ""} · mode ${config.mode}\n`);

    const ctx = { ethers: hre.ethers, artifacts: hre.artifacts, signer: signer || null, config, log: (...a) => console.log(...a) };
    const result = await handover.run(ctx);

    if (Array.isArray(result) && result.length) process.exitCode = 1; // verify / finalize found problems
}

main().catch((e) => {
    console.error(`\n✗ ${e.shortMessage || e.message}`);
    process.exitCode = 1;
});
