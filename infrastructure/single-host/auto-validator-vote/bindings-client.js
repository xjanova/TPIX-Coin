/**
 * bindings-client.js — อ่าน GET /api/v1/validators/key-bindings ครบทุกหน้า แบบมีเพดาน
 *
 *   - ทุกคำขอมีเวลาหมด (ครอบทั้งหัวและเนื้อ) และเนื้อต่อหน้าไม่เกิน maxBytes — อ่านเกินก็ตัดทิ้งก่อน JSON.parse
 *   - หน้า: { success, data:[...], meta:{ next_cursor:int|null } } — อ่านต่อจนกว่า next_cursor = null
 *   - truncated:true / ไม่มี meta แต่ได้แถวเต็มเพดานเก่า (1000) / หน้าเกิน maxPages → ไม่เชื่อทั้งชุด (BindingsError alert)
 *   - ETag ต่อ URL: ส่ง If-None-Match แล้วรับ 304 = ใช้ของเดิม (เว็บแคช 20 วินาทีอยู่แล้ว ประหยัดทั้งสองฝั่ง)
 *
 * Developed by Xman Studio
 */

'use strict';

const DEFAULT_MAX_BYTES = 2 * 1024 * 1024;
const DEFAULT_TIMEOUT_MS = 15000;
const DEFAULT_MAX_PAGES = 50;
/** เพดานแถวของ endpoint รุ่นแรก (ไม่มี meta) — ได้ครบเพดาน = อาจถูกตัด */
const LEGACY_LIMIT = 1000;

class BindingsError extends Error {
    /** @param {boolean} alert  true = ผิดปกติที่คนต้องรู้ (ไม่ใช่เน็ตสะดุดชั่วคราว) */
    constructor(message, alert = false) {
        super(message);
        this.name = 'BindingsError';
        this.alert = alert;
    }
}

/** อ่านเนื้อคำตอบไม่เกิน maxBytes — เกิน = ยกเลิกสตรีมแล้วโยน (ไม่โหลดทั้งก้อนเข้าหน่วยความจำ) */
async function readCapped(res, maxBytes) {
    const declared = Number(res.headers.get('content-length'));
    if (Number.isFinite(declared) && declared > maxBytes) {
        try { await res.body?.cancel(); } catch { /* ไม่สำคัญ */ }
        throw new BindingsError(`bindings response too large (${declared} bytes > ${maxBytes})`, true);
    }
    if (!res.body) return '';
    const reader = res.body.getReader();
    const chunks = [];
    let total = 0;
    for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        total += value.byteLength;
        if (total > maxBytes) {
            try { await reader.cancel(); } catch { /* ไม่สำคัญ */ }
            throw new BindingsError(`bindings response too large (> ${maxBytes} bytes)`, true);
        }
        chunks.push(Buffer.from(value));
    }
    return Buffer.concat(chunks).toString('utf8');
}

/**
 * @param {object} o
 * @param {string} o.url
 * @param {Function} [o.fetchImpl]
 * @param {number} [o.maxBytes]    ต่อหน้า
 * @param {number} [o.timeoutMs]   ต่อหน้า
 * @param {number} [o.maxPages]
 * @param {string} [o.userAgent]
 */
function createBindingsClient({ url, fetchImpl = fetch, maxBytes = DEFAULT_MAX_BYTES, timeoutMs = DEFAULT_TIMEOUT_MS, maxPages = DEFAULT_MAX_PAGES, userAgent = 'tpix-auto-validator-vote/1.1' }) {
    const etags = new Map(); // url → { etag, body }

    async function getPage(pageUrl) {
        const headers = { Accept: 'application/json', 'User-Agent': userAgent };
        const cached = etags.get(pageUrl);
        if (cached) headers['If-None-Match'] = cached.etag;

        const signal = AbortSignal.timeout(timeoutMs);
        let res;
        try {
            res = await fetchImpl(pageUrl, { headers, signal, redirect: 'error' });
        } catch (e) {
            throw new BindingsError(`bindings fetch failed: ${(e && e.name === 'TimeoutError') ? 'timeout' : String((e && e.message) || e)}`);
        }
        if (res.status === 304 && cached) {
            try { await res.body?.cancel(); } catch { /* ไม่สำคัญ */ }
            return cached.body;
        }
        if (!res.ok) {
            try { await res.body?.cancel(); } catch { /* ไม่สำคัญ */ }
            throw new BindingsError(`bindings endpoint answered ${res.status}`);
        }
        let text;
        try {
            text = await readCapped(res, maxBytes);
        } catch (e) {
            if (e instanceof BindingsError) throw e;
            throw new BindingsError(`bindings read failed: ${(e && e.name === 'TimeoutError') ? 'timeout' : String((e && e.message) || e)}`);
        }
        let body;
        try { body = JSON.parse(text); } catch { throw new BindingsError('bindings endpoint: body is not JSON'); }
        if (!body || body.success !== true || !Array.isArray(body.data)) throw new BindingsError('bindings endpoint: unexpected body');

        const etag = res.headers.get('etag');
        if (etag) etags.set(pageUrl, { etag, body });
        else etags.delete(pageUrl);
        return body;
    }

    /** @returns {Promise<object[]>} ทุกแถวจากทุกหน้า */
    async function fetchAll() {
        const rows = [];
        let cursor = null;
        for (let page = 0; page < maxPages; page++) {
            const u = new URL(url);
            if (cursor !== null) u.searchParams.set('cursor', String(cursor));
            const body = await getPage(u.toString());
            rows.push(...body.data);

            if (body.truncated === true || (body.meta && body.meta.truncated === true)) {
                throw new BindingsError('bindings endpoint says the list is truncated', true);
            }
            if (!body.meta) {
                // endpoint รุ่นแรก — หน้าเดียว limit 1000 ไม่บอกว่าถูกตัด
                if (body.data.length >= LEGACY_LIMIT) throw new BindingsError(`bindings list hit the old ${LEGACY_LIMIT}-row cap — may be truncated`, true);
                return rows;
            }
            const next = body.meta.next_cursor;
            if (next === null || next === undefined) return rows;
            if (!Number.isSafeInteger(next) || next <= 0 || (cursor !== null && next <= cursor)) {
                throw new BindingsError(`bindings endpoint: bad next_cursor ${JSON.stringify(next)}`, true);
            }
            cursor = next;
        }
        throw new BindingsError(`bindings list longer than ${maxPages} pages`, true);
    }

    return { fetchAll };
}

module.exports = { createBindingsClient, readCapped, BindingsError, DEFAULT_MAX_BYTES, LEGACY_LIMIT };
