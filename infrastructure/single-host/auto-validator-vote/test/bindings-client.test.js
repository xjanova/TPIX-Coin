/**
 * เทสต์ตัวอ่านรายการผูกกุญแจ — เพดานขนาด · เวลาหมด · หลายหน้า · ถูกตัด · ETag
 */

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { createBindingsClient, BindingsError, LEGACY_LIMIT } = require('../bindings-client');

const URL_ = 'https://tpix.online/api/v1/validators/key-bindings';
const row = (i) => ({ staking_wallet: '0x' + String(i).padStart(40, '0') });
const json = (body, init = {}) => new Response(JSON.stringify(body), { status: 200, headers: { 'Content-Type': 'application/json', ...(init.headers || {}) }, ...init });

/** fetch ปลอม: pages[cursor ?? 'first'] → Response */
function fakeFetch(handler) {
    const calls = [];
    const fn = async (u, opts) => { calls.push({ url: String(u), opts }); return handler(new URL(String(u)), opts); };
    fn.calls = calls;
    return fn;
}

test('reads every page until next_cursor is null', async () => {
    const f = fakeFetch((u) => {
        const c = u.searchParams.get('cursor');
        if (c === null) return json({ success: true, data: [row(1), row(2)], meta: { next_cursor: 2 } });
        if (c === '2') return json({ success: true, data: [row(3)], meta: { next_cursor: 3 } });
        if (c === '3') return json({ success: true, data: [], meta: { next_cursor: null } });
        throw new Error('unexpected ' + c);
    });
    const rows = await createBindingsClient({ url: URL_, fetchImpl: f }).fetchAll();
    assert.deepEqual(rows, [row(1), row(2), row(3)]);
    assert.equal(f.calls.length, 3);
    assert.ok(f.calls.every((c) => c.opts.signal instanceof AbortSignal && c.opts.redirect === 'error'));
});

test('truncated:true or a legacy body at the old cap is refused with alert', async () => {
    const t = createBindingsClient({ url: URL_, fetchImpl: fakeFetch(() => json({ success: true, data: [row(1)], truncated: true })) });
    await assert.rejects(t.fetchAll(), (e) => e instanceof BindingsError && e.alert === true && /truncated/.test(e.message));

    const full = Array.from({ length: LEGACY_LIMIT }, (_, i) => row(i));
    const legacy = createBindingsClient({ url: URL_, fetchImpl: fakeFetch(() => json({ success: true, data: full })) });
    await assert.rejects(legacy.fetchAll(), (e) => e.alert === true && /may be truncated/.test(e.message));

    // รุ่นแรกที่ยังไม่ถึงเพดาน = ใช้ได้
    const small = createBindingsClient({ url: URL_, fetchImpl: fakeFetch(() => json({ success: true, data: [row(1)] })) });
    assert.deepEqual(await small.fetchAll(), [row(1)]);
});

test('bad or non-advancing next_cursor and too many pages are refused', async () => {
    const loop = createBindingsClient({ url: URL_, fetchImpl: fakeFetch(() => json({ success: true, data: [], meta: { next_cursor: 5 } })) });
    await assert.rejects(loop.fetchAll(), (e) => e.alert === true && /bad next_cursor/.test(e.message));

    const str = createBindingsClient({ url: URL_, fetchImpl: fakeFetch(() => json({ success: true, data: [], meta: { next_cursor: '7' } })) });
    await assert.rejects(str.fetchAll(), /bad next_cursor/);

    let n = 0;
    const many = createBindingsClient({ url: URL_, maxPages: 3, fetchImpl: fakeFetch(() => json({ success: true, data: [], meta: { next_cursor: ++n } })) });
    await assert.rejects(many.fetchAll(), (e) => e.alert === true && /longer than 3 pages/.test(e.message));
});

test('body over the size cap is refused before JSON parsing (declared and streamed)', async () => {
    const big = 'x'.repeat(5000);
    const declared = createBindingsClient({ url: URL_, maxBytes: 1000, fetchImpl: fakeFetch(() => new Response(big, { headers: { 'Content-Length': '5000' } })) });
    await assert.rejects(declared.fetchAll(), (e) => e.alert === true && /too large/.test(e.message));

    // ไม่บอกความยาว (chunked) — นับระหว่างอ่าน
    const stream = new ReadableStream({
        start(c) { for (let i = 0; i < 10; i++) c.enqueue(new TextEncoder().encode(big)); c.close(); },
    });
    const streamed = createBindingsClient({ url: URL_, maxBytes: 1000, fetchImpl: fakeFetch(() => new Response(stream)) });
    await assert.rejects(streamed.fetchAll(), (e) => e.alert === true && /too large/.test(e.message));
});

test('timeout: a server that never finishes the body is aborted', async () => {
    const f = async (u, opts) => {
        const body = new ReadableStream({
            start(c) {
                c.enqueue(new TextEncoder().encode('{"success":true,'));
                opts.signal.addEventListener('abort', () => c.error(opts.signal.reason));
            },
        });
        return new Response(body);
    };
    const client = createBindingsClient({ url: URL_, timeoutMs: 50, fetchImpl: f });
    await assert.rejects(client.fetchAll(), (e) => e instanceof BindingsError && e.alert === false && /timeout/.test(e.message));
});

test('network errors, non-200, non-JSON, wrong shape → plain (non-alert) errors', async () => {
    for (const [handler, re] of [
        [() => { throw new TypeError('fetch failed'); }, /fetch failed/],
        [() => new Response('nope', { status: 503 }), /answered 503/],
        [() => new Response('<html>'), /not JSON/],
        [() => json({ success: false, data: [] }), /unexpected body/],
        [() => json({ success: true, data: {} }), /unexpected body/],
    ]) {
        const client = createBindingsClient({ url: URL_, fetchImpl: fakeFetch(handler) });
        await assert.rejects(client.fetchAll(), (e) => e instanceof BindingsError && e.alert === false && re.test(e.message));
    }
});

test('ETag: sends If-None-Match and reuses the cached page on 304', async () => {
    let n = 0;
    const f = fakeFetch((u, opts) => {
        n++;
        if (opts.headers['If-None-Match'] === '"v1"') return new Response(null, { status: 304 });
        return json({ success: true, data: [row(1)], meta: { next_cursor: null } }, { headers: { ETag: '"v1"' } });
    });
    const client = createBindingsClient({ url: URL_, fetchImpl: f });
    assert.deepEqual(await client.fetchAll(), [row(1)]);
    assert.deepEqual(await client.fetchAll(), [row(1)]);
    assert.equal(n, 2);
    assert.equal(f.calls[0].opts.headers['If-None-Match'], undefined);
    assert.equal(f.calls[1].opts.headers['If-None-Match'], '"v1"');
});
