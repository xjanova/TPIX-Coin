/// สคริปต์ provider ที่ฉีดเข้าเฟรมหลักของทุกหน้าในเบราว์เซอร์ของแอป (ก่อนสคริปต์ของเว็บ)
///
/// window.ethereum (EIP-1193 + เมธอดเก่า enable/send/sendAsync) และประกาศตัวแบบ EIP-6963
/// คุยกับแอปผ่าน [bridgeName] (WebMessageListener) — แอปรู้ origin ของเฟรมจาก WebView เอง
/// เว็บแต่งข้อมูลที่ส่งมาได้ แต่แต่ง origin ไม่ได้ ★ ทุกการตัดสินใจเรื่องสิทธิ์อยู่ฝั่งแอป ไม่ใช่สคริปต์นี้
library;

const bridgeName = 'tpixWalletBridge';

/// ไอคอนสำหรับ EIP-6963 (data URI ตามสเปก) — เหรียญ TPIX แบบเวกเตอร์
const _iconSvg =
    "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 96 96'><defs><linearGradient id='g' x1='0' y1='0' x2='1' y2='1'>"
    "<stop offset='0' stop-color='%2322D3EE'/><stop offset='.55' stop-color='%238B5CF6'/><stop offset='1' stop-color='%23F97316'/>"
    "</linearGradient></defs><circle cx='48' cy='48' r='46' fill='url(%23g)'/><circle cx='48' cy='48' r='38' fill='%230B0F1A'/>"
    "<path d='M30 34h36v8H52v24h-8V42H30z' fill='white'/></svg>";

String providerScript({required String version}) => '''
(function () {
  'use strict';
  try {
    if (window.top !== window) return;
  } catch (_) { return; }
  if (window.ethereum && window.ethereum.isTpixWallet) return;
  var bridge = window.$bridgeName;
  if (!bridge || typeof bridge.postMessage !== 'function') return;

  var pending = {};
  var nextId = 1;
  var listeners = {};
  var state = { chainId: null, accounts: [] };
  var readyResolve;
  var ready = new Promise(function (r) { readyResolve = r; });

  function rpcError(code, message, data) {
    var e = new Error(message);
    e.code = code;
    if (data !== undefined) e.data = data;
    return e;
  }

  function emit(event, data) {
    var list = (listeners[event] || []).slice();
    for (var i = 0; i < list.length; i++) {
      try { list[i](data); } catch (err) { setTimeout(function () { throw err; }); }
    }
  }

  function applyState(s) {
    if (!s) return;
    if (typeof s.chainId === 'string') {
      state.chainId = s.chainId;
      provider.chainId = s.chainId;
      provider.networkVersion = String(parseInt(s.chainId, 16));
    }
    if (Array.isArray(s.accounts)) {
      state.accounts = s.accounts.slice();
      provider.selectedAddress = state.accounts[0] || null;
    }
  }

  function post(msg) { bridge.postMessage(JSON.stringify(msg)); }

  bridge.onmessage = function (event) {
    var msg;
    try { msg = JSON.parse(event.data); } catch (_) { return; }
    if (!msg || typeof msg !== 'object') return;
    if (msg.type === 'response') {
      var p = pending[msg.id];
      if (!p) return;
      delete pending[msg.id];
      if (msg.error) p.reject(rpcError(msg.error.code, msg.error.message, msg.error.data));
      else p.resolve(msg.result);
    } else if (msg.type === 'state') {
      var first = state.chainId === null;
      applyState(msg.data);
      if (first) {
        readyResolve();
        emit('connect', { chainId: state.chainId });
      }
    } else if (msg.type === 'event') {
      if (msg.event === 'chainChanged') applyState({ chainId: msg.data });
      if (msg.event === 'accountsChanged') applyState({ accounts: msg.data });
      emit(msg.event, msg.data);
    }
  };

  function send(method, params) {
    return new Promise(function (resolve, reject) {
      var id = nextId++;
      pending[id] = { resolve: resolve, reject: reject };
      try {
        post({ type: 'request', id: id, method: method, params: params });
      } catch (_) {
        delete pending[id];
        reject(rpcError(4900, 'TPIX Wallet is not available'));
      }
    });
  }

  function request(args) {
    if (!args || typeof args !== 'object' || typeof args.method !== 'string' || !args.method) {
      return Promise.reject(rpcError(-32600, 'Invalid request'));
    }
    var method = args.method;
    var params = args.params === undefined ? [] : args.params;
    // ถามบ่อยมาก — ตอบจากสถานะที่แอปส่งมา (หลัง handshake) ไม่ต้องข้ามสะพาน
    if (method === 'eth_chainId') return ready.then(function () { return state.chainId; });
    if (method === 'net_version') return ready.then(function () { return String(parseInt(state.chainId, 16)); });
    if (method === 'eth_accounts') return ready.then(function () { return state.accounts.slice(); });
    return send(method, params);
  }

  function on(event, fn) {
    if (typeof fn !== 'function') return provider;
    (listeners[event] = listeners[event] || []).push(fn);
    return provider;
  }
  function off(event, fn) {
    var list = listeners[event];
    if (!list) return provider;
    var i = list.indexOf(fn);
    if (i >= 0) list.splice(i, 1);
    return provider;
  }

  var provider = {
    isTpixWallet: true,
    isMetaMask: false,
    chainId: null,
    networkVersion: null,
    selectedAddress: null,
    request: request,
    isConnected: function () { return true; },
    on: on,
    addListener: on,
    once: function (event, fn) {
      function wrap(d) { off(event, wrap); fn(d); }
      return on(event, wrap);
    },
    removeListener: off,
    off: off,
    removeAllListeners: function (event) {
      if (event) delete listeners[event]; else listeners = {};
      return provider;
    },
    enable: function () { return request({ method: 'eth_requestAccounts' }); },
    send: function (a, b) {
      if (typeof a === 'string') return request({ method: a, params: b });
      if (a && typeof a === 'object' && typeof b === 'function') return provider.sendAsync(a, b);
      if (a && a.method === 'eth_accounts') return { id: a.id, jsonrpc: '2.0', result: state.accounts.slice() };
      if (a && a.method === 'eth_chainId') return { id: a.id, jsonrpc: '2.0', result: state.chainId };
      throw rpcError(4200, 'Synchronous send is not supported');
    },
    sendAsync: function (payload, cb) {
      request({ method: payload.method, params: payload.params }).then(
        function (result) { cb(null, { id: payload.id, jsonrpc: '2.0', result: result }); },
        function (err) { cb(err, { id: payload.id, jsonrpc: '2.0', error: { code: err.code, message: err.message } }); }
      );
    },
  };

  try {
    Object.defineProperty(window, 'ethereum', { value: provider, configurable: true, writable: false, enumerable: true });
  } catch (_) {
    window.ethereum = provider;
  }
  window.tpixWallet = provider;

  // EIP-6963 — เว็บที่เลือกกระเป๋าจากรายการเห็น "TPIX Wallet" เป็นตัวเลือกของตัวเอง
  var uuid = (window.crypto && window.crypto.randomUUID) ? window.crypto.randomUUID()
    : 'tpix-' + Date.now().toString(16) + '-' + Math.random().toString(16).slice(2);
  var info = Object.freeze({
    uuid: uuid,
    name: 'TPIX Wallet',
    icon: "data:image/svg+xml,$_iconSvg",
    rdns: 'online.tpix.wallet',
  });
  function announce() {
    window.dispatchEvent(new CustomEvent('eip6963:announceProvider', { detail: Object.freeze({ info: info, provider: provider }) }));
  }
  window.addEventListener('eip6963:requestProvider', announce);
  announce();
  window.dispatchEvent(new Event('ethereum#initialized'));

  post({ type: 'hello', version: '$version' });
  // แอปไม่ตอบ (ไม่ควรเกิด) — ห้ามให้ eth_chainId ค้างตลอดกาล: ถือว่าอยู่ TPIX Chain ยังไม่เชื่อม
  setTimeout(function () {
    if (state.chainId !== null) return;
    applyState({ chainId: '0x10c1', accounts: [] });
    readyResolve();
  }, 3000);
})();
''';
