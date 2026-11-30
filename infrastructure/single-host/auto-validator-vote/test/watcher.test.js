/**
 * เทสต์หนึ่งรอบของตัวโหวตทั้งเส้นทาง — docker / เชน / เว็บปลอม ลายเซ็นจริง
 * เน้นสิ่งที่ห้ามพลาด: ซ้อมไม่ส่งอะไร · ไม่มี drop · ไม่ยิงซ้ำในชั่วโมง · ข้ามรอบเมื่ออ่านอะไรไม่ได้
 */

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { ethers } = require('ethers');
const { createWatcher } = require('../watcher');

const NOW = 1_800_000_000;
const SET = ['0x00affa6379fbd969cbe5906cdeee793960a500da', '0xfe0dd72399145f54b5882ea3620f106bafdd5ad5'];
const NODE_ID = '16Uiu2HAmSmFLK2z9HhZifQ3xaZmbZkZbT3hcEodRvVdX9tNnB8xv';

function bindingMessage(w, v, bls) {
    return ['TPIX Chain validator key binding', 'chain_id: 4289', `staking_wallet: ${w}`, `validator_address: ${v}`,
        `bls_public_key: ${bls}`, `node_id: ${NODE_ID}`, 'signed_at: 1761123456'].join('\n');
}

async function applicant(seed) {
    const wallet = new ethers.Wallet('0x' + seed.repeat(32));
    const v = new ethers.Wallet('0x' + (seed === 'aa' ? 'bb' : seed === 'cc' ? 'dd' : 'ef').repeat(32)).address.toLowerCase();
    const w = wallet.address.toLowerCase();
    const bls = '0x' + seed.repeat(48);
    const message = bindingMessage(w, v, bls);
    return { w, v, bls, row: { staking_wallet: w, validator_address: v, bls_public_key: bls, node_id: NODE_ID, message, signature: await wallet.signMessage(message), updated_at: 'x' } };
}

/** สภาพแวดล้อมปลอม — ปรับได้ทีละส่วน */
function world(over = {}) {
    const w = {
        running: ['tpix-validator-1', 'tpix-validator-2', 'tpix-bootnode'],
        snapshot: { validators: SET.map((a, i) => ({ Address: a, BLSPublicKey: '0x' + String(i + 1).repeat(96) })) },
        candidates: {},
        peers: { 'tpix-bootnode': [NODE_ID] },
        failPropose: false,
        nodes: {},   // wallet → {tier,status}
        kyc: {},     // wallet → bool
        bindings: [],
        bindingsFail: false,
        headAge: 2,
        paused: false,
        state: { proposals: {} },
        execs: [],
        logs: [],
        alerts: [],
        ...over,
    };
    w.deps = {
        run: async (cmd, argv) => {
            if (argv[0] === 'ps') return { ok: true, stdout: w.running.join('\n'), stderr: '' };
            assert.equal(argv[0], 'exec');
            const [, c, bin, ...rest] = argv;
            assert.equal(bin, 'polygon-edge');
            assert.deepEqual(rest.slice(-2), ['--grpc-address', '127.0.0.1:10000']);
            w.execs.push([c, ...rest.slice(0, -2)]);
            if (!w.running.includes(c)) return { ok: false, stdout: '', stderr: 'not running' };
            const sub = rest.slice(0, 2).join(' ');
            if (sub === 'ibft snapshot') return { ok: true, stdout: JSON.stringify(w.snapshot), stderr: '' };
            if (sub === 'ibft candidates') return { ok: true, stdout: JSON.stringify({ candidates: (w.candidates[c] || []).map((a) => ({ address: a, vote: true })) }), stderr: '' };
            if (sub === 'peers list') return { ok: true, stdout: JSON.stringify({ peers: w.peers[c] || [] }), stderr: '' };
            if (sub === 'ibft propose') return w.failPropose ? { ok: false, stdout: '', stderr: 'rpc error' } : { ok: true, stdout: '', stderr: '' };
            return { ok: false, stdout: '', stderr: 'unknown' };
        },
        chain: {
            latestBlock: async () => ({ number: 100, timestamp: NOW - w.headAge }),
            operatorCount: async () => BigInt(Object.keys(w.nodes).length),
            operatorAt: async (i) => ethers.getAddress(Object.keys(w.nodes)[i]),
            nodeInfo: async (a) => w.nodes[a],
            kycApproved: async (a) => w.kyc[a] === true,
        },
        fetchBindings: async () => { if (w.bindingsFail) throw new Error('503'); return w.bindings; },
        recoverAddress: ethers.verifyMessage,
        now: () => NOW,
        log: (level, event, fields) => w.logs.push({ level, event, ...fields }),
        alert: async (message, fields) => w.alerts.push({ message, ...fields }),
        loadState: () => w.state,
        saveState: (s) => { w.state = s; },
        exists: () => w.paused,
        maintenanceHeld: async () => false,
    };
    return w;
}

const CFG = {
    docker: 'docker', grpc: '127.0.0.1:10000', peerHubs: ['tpix-bootnode'], requirePeer: true,
    cooldown: 3600, maxBatch: 3, maxHeadAge: 30, pauseFile: '/state/PAUSE', dryRun: false,
};
const proposals = (w) => w.execs.filter((e) => e[1] === 'ibft' && e[2] === 'propose');

async function eligibleWorld(over = {}) {
    const a = await applicant('aa');
    const w = world({ nodes: { [a.w]: { tier: 3, status: 1 } }, kyc: { [a.w]: true }, bindings: [a.row], ...over });
    return { w, a };
}

test('live: proposes auth on every running local validator, then rate-limits', async () => {
    const { w, a } = await eligibleWorld();
    const watcher = createWatcher(CFG, w.deps);
    await watcher.tick();
    const p = proposals(w);
    assert.deepEqual(p.map((e) => e[0]), ['tpix-validator-1', 'tpix-validator-2']);
    for (const e of p) assert.deepEqual(e.slice(1), ['ibft', 'propose', '--addr', a.v, '--bls', a.bls, '--vote', 'auth']);
    assert.equal(w.state.proposals[a.v], NOW);

    // รอบถัดไปในชั่วโมงเดียวกัน — ไม่ยิงซ้ำ
    w.execs = [];
    await watcher.tick();
    assert.equal(proposals(w).length, 0);
    assert.ok(w.logs.some((l) => l.event === 'skip_candidate' && l.reason === 'rate_limited'));
});

test('never sends drop — not even for a set member whose stake is gone', async () => {
    const { w } = await eligibleWorld();
    // validator ในชุดที่ไม่มีโหนดใน registry แล้ว — ตัวโหวตต้องไม่ทำอะไรกับมัน
    w.nodes[SET[0]] = { tier: 3, status: 3 };
    await createWatcher(CFG, w.deps).tick();
    assert.ok(w.execs.every((e) => !e.includes('drop')));
    assert.ok(proposals(w).every((e) => e[e.length - 1] === 'auth'));
});

test('dry-run: decides and logs but sends nothing and records nothing', async () => {
    const { w, a } = await eligibleWorld();
    await createWatcher({ ...CFG, dryRun: true }, w.deps).tick();
    assert.equal(proposals(w).length, 0);
    assert.deepEqual(w.state.proposals, {});
    assert.ok(w.logs.some((l) => l.event === 'would_propose' && l.address === a.v));
});

test('works with a single local validator (others moved to another host)', async () => {
    const { w } = await eligibleWorld({ running: ['tpix-validator-1', 'tpix-bootnode'] });
    await createWatcher(CFG, w.deps).tick();
    assert.deepEqual(proposals(w).map((e) => e[0]), ['tpix-validator-1']);
});

test('only proposes on validators that are not already proposing it; skips if all are', async () => {
    const { w, a } = await eligibleWorld();
    w.candidates = { 'tpix-validator-1': [a.v] };
    await createWatcher(CFG, w.deps).tick();
    assert.deepEqual(proposals(w).map((e) => e[0]), ['tpix-validator-2']);

    const { w: w2, a: a2 } = await eligibleWorld();
    w2.candidates = { 'tpix-validator-1': [a2.v], 'tpix-validator-2': [a2.v] };
    await createWatcher(CFG, w2.deps).tick();
    assert.equal(proposals(w2).length, 0);
    assert.ok(w2.logs.some((l) => l.reason === 'already_in_ibft_candidates'));
});

test('not eligible: KYC missing, not Active, wrong tier, already in set', async () => {
    for (const mutate of [
        (w, a) => { w.kyc[a.w] = false; },
        (w, a) => { w.nodes[a.w] = { tier: 3, status: 2 }; },
        (w, a) => { w.nodes[a.w] = { tier: 0, status: 1 }; },
        (w, a) => { w.snapshot.validators.push({ Address: a.v, BLSPublicKey: '0x' + '9'.repeat(96) }); },
    ]) {
        const { w, a } = await eligibleWorld();
        mutate(w, a);
        await createWatcher(CFG, w.deps).tick();
        assert.equal(proposals(w).length, 0);
    }
});

test('more than 3 eligible at once → none proposed, alert raised', async () => {
    const people = [];
    for (const s of ['a1', 'b2', 'c3', 'd4']) {
        const wallet = new ethers.Wallet('0x' + s.repeat(32));
        const w = wallet.address.toLowerCase();
        const v = new ethers.Wallet('0x' + (s + '9').padEnd(64, '7')).address.toLowerCase();
        const bls = '0x' + s.repeat(48);
        const message = bindingMessage(w, v, bls);
        people.push({ w, row: { staking_wallet: w, validator_address: v, bls_public_key: bls, node_id: NODE_ID, message, signature: await wallet.signMessage(message) } });
    }
    const w = world({
        nodes: Object.fromEntries(people.map((p) => [p.w, { tier: 3, status: 1 }])),
        kyc: Object.fromEntries(people.map((p) => [p.w, true])),
        bindings: people.map((p) => p.row),
    });
    await createWatcher(CFG, w.deps).tick();
    assert.equal(proposals(w).length, 0);
    assert.equal(w.alerts.length, 1);
    assert.match(w.alerts[0].message, /4 candidates eligible at once/);
});

test('guards: BLS reused from the set, node not peered', async () => {
    const { w, a } = await eligibleWorld();
    w.snapshot.validators[0].BLSPublicKey = a.bls;
    await createWatcher(CFG, w.deps).tick();
    assert.equal(proposals(w).length, 0);
    assert.ok(w.logs.some((l) => l.reason === 'bls_already_in_set'));

    const { w: w2 } = await eligibleWorld({ peers: {} });
    await createWatcher(CFG, w2.deps).tick();
    assert.equal(proposals(w2).length, 0);
    assert.ok(w2.logs.some((l) => l.reason === 'node_not_peered'));

    // ปิดด่านเพียร์ได้
    const { w: w3 } = await eligibleWorld({ peers: {} });
    await createWatcher({ ...CFG, requirePeer: false }, w3.deps).tick();
    assert.equal(proposals(w3).length, 2);
});

test('skips the whole tick when anything is unreadable or unsafe', async () => {
    const cases = [
        ['paused', { paused: true }],
        ['no_local_validator_running', { running: ['tpix-bootnode'] }],
        ['chain_not_progressing', { headAge: 120 }],
        ['ibft_snapshot_unreadable', { snapshot: { validators: [] } }],
        ['bindings_unreadable', { bindingsFail: true }],
    ];
    for (const [reason, over] of cases) {
        const { w } = await eligibleWorld(over);
        await createWatcher(CFG, w.deps).tick();
        assert.equal(proposals(w).length, 0, reason);
        assert.ok(w.logs.some((l) => l.event === 'skip_tick' && l.reason === reason), reason);
    }
});

test('a failed proposal is still recorded (no retry storm) and alerts', async () => {
    const { w, a } = await eligibleWorld({ failPropose: true });
    await createWatcher(CFG, w.deps).tick();
    assert.equal(proposals(w).length, 2);
    assert.equal(w.state.proposals[a.v], NOW);
    assert.equal(w.alerts.length, 1);
});
