/**
 * Move ownership of the TPIX Chain admin contracts from the owner EOA to a
 * TimelockController (TPIXOwnerTimelock) with a 48-hour delay.
 *
 * Used by scripts/handover-to-timelock.js (hardhat run) and test/TimelockHandover.test.js.
 * Every step reads the chain first and skips what is already done, so any mode can be re-run.
 *
 * Order (acceptOwnership on Ownable2Step must be sent BY the new owner = the timelock):
 *   deploy    TPIXOwnerTimelock(minDelay 0, proposer = executor = EOA, admin = none → self-administered)
 *             then grantRole(CANCELLER_ROLE, backup) through the timelock (delay 0)
 *   transfer  setGuardian(EOA, true) on the bridge contracts that have guardians (so the EOA keeps
 *             its instant pause after it stops being owner), then transferOwnership(timelock) /
 *             setFeeToSetter(timelock)
 *   accept    schedule + execute acceptOwnership() through the timelock (delay still 0)
 *   finalize  schedule + execute updateDelay(MIN_DELAY) through the timelock — the LAST step,
 *             after that every owner action waits MIN_DELAY. Then verify on-chain.
 *
 * Executor = the owner EOA only (not open): an "open" executor lets anyone run a ready action the
 * moment the delay ends, which takes away the owner's last chance to cancel at the end of the
 * window and lets a third party pick the exact block. The EOA is the only proposer anyway, so an
 * open executor would not help if that key is lost.
 */

const fs = require("fs");
const path = require("path");

const DEFAULT_MIN_DELAY = 172800n; // 48 h
const EXPECTED_CHAIN_ID = 4289;

/** Contracts handed to the timelock. `guardians: true` = has guardian pause (must stay instant). */
const CORE_TARGETS = [
    { name: "USDT_TPIX", guardians: false },
    { name: "TPIXBridgeMinter", guardians: true },
    { name: "TPIXBridgeVault", guardians: true },
    { name: "NodeRegistryV2", guardians: false },
    { name: "TPIXDEXFactory", guardians: false, kind: "feeToSetter" },
];
/**
 * Only with INCLUDE_KYC=1. ValidatorKYC stays with the owner EOA by default: submitKYC / approveKYC /
 * rejectKYC / eraseKYCData are onlyOwner and the web admin (Admin → Validator KYC) signs them with the
 * owner wallet for every applicant. Behind the timelock each of those would wait MIN_DELAY (48 h), and
 * a PDPA erasure request could not be honoured promptly. Hand it over only after KYC moves to its own
 * role/contract, or if a 48 h wait per approval is really wanted.
 */
const KYC_TARGETS = [{ name: "ValidatorKYC", guardians: false }];
/** Owned by a different key (0xBa46…D50a) — only with INCLUDE_FACTORIES=1, and that key must sign `transfer`. */
const FACTORY_TARGETS = [
    { name: "TPIXTokenFactoryV2", guardians: false },
    { name: "TPIXNFTFactory", guardians: false },
];

const OWNABLE_ABI = [
    "function owner() view returns (address)",
    "function pendingOwner() view returns (address)",
    "function transferOwnership(address)",
    "function acceptOwnership()",
];
const FEE_SETTER_ABI = [
    "function feeToSetter() view returns (address)",
    "function setFeeToSetter(address)",
    "function setFeeTo(address)",
];
const GUARDIAN_ABI = [
    "function guardians(address) view returns (bool)",
    "function setGuardian(address,bool)",
    "function pause()",
    "function paused() view returns (bool)",
];

// TimelockController.OperationState
const OP = { Unset: 0, Waiting: 1, Ready: 2, Done: 3 };

const MODES = ["plan", "deploy", "transfer", "accept", "finalize", "verify"];

// ─────────────────────────────────────────────────────────────────────────────
// config
// ─────────────────────────────────────────────────────────────────────────────

function parseAddress(ethers, raw, label) {
    const v = String(raw || "").trim();
    if (!/^0x[0-9a-fA-F]{40}$/.test(v)) throw new Error(`${label} is not an address: "${v}"`);
    return ethers.getAddress(v.toLowerCase());
}

function loadRegistry(registryPath) {
    return JSON.parse(fs.readFileSync(registryPath, "utf8"));
}

/**
 * Build the config from env + deployed-contracts.json.
 *   HANDOVER_MODE      plan (default) | deploy | transfer | accept | finalize | verify
 *   MIN_DELAY          seconds, default 172800
 *   BACKUP_CANCELLER   required for every mode except plan
 *   TIMELOCK           optional — reuse this timelock (else the record in deployments/)
 *   TIMELOCK_OVERRIDE  1 = let `deploy` adopt / `transfer` use a TIMELOCK that differs from the record
 *                      (code hash is still checked; without it `deploy` never rewrites the record to another address)
 *   CONFIRM_ONE_STEP   comma list of one-step Ownable targets `transfer` may hand over (e.g. ValidatorKYC) —
 *                      transferOwnership on those is final at once, there is no accept step to catch a mistake
 *   OWNER_EOA          optional — default: `owner` of NodeRegistryV2 in the registry
 *   GUARDIANS          comma list kept/added as guardian on the bridge contracts before transfer
 *                      (default: OWNER_EOA; "none" = do not touch guardians)
 *   INCLUDE_KYC        1 = also hand over ValidatorKYC (off by default — see KYC_TARGETS)
 *   INCLUDE_FACTORIES  1 = also hand over TPIXTokenFactoryV2 / TPIXNFTFactory (off by default)
 */
function configFromEnv({ ethers, env, registryPath, recordDir }) {
    const registry = loadRegistry(registryPath);
    const byName = (name) => (registry.contracts || []).find((c) => c.name === name);

    const mode = (env.HANDOVER_MODE || "plan").trim().toLowerCase();
    if (!MODES.includes(mode)) throw new Error(`HANDOVER_MODE must be one of ${MODES.join(", ")} — got "${mode}"`);

    const rawDelay = (env.MIN_DELAY || "").trim() || DEFAULT_MIN_DELAY.toString();
    if (!/^\d+$/.test(rawDelay)) throw new Error(`MIN_DELAY must be whole seconds — got "${rawDelay}"`);
    const minDelay = BigInt(rawDelay);

    const ownerEoa = env.OWNER_EOA
        ? parseAddress(ethers, env.OWNER_EOA, "OWNER_EOA")
        : parseAddress(ethers, (byName("NodeRegistryV2") || {}).owner, "registry NodeRegistryV2.owner");

    const backupCanceller = env.BACKUP_CANCELLER ? parseAddress(ethers, env.BACKUP_CANCELLER, "BACKUP_CANCELLER") : null;
    if (!backupCanceller && mode !== "plan") throw new Error("BACKUP_CANCELLER is required (address of the backup wallet that may cancel)");

    const timelock = env.TIMELOCK ? parseAddress(ethers, env.TIMELOCK, "TIMELOCK") : null;
    const allowTimelockOverride = /^(1|true|yes)$/i.test((env.TIMELOCK_OVERRIDE || "").trim());
    const confirmOneStep = (env.CONFIRM_ONE_STEP || "")
        .split(",")
        .map((s) => s.trim())
        .filter(Boolean);

    let guardians = [ownerEoa];
    const rawG = (env.GUARDIANS || "").trim();
    if (rawG.toLowerCase() === "none") guardians = [];
    else if (rawG) guardians = rawG.split(",").map((g, i) => parseAddress(ethers, g, `GUARDIANS[${i}]`));

    const includeKyc = /^(1|true|yes)$/i.test((env.INCLUDE_KYC || "").trim());
    const includeFactories = /^(1|true|yes)$/i.test((env.INCLUDE_FACTORIES || "").trim());
    const wanted = [...CORE_TARGETS, ...(includeKyc ? KYC_TARGETS : []), ...(includeFactories ? FACTORY_TARGETS : [])];
    const targets = [];
    for (const t of wanted) {
        const entry = byName(t.name);
        if (!entry) throw new Error(`${t.name} is not in ${path.basename(registryPath)}`);
        targets.push({ ...t, address: parseAddress(ethers, entry.address, `${t.name}.address`) });
    }

    // everything else in the registry — plan mode reports the ones the EOA also controls
    const others = (registry.contracts || [])
        .filter((c) => !targets.some((t) => t.name === c.name) && /^0x[0-9a-fA-F]{40}$/.test(c.address || ""))
        .map((c) => ({ name: c.name, address: ethers.getAddress(c.address.toLowerCase()) }));

    return {
        mode,
        expectedChainId: EXPECTED_CHAIN_ID,
        minDelay,
        ownerEoa,
        backupCanceller,
        timelock,
        allowTimelockOverride,
        confirmOneStep,
        guardians,
        includeKyc,
        includeFactories,
        targets,
        others,
        recordPath: path.join(recordDir, `timelock-${EXPECTED_CHAIN_ID}.json`),
    };
}

// ─────────────────────────────────────────────────────────────────────────────
// helpers
// ─────────────────────────────────────────────────────────────────────────────

const ZERO = "0x0000000000000000000000000000000000000000";
const same = (a, b) => !!a && !!b && a.toLowerCase() === b.toLowerCase();

/**
 * true only when the error proves the contract has no such view function:
 *   CALL_EXCEPTION with no revert data  — the call reverted (no matching selector, no fallback)
 *   BAD_DATA with value "0x"            — the call "succeeded" with an empty return (fallback / no code)
 * Anything else (timeout, NETWORK_ERROR, SERVER_ERROR, a revert WITH data …) is not proof.
 */
function isMissingFunction(e) {
    if (!e) return false;
    if (e.code === "CALL_EXCEPTION") return e.data == null || e.data === "0x";
    if (e.code === "BAD_DATA") return e.value === "0x" || e.value == null;
    // Hardhat's in-process network throws a SolidityError (no ethers code) for the same empty revert
    // with data "0x"; a plain Error without that data field is NOT accepted
    if (e.code == null && e.data === "0x" && /revert/i.test(String(e.message || ""))) return true;
    // Polygon Edge (TPIX Chain, seen 2026-11-30) answers an eth_call revert with JSON-RPC error
    // -32600 "execution was reverted" and no data; hardhat-ethers passes it through as a ProviderError
    // with that numeric code. A numeric code means the node itself answered — not a transport failure.
    if (typeof e.code === "number" && /revert/i.test(String(e.message || "")) && (e.data == null || e.data === "0x")) return true;
    return false;
}

/**
 * Call an optional view function. Returns undefined when the contract does not have it; rethrows
 * every other error so a flaky RPC cannot make a two-step (Ownable2Step) contract look one-step —
 * `accept` would then skip it and leave the handover half-done.
 */
async function tryCall(fn, label) {
    try {
        return await fn();
    } catch (e) {
        if (isMissingFunction(e)) return undefined;
        throw new Error(
            `could not read ${label || "a view function"} (${e.code || "error"}: ${e.shortMessage || e.message}) — ` +
                "RPC/network problem, not treating it as missing; fix the connection and re-run"
        );
    }
}

function readRecord(recordPath) {
    if (!recordPath || !fs.existsSync(recordPath)) return null;
    return JSON.parse(fs.readFileSync(recordPath, "utf8"));
}

function writeRecord(recordPath, data) {
    if (!recordPath) return;
    fs.mkdirSync(path.dirname(recordPath), { recursive: true });
    fs.writeFileSync(recordPath, JSON.stringify(data, null, 2) + "\n");
}

/** ctx = { ethers, signer (may be null in plan), config, log } */
async function checkChain(ctx) {
    const chainId = Number((await ctx.ethers.provider.getNetwork()).chainId);
    if (chainId !== ctx.config.expectedChainId) {
        throw new Error(`wrong chain: connected to ${chainId}, this handover is only for ${ctx.config.expectedChainId}`);
    }
    return chainId;
}

function timelockAddress(ctx) {
    if (ctx.config.timelock) return ctx.config.timelock;
    const rec = readRecord(ctx.config.recordPath);
    if (rec && rec.address) return ctx.ethers.getAddress(rec.address.toLowerCase());
    return null;
}

async function timelockAt(ctx, address) {
    return ctx.ethers.getContractAt("TPIXOwnerTimelock", address, ctx.signer || ctx.ethers.provider);
}

async function roles(tl) {
    return {
        ADMIN: await tl.DEFAULT_ADMIN_ROLE(),
        PROPOSER: await tl.PROPOSER_ROLE(),
        EXECUTOR: await tl.EXECUTOR_ROLE(),
        CANCELLER: await tl.CANCELLER_ROLE(),
    };
}

/** Read one target: who controls it, whether it is two-step, its code. */
async function readTarget(ctx, t) {
    const { ethers } = ctx;
    const code = await ethers.provider.getCode(t.address);
    const out = { ...t, hasCode: code !== "0x", controller: null, pendingOwner: null, twoStep: false };
    if (!out.hasCode) return out;
    if (t.kind === "feeToSetter") {
        const c = new ethers.Contract(t.address, FEE_SETTER_ABI, ethers.provider);
        out.controller = await c.feeToSetter();
        out.kind = "feeToSetter";
        return out;
    }
    const c = new ethers.Contract(t.address, OWNABLE_ABI, ethers.provider);
    out.controller = await c.owner();
    const pending = await tryCall(() => c.pendingOwner(), `${t.name}.pendingOwner()`);
    out.twoStep = pending !== undefined;
    out.pendingOwner = pending === undefined ? null : pending;
    out.kind = out.twoStep ? "ownable2step" : "ownable";
    if (t.guardians) {
        const g = new ethers.Contract(t.address, GUARDIAN_ABI, ethers.provider);
        out.guardianStatus = {};
        for (const addr of ctx.config.guardians) out.guardianStatus[addr] = await g.guardians(addr);
        out.paused = await g.paused();
    }
    return out;
}

/** true when the timelock fully controls the target (owner = timelock and nothing pending). */
function handedOver(r, tl) {
    if (!tl || !r.hasCode) return false;
    if (!same(r.controller, tl)) return false;
    return !r.twoStep || r.pendingOwner === ZERO;
}

/**
 * Run one call through the timelock: schedule (with the timelock's current min delay) and execute
 * when ready. Idempotent — the operation id is fixed by `label`, so a re-run finds the same operation.
 * Returns "executed" | "done-before" | "waiting".
 */
async function throughTimelock(ctx, tl, target, data, label) {
    const { ethers, signer, log } = ctx;
    const salt = ethers.id(`tpix-timelock-handover:${label}`);
    const pred = ethers.ZeroHash;
    const id = await tl.hashOperation(target, 0, data, pred, salt);
    let state = Number(await tl.getOperationState(id));
    if (state === OP.Done) {
        log(`   ${label}: timelock operation already executed earlier`);
        return "done-before";
    }
    if (state === OP.Unset) {
        const delay = await tl.getMinDelay();
        await (await tl.connect(signer).schedule(target, 0, data, pred, salt, delay)).wait();
        log(`   ${label}: scheduled (delay ${delay}s) id ${id}`);
        state = Number(await tl.getOperationState(id));
    }
    if (state === OP.Waiting) {
        // delay 0 on a live chain: ready as soon as the next block lands — wait up to ~60 s for it
        const ts = Number(await tl.getTimestamp(id));
        const head = await ethers.provider.getBlock("latest");
        if (ts - Number(head.timestamp) <= 30) {
            for (let i = 0; i < 30 && state === OP.Waiting; i++) {
                await new Promise((res) => setTimeout(res, 2000));
                state = Number(await tl.getOperationState(id));
            }
        }
    }
    if (state === OP.Waiting) {
        const ts = await tl.getTimestamp(id);
        log(`   ${label}: waiting — executable after ${new Date(Number(ts) * 1000).toISOString()} — re-run this mode then`);
        return "waiting";
    }
    await (await tl.connect(signer).execute(target, 0, data, pred, salt)).wait();
    log(`   ${label}: executed through the timelock ✓`);
    return "executed";
}

async function requireSigner(ctx, who) {
    if (!ctx.signer) throw new Error("no signer — set DEPLOYER_KEY");
    if (who && !same(ctx.signer.address, who)) {
        throw new Error(`this step must be signed by ${who} — the signer is ${ctx.signer.address}`);
    }
}

async function requireTimelock(ctx) {
    const addr = timelockAddress(ctx);
    if (!addr) throw new Error("no timelock yet — run HANDOVER_MODE=deploy first (or set TIMELOCK)");
    if ((await ctx.ethers.provider.getCode(addr)) === "0x") throw new Error(`timelock ${addr} has no code on this chain`);
    const tl = await timelockAt(ctx, addr);
    const r = await roles(tl);
    // the EOA must be able to propose + execute, otherwise handing ownership over locks it out
    if (!(await tl.hasRole(r.PROPOSER, ctx.config.ownerEoa)) || !(await tl.hasRole(r.EXECUTOR, ctx.config.ownerEoa))) {
        throw new Error(`timelock ${addr} does not give PROPOSER + EXECUTOR to ${ctx.config.ownerEoa} — refusing`);
    }
    return { tl, addr, r };
}

/** Zero the byte ranges solc fills in at deploy time (immutables) — hex string without 0x. */
function maskImmutables(hex, immutableReferences) {
    const bytes = Buffer.from(hex.replace(/^0x/, ""), "hex");
    for (const refs of Object.values(immutableReferences || {})) {
        for (const { start, length } of refs) bytes.fill(0, start, start + length);
    }
    return bytes;
}

/**
 * Prove `addr` is a TPIXOwnerTimelock built from this repo's source, before anything is handed to it.
 *
 * Method: compare the live runtime code with the compiled artifact's `deployedBytecode`.
 *  - Runtime code does not contain constructor arguments (minDelay / proposers / executors / admin
 *    only go to storage), so a correct deploy with any args has the same runtime code.
 *  - Immutables WOULD be patched into the runtime code at deploy time. OZ 5 TimelockController has
 *    none today, but we still read `immutableReferences` from the build info and zero those byte
 *    ranges in BOTH codes before hashing, so the check stays sound if a future OZ adds one.
 *  - The trailing CBOR metadata (source hash + compiler) is part of the comparison on purpose: a
 *    look-alike contract with the same ABI and roles (e.g. a plain TimelockController or a fork
 *    with a backdoor) has a different hash and is refused.
 * Roles are checked separately by requireTimelock (code proves WHAT it is, roles prove WHO runs it).
 * If the compiler settings change after the live deploy the hashes differ too — rebuild with the
 * settings used for the deploy rather than bypassing this.
 */
async function requireTimelockCode(ctx, addr) {
    const artifacts = ctx.artifacts || require("hardhat").artifacts;
    const art = await artifacts.readArtifact("TPIXOwnerTimelock");
    const fqn = `${art.sourceName}:${art.contractName}`;
    const info = await artifacts.getBuildInfo(fqn);
    const refs =
        (info && info.output.contracts[art.sourceName][art.contractName].evm.deployedBytecode.immutableReferences) || {};

    const live = await ctx.ethers.provider.getCode(addr);
    const liveMasked = maskImmutables(live, refs);
    const wantMasked = maskImmutables(art.deployedBytecode, refs);
    const liveHash = ctx.ethers.keccak256(liveMasked);
    const wantHash = ctx.ethers.keccak256(wantMasked);
    if (liveHash !== wantHash) {
        throw new Error(
            `timelock ${addr} code hash ${liveHash} is not the compiled TPIXOwnerTimelock (${wantHash}) — refusing to hand anything to it`
        );
    }
    return liveHash;
}

/**
 * Before any ownership leaves the EOA: the timelock must be the one `deploy` recorded (unless
 * TIMELOCK_OVERRIDE=1), must be real TPIXOwnerTimelock code, and must give the EOA its roles.
 * requireTimelock alone only checks roles, which any contract can fake.
 */
async function requireTrustedTimelock(ctx) {
    const rec = readRecord(ctx.config.recordPath);
    const recorded = rec && rec.address ? ctx.ethers.getAddress(rec.address.toLowerCase()) : null;
    const chosen = timelockAddress(ctx);
    if (!ctx.config.allowTimelockOverride) {
        if (!recorded) {
            throw new Error(`no timelock record at ${ctx.config.recordPath} — run HANDOVER_MODE=deploy (or set TIMELOCK_OVERRIDE=1 to trust TIMELOCK)`);
        }
        if (!same(chosen, recorded)) {
            throw new Error(`TIMELOCK ${chosen} is not the recorded timelock ${recorded} — refusing (TIMELOCK_OVERRIDE=1 if this is really intended)`);
        }
    }
    const res = await requireTimelock(ctx);
    await requireTimelockCode(ctx, res.addr);
    return res;
}

// ─────────────────────────────────────────────────────────────────────────────
// modes
// ─────────────────────────────────────────────────────────────────────────────

/** Read-only report. Sends nothing. */
async function plan(ctx) {
    const { config, log, ethers } = ctx;
    const chainId = await checkChain(ctx);
    const tlAddr = timelockAddress(ctx);
    log(`chain ${chainId} · owner EOA ${config.ownerEoa} · signer ${ctx.signer ? ctx.signer.address : "(none)"}`);
    log(`target delay ${config.minDelay}s (${Number(config.minDelay) / 3600} h) · backup canceller ${config.backupCanceller || "(BACKUP_CANCELLER not set)"}`);
    log(`guardians kept on the bridge contracts: ${config.guardians.length ? config.guardians.join(", ") : "(none — GUARDIANS=none)"}`);
    log(
        `ValidatorKYC: ${
            config.includeKyc
                ? "INCLUDED — every submit/approve/reject/erase KYC will wait the full delay"
                : "stays with the owner EOA (web admin signs KYC approvals with it; INCLUDE_KYC=1 to hand it over too)"
        }`
    );
    log(`factories (TPIXTokenFactoryV2 / TPIXNFTFactory): ${config.includeFactories ? "INCLUDED" : "skipped (INCLUDE_FACTORIES not set)"}`);

    const status = { chainId, timelock: null, targets: [], others: [] };
    if (tlAddr && (await ethers.provider.getCode(tlAddr)) !== "0x") {
        const tl = await timelockAt(ctx, tlAddr);
        const r = await roles(tl);
        status.timelock = {
            address: tlAddr,
            minDelay: await tl.getMinDelay(),
            eoaProposer: await tl.hasRole(r.PROPOSER, config.ownerEoa),
            eoaExecutor: await tl.hasRole(r.EXECUTOR, config.ownerEoa),
            backupCanceller: config.backupCanceller ? await tl.hasRole(r.CANCELLER, config.backupCanceller) : false,
            selfAdmin: await tl.hasRole(r.ADMIN, tlAddr),
            eoaAdmin: await tl.hasRole(r.ADMIN, config.ownerEoa),
        };
        const s = status.timelock;
        log(`\ntimelock ${tlAddr}: minDelay ${s.minDelay}s · EOA proposer ${s.eoaProposer} · executor ${s.eoaExecutor} · backup canceller ${s.backupCanceller} · self-admin ${s.selfAdmin} · EOA admin ${s.eoaAdmin}`);
    } else {
        log(`\ntimelock: ${tlAddr ? `${tlAddr} (NO CODE on this chain)` : "not deployed yet"}`);
    }

    log("\ncontracts:");
    for (const t of config.targets) {
        const r = await readTarget(ctx, t);
        status.targets.push(r);
        if (!r.hasCode) {
            log(`  ${t.name.padEnd(20)} ${t.address}  NO CODE`);
            continue;
        }
        const ctl = r.kind === "feeToSetter" ? "feeToSetter" : "owner";
        let line = `  ${t.name.padEnd(20)} ${t.address}  ${r.kind.padEnd(12)} ${ctl} ${r.controller}`;
        if (r.twoStep) line += `  pending ${r.pendingOwner}`;
        if (handedOver(r, tlAddr)) line += "  ✓ timelock";
        else if (!same(r.controller, config.ownerEoa) && !same(r.controller, tlAddr)) line += "  ⚠ controlled by another key";
        log(line);
        if (r.guardianStatus) {
            const gs = Object.entries(r.guardianStatus).map(([a, ok]) => `${a}=${ok}`).join(" ");
            log(`  ${"".padEnd(20)} guardians: ${gs || "(none checked)"} · paused ${r.paused}`);
        }
    }

    // anything else in the registry the EOA controls
    for (const o of config.others) {
        if ((await ethers.provider.getCode(o.address)) === "0x") continue;
        const own = await tryCall(() => new ethers.Contract(o.address, OWNABLE_ABI, ethers.provider).owner(), `${o.name}.owner()`);
        const fts = await tryCall(() => new ethers.Contract(o.address, FEE_SETTER_ABI, ethers.provider).feeToSetter(), `${o.name}.feeToSetter()`);
        if (same(own, config.ownerEoa) || same(fts, config.ownerEoa)) status.others.push(o);
    }
    if (status.others.length) {
        log("\nALSO controlled by the owner EOA but NOT part of this handover:");
        for (const o of status.others) log(`  ${o.name} ${o.address}`);
    }

    log("\nsteps (each mode is safe to re-run; set the same env every time):");
    log("  1. HANDOVER_MODE=deploy    deploy TPIXOwnerTimelock (delay 0) + grant CANCELLER to the backup");
    log("  2. HANDOVER_MODE=transfer  setGuardian(GUARDIANS) on Minter/Vault, transferOwnership / setFeeToSetter → timelock");
    log("     (timelock must match the record + code hash; with INCLUDE_KYC=1 also CONFIRM_ONE_STEP=ValidatorKYC — one-step Ownable, final at once)");
    log("  3. HANDOVER_MODE=accept    acceptOwnership() through the timelock (delay 0)");
    log(`  4. HANDOVER_MODE=finalize  updateDelay(${config.minDelay}) through the timelock, then verify`);
    log("  (HANDOVER_MODE=verify re-checks everything any time)");
    return status;
}

async function deploy(ctx) {
    const { config, log, ethers } = ctx;
    await checkChain(ctx);
    if (same(config.backupCanceller, config.ownerEoa)) throw new Error("BACKUP_CANCELLER must be a different wallet from the owner EOA");

    // The record written below is what `transfer` trusts, so adopting an address here gets the same
    // gate as `transfer`: only the recorded timelock unless TIMELOCK_OVERRIDE=1, and only real
    // TPIXOwnerTimelock code either way — checked BEFORE the record is (re)written.
    const prev = readRecord(config.recordPath) || {};
    const recorded = prev.address ? ethers.getAddress(prev.address.toLowerCase()) : null;
    let addr = timelockAddress(ctx);
    let deployTx = null;
    if (addr) {
        if (!same(addr, recorded) && !config.allowTimelockOverride) {
            throw new Error(
                recorded
                    ? `TIMELOCK ${addr} is not the recorded timelock ${recorded} — refusing to overwrite the record (TIMELOCK_OVERRIDE=1 if this is really intended)`
                    : `no timelock record at ${config.recordPath} — unset TIMELOCK to deploy a new one, or set TIMELOCK_OVERRIDE=1 to adopt ${addr}`
            );
        }
        if ((await ethers.provider.getCode(addr)) === "0x") throw new Error(`timelock ${addr} has no code — remove the record or fix TIMELOCK`);
        await requireTimelockCode(ctx, addr);
        log(`timelock already at ${addr} — reusing (code is the compiled TPIXOwnerTimelock)`);
    } else {
        await requireSigner(ctx, config.ownerEoa);
        const F = await ethers.getContractFactory("TPIXOwnerTimelock", ctx.signer);
        // delay 0 for the handover, raised to MIN_DELAY by `finalize` as the last step
        const tl = await F.deploy(0, [config.ownerEoa], [config.ownerEoa], ethers.ZeroAddress);
        await tl.waitForDeployment();
        addr = await tl.getAddress();
        deployTx = tl.deploymentTransaction() ? tl.deploymentTransaction().hash : null;
        log(`TPIXOwnerTimelock deployed at ${addr}`);
    }

    // pin the address for the rest of this step (the record is written just below)
    const { tl, r } = await requireTimelock({ ...ctx, config: { ...config, timelock: addr } });

    // the record holds addresses only — never a key
    writeRecord(config.recordPath, {
        name: "TPIXOwnerTimelock",
        chainId: config.expectedChainId,
        address: addr,
        sourceFile: "contracts/src/governance/TPIXOwnerTimelock.sol",
        targetMinDelay: config.minDelay.toString(),
        proposer: config.ownerEoa,
        executor: config.ownerEoa,
        cancellers: [config.ownerEoa, config.backupCanceller],
        admin: "self (no external admin)",
        deployTx: deployTx || prev.deployTx || null,
        recordedAt: prev.recordedAt || new Date().toISOString(),
    });

    if (await tl.hasRole(r.CANCELLER, config.backupCanceller)) {
        log(`backup ${config.backupCanceller} already has CANCELLER_ROLE`);
    } else {
        await requireSigner(ctx, config.ownerEoa);
        const data = tl.interface.encodeFunctionData("grantRole", [r.CANCELLER, config.backupCanceller]);
        await throughTimelock(ctx, tl, addr, data, `grantCanceller:${config.backupCanceller}`);
    }
    return addr;
}

async function transfer(ctx) {
    const { config, log, ethers } = ctx;
    await checkChain(ctx);
    await requireSigner(ctx);
    const { addr: tlAddr } = await requireTrustedTimelock(ctx);
    const me = ctx.signer.address;
    const results = {};

    // read everything first, refuse before ANY transaction if a one-step handover is not confirmed
    const reads = [];
    for (const t of config.targets) {
        const r = await readTarget(ctx, t);
        if (!r.hasCode) throw new Error(`${t.name} ${t.address} has no code on this chain`);
        reads.push(r);
    }
    const confirmed = config.confirmOneStep || [];
    const unconfirmed = reads.filter(
        (r) => r.kind === "ownable" && !handedOver(r, tlAddr) && same(r.controller, me) && !confirmed.includes(r.name)
    );
    if (unconfirmed.length) {
        const names = unconfirmed.map((r) => r.name).join(",");
        throw new Error(
            `${names}: one-step transferOwnership is final at once (no accept step) — set CONFIRM_ONE_STEP=${names} to confirm`
        );
    }

    for (const r of reads) {
        const t = r;
        if (handedOver(r, tlAddr) || (r.twoStep && same(r.pendingOwner, tlAddr))) {
            log(`  ${t.name}: already ${handedOver(r, tlAddr) ? "owned by" : "pending to"} the timelock — skip`);
            results[t.name] = "skip";
            continue;
        }
        if (!same(r.controller, me)) {
            log(`  ${t.name}: controlled by ${r.controller}, not the signer — skip (that key must run transfer)`);
            results[t.name] = "not-signer";
            continue;
        }

        // keep the instant pause: guardians must be set BEFORE the owner path goes behind the delay
        if (t.guardians) {
            const g = new ethers.Contract(t.address, GUARDIAN_ABI, ctx.signer);
            for (const addr of config.guardians) {
                if (await g.guardians(addr)) continue;
                await (await g.setGuardian(addr, true)).wait();
                log(`  ${t.name}: setGuardian(${addr}, true) ✓`);
            }
        }

        if (r.kind === "feeToSetter") {
            const c = new ethers.Contract(t.address, FEE_SETTER_ABI, ctx.signer);
            await (await c.setFeeToSetter(tlAddr)).wait();
            log(`  ${t.name}: setFeeToSetter(timelock) ✓ (one step — done)`);
        } else {
            const c = new ethers.Contract(t.address, OWNABLE_ABI, ctx.signer);
            await (await c.transferOwnership(tlAddr)).wait();
            log(`  ${t.name}: transferOwnership(timelock) ✓ ${r.twoStep ? "(pending — run accept)" : "(one step — done)"}`);
        }
        results[t.name] = "sent";
    }
    return results;
}

async function accept(ctx) {
    const { config, log, ethers } = ctx;
    await checkChain(ctx);
    await requireSigner(ctx, config.ownerEoa);
    const { tl, addr: tlAddr } = await requireTimelock(ctx);
    const iface = new ethers.Interface(OWNABLE_ABI);
    const results = {};
    for (const t of config.targets) {
        const r = await readTarget(ctx, t);
        if (!r.twoStep) continue;
        if (handedOver(r, tlAddr)) {
            log(`  ${t.name}: already owned by the timelock — skip`);
            results[t.name] = "skip";
            continue;
        }
        if (!same(r.pendingOwner, tlAddr)) {
            log(`  ${t.name}: pendingOwner is ${r.pendingOwner}, not the timelock — run transfer first`);
            results[t.name] = "not-pending";
            continue;
        }
        results[t.name] = await throughTimelock(ctx, tl, t.address, iface.encodeFunctionData("acceptOwnership"), `accept:${t.name}:${t.address}`);
    }
    return results;
}

/** On-chain checks. Returns a list of problems (empty = all good). Sends nothing. */
async function verify(ctx) {
    const { config, log, ethers } = ctx;
    await checkChain(ctx);
    const problems = [];
    const tlAddr = timelockAddress(ctx);
    if (!tlAddr || (await ethers.provider.getCode(tlAddr)) === "0x") return ["timelock not deployed"];
    const tl = await timelockAt(ctx, tlAddr);
    const r = await roles(tl);

    const delay = await tl.getMinDelay();
    if (delay !== config.minDelay) problems.push(`getMinDelay() = ${delay}, expected ${config.minDelay}`);
    if (!(await tl.hasRole(r.ADMIN, tlAddr))) problems.push("timelock is not its own admin");
    if (await tl.hasRole(r.ADMIN, config.ownerEoa)) problems.push("owner EOA still holds DEFAULT_ADMIN_ROLE on the timelock");
    if (!(await tl.hasRole(r.PROPOSER, config.ownerEoa))) problems.push("owner EOA is not proposer");
    if (!(await tl.hasRole(r.EXECUTOR, config.ownerEoa))) problems.push("owner EOA is not executor");
    if (await tl.hasRole(r.EXECUTOR, ethers.ZeroAddress)) problems.push("executor role is open to everyone");
    if (config.backupCanceller && !(await tl.hasRole(r.CANCELLER, config.backupCanceller))) problems.push("backup is not canceller");
    if (config.backupCanceller && (await tl.hasRole(r.PROPOSER, config.backupCanceller))) problems.push("backup must not be proposer");

    for (const t of config.targets) {
        const rt = await readTarget(ctx, t);
        if (!rt.hasCode) {
            problems.push(`${t.name}: no code`);
            continue;
        }
        if (!same(rt.controller, tlAddr)) problems.push(`${t.name}: ${rt.kind === "feeToSetter" ? "feeToSetter" : "owner"} is ${rt.controller}, not the timelock`);
        if (rt.twoStep && rt.pendingOwner !== ZERO) problems.push(`${t.name}: pendingOwner is ${rt.pendingOwner}, expected 0x0`);

        // the EOA must no longer pass the owner check (eth_call only — nothing is sent)
        const data =
            rt.kind === "feeToSetter"
                ? new ethers.Interface(FEE_SETTER_ABI).encodeFunctionData("setFeeTo", [config.ownerEoa])
                : new ethers.Interface(OWNABLE_ABI).encodeFunctionData("transferOwnership", [config.ownerEoa]);
        let passes;
        try {
            await ethers.provider.call({ from: config.ownerEoa, to: t.address, data });
            passes = true;
        } catch (e) {
            // network trouble is not proof of a revert — only accept a real revert
            const reverted = e.code === "CALL_EXCEPTION" || /revert|VM Exception/i.test(String(e.message || ""));
            if (!reverted) throw e;
            passes = false;
        }
        if (passes) problems.push(`${t.name}: owner EOA still passes the owner check`);

        if (rt.guardianStatus && config.guardians.length && !Object.values(rt.guardianStatus).some(Boolean)) {
            problems.push(`${t.name}: none of GUARDIANS is a guardian — nobody can pause it instantly`);
        }
    }
    if (problems.length) {
        log("verify: PROBLEMS");
        for (const p of problems) log(`  ✗ ${p}`);
    } else {
        log(`verify: OK — timelock ${tlAddr} owns every target, delay ${delay}s, EOA no longer passes onlyOwner`);
    }
    return problems;
}

async function finalize(ctx) {
    const { config, log, ethers } = ctx;
    await checkChain(ctx);
    await requireSigner(ctx, config.ownerEoa);
    const { tl, addr: tlAddr, r } = await requireTimelock(ctx);

    // refuse to lock in the delay while anything is still half-way — fixing it later would take MIN_DELAY
    const missing = [];
    if (!(await tl.hasRole(r.CANCELLER, config.backupCanceller))) missing.push("backup CANCELLER_ROLE (run deploy)");
    for (const t of config.targets) {
        const rt = await readTarget(ctx, t);
        if (!handedOver(rt, tlAddr)) missing.push(`${t.name} (owner ${rt.controller}${rt.twoStep ? `, pending ${rt.pendingOwner}` : ""})`);
    }
    if (missing.length) throw new Error(`not finalizing — still to do: ${missing.join("; ")}`);

    const current = await tl.getMinDelay();
    if (current === config.minDelay) {
        log(`minDelay already ${current}s — nothing to finalize`);
    } else {
        const data = tl.interface.encodeFunctionData("updateDelay", [config.minDelay]);
        const res = await throughTimelock(ctx, tl, tlAddr, data, `updateDelay:${config.minDelay}`);
        if (res === "waiting") return ["updateDelay is waiting for the current delay"];
    }
    return verify(ctx);
}

async function run(ctx) {
    const mode = ctx.config.mode;
    if (mode === "plan") return plan(ctx);
    if (mode === "deploy") return deploy(ctx);
    if (mode === "transfer") return transfer(ctx);
    if (mode === "accept") return accept(ctx);
    if (mode === "finalize") return finalize(ctx);
    if (mode === "verify") return verify(ctx);
    throw new Error(`unknown mode ${mode}`);
}

module.exports = {
    DEFAULT_MIN_DELAY,
    EXPECTED_CHAIN_ID,
    CORE_TARGETS,
    KYC_TARGETS,
    FACTORY_TARGETS,
    MODES,
    configFromEnv,
    plan,
    deploy,
    transfer,
    accept,
    finalize,
    verify,
    run,
    throughTimelock,
    isMissingFunction,
    requireTimelockCode,
};
