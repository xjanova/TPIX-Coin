/**
 * เทสต์เกณฑ์ + ตัวจำกัดอัตราของตัวโหวตอัตโนมัติ — ลายเซ็นจริงด้วย ethers ไม่ mock
 *
 *   cd infrastructure/single-host/auto-validator-vote && npm ci && node --test test/
 */

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { ethers } = require('ethers');
const lib = require('../lib');

// กุญแจทดสอบสาธารณะ — ห้ามใช้บนเชนจริง
const wallet = new ethers.Wallet('0x' + '11'.repeat(32));
const other = new ethers.Wallet('0x' + '22'.repeat(32));
const validatorKey = new ethers.Wallet('0x' + '33'.repeat(32));
const W = wallet.address.toLowerCase();
const V = validatorKey.address.toLowerCase();
const BLS = '0x' + 'ab'.repeat(48);
const NODE_ID = '16Uiu2HAmSmFLK2z9HhZifQ3xaZmbZkZbT3hcEodRvVdX9tNnB8xv';

/** ข้อความเดียวกับ TPIX-Masternode electron/validator-binding.js buildBindingMessage */
function message({ chainId = 4289, stakingWallet = W, validatorAddress = V, blsPublicKey = BLS, nodeId = NODE_ID, signedAt = 1761123456 } = {}) {
    return [
        'TPIX Chain validator key binding',
        `chain_id: ${chainId}`,
        `staking_wallet: ${String(stakingWallet).toLowerCase()}`,
        `validator_address: ${String(validatorAddress).toLowerCase()}`,
        `bls_public_key: ${String(blsPublicKey).toLowerCase()}`,
        `node_id: ${nodeId}`,
        `signed_at: ${signedAt}`,
    ].join('\n');
}

async function binding(over = {}, msgOver = {}, signer = wallet, validatorSigner = validatorKey) {
    const msg = message(msgOver);
    return {
        staking_wallet: W,
        validator_address: V,
        bls_public_key: BLS,
        node_id: NODE_ID,
        message: msg,
        signature: await signer.signMessage(msg),
        validator_signature: await validatorSigner.signMessage(msg),
        updated_at: '2026-11-30T00:00:00+00:00',
        ...over,
    };
}

const goodNode = { tier: 3, status: 1 };
const recover = ethers.verifyMessage;

async function evaluate(over = {}) {
    return lib.evaluateCandidate({
        stakingWallet: W,
        node: goodNode,
        kycApproved: true,
        binding: await binding(),
        validatorSet: new Set(['0x' + '01'.repeat(20)]),
        recoverAddress: recover,
        ...over,
    });
}

// ── เกณฑ์ ────────────────────────────────────────────────────────────────────────────

test('eligible when every approval passes', async () => {
    const r = await evaluate();
    assert.equal(r.eligible, true);
    assert.equal(r.binding.validator_address, V);
    assert.equal(r.binding.bls_public_key, BLS);
    assert.equal(r.binding.node_id, NODE_ID);
});

test('mixed-case input still matches (addresses compared lower-case)', async () => {
    const b = await binding({ staking_wallet: wallet.address, validator_address: validatorKey.address, bls_public_key: BLS.toUpperCase().replace('0X', '0x') });
    const r = await evaluate({ stakingWallet: wallet.address, binding: b });
    assert.equal(r.eligible, true);
});

test('registry: missing node, not Active, not Validator tier', async () => {
    assert.equal((await evaluate({ node: null })).reason, 'no_registry_node');
    for (const status of [0, 2, 3, 4]) {
        assert.equal((await evaluate({ node: { tier: 3, status } })).reason, 'node_not_active', `status ${status}`);
    }
    for (const tier of [0, 1, 2]) {
        assert.equal((await evaluate({ node: { tier, status: 1 } })).reason, 'not_validator_tier', `tier ${tier}`);
    }
});

test('KYC must be exactly true', async () => {
    for (const k of [false, undefined, null, 'true', 1]) {
        assert.equal((await evaluate({ kycApproved: k })).reason, 'kyc_not_approved');
    }
});

test('no binding', async () => {
    assert.equal((await evaluate({ binding: null })).reason, 'no_binding');
});

test('signature must recover to the staking wallet', async () => {
    // เซ็นด้วยกุญแจ validator (ไม่ใช่กระเป๋า) — ลายเซ็นจริงแต่ผิดคน
    assert.equal((await evaluate({ binding: await binding({}, {}, validatorKey) })).reason, 'signature_not_from_staking_wallet');
    assert.equal((await evaluate({ binding: await binding({}, {}, other) })).reason, 'signature_not_from_staking_wallet');
    assert.equal((await evaluate({ binding: await binding({ signature: '0x' + '00'.repeat(65) }) })).reason, 'signature_unrecoverable');
    assert.equal((await evaluate({ binding: await binding({ signature: '0x1234' }) })).reason, 'bad_signature_format');
});

test('validator_signature is required and must recover to validator_address', async () => {
    assert.equal((await evaluate({ binding: await binding({ validator_signature: undefined }) })).reason, 'no_validator_signature');
    assert.equal((await evaluate({ binding: await binding({ validator_signature: '' }) })).reason, 'no_validator_signature');
    assert.equal((await evaluate({ binding: await binding({ validator_signature: '0x1234' }) })).reason, 'bad_validator_signature_format');
    // ลายเซ็นจริงแต่ไม่ใช่กุญแจ validator — กระเป๋าที่ stake เซ็นแทน / กุญแจอื่น
    assert.equal((await evaluate({ binding: await binding({}, {}, wallet, wallet) })).reason, 'signature_not_from_validator_key');
    assert.equal((await evaluate({ binding: await binding({}, {}, wallet, other) })).reason, 'signature_not_from_validator_key');
    assert.equal((await evaluate({ binding: await binding({ validator_signature: '0x' + '00'.repeat(65) }) })).reason, 'validator_signature_unrecoverable');
    // ลายเซ็น validator ของข้อความอื่น (เช่น signed_at อื่น) ใช้ไม่ได้
    const otherMsgSig = await validatorKey.signMessage(message({ signedAt: 1 }));
    assert.equal((await evaluate({ binding: await binding({ validator_signature: otherMsgSig }) })).reason, 'signature_not_from_validator_key');
});

test('validator address equal to the staking wallet is refused', async () => {
    const msg = message({ validatorAddress: W });
    const b = { ...(await binding({ validator_address: W })), message: msg, signature: await wallet.signMessage(msg), validator_signature: await wallet.signMessage(msg) };
    assert.equal((await evaluate({ binding: b })).reason, 'validator_is_staking_wallet');
});

test('message must carry the same validator address and BLS key, this wallet, chain 4289', async () => {
    const otherAddr = '0x' + '77'.repeat(20);
    const otherBls = '0x' + 'cd'.repeat(48);
    // ฟิลด์ข้างนอกถูกเปลี่ยน แต่ข้อความที่เซ็นยังเป็นของเดิม
    assert.equal((await evaluate({ binding: await binding({ validator_address: otherAddr }) })).reason, 'message_validator_mismatch');
    assert.equal((await evaluate({ binding: await binding({ bls_public_key: otherBls }) })).reason, 'message_bls_mismatch');
    // ข้อความเซ็นถูกคน แต่เนื้อความเป็นของกระเป๋าอื่น / เชนอื่น
    assert.equal((await evaluate({ binding: await binding({}, { stakingWallet: other.address }) })).reason, 'message_wallet_mismatch');
    assert.equal((await evaluate({ binding: await binding({}, { chainId: 1 }) })).reason, 'message_wrong_chain');
});

test('message must be the binding format', async () => {
    const b = await binding();
    const signedBy = async (msg) => ({ ...b, message: msg, signature: await wallet.signMessage(msg) });
    assert.equal((await evaluate({ binding: await signedBy('hello') })).reason, 'bad_message');
    assert.equal((await evaluate({ binding: await signedBy(b.message + '\nvalidator_address: ' + V) })).reason, 'bad_message');
    assert.equal((await evaluate({ binding: await signedBy(b.message.replace('TPIX Chain', 'TPIX chain')) })).reason, 'bad_message');
    assert.equal((await evaluate({ binding: { ...b, message: undefined } })).reason, 'bad_message');
});

test('binding of another wallet is not used for this wallet', async () => {
    assert.equal((await evaluate({ binding: await binding({ staking_wallet: other.address }) })).reason, 'binding_wallet_mismatch');
});

test('malformed key fields are refused', async () => {
    assert.equal((await evaluate({ binding: await binding({ validator_address: '0x12' }) })).reason, 'bad_validator_address');
    assert.equal((await evaluate({ binding: await binding({ bls_public_key: '0x' + 'ab'.repeat(32) }) })).reason, 'bad_bls_key');
});

test('already in the IBFT set is not eligible', async () => {
    const r = await evaluate({ validatorSet: new Set([V]) });
    assert.equal(r.eligible, false);
    assert.equal(r.reason, 'already_in_set');
});

test('a bad node_id in the message does not make it eligible-with-garbage — node_id becomes null', async () => {
    const r = await evaluate({ binding: await binding({}, { nodeId: 'not-a-peer' }) });
    assert.equal(r.eligible, true);
    assert.equal(r.binding.node_id, null);
});

// ── ดัชนีการผูก ──────────────────────────────────────────────────────────────────────

test('indexBindings drops wallets that share a validator address or BLS key, and duplicate rows', async () => {
    const a = await binding();
    const b = { ...(await binding()), staking_wallet: other.address.toLowerCase() }; // อ้าง validator เดียวกัน
    const c = { staking_wallet: '0x' + '55'.repeat(20), validator_address: '0x' + '66'.repeat(20), bls_public_key: '0x' + 'ee'.repeat(48) };
    const { byWallet, conflicts } = lib.indexBindings([a, b, c, null, { staking_wallet: 'junk' }]);
    assert.deepEqual([...byWallet.keys()], [c.staking_wallet]);
    assert.ok(conflicts.has(W) && conflicts.has(other.address.toLowerCase()));

    const dup = lib.indexBindings([a, { ...a }]);
    assert.equal(dup.byWallet.size, 0);
    assert.equal(lib.indexBindings('nope').byWallet.size, 0);
});

// ── ตัวจำกัดอัตรา ─────────────────────────────────────────────────────────────────────

test('rate limiter: one proposal per candidate per hour', () => {
    const t0 = 1_800_000_000;
    let state = { proposals: {} };
    assert.equal(lib.canPropose(state, V, t0), true);
    state = lib.recordProposal(state, V.toUpperCase().replace('0X', '0x'), t0);
    assert.equal(lib.canPropose(state, V, t0), false);
    assert.equal(lib.canPropose(state, V, t0 + 3599), false);
    assert.equal(lib.canPropose(state, V, t0 + 3600), true);
    assert.equal(lib.canPropose(state, '0x' + '99'.repeat(20), t0), true, 'other candidates are independent');
    // นาฬิกาถอยหลัง — ไม่ปล่อย
    assert.equal(lib.canPropose(state, V, t0 - 10), false);
    // cooldown ปรับได้
    assert.equal(lib.canPropose(state, V, t0 + 60, 60), true);
});

test('rate limiter survives a garbage state file and prunes old entries', () => {
    const t0 = 1_800_000_000;
    assert.equal(lib.canPropose(null, V, t0), true);
    assert.equal(lib.canPropose({}, V, t0), true);
    assert.equal(lib.canPropose({ proposals: { [V]: 'x' } }, V, t0), true);
    const pruned = lib.pruneState({ proposals: { [V]: t0 - 8 * 24 * 3600, a: t0 - 10, b: 'x' } }, t0);
    assert.deepEqual(pruned.proposals, { a: t0 - 10 });
});

// ── แผนการเสนอ ──────────────────────────────────────────────────────────────────────

const containers = (obj) => new Map(Object.entries(obj).map(([c, list]) => [c, new Set(list)]));
const cand = (n) => ({ address: '0x' + String(n).repeat(40).slice(0, 40) });

test('plan: proposes to every local validator not already proposing it', () => {
    const plan = lib.planProposals([{ address: V }], {
        state: {}, now: 1, candidatesByContainer: containers({ 'tpix-validator-1': [], 'tpix-validator-2': [V] }),
    });
    assert.equal(plan.alert, null);
    assert.deepEqual(plan.propose.map((p) => [p.address, p.containers]), [[V, ['tpix-validator-1']]]);
});

test('plan: skip a candidate already in ibft candidates of every local validator', () => {
    const plan = lib.planProposals([{ address: V }], {
        state: {}, now: 1, candidatesByContainer: containers({ 'tpix-validator-1': [V], 'tpix-validator-2': [V] }),
    });
    assert.deepEqual(plan.propose, []);
    assert.deepEqual(plan.skipped, [{ address: V, reason: 'already_in_ibft_candidates' }]);
});

test('plan: rate limited candidate is skipped, others go ahead', () => {
    const now = 1_800_000_000;
    const state = lib.recordProposal({}, V, now - 100);
    const plan = lib.planProposals([{ address: V }, cand(2)], {
        state, now, candidatesByContainer: containers({ 'tpix-validator-1': [] }),
    });
    assert.deepEqual(plan.propose.map((p) => p.address), [cand(2).address]);
    assert.deepEqual(plan.skipped, [{ address: V, reason: 'rate_limited' }]);
});

test('plan: more than 3 NEW eligible at once → propose none and alert', () => {
    const many = [cand(1), cand(2), cand(3), cand(4)];
    const plan = lib.planProposals(many, { state: {}, now: 1, candidatesByContainer: containers({ 'tpix-validator-1': [] }) });
    assert.match(plan.alert, /4 new candidates eligible at once/);
    assert.deepEqual(plan.propose, []);
    assert.equal(plan.skipped.length, 4);

    const three = lib.planProposals(many.slice(0, 3), { state: {}, now: 1, candidatesByContainer: containers({ 'tpix-validator-1': [] }) });
    assert.equal(three.alert, null);
    assert.equal(three.propose.length, 3);
});

test('plan: candidates already pending in ibft candidates do not count toward the batch cap', () => {
    const many = [cand(1), cand(2), cand(3), cand(4), cand(5)];
    // 2 ตัวเสนอค้างอยู่แล้ว (ตัวหนึ่งค้างแค่บางเครื่อง) → ใหม่จริง 3 ตัว = ไม่เกินเพดาน
    const plan = lib.planProposals(many, {
        state: {}, now: 1,
        candidatesByContainer: containers({ 'tpix-validator-1': [cand(1).address, cand(2).address], 'tpix-validator-2': [cand(1).address] }),
    });
    assert.equal(plan.alert, null);
    assert.deepEqual(plan.skipped, [{ address: cand(1).address, reason: 'already_in_ibft_candidates' }]);
    assert.deepEqual(plan.propose.map((p) => p.address), [2, 3, 4, 5].map((n) => cand(n).address));
    assert.deepEqual(plan.propose[0].containers, ['tpix-validator-2']);
});

test('state helpers: shape check and merge keeps the latest time', () => {
    assert.equal(lib.isValidState({ proposals: {} }), true);
    assert.equal(lib.isValidState({ proposals: { [V]: 5 } }), true);
    for (const bad of [null, [], 'x', {}, { proposals: [] }, { proposals: null }, { proposals: { [V]: 'x' } }]) {
        assert.equal(lib.isValidState(bad), false, JSON.stringify(bad));
    }
    const m = lib.mergeState({ proposals: { a: 10, b: 50 } }, { proposals: { a: 20, b: 40, c: 5, d: 'x' } });
    assert.deepEqual(m.proposals, { a: 20, b: 50, c: 5 });
});

test('dockerArgvAllowed: only the exact commands the watcher needs', () => {
    const G = ['--grpc-address', '127.0.0.1:10000'];
    const ok = [
        ['ps', '--filter', 'status=running', '--format', '{{.Names}}'],
        ['exec', 'tpix-validator-1', 'polygon-edge', 'ibft', 'snapshot', '--json', ...G],
        ['exec', 'tpix-validator-9', 'polygon-edge', 'ibft', 'candidates', '--json', ...G],
        ['exec', 'tpix-bootnode', 'polygon-edge', 'peers', 'list', '--json', ...G],
        ['exec', 'tpix-validator-2', 'polygon-edge', 'ibft', 'propose', '--addr', V, '--bls', BLS, '--vote', 'auth', ...G],
    ];
    for (const a of ok) assert.equal(lib.dockerArgvAllowed(a), true, a.join(' '));
    const bad = [
        ['ps', '-a'],
        ['run', '--privileged', 'alpine'],
        ['exec', 'tpix-validator-10', 'polygon-edge', 'ibft', 'snapshot', '--json', ...G],
        ['exec', 'tpix-validator-0', 'polygon-edge', 'ibft', 'snapshot', '--json', ...G],
        ['exec', 'tpix-validator-1-old', 'polygon-edge', 'ibft', 'snapshot', '--json', ...G],
        ['exec', 'blockscout', 'polygon-edge', 'ibft', 'snapshot', '--json', ...G],
        ['exec', 'tpix-validator-1', 'sh', '-c', 'id'],
        ['exec', '-u', 'root', 'tpix-validator-1', 'polygon-edge', 'ibft', 'snapshot', '--json', ...G],
        ['exec', 'tpix-validator-1', 'polygon-edge', 'ibft', 'propose', '--addr', V, '--bls', BLS, '--vote', 'drop', ...G],
        ['exec', 'tpix-bootnode', 'polygon-edge', 'ibft', 'propose', '--addr', V, '--bls', BLS, '--vote', 'auth', ...G],
        ['exec', 'tpix-validator-1', 'polygon-edge', 'ibft', 'propose', '--addr', '0x12', '--bls', BLS, '--vote', 'auth', ...G],
        ['exec', 'tpix-validator-1', 'polygon-edge', 'secrets', 'output', '--json', ...G],
        ['exec', 'tpix-validator-1', 'polygon-edge', 'ibft', 'snapshot', '--json'],
        ['exec', 'tpix-validator-1', 'polygon-edge', 'ibft', 'snapshot', '--json', '--grpc-address', '1.2.3.4:1;rm'],
        'exec',
        null,
    ];
    for (const a of bad) assert.equal(lib.dockerArgvAllowed(a), false, JSON.stringify(a));
});

test('plan: works with a single local validator', () => {
    const plan = lib.planProposals([{ address: V }], { state: {}, now: 1, candidatesByContainer: containers({ 'tpix-validator-3': [] }) });
    assert.deepEqual(plan.propose[0].containers, ['tpix-validator-3']);
});

// ── ตัวแปลงผล polygon-edge ────────────────────────────────────────────────────────────

test('parseSnapshot reads Address/BLSPublicKey and refuses empty or broken output', () => {
    const s = lib.parseSnapshot(JSON.stringify({ number: 5, validators: [{ Address: '0x00AFfa6379fBd969CBe5906cDeee793960a500DA', BLSPublicKey: BLS.toUpperCase().replace('0X', '0x') }] }));
    assert.ok(s.addresses.has('0x00affa6379fbd969cbe5906cdeee793960a500da'));
    assert.ok(s.bls.has(BLS));
    assert.equal(lib.parseSnapshot('{"validators":[]}'), null);
    assert.equal(lib.parseSnapshot('garbage'), null);
    assert.equal(lib.parseSnapshot('{"validators":[{"Address":"0x12"}]}'), null);
});

test('parseCandidates / parsePeers / localValidators', () => {
    assert.deepEqual([...lib.parseCandidates(`{"candidates":[{"address":"${validatorKey.address}","vote":true}]}`)], [V]);
    assert.equal(lib.parseCandidates('{"candidates":[]}').size, 0);
    assert.ok(lib.parsePeers(`{"peers":["${NODE_ID}"]}`).has(NODE_ID));
    assert.deepEqual(
        lib.localValidators('tpix-bootnode\ntpix-validator-2\nblockscout\ntpix-validator-1\ntpix-validator-1-old\n'),
        ['tpix-validator-1', 'tpix-validator-2'],
    );
    assert.deepEqual(lib.localValidators(''), []);
});
