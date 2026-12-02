import 'dart:async';

import 'package:reown_walletkit/reown_walletkit.dart' show ReownWalletKit, SubscribeOptions;

/// คุมสาย WebSocket ไป relay ของ WalletConnect
///
/// reown_core 1.3.8 ไม่ ping สาย และกลืน error ของ subscribe/publish — socket ที่ตายเงียบ
/// (แอปอยู่เบื้องหลังนาน / สลับ Wi-Fi ↔ มือถือ) ยังรายงาน isConnected = true
class WcRelayGuard {
  WcRelayGuard({
    required bool Function() isConnected,
    required Future<void> Function() connect,
    required Future<void> Function() disconnect,
    required Future<String> Function(String topic) subscribe,
    this.probeTimeout = const Duration(seconds: 4),
    this.reconnectTimeout = const Duration(seconds: 15),
  })  : _isConnected = isConnected,
        _connect = connect,
        _disconnect = disconnect,
        _subscribe = subscribe;

  factory WcRelayGuard.forKit(ReownWalletKit kit) {
    final relay = kit.core.relayClient;
    return WcRelayGuard(
      isConnected: () => relay.isConnected,
      connect: relay.connect,
      disconnect: relay.disconnect,
      subscribe: (topic) => relay.subscribe(options: SubscribeOptions(topic: topic)),
    );
  }

  final bool Function() _isConnected;
  final Future<void> Function() _connect;
  final Future<void> Function() _disconnect;
  final Future<String> Function(String topic) _subscribe;
  final Duration probeTimeout;
  final Duration reconnectTimeout;

  Future<void>? _reconnecting;

  /// relay ตอบจริงไหม — ฟัง topic เดิมซ้ำ (ไม่มีผลข้างเคียง) · ได้ id กลับมา = สายยังมีชีวิต
  Future<bool> probe(String topic) async {
    if (!_isConnected()) return false;
    try {
      return (await _subscribe(topic).timeout(probeTimeout)).isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// ตัดสายแล้วต่อใหม่ (ทีละรอบ — เรียกซ้อนได้รอบเดียวกัน) ไม่โยน error
  Future<void> reconnect() {
    final running = _reconnecting;
    if (running != null) return running;
    final started = _doReconnect().whenComplete(() => _reconnecting = null);
    _reconnecting = started;
    return started;
  }

  Future<void> _doReconnect() async {
    Future<void> cycle() async {
      if (_isConnected()) await _disconnect();
      await _connect();
    }

    try {
      await cycle().timeout(reconnectTimeout);
    } catch (_) {
      // ต่อไม่ได้ (ไม่มีเน็ต) — ผู้เรียกดูผลจาก probe เอง
    }
  }

  /// true = สายใช้ได้ (ตายอยู่ก็ต่อใหม่ให้แล้ว) · [topic] null = ดูแค่สถานะ socket
  Future<bool> ensureAlive(String? topic) async {
    await _reconnecting;
    if (topic == null) {
      if (!_isConnected()) await reconnect();
      return _isConnected();
    }
    if (await probe(topic)) return true;
    await reconnect();
    return probe(topic);
  }

  /// เริ่ม [start] แล้วรอ [arrived] — ไม่มาในช่วงแรก → [retry] แล้วรอต่อ จนครบ [windows]
  /// error ของ [start] ออกทันที (URI เสีย / ออฟไลน์) แต่ [start] ที่ค้างไม่จบไม่ทำให้ค้างตาม
  static Future<bool> untilArrived({
    required Future<void> arrived,
    required Future<void> Function() start,
    required Future<void> Function() retry,
    List<Duration> windows = const [Duration(seconds: 5), Duration(seconds: 8), Duration(seconds: 8)],
  }) async {
    final failed = Completer<bool>();
    failed.future.ignore();
    unawaited(start().then<void>((_) {}, onError: (Object e, StackTrace s) {
      if (!failed.isCompleted) failed.completeError(e, s);
    }));
    final done = arrived.then((_) => true);
    for (var i = 0; i < windows.length; i++) {
      if (i > 0) {
        if (await Future.any([done, failed.future, retry().then((_) => false)])) return true;
      }
      final ok = await Future.any([done, failed.future]).timeout(windows[i], onTimeout: () => false);
      if (ok) return true;
    }
    return false;
  }
}
