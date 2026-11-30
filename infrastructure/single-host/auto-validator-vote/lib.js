/**
 * lib.js — กติกาของตัวโหวต validator อัตโนมัติ (ไม่มี I/O — เทสต์ได้ทั้งหมด)
 *
 * เกณฑ์ "พร้อมโหวตเข้า" ต้องตรงกับแอปเดสก์ท็อป (TPIX-Masternode) ทุกข้อ:
 *   1. NodeRegistryV2: โหนดของกระเป๋าที่ stake  status = Active (1)  และ  tier = Validator (3)
 *   2. ValidatorKYC.isApproved(stakingWallet) = true
 *   3. มีการผูกกุญแจ {staking_wallet, validator_address, bls_public_key, node_id, message, signature, validator_signature}
 *      - signature (personal_sign) กู้คืนได้ staking_wallet
 *      - validator_signature (personal_sign ข้อความเดียวกัน) กู้คืนได้ validator_address — พิสูจน์ว่าคนผูกถือกุญแจ
 *        validator จริง (ไม่งั้นใครก็ผูกที่อยู่ของคนอื่นเข้ากับ stake ตัวเองได้ — เหมือน ValidatorKeyBindingService::bind)
 *      - message เป็นข้อความผูกกุญแจของเชน 4289 ของกระเป๋านี้ และมี validator_address + bls ตัวเดียวกัน
 *        (รูปแบบ = TPIX-Masternode electron/validator-binding.js buildBindingMessage)
 *   4. validator_address ยังไม่อยู่ในชุด IBFT ปัจจุบัน
 *
 * โหวตได้แค่ "auth" — ไม่มีทางสั่ง drop จากโค้ดนี้
 *
 * Developed by Xman Studio
 */

'use strict';

const CHAIN_ID = 4289;
const BINDING_TITLE = 'TPIX Chain validator key binding';
const STATUS_ACTIVE = 1;
const TIER_VALIDATOR = 3;
const DEFAULT_COOLDOWN_SECONDS = 3600;
const DEFAULT_MAX_BATCH = 3;

const ADDRESS_RE = /^0x[0-9a-f]{40}$/;
const BLS_RE = /^0x[0-9a-f]{96}$/;
const NODE_ID_RE = /^16Uiu2HA[1-9A-HJ-NP-Za-km-z]{40,60}$/;
const SIG_RE = /^0x[0-9a-fA-F]{130}$/;
/** container ที่ exec เข้าได้ — ชื่อตรงตัวเท่านั้น */
const VALIDATOR_CONTAINER_RE = /^tpix-validator-[1-9]$/;
const EXEC_CONTAINER_RE = /^(tpix-validator-[1-9]|tpix-bootnode)$/;
const GRPC_RE = /^[A-Za-z0-9.-]+:\d{1,5}$/;

const lower = (v) => String(v ?? '').trim().toLowerCase();

/**
 * แยกข้อความผูกกุญแจเป็นฟิลด์ (บรรทัดแรก = ชื่อ ตามด้วย "key: value")
 * @returns {null | Record<string,string>}
 */
function parseBindingMessage(message) {
    if (typeof message !== 'string' || message.length > 2000) return null;
    const lines = message.split('\n');
    if (lines[0] !== BINDING_TITLE) return null;
    const out = {};
    for (const line of lines.slice(1)) {
        const i = line.indexOf(': ');
        if (i <= 0) return null;
        const key = line.slice(0, i);
        if (Object.prototype.hasOwnProperty.call(out, key)) return null; // ซ้ำ = ข้อความแปลก ไม่เชื่อ
        out[key] = line.slice(i + 2);
    }
    return out;
}

/**
 * ตรวจการผูกกุญแจหนึ่งแถว (ข้อ 3) — recoverAddress ฉีดเข้ามา (ethers.verifyMessage ในตัวจริง)
 * @returns {{ok:true, binding:object} | {ok:false, reason:string}}
 */
function checkBinding(raw, stakingWallet, recoverAddress) {
    if (!raw || typeof raw !== 'object') return { ok: false, reason: 'no_binding' };
    const wallet = lower(stakingWallet);
    const b = {
        staking_wallet: lower(raw.staking_wallet),
        validator_address: lower(raw.validator_address),
        bls_public_key: lower(raw.bls_public_key),
        node_id: String(raw.node_id ?? ''),
        message: raw.message,
        signature: String(raw.signature ?? ''),
        validator_signature: String(raw.validator_signature ?? ''),
    };
    if (b.staking_wallet !== wallet) return { ok: false, reason: 'binding_wallet_mismatch' };
    if (!ADDRESS_RE.test(b.validator_address)) return { ok: false, reason: 'bad_validator_address' };
    if (!BLS_RE.test(b.bls_public_key)) return { ok: false, reason: 'bad_bls_key' };
    if (!SIG_RE.test(b.signature)) return { ok: false, reason: 'bad_signature_format' };
    if (!b.validator_signature) return { ok: false, reason: 'no_validator_signature' };
    if (!SIG_RE.test(b.validator_signature)) return { ok: false, reason: 'bad_validator_signature_format' };
    if (b.validator_address === wallet) return { ok: false, reason: 'validator_is_staking_wallet' };

    const m = parseBindingMessage(b.message);
    if (!m) return { ok: false, reason: 'bad_message' };
    if (m.chain_id !== String(CHAIN_ID)) return { ok: false, reason: 'message_wrong_chain' };
    if (lower(m.staking_wallet) !== wallet) return { ok: false, reason: 'message_wallet_mismatch' };
    if (lower(m.validator_address) !== b.validator_address) return { ok: false, reason: 'message_validator_mismatch' };
    if (lower(m.bls_public_key) !== b.bls_public_key) return { ok: false, reason: 'message_bls_mismatch' };

    let recovered;
    try {
        recovered = lower(recoverAddress(b.message, b.signature));
    } catch {
        return { ok: false, reason: 'signature_unrecoverable' };
    }
    if (recovered !== wallet) return { ok: false, reason: 'signature_not_from_staking_wallet' };

    let recoveredValidator;
    try {
        recoveredValidator = lower(recoverAddress(b.message, b.validator_signature));
    } catch {
        return { ok: false, reason: 'validator_signature_unrecoverable' };
    }
    if (recoveredValidator !== b.validator_address) return { ok: false, reason: 'signature_not_from_validator_key' };

    // node_id ใช้แค่ตรวจเพียร์ก่อนโหวต — เอาจากข้อความที่เซ็นแล้วเท่านั้น
    const nodeId = m.node_id && NODE_ID_RE.test(m.node_id) ? m.node_id : null;
    return { ok: true, binding: { ...b, node_id: nodeId } };
}

/**
 * เกณฑ์ทั้ง 4 ข้อของกระเป๋าหนึ่งใบ
 *
 * @param {object} o
 * @param {string} o.stakingWallet
 * @param {{tier:number,status:number}|null} o.node      NodeRegistryV2.getNodeInfo
 * @param {boolean} o.kycApproved                          ValidatorKYC.isApproved
 * @param {object|null} o.binding                          แถวจาก /api/v1/validators/key-bindings
 * @param {Set<string>} o.validatorSet                     ที่อยู่ในชุด IBFT ปัจจุบัน (ตัวพิมพ์เล็ก)
 * @param {Function} o.recoverAddress                      (message, signature) => address
 * @returns {{eligible:boolean, reason:string, binding?:object}}
 */
function evaluateCandidate({ stakingWallet, node, kycApproved, binding, validatorSet, recoverAddress }) {
    if (!node) return { eligible: false, reason: 'no_registry_node' };
    if (Number(node.status) !== STATUS_ACTIVE) return { eligible: false, reason: 'node_not_active' };
    if (Number(node.tier) !== TIER_VALIDATOR) return { eligible: false, reason: 'not_validator_tier' };
    if (kycApproved !== true) return { eligible: false, reason: 'kyc_not_approved' };
    const checked = checkBinding(binding, stakingWallet, recoverAddress);
    if (!checked.ok) return { eligible: false, reason: checked.reason };
    if (validatorSet.has(checked.binding.validator_address)) return { eligible: false, reason: 'already_in_set', binding: checked.binding };
    return { eligible: true, reason: 'eligible', binding: checked.binding };
}

/**
 * กันการผูกที่กำกวม: กระเป๋าเดียวมีหลายแถว หรือที่อยู่ validator/BLS เดียวถูกอ้างโดยหลายกระเป๋า
 * → ไม่เชื่อทั้งหมดที่ชนกัน (เว็บควรมีแถว active แถวเดียวอยู่แล้ว ชน = มีอะไรผิด)
 * @returns {{byWallet: Map<string,object>, conflicts: Set<string>}}  conflicts = กระเป๋าที่ตัดทิ้ง
 */
function indexBindings(rows) {
    const byWallet = new Map();
    const conflicts = new Set();
    const claim = new Map(); // validator/bls → wallet
    for (const row of Array.isArray(rows) ? rows : []) {
        const w = lower(row && row.staking_wallet);
        if (!ADDRESS_RE.test(w)) continue;
        if (byWallet.has(w)) conflicts.add(w);
        byWallet.set(w, row);
        for (const k of [lower(row.validator_address), lower(row.bls_public_key)]) {
            if (!k) continue;
            const prev = claim.get(k);
            if (prev && prev !== w) { conflicts.add(prev); conflicts.add(w); }
            claim.set(k, w);
        }
    }
    for (const w of conflicts) byWallet.delete(w);
    return { byWallet, conflicts };
}

// ── ตัวจำกัดอัตรา: เสนอ auth ได้ไม่เกิน 1 ครั้ง / ผู้สมัคร / ชั่วโมง ───────────────────────

/** state = { proposals: { [validatorAddress]: unixSeconds } } */
function canPropose(state, address, now, cooldown = DEFAULT_COOLDOWN_SECONDS) {
    const last = state && state.proposals ? state.proposals[lower(address)] : undefined;
    if (!Number.isFinite(last)) return true;
    if (last > now) return false; // นาฬิกาถอยหลัง — ไม่เสี่ยง รอจนเลยเวลาที่บันทึกไว้
    return now - last >= cooldown;
}

function recordProposal(state, address, now) {
    const proposals = { ...((state && state.proposals) || {}), [lower(address)]: now };
    return { ...(state || {}), proposals };
}

/** ทิ้งบันทึกที่เก่ากว่า keep วินาที (เก็บไฟล์ให้เล็ก) */
function pruneState(state, now, keep = 7 * 24 * 3600) {
    const proposals = {};
    for (const [a, t] of Object.entries((state && state.proposals) || {})) {
        if (Number.isFinite(t) && now - t < keep) proposals[a] = t;
    }
    return { ...(state || {}), proposals };
}

/**
 * ไฟล์ state ที่อ่านมาหน้าตาถูกไหม — ผิดรูป = ไม่เชื่อ (อย่าเริ่มด้วยตัวจำกัดอัตราว่างเปล่า)
 * @returns {boolean}
 */
function isValidState(state) {
    if (!state || typeof state !== 'object' || Array.isArray(state)) return false;
    const p = state.proposals;
    if (!p || typeof p !== 'object' || Array.isArray(p)) return false;
    return Object.values(p).every((t) => Number.isFinite(t));
}

/** รวมสองบันทึก — เอาเวลาล่าสุดของแต่ละที่อยู่ (หน่วยความจำ ∪ ไฟล์) */
function mergeState(a, b) {
    const proposals = { ...((a && a.proposals) || {}) };
    for (const [addr, t] of Object.entries((b && b.proposals) || {})) {
        if (!Number.isFinite(t)) continue;
        if (!Number.isFinite(proposals[addr]) || t > proposals[addr]) proposals[addr] = t;
    }
    return { ...(a || {}), ...(b || {}), proposals };
}

/**
 * จากรายชื่อที่ผ่านเกณฑ์ → ตัดสินว่าจะเสนอใคร
 *   - อยู่ใน `ibft candidates` ของ validator ทุกตัวในเครื่องแล้ว → ข้าม (กำลังเสนออยู่)
 *   - ตัว "ใหม่" (ยังไม่อยู่ใน candidates ของ validator ตัวไหนเลย) มากกว่า maxBatch พร้อมกัน = ผิดปกติ
 *     → ไม่เสนอใครเลย + alert  (ตัวที่เสนอค้างอยู่แล้วไม่นับ — ไม่งั้นค้างไว้ 4 ตัวก็ล็อกทั้งระบบ)
 *   - เสนอไปแล้วในชั่วโมงนี้ → ข้าม
 *
 * @param {Array<{address:string}>} eligible
 * @param {object} o
 * @param {object} o.state
 * @param {number} o.now
 * @param {Map<string,Set<string>>} o.candidatesByContainer   container → ที่อยู่ที่เสนออยู่
 * @returns {{alert:string|null, propose:Array<{address:string, containers:string[]}>, skipped:Array<{address:string, reason:string}>}}
 */
function planProposals(eligible, { state, now, candidatesByContainer, cooldown = DEFAULT_COOLDOWN_SECONDS, maxBatch = DEFAULT_MAX_BATCH }) {
    const skipped = [];
    const containers = [...candidatesByContainer.keys()];
    const pendingSomewhere = (addr) => containers.some((c) => candidatesByContainer.get(c).has(addr));
    const fresh = eligible.filter((e) => !pendingSomewhere(lower(e.address)));
    if (fresh.length > maxBatch) {
        return {
            alert: `${fresh.length} new candidates eligible at once (max ${maxBatch}) — proposing none`,
            propose: [],
            skipped: eligible.map((e) => ({ address: lower(e.address), reason: 'too_many_eligible' })),
        };
    }
    const propose = [];
    for (const e of eligible) {
        const addr = lower(e.address);
        const todo = containers.filter((c) => !candidatesByContainer.get(c).has(addr));
        if (containers.length > 0 && todo.length === 0) {
            skipped.push({ address: addr, reason: 'already_in_ibft_candidates' });
            continue;
        }
        if (!canPropose(state, addr, now, cooldown)) {
            skipped.push({ address: addr, reason: 'rate_limited' });
            continue;
        }
        propose.push({ ...e, address: addr, containers: todo });
    }
    return { alert: null, propose, skipped };
}

// ── แปลงผลของ polygon-edge ──────────────────────────────────────────────────────────

/** `ibft snapshot --json` → { addresses:Set, bls:Set } หรือ null ถ้าอ่านไม่ได้/ว่าง */
function parseSnapshot(text) {
    let j;
    try { j = JSON.parse(String(text)); } catch { return null; }
    const vals = j && Array.isArray(j.validators) ? j.validators : null;
    if (!vals || vals.length === 0) return null;
    const addresses = new Set();
    const bls = new Set();
    for (const v of vals) {
        const a = lower(v.Address ?? v.address);
        if (!ADDRESS_RE.test(a)) return null;
        addresses.add(a);
        const k = lower(v.BLSPublicKey ?? v.blsPublicKey ?? v.bls);
        if (k) bls.add(k);
    }
    return { addresses, bls };
}

/** `ibft candidates --json` → Set ของที่อยู่ (อ่านแบบทนรูปแบบ: ทุก 0x+40hex ในผล) */
function parseCandidates(text) {
    return new Set((String(text).match(/0x[0-9a-fA-F]{40}/g) || []).map(lower));
}

/** `peers list --json` → Set ของ peer ID */
function parsePeers(text) {
    return new Set(String(text).match(/16Uiu2HA[1-9A-HJ-NP-Za-km-z]{40,60}/g) || []);
}

/** ชื่อ container validator ในเครื่องที่รันอยู่ (ผลของ docker ps --format {{.Names}}) */
function localValidators(psOutput, pattern = VALIDATOR_CONTAINER_RE) {
    return String(psOutput).split(/\r?\n/).map((s) => s.trim()).filter((s) => pattern.test(s)).sort();
}

// ── ด่านคำสั่ง docker: สิ่งเดียวที่โค้ดนี้ส่งเข้า docker ได้ ──────────────────────────────────
// (ด่านที่สองหลัง socket proxy — proxy กรองตาม path ของ API แต่ตรวจ argv ข้างใน exec ไม่ได้)

const PS_ARGV = ['ps', '--filter', 'status=running', '--format', '{{.Names}}'];

const same = (a, b) => a.length === b.length && a.every((x, i) => x === b[i]);

/**
 * argv ที่ส่งให้ `docker` ได้ — นอกนั้นปฏิเสธทั้งหมด:
 *   ps --filter status=running --format {{.Names}}
 *   exec <tpix-validator-[1-9]|tpix-bootnode> polygon-edge ibft snapshot|candidates --json --grpc-address <host:port>
 *   exec <tpix-validator-[1-9]>               polygon-edge ibft propose --addr <0x40> --bls <0x96> --vote auth --grpc-address <host:port>
 *   exec <tpix-validator-[1-9]|tpix-bootnode> polygon-edge peers list --json --grpc-address <host:port>   (อ่านอย่างเดียว — ด่านเพียร์)
 * @returns {boolean}
 */
function dockerArgvAllowed(argv) {
    if (!Array.isArray(argv) || !argv.every((a) => typeof a === 'string')) return false;
    if (same(argv, PS_ARGV)) return true;
    if (argv[0] !== 'exec' || !EXEC_CONTAINER_RE.test(argv[1]) || argv[2] !== 'polygon-edge') return false;
    const rest = argv.slice(3);
    const n = rest.length;
    if (n < 2 || rest[n - 2] !== '--grpc-address' || !GRPC_RE.test(rest[n - 1])) return false;
    const cmd = rest.slice(0, n - 2);
    if (same(cmd, ['ibft', 'snapshot', '--json']) || same(cmd, ['ibft', 'candidates', '--json'])) return true;
    if (same(cmd, ['peers', 'list', '--json'])) return true;
    return cmd.length === 8 && VALIDATOR_CONTAINER_RE.test(argv[1])
        && cmd[0] === 'ibft' && cmd[1] === 'propose'
        && cmd[2] === '--addr' && ADDRESS_RE.test(cmd[3])
        && cmd[4] === '--bls' && BLS_RE.test(cmd[5])
        && cmd[6] === '--vote' && cmd[7] === 'auth';
}

module.exports = {
    CHAIN_ID,
    BINDING_TITLE,
    STATUS_ACTIVE,
    TIER_VALIDATOR,
    DEFAULT_COOLDOWN_SECONDS,
    DEFAULT_MAX_BATCH,
    ADDRESS_RE,
    BLS_RE,
    parseBindingMessage,
    checkBinding,
    evaluateCandidate,
    indexBindings,
    VALIDATOR_CONTAINER_RE,
    EXEC_CONTAINER_RE,
    canPropose,
    recordProposal,
    pruneState,
    isValidState,
    mergeState,
    planProposals,
    parseSnapshot,
    parseCandidates,
    parsePeers,
    localValidators,
    dockerArgvAllowed,
};
