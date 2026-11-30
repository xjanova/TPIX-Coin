#!/usr/bin/env node
/**
 * auto-vote.js — โหวต "auth" ให้โหนดที่ผ่านการอนุมัติบนเชนครบทุกข้อ เข้าเป็น validator IBFT อัตโนมัติ
 *
 * รันบนเครื่องเชน (123.253.62.252) ในคอนเทนเนอร์เล็ก ๆ (Dockerfile ในโฟลเดอร์นี้) ผู้ใช้ไม่ใช่ root
 * คุยกับ docker ผ่าน socket proxy (DOCKER_HOST=tcp://tpix-autovote-dockerproxy:2375 — ไม่เห็น docker.sock เอง)
 * แล้วสั่ง `docker exec <validator> polygon-edge ibft propose … --vote auth` กับ validator ที่รันอยู่ในเครื่องนี้
 * (1–4 ตัว — validator ที่ย้ายไปเครื่องอื่นมีตัวโหวตของเครื่องนั้นเอง)
 * เกณฑ์อยู่ใน lib.js · ลำดับในรอบอยู่ใน watcher.js
 *
 * ทุกการตัดสินพิมพ์เป็น JSON หนึ่งบรรทัด ขึ้นต้นด้วย <ระดับ syslog> → journald แยกระดับให้เอง
 *
 * ใช้:  node auto-vote.js [--once] [--dry-run]
 *   ค่าเริ่มต้นคือซ้อม (TPIX_AUTOVOTE_DRY_RUN ไม่ได้ตั้ง = 1) — ต้องตั้ง TPIX_AUTOVOTE_DRY_RUN=0 ถึงจะโหวตจริง
 *   --dry-run บังคับซ้อมเสมอไม่ว่า env จะเป็นอะไร
 *
 * Developed by Xman Studio
 */

'use strict';

const fs = require('fs');
const path = require('path');
const { execFile } = require('child_process');
const { ethers } = require('ethers');
const lib = require('./lib');
const { createWatcher } = require('./watcher');
const { createBindingsClient } = require('./bindings-client');

const env = process.env;
const args = new Set(process.argv.slice(2));
for (const a of args) {
    if (!['--once', '--dry-run'].includes(a)) {
        process.stderr.write(`unknown argument: ${a}\nusage: node auto-vote.js [--once] [--dry-run]\n`);
        process.exit(2);
    }
}

const CFG = {
    rpcUrl: env.TPIX_RPC_URL || 'http://127.0.0.1:8545',
    bindingsUrl: env.TPIX_BINDINGS_URL || 'https://tpix.online/api/v1/validators/key-bindings',
    registry: env.TPIX_NODE_REGISTRY || '0x0611E3747B3D29d5f2a6347a66e93dE066344098',
    kyc: env.TPIX_VALIDATOR_KYC || '0x55E918D8D4D3EC9499f26981B49769Af7Fc094a3',
    grpc: env.TPIX_GRPC || '127.0.0.1:10000',
    docker: env.DOCKER_BIN || 'docker',
    peerHubs: (env.TPIX_PEER_HUBS ?? 'tpix-bootnode').split(/\s+/).filter(Boolean),
    requirePeer: env.TPIX_AUTOVOTE_REQUIRE_PEER !== '0',
    interval: Number(env.TPIX_AUTOVOTE_INTERVAL || 60),
    cooldown: Number(env.TPIX_AUTOVOTE_COOLDOWN || lib.DEFAULT_COOLDOWN_SECONDS),
    maxBatch: Number(env.TPIX_AUTOVOTE_MAX_BATCH || lib.DEFAULT_MAX_BATCH),
    maxHeadAge: Number(env.TPIX_AUTOVOTE_MAX_HEAD_AGE || 30),
    stateFile: env.TPIX_AUTOVOTE_STATE || '/state/state.json',
    pauseFile: env.TPIX_AUTOVOTE_PAUSE_FILE || '/state/PAUSE',
    maintLock: env.TPIX_MAINT_LOCK || '/hostrun/tpix-chain-maint.lock',
    alertUrl: env.TPIX_AUTOVOTE_ALERT_URL || '',
    alertAfterFailures: Number(env.TPIX_AUTOVOTE_ALERT_AFTER_FAILURES || 15),
    dryRun: args.has('--dry-run') || env.TPIX_AUTOVOTE_DRY_RUN !== '0',
    once: args.has('--once'),
};
// ค่าตัวเลขพัง = ไม่เริ่ม (cooldown 0 หรือ NaN จะปลดตัวจำกัดอัตราทิ้ง)
for (const k of ['interval', 'cooldown', 'maxBatch', 'maxHeadAge', 'alertAfterFailures']) {
    if (!Number.isFinite(CFG[k]) || CFG[k] < 1) {
        process.stderr.write(`bad config ${k}=${CFG[k]}\n`);
        process.exit(2);
    }
}

// ── log → journald (stdout; คำนำหน้า <N> = ระดับ syslog) ──────────────────────────────
const LEVEL = { alert: 1, err: 3, warning: 4, notice: 5, info: 6 };
function log(level, event, fields = {}) {
    const line = JSON.stringify({ ts: new Date().toISOString(), level, event, dry_run: CFG.dryRun, ...fields });
    process.stdout.write(`<${LEVEL[level] ?? 6}>${line}\n`);
}

function run(cmd, argv, timeout = 20000) {
    return new Promise((resolve) => {
        execFile(cmd, argv, { timeout, maxBuffer: 4 * 1024 * 1024 }, (error, stdout, stderr) => {
            resolve({ ok: !error, code: error ? error.code : 0, stdout: String(stdout), stderr: String(stderr) });
        });
    });
}

/**
 * ยังไม่มีไฟล์ (ติดตั้งใหม่) = ยังไม่เคยเสนอใคร · อ่าน/แปลงไม่ได้ = โยน → watcher ไม่เสนอใครจนกว่าจะแก้
 * (เริ่มด้วยตัวจำกัดอัตราว่าง ๆ เมื่อไฟล์พัง = ปลดด่าน "ชั่วโมงละครั้ง" ทิ้งเงียบ ๆ)
 */
function loadState() {
    let text;
    try {
        text = fs.readFileSync(CFG.stateFile, 'utf8');
    } catch (e) {
        if (e && e.code === 'ENOENT') return { proposals: {} };
        throw e;
    }
    return JSON.parse(text);
}
function saveState(state) {
    fs.mkdirSync(path.dirname(CFG.stateFile), { recursive: true });
    const tmp = `${CFG.stateFile}.tmp`;
    fs.writeFileSync(tmp, JSON.stringify(state, null, 2));
    fs.renameSync(tmp, CFG.stateFile);
}

async function maintenanceHeld() {
    if (!fs.existsSync(CFG.maintLock)) return false;
    // flock -n ที่ไม่ได้ล็อกจะออก 1 แบบเงียบ — มีข้อความ = เปิดไฟล์ไม่ได้ (ไม่ใช่มีคนถือ) ให้เตือนแล้วไปต่อ
    // (ด่าน "เชนต้องเดิน" ยังกันช่วงรีสตาร์ทอยู่)
    const r = await run('flock', ['-n', '-s', CFG.maintLock, 'true'], 5000);
    if (r.ok) return false;
    if (r.code === 1 && !r.stderr.trim()) return true;
    log('warning', 'maintenance_lock_unreadable', { lock: CFG.maintLock, code: r.code, stderr: r.stderr.trim().slice(0, 200) });
    return false;
}

async function alert(message, fields) {
    log('alert', 'alert', { message, ...fields });
    if (!CFG.alertUrl) return;
    try {
        await fetch(CFG.alertUrl, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ source: 'tpix-auto-validator-vote', message, ...fields }),
            signal: AbortSignal.timeout(10000),
        });
    } catch (e) {
        log('warning', 'alert_webhook_failed', { error: String(e.message || e) });
    }
}

const REGISTRY_ABI = [
    'function getOperatorCount() view returns (uint256)',
    'function operators(uint256) view returns (address)',
    'function getNodeInfo(address) view returns (tuple(address operator, uint8 tier, uint8 status, uint256 stakedAmount, uint256 registeredAt, uint256 unlockAt, uint256 lastRewardAt, uint256 totalRewards, uint256 uptime, bytes32 nodeId, string endpoint, uint256 rewardDebt, uint256 pendingUnclaimed))',
];
const KYC_ABI = ['function isApproved(address) view returns (bool)'];

const provider = new ethers.JsonRpcProvider(CFG.rpcUrl, lib.CHAIN_ID, { staticNetwork: true });
const registry = new ethers.Contract(CFG.registry, REGISTRY_ABI, provider);
const kyc = new ethers.Contract(CFG.kyc, KYC_ABI, provider);

// ทุกหน้า · หน้าละไม่เกิน 2 MB · หน้าละไม่เกิน 15 วินาที · ถูกตัด/ใหญ่ผิดปกติ = alert และข้ามรอบ
const bindingsClient = createBindingsClient({ url: CFG.bindingsUrl });
const fetchBindings = () => bindingsClient.fetchAll();

const watcher = createWatcher(CFG, {
    run,
    chain: {
        latestBlock: () => provider.getBlock('latest'),
        operatorCount: () => registry.getOperatorCount(),
        operatorAt: (i) => registry.operators(i),
        nodeInfo: (w) => registry.getNodeInfo(w),
        kycApproved: (w) => kyc.isApproved(w),
    },
    fetchBindings,
    recoverAddress: ethers.verifyMessage,
    now: () => Math.floor(Date.now() / 1000),
    log,
    alert,
    loadState,
    saveState,
    exists: (p) => fs.existsSync(p),
    maintenanceHeld,
});

let stopping = false;
for (const sig of ['SIGTERM', 'SIGINT']) {
    process.on(sig, () => { stopping = true; log('notice', 'stopping', { signal: sig }); if (CFG.once) process.exit(0); });
}

(async () => {
    log('notice', 'start', {
        rpc: CFG.rpcUrl, bindings: CFG.bindingsUrl, registry: CFG.registry, kyc: CFG.kyc,
        interval: CFG.interval, cooldown: CFG.cooldown, max_batch: CFG.maxBatch, require_peer: CFG.requirePeer,
    });
    do {
        try {
            await watcher.tick();
        } catch (e) {
            log('err', 'tick_failed', { error: String((e && e.shortMessage) || (e && e.message) || e) });
        }
        if (CFG.once) break;
        for (let waited = 0; waited < CFG.interval && !stopping; waited++) await new Promise((r) => setTimeout(r, 1000));
    } while (!stopping);
    process.exit(0);
})();
