/**
 * watcher.js — หนึ่งรอบของตัวโหวตอัตโนมัติ (I/O ทั้งหมดฉีดเข้ามา — เทสต์ได้ทั้งเส้นทาง)
 *
 * ลำดับในรอบ:
 *   1. ข้ามรอบถ้า: มีไฟล์หยุด · มีงานบำรุงรักษาถือ /run/tpix-chain-maint.lock · ไม่มี validator ในเครื่องรัน ·
 *      หัวเชนเก่ากว่า maxHeadAge (เชนไม่เดิน) · อ่านชุด IBFT / รายการผูกกุญแจ / candidates ไม่ได้
 *   2. กระเป๋าทุกใบใน NodeRegistryV2 (operators[]) → lib.evaluateCandidate
 *   3. ตัวใหม่ (ยังไม่อยู่ใน `ibft candidates`) ผ่านเกณฑ์ > maxBatch ตัวพร้อมกัน → ไม่เสนอเลย + alert (ชั่วโมงละครั้ง)
 *      ไฟล์ state อ่านไม่ได้และไม่มีบันทึกในหน่วยความจำ → ไม่เสนอเลย + alert
 *   4. ข้าม: อยู่ใน `ibft candidates` ของทุกตัวแล้ว · เสนอไปแล้วในชั่วโมงนี้ · BLS ซ้ำกับตัวในชุด ·
 *      (requirePeer) node ID ยังไม่เป็นเพียร์กับ validator หรือ bootnode ในเครื่องนี้
 *   5. `ibft propose … --vote auth` บน validator ในเครื่องที่ยังไม่ได้เสนอ — ไม่มีทางสั่ง drop
 *
 * Developed by Xman Studio
 */

'use strict';

const lib = require('./lib');

/**
 * @param {object} cfg   ดู auto-vote.js CFG
 * @param {object} d     deps: run, chain{latestBlock,operatorCount,operatorAt,nodeInfo,kycApproved},
 *                       fetchBindings, recoverAddress, now, log, alert, loadState, saveState, exists, maintenanceHeld
 */
const ALERT_REPEAT_SECONDS = 3600;
/** ข้ามรอบเพราะอ่านอะไรไม่ได้ติดกันกี่รอบถึงจะ alert (รอบละนาที → ~15 นาที) */
const DEFAULT_ALERT_AFTER_FAILURES = 15;

function createWatcher(cfg, d) {
    /** ทุกคำสั่ง docker ผ่านที่นี่ — argv นอกรายการ lib.dockerArgvAllowed ไม่ถูกส่งเลย */
    async function docker(argv) {
        if (!lib.dockerArgvAllowed(argv)) {
            d.log('err', 'docker_refused', { argv: argv.slice(0, 4) });
            return { ok: false, code: -1, stdout: '', stderr: 'refused by allowlist' };
        }
        return d.run(cfg.docker, argv);
    }
    const edge = (container, argv) => docker(['exec', container, 'polygon-edge', ...argv, '--grpc-address', cfg.grpc]);

    // alert ซ้ำเรื่องเดิมได้ไม่เกินชั่วโมงละครั้ง (ตัวโหวตรันทุกนาที — ไม่งั้นท่วม webhook)
    const lastAlert = new Map();
    async function alertOnce(key, message, fields) {
        const now = d.now();
        const last = lastAlert.get(key);
        if (Number.isFinite(last) && now >= last && now - last < ALERT_REPEAT_SECONDS) {
            d.log('warning', 'alert_suppressed', { key, message });
            return;
        }
        lastAlert.set(key, now);
        await d.alert(message, fields);
    }

    // ตัวจำกัดอัตราในหน่วยความจำ — แหล่งจริงระหว่างที่โปรเซสยังรัน ไฟล์เป็นแค่สำเนาไว้ข้ามรีสตาร์ท
    // null = ยังไม่เคยอ่านไฟล์สำเร็จ (ห้ามเสนอใคร)
    let mem = null;

    /** @returns {object|null} state ที่ใช้ได้ หรือ null = ไม่รู้ว่าเคยเสนอใครไปบ้าง ห้ามเสนอ */
    async function currentState(now) {
        let fromFile;
        try {
            fromFile = d.loadState();
            if (!lib.isValidState(fromFile)) throw new Error('state file has the wrong shape');
        } catch (e) {
            await alertOnce('state_unreadable', 'auto-vote state file unreadable — rate limiter cannot be trusted', {
                error: String((e && e.message) || e), using_memory: mem !== null,
            });
            if (mem === null) return null;
            return mem;
        }
        mem = lib.pruneState(lib.mergeState(mem || { proposals: {} }, fromFile), now);
        return mem;
    }

    function persist() {
        try {
            d.saveState(mem);
            return true;
        } catch (e) {
            d.log('err', 'state_save_failed', { error: String((e && e.message) || e) });
            return false;
        }
    }

    // ข้ามรอบเพราะอ่านอะไรไม่ได้ (ระดับ err) หรือ throw ติดกันหลายรอบ = มีอะไรพังค้าง ไม่ใช่เน็ตสะดุด
    // ระหว่างนั้นไม่มีใครถูกโหวตเข้า — แจ้งคนเมื่อครบ alertAfterFailures รอบ (ซ้ำได้ชั่วโมงละครั้ง)
    // ข้ามรอบโดยตั้งใจ (PAUSE / งานบำรุงรักษา / ไม่มี validator ในเครื่อง) ไม่นับและไม่รีเซ็ต
    let failStreak = 0;
    let failReason = null;
    let neutral = false;
    function fail(reason, fields = {}) {
        failReason = reason;
        return d.log('err', 'skip_tick', { reason, ...fields });
    }
    function skip(level, fields) {
        neutral = true;
        return d.log(level, 'skip_tick', fields);
    }
    async function noteFailure(reason, error) {
        failStreak++;
        const after = cfg.alertAfterFailures || DEFAULT_ALERT_AFTER_FAILURES;
        if (failStreak < after) return;
        await alertOnce('stuck', `auto-vote skipped ${failStreak} checks in a row (last: ${reason}) — nobody is voted in until this is fixed`, {
            reason, error, streak: failStreak,
        });
    }

    async function tick() {
        failReason = null;
        neutral = false;
        let result;
        try {
            result = await tickOnce();
        } catch (e) {
            await noteFailure('exception', String((e && e.shortMessage) || (e && e.message) || e));
            throw e;
        }
        if (failReason) await noteFailure(failReason);
        else if (!neutral) failStreak = 0;
        return result;
    }

    async function tickOnce() {
        const log = d.log;
        if (d.exists(cfg.pauseFile)) return skip('notice', { reason: 'paused', pause_file: cfg.pauseFile });
        if (await d.maintenanceHeld()) return skip('notice', { reason: 'maintenance_lock_held' });

        const ps = await docker(['ps', '--filter', 'status=running', '--format', '{{.Names}}']);
        if (!ps.ok) return fail('docker_ps_failed', { stderr: ps.stderr.trim().slice(0, 300) });
        const containers = lib.localValidators(ps.stdout);
        if (containers.length === 0) return skip('warning', { reason: 'no_local_validator_running' });

        // เชนต้องเดิน — เสียงเข้าบล็อกตอนผู้เสนอได้คิว เชนค้าง = โหวตไม่มีผลและเสี่ยงสับสน
        const head = await d.chain.latestBlock();
        const now = d.now();
        if (!head || now - Number(head.timestamp) > cfg.maxHeadAge) {
            return fail('chain_not_progressing', { head: head ? head.number : null, head_age: head ? now - Number(head.timestamp) : null });
        }

        let snapshot = null;
        for (const c of containers) {
            const r = await edge(c, ['ibft', 'snapshot', '--json']);
            if (r.ok && (snapshot = lib.parseSnapshot(r.stdout))) break;
        }
        if (!snapshot) return fail('ibft_snapshot_unreadable');

        let rows;
        try { rows = await d.fetchBindings(); } catch (e) {
            const error = String((e && e.message) || e);
            if (e && e.alert) await alertOnce('bindings', `bindings list rejected: ${error}`, {});
            return fail('bindings_unreadable', { error });
        }
        const { byWallet, conflicts } = lib.indexBindings(rows);
        for (const w of conflicts) log('warning', 'decision', { staking_wallet: w, eligible: false, reason: 'binding_conflict' });

        const count = Number(await d.chain.operatorCount());
        const eligible = [];
        for (let i = 0; i < count; i++) {
            const wallet = String(await d.chain.operatorAt(i)).toLowerCase();
            const info = await d.chain.nodeInfo(wallet);
            const node = info ? { tier: Number(info.tier), status: Number(info.status) } : null;
            // KYC ถามเฉพาะตัวที่ผ่านข้อ 1 — ไม่ต้องยิง RPC ให้ทุกกระเป๋า
            const kycApproved = node && node.status === lib.STATUS_ACTIVE && node.tier === lib.TIER_VALIDATOR
                ? (await d.chain.kycApproved(wallet)) === true : false;
            const verdict = lib.evaluateCandidate({
                stakingWallet: wallet,
                node,
                kycApproved,
                binding: byWallet.get(wallet) || null,
                validatorSet: snapshot.addresses,
                recoverAddress: d.recoverAddress,
            });
            // ลง log เฉพาะชั้น Validator — โหนดชั้นอื่นไม่ต้องลงทุกนาที
            if (node && node.tier === lib.TIER_VALIDATOR) {
                log('info', 'decision', {
                    staking_wallet: wallet,
                    eligible: verdict.eligible,
                    reason: verdict.reason,
                    validator_address: verdict.binding ? verdict.binding.validator_address : undefined,
                });
            }
            if (verdict.eligible) eligible.push({ wallet, ...verdict.binding, address: verdict.binding.validator_address });
        }

        const candidatesByContainer = new Map();
        for (const c of containers) {
            const r = await edge(c, ['ibft', 'candidates', '--json']);
            if (!r.ok) return fail('ibft_candidates_unreadable', { container: c });
            candidatesByContainer.set(c, lib.parseCandidates(r.stdout));
        }

        const state = await currentState(now);
        if (state === null) {
            for (const e of eligible) log('err', 'skip_candidate', { address: e.address, reason: 'state_unreadable' });
            return { eligible: eligible.length, proposed: [] };
        }
        const plan = lib.planProposals(eligible, { state, now, candidatesByContainer, cooldown: cfg.cooldown, maxBatch: cfg.maxBatch });
        if (plan.alert) await alertOnce('too_many_eligible', plan.alert, { eligible: eligible.map((e) => ({ staking_wallet: e.wallet, validator_address: e.address })) });
        for (const s of plan.skipped) log('notice', 'skip_candidate', s);

        const setSize = snapshot.addresses.size;
        const proposed = [];
        for (const p of plan.propose) {
            if (!lib.ADDRESS_RE.test(p.address) || !lib.BLS_RE.test(p.bls_public_key)) continue; // lib ตรวจแล้ว — กันซ้ำก่อนส่งเข้า exec
            if (snapshot.bls.has(p.bls_public_key)) {
                log('warning', 'skip_candidate', { address: p.address, reason: 'bls_already_in_set' });
                continue;
            }
            if (cfg.requirePeer) {
                const hubs = [...containers, ...cfg.peerHubs];
                let peered = false;
                if (p.node_id) {
                    for (const h of hubs) {
                        const r = await edge(h, ['peers', 'list', '--json']);
                        if (r.ok && lib.parsePeers(r.stdout).has(p.node_id)) { peered = true; break; }
                    }
                }
                if (!peered) {
                    log('notice', 'skip_candidate', { address: p.address, reason: p.node_id ? 'node_not_peered' : 'no_node_id', node_id: p.node_id, checked: hubs });
                    continue;
                }
            }

            log('notice', cfg.dryRun ? 'would_propose' : 'propose', {
                staking_wallet: p.wallet, address: p.address, bls: p.bls_public_key, containers: p.containers,
                set_size: setSize, votes_needed: Math.floor(setSize / 2) + 1, local_validators: containers.length,
            });
            if (cfg.dryRun) continue;

            // vote เป็นค่าคงที่ "auth" — โค้ดนี้ไม่มีทางถอดใครออก
            const argv = ['ibft', 'propose', '--addr', p.address, '--bls', p.bls_public_key, '--vote', 'auth'];
            // จดในหน่วยความจำ "ก่อน" ยิง — ยิงสำเร็จบางส่วน/ล้มเหลว/โยนกลางทาง ก็ไม่ยิงซ้ำภายในชั่วโมง
            mem = lib.recordProposal(mem, p.address, now);
            let ok = 0;
            for (const c of p.containers) {
                const r = await edge(c, argv);
                if (r.ok) ok++;
                log(r.ok ? 'notice' : 'err', 'propose_result', { container: c, address: p.address, ok: r.ok, stderr: r.ok ? undefined : r.stderr.trim().slice(0, 300) });
            }
            if (!persist()) await alertOnce('state_save', 'auto-vote state file not writable — rate limit kept in memory only (lost on restart)', { address: p.address });
            proposed.push({ address: p.address, ok });
            if (ok === 0) await d.alert('auth proposal failed on every local validator', { address: p.address });
        }
        if (!cfg.dryRun && !persist()) await alertOnce('state_save', 'auto-vote state file not writable — rate limit kept in memory only (lost on restart)', {});
        return { eligible: eligible.length, proposed };
    }

    return { tick };
}

module.exports = { createWatcher };
