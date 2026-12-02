import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:reown_walletkit/reown_walletkit.dart';
import 'package:tpix_wallet/models/chain_config.dart';
import 'package:tpix_wallet/providers/wallet_provider.dart';
import 'package:tpix_wallet/services/app_return.dart';
import 'package:tpix_wallet/services/evm_request_executor.dart';
import 'package:tpix_wallet/services/rpc_client.dart' show RpcException, RpcUnavailableException;
import 'package:tpix_wallet/services/tpix_dex_service.dart' show TpixDexService;
import 'package:tpix_wallet/services/tx_decoder.dart' show TxFeeQuote, TxFeeState;
import 'package:tpix_wallet/services/wallet_service.dart' show InsufficientGasException, WalletChangedException;
import 'package:tpix_wallet/services/wc_deep_link.dart';
import 'package:tpix_wallet/services/wc_relay_guard.dart';
import 'package:tpix_wallet/services/wc_request_rules.dart';

/// WalletConnect v2 service — manages dApp connections for TPIX Wallet.
///
/// Flow:
/// 1. dApp shows QR code / deep link (tpixwallet://wc?uri=… จากเว็บบนมือถือ)
/// 2. User scans → [pair] creates pairing (รอ init ให้เสร็จก่อนถ้าเปิดแอปเย็นจากลิงก์)
/// 3. dApp sends SessionProposal → เข้าคิว [pendingProposal] (ตัวหน้าสุดโชว์บนการ์ด)
/// 4. User approves → wallet responds with approved namespaces
/// 5. dApp sends requests (personal_sign, eth_sendTransaction) → เข้าคิว [pendingRequest]
///    สลับ/เพิ่มเชน + คำขอที่ตอบได้เลย (params เสีย / ขอกระเป๋าอื่น) ตอบเองไม่ขึ้นการ์ด
/// 6. Wallet signs and responds — ถ้ามาจากลิงก์ของเบราว์เซอร์ ส่งเสร็จแล้วพากลับเบราว์เซอร์ ([WcVisit])
class WalletConnectService extends ChangeNotifier {
  /// [moveToBack] / [clock] / [sessionAccounts] ให้เทสต์ใส่ของปลอมได้ — แอปจริงใช้ค่าเริ่มต้น
  /// [sessionAccounts] = บัญชี CAIP-10 ที่ session อนุมัติไว้ (topic → accounts · null = ไม่เจอ session)
  WalletConnectService({
    Future<bool> Function()? moveToBack,
    DateTime Function()? clock,
    List<String>? Function(String topic)? sessionAccounts,
  })  : _moveToBack = moveToBack ?? AppReturn.moveToBack,
        _clock = clock ?? DateTime.now,
        _sessionAccountsLookup = sessionAccounts;

  // ================================================================
  //  Constants
  // ================================================================

  /// Register at https://cloud.reown.com to get your project ID.
  /// Replace this placeholder before release.
  static const String _projectId = '52dc35105b74ddd9ade472de308b02d5';

  static const PairingMetadata _metadata = PairingMetadata(
    name: 'TPIX Wallet',
    description: 'Official wallet for TPIX Chain — gasless, fast, secure.',
    url: 'https://tpix.online',
    // โลโก้เหรียญ TPIX ตัวใหม่ (แทน /tpixlogo.webp ตัวเก่า) — ?v=2 กันแคช Cloudflare รูปเก่า
    icons: ['https://tpix.online/images/brand/tpix-coin.png?v=2'],
    redirect: Redirect(
      native: 'tpixwallet://',
      universal: 'https://tpix.online/wallet',
    ),
  );

  /// Supported EVM chains: TPIX (4289), BSC (56), Polygon (137), ETH (1)
  static final List<String> _supportedChains =
      ChainConfig.all.map((c) => 'eip155:${c.chainId}').toList();

  static final Set<int> _supportedChainIds = ChainConfig.all.map((c) => c.chainId).toSet();

  static const List<String> _supportedMethods = [
    'personal_sign',
    'eth_sign',
    'eth_signTransaction',
    'eth_sendTransaction',
    'eth_signTypedData',
    'eth_signTypedData_v4',
    'wallet_switchEthereumChain',
    'wallet_addEthereumChain',
  ];

  static const List<String> _supportedEvents = [
    'chainChanged',
    'accountsChanged',
  ];

  /// pair มาก่อน init เสร็จ (เปิดแอปเย็นจากลิงก์ของเว็บ) → รอได้นานสุดเท่านี้ แล้วค่อยบอกว่าเชื่อมไม่สำเร็จ
  static const readyTimeout = Duration(seconds: 15);

  /// ช่วงที่โชว์ "กำลังรอคำขอจากเว็บ…" หลังถูกเปิดจากลิงก์ (คำขอวิ่งทาง relay มาถึงทีหลังลิงก์ได้)
  static const browserWaitWindow = Duration(seconds: 30);

  /// คำขอที่รอผู้ใช้ได้มากสุด — เว็บที่ยิงคำขอรัว ๆ ไม่ทำให้คิวโตไม่จำกัด
  static const _maxQueuedRequests = 20;

  // ================================================================
  //  State
  // ================================================================

  final Future<bool> Function() _moveToBack;
  final DateTime Function() _clock;
  final List<String>? Function(String topic)? _sessionAccountsLookup;

  /// บัญชีที่ session นี้อนุมัติไว้ตอนเชื่อมต่อ (`eip155:<chain>:<address>`) — null = ไม่เจอ session
  List<String>? _sessionAccounts(String topic) {
    if (isLocalTopic(topic)) {
      final local = _localSessions[topic];
      return local?.accounts().map((a) => 'eip155:${ChainConfig.tpix.chainId}:$a').toList();
    }
    final lookup = _sessionAccountsLookup;
    if (lookup != null) return lookup(topic);
    try {
      return _walletKit?.sessions.get(topic)?.namespaces['eip155']?.accounts;
    } catch (_) {
      return null;
    }
  }

  /// กระเป๋าที่เปิดอยู่เซ็นคำขอของ session [topic] ได้ไหม (ดู [WcRequestRules.sessionAllows])
  @visibleForTesting
  ({bool allowed, String? expected}) debugSessionBinding(String topic, String? signer) =>
      WcRequestRules.sessionAllows(sessionAccounts: _sessionAccounts(topic), signer: signer);

  ReownWalletKit? _walletKit;

  /// คุมสายไป relay (ตรวจว่ายังมีชีวิต / ต่อใหม่) — สร้างตอน init เสร็จ
  WcRelayGuard? _relay;
  AppLifecycleListener? _lifecycle;

  /// pairing topic → ตัวรอ "คำขอเชื่อมต่อมาถึง" ของ [pair]
  final Map<String, Completer<void>> _proposalWaiters = {};
  WalletProvider? _walletProvider;

  bool _initialized = false;
  bool get initialized => _initialized;
  bool _initializing = false;
  bool _disposed = false;

  /// pair ที่รอ init รอบปัจจุบันจบ (สำเร็จหรือล้ม)
  final List<Completer<void>> _initWaiters = [];

  /// คำขอที่ SDK ส่งมาระหว่าง init — ยังตอบเองไม่ได้ เก็บไว้ทำต่อตอน init เสร็จ
  final List<SessionRequestEvent> _earlyRequests = [];

  /// คิวคำขอเชื่อมต่อ / คำขอเซ็น — ตัวหน้าสุดโชว์บนการ์ด ตอบแล้วตัวถัดไปขึ้นแทน
  /// (เดิมช่องเดียว: คำขอที่สองทับตัวแรก เว็บรอคำตอบตัวแรกไปตลอดกาล)
  final List<SessionProposalEvent> _proposals = [];
  final List<SessionRequestEvent> _requests = [];

  /// ค่าธรรมเนียมที่ประเมินไว้ของคำขอส่งธุรกรรม (id → กระเป๋าที่ใช้ประเมิน + เวลา + ผล) — ดู [pendingFeeQuote]
  final Map<int, ({String from, DateTime at, Future<TxFeeQuote> quote})> _feeQuotes = {};

  /// ผลประเมินเก่ากว่านี้ = ประเมินใหม่ตอนการ์ดวาดรอบถัดไป (ราคาแก๊ส / ยอดเปลี่ยนได้ระหว่างผู้ใช้อ่าน)
  /// ตอนส่งจริงยังเช็กยอดด้วยราคาล่าสุดอีกชั้น (WalletService._signAndSend)
  static const _feeQuoteTtl = Duration(seconds: 60);

  /// id คำขอที่รับเข้ามาแล้ว — SDK กับการกวาดคลังคำขอค้างส่งตัวเดียวกันซ้ำได้
  final LinkedHashSet<int> _seenRequestIds = LinkedHashSet<int>();

  /// ผลตรวจ Verify ของแต่ละคำขอ จับไว้ตอนรับเข้าคิว (ผูกกับตัววัตถุคำขอ ไม่ใช่ id ที่เว็บตั้งเอง)
  /// ★ ห้ามอ่านสดจาก kit.pendingRequests — SDK ลบรายการนั้นเมื่อครบ 5 นาที แต่คิวของเรายังโชว์การ์ดอยู่
  ///   คำเตือนแดง (scam / mismatch) จะกลายเป็น "ตรวจไม่ได้" สีเทา ก่อนผู้ใช้กดยืนยัน
  final Expando<VerifyContext> _requestVerify = Expando<VerifyContext>('wcRequestVerify');

  /// กำลังส่งคำตอบอยู่ — กันแตะซ้ำแล้วตอบสองรอบ (หรือไปตอบตัวถัดไปที่ผู้ใช้ยังไม่เห็น)
  bool _busy = false;
  bool get busy => _busy;

  WcNotice? _notice;

  /// ข้อความที่หน้าเชื่อมต่อต้องโชว์ผู้ใช้ (null = ไม่มี)
  WcNotice? get notice => _notice;

  /// อนุมัติการเชื่อมต่อแล้ว รอเว็บส่งคำขอยืนยันเข้าสู่ระบบ (ขั้นที่ 2) — ดู [awaitingSignIn]
  DateTime? _signInWaitSince;
  Timer? _signInWaitTimer;

  WcVisit? _visit;
  Timer? _visitTimer;

  /// คำขอที่เพิ่งตอบไป (id → เวลา + มีข้อความให้ผู้ใช้อ่านไหม)
  /// relay ส่งคำขอมาถึงก่อนลิงก์ requestId ของเว็บได้ (เช่น สลับเชนที่ตอบเองทันที) — ลิงก์มาทีหลังต้องไม่รอเก้อ
  final LinkedHashMap<int, ({DateTime at, bool notice})> _recentAnswers = LinkedHashMap();

  /// Current pending session proposal (head of the queue)
  SessionProposalEvent? get pendingProposal => _proposals.isEmpty ? null : _proposals.first;

  /// Current pending session request (head of the queue)
  SessionRequestEvent? get pendingRequest => _requests.isEmpty ? null : _requests.first;

  /// Active sessions
  List<SessionData> get sessions =>
      _initialized ? (_walletKit?.sessions.getAll() ?? const []) : const [];

  /// Whether there's a pending approval to show
  bool get hasPendingProposal => _proposals.isNotEmpty;
  bool get hasPendingRequest => _requests.isNotEmpty;

  /// จำนวนคำขอในคิว (รวมตัวที่โชว์อยู่)
  int get pendingRequestCount => _requests.length;

  /// Callback when a session proposal arrives (UI should show approval dialog)
  void Function(SessionProposalEvent)? onProposalReceived;

  /// Callback when a sign/tx request needs the user (หรือมีข้อความเรื่องคำขอที่ผู้ใช้ต้องเห็น)
  void Function(SessionRequestEvent)? onRequestReceived;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// โชว์ข้อความบนหน้าเชื่อมต่อ (เช่น ลิงก์จากเว็บเสีย)
  void showNotice(WcNotice notice) {
    _notice = notice;
    _notify();
  }

  /// [notify] false = ตอนหน้าเชื่อมต่อกำลังถูกรื้อ (แจ้ง listener ตอนนั้นไม่ได้)
  void clearNotice({bool notify = true}) {
    if (_notice == null) return;
    _notice = null;
    if (notify) _notify();
  }

  // ================================================================
  //  Init
  // ================================================================

  /// Initialize WalletConnect SDK. Call once after wallet is unlocked.
  Future<void> init(WalletProvider walletProvider) async {
    _walletProvider = walletProvider;
    if (_initialized || _initializing) return;
    _initializing = true;

    try {
      final kit = ReownWalletKit(
        core: ReownCore(projectId: _projectId),
        metadata: _metadata,
      );

      // สมัครรับ event "ก่อน" init — ตอน init SDK resubscribe แล้ว relay ส่งคำขอที่ค้างไว้เข้ามาได้ทันที
      // (เปิดแอปเย็นจากลิงก์ requestId ของเว็บ) สมัครทีหลังจะพลาดคำขอนั้นไปเงียบ ๆ
      _registerEventHandlers(kit);
      await kit.init();

      _walletKit = kit;
      _relay = WcRelayGuard.forKit(kit);
      if (!_disposed) _lifecycle ??= AppLifecycleListener(onRestart: _onAppBack);
      _initialized = true;
      debugPrint('[WC] WalletConnect initialized');

      final early = List.of(_earlyRequests);
      _earlyRequests.clear();
      for (final event in early) {
        _intakeRequest(kit, event);
      }
      final visit = _visit;
      if (visit != null) _recoverPendingFor(visit);
      _notify();
    } catch (e) {
      debugPrint('[WC] Init failed: ${e.runtimeType}');
    } finally {
      _initializing = false;
      for (final waiter in _initWaiters) {
        if (!waiter.isCompleted) waiter.complete();
      }
      _initWaiters.clear();
    }
  }

  void _registerEventHandlers(ReownWalletKit kit) {
    // Session proposal — dApp wants to connect
    kit.onSessionProposal.subscribe(_handleSessionProposal);
    kit.onProposalExpire.subscribe(_handleProposalExpire);

    // Session request — dApp wants wallet to do something
    kit.onSessionRequest.subscribe(_handleSessionRequest);

    // Session delete / expire — dApp disconnected → คำขอค้างของ session นั้นไม่มีใครรอแล้ว
    kit.onSessionDelete.subscribe((e) => _dropSession(e.topic));
    kit.onSessionExpire.subscribe((e) => _dropSession(e.topic));

    // Register request handlers for ทุกเชน × ทุกเมธอด — เดิมลงทะเบียนแค่
    // eip155:4289 ทำให้คำขอบนเชนอื่น (เช่น personal_sign/eth_sendTransaction
    // ตอนเทรดจริงบน BSC จากเว็บผ่าน QR) ถูก SDK ปฏิเสธอัตโนมัติ
    // โดยไม่เข้า flow ยืนยันของผู้ใช้เลย
    for (final chain in _supportedChains) {
      for (final method in _supportedMethods) {
        kit.registerRequestHandler(
          chainId: chain,
          method: method,
        );
      }
    }
  }

  /// รอให้ init เสร็จ — true = พร้อมใช้
  Future<bool> _waitUntilReady(Duration timeout) async {
    if (_initialized) return true;
    final wallet = _walletProvider;
    // init รอบก่อนล้มไปแล้ว (เช่น เปิดแอปตอนเน็ตหลุด) → ลองใหม่เลย
    if (!_initializing && wallet != null) unawaited(init(wallet));
    if (_initialized) return true;

    final waiter = Completer<void>();
    _initWaiters.add(waiter);
    final timer = Timer(timeout, () {
      if (!waiter.isCompleted) waiter.complete();
    });
    await waiter.future;
    timer.cancel();
    _initWaiters.remove(waiter);
    return _initialized && !_disposed;
  }

  // ================================================================
  //  Pairing (QR scan / deep link)
  // ================================================================

  /// Parse a WalletConnect URI and initiate pairing.
  /// Called when user scans QR code or opens wc: / tpixwallet://wc?uri= deep link.
  ///
  /// เปิดแอปเย็นจากลิงก์ = มาถึงก่อน init เสร็จ → รอ init สูงสุด [readyTimeout] ก่อนยอมแพ้
  /// โยน [WalletConnectPairException] เสมอเมื่อไม่สำเร็จ (ข้อความไม่มี URI — มี symKey)
  Future<void> pair(String uri) async {
    final topic = WcDeepLink.pairingTopicOf(uri);
    try {
      if (topic == null) throw const WalletConnectPairException('invalid_uri');
      if (!await _waitUntilReady(readyTimeout)) throw const WalletConnectPairException('not_ready');
      await _pairAndAwaitProposal(_walletKit!, topic, Uri.parse(uri.trim()));
      debugPrint('[WC] Pairing initiated');
    } catch (e) {
      // ห้าม log ตัว error ดิบ — FormatException ของ Uri มีทั้ง URI (symKey) ติดมา
      debugPrint('[WC] Pairing failed: ${e.runtimeType}');
      // ลิงก์จับคู่จากเบราว์เซอร์ล้ม = ไม่มีคำขอเชื่อมต่อตามมาแน่ → เลิกนับว่ามาจากเบราว์เซอร์
      final visit = _visit;
      if (visit != null && visit.kind == WcVisitKind.pair && (visit.topic == null || visit.topic == topic)) {
        _endVisit();
        _notify();
      }
      if (e is WalletConnectPairException) rethrow;
      throw const WalletConnectPairException('pair_failed');
    }
  }

  /// จับคู่แล้วรอจนคำขอเชื่อมต่อมาถึงจริง — สายตายแล้ว = ต่อใหม่แล้วฟังซ้ำเอง (ผู้ใช้ไม่ต้องสแกนซ้ำ)
  /// ★ `pair()` ของ SDK คืนว่าสำเร็จแม้ subscribe ไปไม่ถึง relay (กลืน error) หรือค้างไม่จบเมื่อ socket ตายเงียบ
  ///   เดิมจึง "สแกนครั้งแรกไม่มีอะไรเกิดขึ้น" ต้องสแกนซ้ำ
  Future<void> _pairAndAwaitProposal(ReownWalletKit kit, String topic, Uri uri) async {
    final key = topic.toLowerCase();
    if (_proposals.any((p) => p.params.pairingTopic.toLowerCase() == key)) return; // การ์ดขึ้นอยู่แล้ว
    final waiter = _proposalWaiters.putIfAbsent(key, Completer<void>.new);
    try {
      final arrived = await WcRelayGuard.untilArrived(
        arrived: waiter.future,
        start: () async => kit.pair(uri: uri),
        // symKey ถูกบันทึกก่อน subscribe เสมอ → ต่อสายใหม่แล้วฟัง topic เดิมพอ relay ส่งคำขอที่ค้างมาให้
        retry: () async {
          await _relay?.reconnect();
          await _relay?.probe(topic);
        },
      );
      if (!arrived) throw const WalletConnectPairException('no_proposal');
    } finally {
      if (identical(_proposalWaiters[key], waiter)) _proposalWaiters.remove(key);
    }
  }

  /// แอปกลับมาด้านหน้า — มือถือตัดเน็ตของแอปเบื้องหลัง socket ตายเงียบโดย SDK ไม่รู้ตัว
  /// ตรวจแล้วต่อใหม่ทันที คำขอที่ค้างอยู่ (เช่น ยืนยันเข้าสู่ระบบ) จะได้ขึ้นเลย
  void _onAppBack() {
    final relay = _relay;
    if (relay == null || !_initialized || _disposed) return;
    final all = sessions;
    unawaited(relay.ensureAlive(all.isEmpty ? null : all.first.topic));
  }

  /// เพิ่งอนุมัติการเชื่อมต่อจากการสแกน QR — เว็บกำลังจะส่งคำขอยืนยันเข้าสู่ระบบตามมา
  bool get awaitingSignIn {
    final since = _signInWaitSince;
    if (since == null || _proposals.isNotEmpty || _requests.isNotEmpty) return false;
    final age = _clock().difference(since);
    return !age.isNegative && age < browserWaitWindow;
  }

  void _beginSignInWait() {
    _signInWaitSince = _clock();
    _signInWaitTimer?.cancel();
    _signInWaitTimer = Timer(browserWaitWindow, () {
      _signInWaitSince = null;
      _notify();
    });
  }

  void _endSignInWait() {
    _signInWaitSince = null;
    _signInWaitTimer?.cancel();
    _signInWaitTimer = null;
  }

  // ================================================================
  //  Browser visit (เปิดจาก tpixwallet://wc ของเว็บบนมือถือ)
  // ================================================================

  /// แอปถูกเปิดจากลิงก์ tpixwallet://wc — ตอบตัวที่ลิงก์รอเสร็จแล้วพากลับเบราว์เซอร์ (ดู [WcVisit])
  /// ลิงก์เสีย = ไม่นับ (และล้างรอบเดิม — ลิงก์ล่าสุดชนะเสมอ)
  void beginBrowserVisit(WcDeepLink link) {
    final now = _clock();
    final visit = WcVisit.fromLink(link, now);
    _endVisit();

    // คำขอที่ลิงก์นี้พูดถึงถูกตอบไปแล้ว (relay มาถึงก่อนลิงก์) → เว็บได้คำตอบแล้ว ไม่ต้องรอ
    // มีข้อความให้อ่าน (เช่น เว็บขอกระเป๋าอื่น) = อยู่ในแอป · ไม่มี = พากลับเบราว์เซอร์ทันที
    final rid = visit?.requestId;
    final answered = rid == null ? null : _recentAnswers[rid];
    if (answered != null && !now.isBefore(answered.at) && now.difference(answered.at) < WcVisit.ttl) {
      _notify();
      if (!answered.notice) unawaited(_moveBackSafely());
      return;
    }

    _visit = visit;
    if (visit != null && visit.kind != WcVisitKind.open) {
      // ปิดป้าย "กำลังรอ…" เองเมื่อหมดช่วงรอ (ไม่งั้นค้างจนกว่าจะมีอะไรให้วาดใหม่)
      _visitTimer = Timer(browserWaitWindow, _notify);
    }
    if (visit != null) _recoverPendingFor(visit);
    _notify();
  }

  /// flow ในแอป (กดสแกน QR เอง) — ห้ามพากลับเบราว์เซอร์
  void endBrowserVisit() {
    if (_visit == null) return;
    _endVisit();
    _notify();
  }

  void _endVisit() {
    _visit = null;
    _visitTimer?.cancel();
    _visitTimer = null;
  }

  /// ถูกเปิดจากลิงก์คำขอของเว็บ แต่คำขอยังวิ่งมาไม่ถึง — หน้าเชื่อมต่อโชว์ "กำลังรอคำขอจากเว็บ…"
  bool get awaitingBrowserRequest => _awaiting(WcVisitKind.request);

  /// ถูกเปิดจากลิงก์จับคู่ของเว็บ แต่คำขอเชื่อมต่อยังมาไม่ถึง — โชว์ "กำลังเชื่อมต่อ…" ต่อ
  bool get awaitingBrowserProposal => _awaiting(WcVisitKind.pair);

  bool _awaiting(WcVisitKind kind) {
    final visit = _visit;
    if (visit == null || visit.kind != kind || _proposals.isNotEmpty || _requests.isNotEmpty) return false;
    final age = _clock().difference(visit.startedAt);
    return !age.isNegative && age < browserWaitWindow;
  }

  /// คำขอที่ SDK รับไว้แล้วแต่แอปไม่มีในคิว (เช่น ระบบปิดแอปทิ้งหลังรับคำขอ แล้วเว็บเด้งกลับมาเปิดใหม่)
  /// กวาดเฉพาะตัวที่ลิงก์ระบุ — ไม่ขุดคำขอเก่าค้างข้ามวันขึ้นมาให้ผู้ใช้เซ็น
  void _recoverPendingFor(WcVisit visit) {
    final kit = _walletKit;
    if (kit == null || !_initialized) return; // init เสร็จแล้วเรียกซ้ำเอง
    if (visit.requestId == null && (visit.kind != WcVisitKind.request || visit.topic == null)) return;
    final Map<String, SessionRequest> pending;
    try {
      pending = kit.getPendingSessionRequests();
    } catch (e) {
      debugPrint('[WC] pending requests unavailable: ${e.runtimeType}');
      return;
    }
    final now = _clock();
    for (final request in pending.values) {
      final wanted = visit.requestId != null
          ? request.id == visit.requestId
          : request.topic.toLowerCase() == visit.topic && _isRecentRequestId(request.id, now);
      if (!wanted || _seenRequestIds.contains(request.id)) continue;
      _intakeRequest(kit, SessionRequestEvent.fromSessionRequest(request));
    }
  }

  /// id ของ JSON-RPC ฝั่ง WalletConnect JS = เวลา(ms) × 1000 + สุ่ม — ใช้ดูอายุคำขอได้
  static bool _isRecentRequestId(int id, DateTime now) {
    final age = now.millisecondsSinceEpoch - id ~/ 1000;
    return age >= -const Duration(minutes: 1).inMilliseconds && age <= const Duration(minutes: 10).inMilliseconds;
  }

  Future<void> _afterAnswer(WcAnswered answered, {required bool delivered, required bool notice}) async {
    final now = _clock();
    if (answered.kind == WcAnswerKind.request) {
      _recentAnswers.remove(answered.id);
      _recentAnswers[answered.id] = (at: now, notice: notice || !delivered);
      while (_recentAnswers.length > 64) {
        _recentAnswers.remove(_recentAnswers.keys.first);
      }
    }

    final visit = _visit;
    if (visit == null) return;
    final step = visit.afterAnswer(
      answered,
      delivered: delivered,
      notice: notice,
      morePending: _proposals.isNotEmpty || _requests.isNotEmpty,
      now: now,
    );
    if (step.visit == null) {
      _endVisit();
    } else {
      _visit = step.visit;
    }
    if (step.moveBack) await _moveBackSafely();
  }

  Future<void> _moveBackSafely() async {
    try {
      await _moveToBack();
    } catch (e) {
      debugPrint('[WC] move to back failed: ${e.runtimeType}');
    }
  }

  /// เทสต์: เล่นขั้น "หลังตอบ" เหมือนตอนส่งคำตอบให้เว็บเสร็จ (ไม่ต้องมี SDK / relay จริง)
  @visibleForTesting
  Future<void> debugAfterAnswer(WcAnswered answered, {bool delivered = true, bool notice = false}) =>
      _afterAnswer(answered, delivered: delivered, notice: notice);

  // ================================================================
  //  Session Proposal
  // ================================================================

  void _handleSessionProposal(SessionProposalEvent? event) {
    if (event == null) return;
    final waiter = _proposalWaiters[event.params.pairingTopic.toLowerCase()];
    if (waiter != null && !waiter.isCompleted) waiter.complete();
    if (_proposals.any((p) => p.id == event.id)) return;
    _proposals.add(event);
    _notify();
    onProposalReceived?.call(event);
  }

  void _handleProposalExpire(SessionProposalEvent? event) {
    if (event == null) return;
    final before = _proposals.length;
    _proposals.removeWhere((p) => p.id == event.id);
    if (_proposals.length != before) _notify();
  }

  /// Approve the session proposal the user is looking at ([proposalId] = ตัวที่โชว์บนการ์ด).
  Future<void> approveProposal(int proposalId) async {
    final proposal = pendingProposal;
    final kit = _walletKit;
    final address = _walletProvider?.address;
    if (proposal == null || proposal.id != proposalId || kit == null || address == null || _busy) return;

    _busy = true;
    _notice = null;
    _notify();
    var delivered = false;
    try {
      // Build approved namespaces — approve all supported chains with wallet address
      final accounts = ChainConfig.all
          .map((c) => 'eip155:${c.chainId}:$address')
          .toList();

      final approvedNamespaces = {
        'eip155': Namespace(
          chains: _supportedChains,
          accounts: accounts,
          methods: _supportedMethods,
          events: _supportedEvents,
        ),
      };

      // SDK กลืน error ตอนส่ง — ตรวจสายก่อน ไม่งั้นคำอนุมัติหายแต่แอปคิดว่าส่งแล้ว
      if (await _relay?.ensureAlive(proposal.params.pairingTopic) == false) {
        throw const WalletConnectPairException('relay_down');
      }
      // คำขอเซ็นเข้ามาได้ทันทีที่อนุมัติถึงเว็บ (ก่อนบรรทัดถัดไป) → เริ่มรอก่อนส่ง
      // มาจากเบราว์เซอร์ในเครื่อง = แอปจะพากลับเบราว์เซอร์ ไม่ต้องบอกให้รอในแอป
      if (_visit == null) _beginSignInWait();
      await kit.approveSession(
        id: proposal.id,
        namespaces: approvedNamespaces,
      );
      delivered = true;
      debugPrint('[WC] Session approved');
    } catch (e) {
      debugPrint('[WC] Approve failed: ${e.runtimeType}');
      _endSignInWait();
      _notice = const WcNotice('wc.approveFailed');
    } finally {
      _proposals.removeWhere((p) => p.id == proposal.id);
      _busy = false;
      _notify();
    }
    await _afterAnswer(_answeredProposal(proposal), delivered: delivered, notice: !delivered);
  }

  /// Reject the session proposal the user is looking at.
  Future<void> rejectProposal(int proposalId) async {
    final proposal = pendingProposal;
    final kit = _walletKit;
    if (proposal == null || proposal.id != proposalId || kit == null || _busy) return;

    _busy = true;
    _notice = null;
    _notify();
    var delivered = false;
    try {
      await kit.rejectSession(
        id: proposal.id,
        reason: Errors.getSdkError(Errors.USER_REJECTED).toSignError(),
      );
      delivered = true;
    } catch (e) {
      debugPrint('[WC] Reject failed: ${e.runtimeType}');
      _notice = const WcNotice('wc.answerFailed');
    } finally {
      _proposals.removeWhere((p) => p.id == proposal.id);
      _busy = false;
      _notify();
    }
    await _afterAnswer(_answeredProposal(proposal), delivered: delivered, notice: !delivered);
  }

  WcAnswered _answeredProposal(SessionProposalEvent proposal) => WcAnswered(
        kind: WcAnswerKind.proposal,
        id: proposal.id,
        topics: {proposal.params.pairingTopic.toLowerCase()},
      );

  // ================================================================
  //  Session Requests (sign / send)
  // ================================================================

  void _handleSessionRequest(SessionRequestEvent? event) {
    if (event == null) return;
    final kit = _walletKit;
    if (kit == null || !_initialized) {
      _earlyRequests.add(event);
      return;
    }
    _intakeRequest(kit, event);
  }

  /// คำขอเข้ามา → ตอบเอง (เปลี่ยนเชน / ปฏิเสธ) หรือเข้าคิวให้ผู้ใช้ยืนยัน
  void _intakeRequest(ReownWalletKit kit, SessionRequestEvent event) {
    if (!_markSeen(event.id)) return;
    final intake = WcRequestRules.decideIntake(
      method: event.method,
      params: event.params,
      supportedChainIds: _supportedChainIds,
      activeAddress: _walletProvider?.address,
      chainId: event.chainId,
      // เซ็นได้เฉพาะกระเป๋าที่ session นี้อนุมัติไว้ (คำขอที่ไม่ระบุที่อยู่ก็ตรวจ)
      checkSession: true,
      sessionAccounts: _sessionAccounts(event.topic),
    );
    switch (intake) {
      case WcAutoOk(:final chainChanged):
        unawaited(_answerAutoOk(kit, event, chainChanged));
      case final WcAutoReject reject:
        unawaited(_answerAutoReject(kit, event, reject));
      case WcAskUser():
        if (_requests.length >= _maxQueuedRequests) {
          unawaited(_answerAutoReject(
            kit,
            event,
            const WcAutoReject(code: -32005, message: 'Too many pending requests'),
          ));
          return;
        }
        // id เป็นเลขที่เว็บตั้งเอง ส่งซ้ำได้ — คำขอใหม่ห้ามได้ค่าธรรมเนียมที่ประเมินไว้ของคำขอเก่า id เดียวกัน
        _feeQuotes.remove(event.id);
        _captureVerify(kit, event);
        _requests.add(event);
        _endSignInWait();
        _ensureTpixDexConfig(event.chainId);
        _notify();
        onRequestReceived?.call(event);
    }
  }

  bool _markSeen(int id) {
    if (!_seenRequestIds.add(id)) return false;
    while (_seenRequestIds.length > 256) {
      _seenRequestIds.remove(_seenRequestIds.first);
    }
    return true;
  }

  /// สลับ/เพิ่มเชนที่รองรับ → สำเร็จ (result null) + แจ้ง chainChanged ตอนสลับ
  Future<void> _answerAutoOk(ReownWalletKit kit, SessionRequestEvent event, int? chainChanged) async {
    var delivered = false;
    try {
      // EIP-3326/3085: สำเร็จ = result null แต่ respondSessionRequest ของ SDK ไม่ยอมให้ result
      // และ error เป็น null พร้อมกัน → ส่งผลลัพธ์ผ่าน pairing ตรง ๆ (ทางเดียวกับที่ SDK ใช้ข้างใน)
      // แล้วลบออกจากคลังคำขอค้างเอง (ไม่งั้นค้างอยู่ใน getPendingSessionRequests)
      await kit.core.pairing.sendResult(event.id, event.topic, MethodConstants.WC_SESSION_REQUEST, null);
      await kit.pendingRequests.delete(event.id.toString());
      delivered = true;
    } catch (e) {
      debugPrint('[WC] auto answer failed: ${e.runtimeType}');
    }
    if (delivered && chainChanged != null) {
      try {
        await kit.emitSessionEvent(
          topic: event.topic,
          chainId: 'eip155:$chainChanged',
          event: SessionEventParams(name: 'chainChanged', data: chainChanged),
        );
      } catch (e) {
        // session รุ่นเก่าที่ไม่ได้อนุมัติ event นี้ — คำตอบหลักไปแล้ว ไม่ต้องทำอะไรต่อ
        debugPrint('[WC] chainChanged emit failed: ${e.runtimeType}');
      }
    }
    await _afterAnswer(_answeredRequest(event, auto: true), delivered: delivered, notice: false);
  }

  /// ปฏิเสธเอง — เว็บขอกระเป๋าอื่น (4100 wallet_changed) ต้องบอกผู้ใช้ด้วยว่าเว็บรอที่อยู่ไหน
  Future<void> _answerAutoReject(ReownWalletKit kit, SessionRequestEvent event, WcAutoReject reject) async {
    final delivered = await _respondError(kit, event, JsonRpcError(code: reject.code, message: reject.message));
    final expected = reject.walletExpected;
    if (expected != null) {
      _notice = _walletChangedNotice(expected);
      _notify();
      onRequestReceived?.call(event); // ให้หน้าแรกเปิดหน้าเชื่อมต่อขึ้นมาโชว์ข้อความ
    }
    await _afterAnswer(_answeredRequest(event, auto: true), delivered: delivered, notice: expected != null);
  }

  WcNotice _walletChangedNotice(String expected) {
    final active = _walletProvider?.address;
    return WcNotice('wc.walletChanged', {
      'expected': wcShortAddress(expected),
      'active': active == null ? '—' : wcShortAddress(active),
    });
  }

  Future<bool> _respondError(ReownWalletKit kit, SessionRequestEvent event, JsonRpcError error) async {
    try {
      await kit.respondSessionRequest(
        topic: event.topic,
        response: JsonRpcResponse(id: event.id, error: error),
      );
      return true;
    } catch (e) {
      debugPrint('[WC] respond error failed: ${e.runtimeType}');
      return false;
    }
  }

  WcAnswered _answeredRequest(SessionRequestEvent event, {bool auto = false}) {
    String? pairingTopic;
    try {
      pairingTopic = _walletKit?.sessions.get(event.topic)?.pairingTopic;
    } catch (_) {
      pairingTopic = null;
    }
    return WcAnswered(
      kind: WcAnswerKind.request,
      id: event.id,
      topics: {event.topic.toLowerCase(), if (pairingTopic != null) pairingTopic.toLowerCase()},
      auto: auto,
    );
  }

  /// Approve and execute the request the user is looking at ([requestId] = ตัวที่โชว์บนการ์ด).
  ///
  /// [shown] = ตัววัตถุคำขอที่การ์ดโชว์ตอนผู้ใช้กดยืนยัน — ไม่ใช่ตัวเดียวกับหัวคิวตอนนี้ = ไม่ทำอะไร
  /// ★ id เป็นเลขที่เว็บตั้งเอง ส่งซ้ำได้ และระหว่างรอ PIN หัวคิวเปลี่ยนได้ (session ถูกตัด → คำขอถูกลบ)
  ///   เทียบแค่ id = เซ็นคำขอ "คนละตัว" ที่ id ตรงกันและผู้ใช้ไม่เคยเห็น
  Future<void> approveRequest(int requestId, {Object? shown}) async {
    final request = pendingRequest;
    final kit = _walletKit;
    final wallet = _walletProvider;
    if (request == null || request.id != requestId || wallet == null || _busy) return;
    // คำขอจากเบราว์เซอร์ในแอป ตอบกลับหน้าเว็บตรง ๆ ไม่ต้องมี SDK
    final local = isLocalTopic(request.topic);
    if (!local && kit == null) return;
    if (shown != null && !identical(request, shown)) return;

    _busy = true;
    _notice = null;
    _notify();

    JsonRpcResponse response;
    WcNotice? notice;
    // เช็กอีกรอบตอนกด — ผู้ใช้อาจสลับกระเป๋าหลังคำขอเข้ามา
    final requested = WcRequestRules.requestedAddress(request.method, request.params).address;
    final expected = WcRequestRules.walletChangedExpected(requested: requested, active: wallet.address);
    // และกระเป๋าที่เปิดอยู่ต้องเป็นใบที่ session อนุมัติไว้ (สลับใบหลังคำขอเข้าคิว = ไม่เซ็น)
    final bound = expected != null
        ? null
        : WcRequestRules.sessionAllows(sessionAccounts: _sessionAccounts(request.topic), signer: wallet.address);
    if (expected != null || (bound != null && !bound.allowed)) {
      response = JsonRpcResponse(
        id: request.id,
        error: const JsonRpcError(code: WcRequestRules.walletChangedCode, message: WcRequestRules.walletChangedMessage),
      );
      final shown = expected ?? bound?.expected;
      notice = shown == null ? const WcNotice('wc.requestFailed') : _walletChangedNotice(shown);
    } else {
      try {
        final result = await _execute(request, wallet);
        response = JsonRpcResponse(id: request.id, result: result);
        debugPrint('[WC] Request approved: ${request.method}');
      } catch (e) {
        debugPrint('[WC] Request failed: ${e.runtimeType}');
        response = JsonRpcResponse(id: request.id, error: _errorFor(e));
        notice = e is WalletChangedException && requested != null ? _walletChangedNotice(requested) : _noticeFor(e);
      }
    }

    var delivered = false;
    try {
      if (local) {
        _completeLocal(request, response);
      } else {
        if (await _relay?.ensureAlive(request.topic) == false) {
          throw const WalletConnectPairException('relay_down');
        }
        await kit!.respondSessionRequest(topic: request.topic, response: response);
      }
      delivered = true;
    } catch (e) {
      debugPrint('[WC] respond failed: ${e.runtimeType}');
      // ธุรกรรมอาจออกไปแล้วแต่เว็บไม่รู้ — บอกให้ดูประวัติก่อนลองซ้ำ
      notice ??= WcNotice(request.method == 'eth_sendTransaction' ? 'wc.answerFailedTx' : 'wc.answerFailed');
    } finally {
      _requests.removeWhere((r) => r.id == request.id);
      _notice = notice;
      _busy = false;
      _notify();
    }
    // คำขอจากเบราว์เซอร์ในแอป: ไม่มีเว็บภายนอกให้พากลับ
    if (!local) await _afterAnswer(_answeredRequest(request), delivered: delivered, notice: notice != null);
  }

  /// Reject the request the user is looking at.
  Future<void> rejectRequest(int requestId) async {
    final request = pendingRequest;
    final kit = _walletKit;
    if (request == null || request.id != requestId || _busy) return;
    final local = isLocalTopic(request.topic);
    if (!local && kit == null) return;

    _busy = true;
    _notice = null;
    _notify();
    const rejected = JsonRpcError(code: 4001, message: 'User rejected the request');
    final bool delivered;
    if (local) {
      _completeLocal(request, JsonRpcResponse(id: request.id, error: rejected));
      delivered = true;
    } else {
      delivered = await _respondError(kit!, request, rejected);
    }
    _requests.removeWhere((r) => r.id == request.id);
    if (!delivered) _notice = const WcNotice('wc.answerFailed');
    _busy = false;
    _notify();
    if (!local) await _afterAnswer(_answeredRequest(request), delivered: delivered, notice: !delivered);
  }

  // ================================================================
  //  เบราว์เซอร์ในแอป (session ในเครื่อง)
  // ================================================================
  //
  // เว็บที่เปิดในเบราว์เซอร์ของแอปขอเซ็น/ส่งธุรกรรม → เข้าคิวเดียวกับ WalletConnect
  // = การ์ดเดียวกัน (อ่าน calldata · คำเตือน · ติ๊กตรวจแล้ว · อ่านข้อความจนจบ · หน่วงปุ่ม · PIN)
  // ตัวตนของเว็บ = origin ที่ WebView รับรอง (ไม่ใช่ metadata ที่เว็บตั้งเอง) — หนึ่ง origin หนึ่ง topic

  static const localTopicPrefix = 'tpix-browser:';

  static bool isLocalTopic(String topic) => topic.startsWith(localTopicPrefix);

  /// topic ของ origin นั้น ("https://tpix.online" → "tpix-browser:https://tpix.online")
  static String localTopicFor(String origin) => '$localTopicPrefix$origin';

  final Map<String, WcLocalSession> _localSessions = {};

  /// คำขอจากเบราว์เซอร์ → ตัวรอคำตอบของหน้าเว็บ (ผูกกับตัววัตถุคำขอ ไม่ใช่ id ที่เว็บตั้งเอง)
  final Expando<Completer<String>> _localWaiters = Expando<Completer<String>>('wcLocalWaiter');

  /// เบราว์เซอร์เปิดหน้าเว็บของ origin นี้อยู่ — [WcLocalSession.accounts] = กระเป๋าที่ผู้ใช้อนุญาตให้เว็บนี้เห็น
  void registerLocalSession(WcLocalSession session) {
    _localSessions[localTopicFor(session.origin)] = session;
  }

  /// ออกจากหน้าเว็บนั้นแล้ว (เปลี่ยนเว็บ / ปิดเบราว์เซอร์) — คำขอที่ค้างของเว็บนั้นถูกปฏิเสธทั้งหมด
  void unregisterLocalSession(String origin) {
    final topic = localTopicFor(origin);
    _localSessions.remove(topic);
    cancelLocalRequests(topic);
  }

  /// ปฏิเสธคำขอที่ค้างของ [topic] (ยกเว้นตัวที่กำลังเซ็น/ส่งอยู่ — ปล่อยให้จบเอง)
  void cancelLocalRequests(String topic) {
    final head = pendingRequest;
    final dropped = <SessionRequestEvent>[];
    _requests.removeWhere((r) {
      if (r.topic != topic) return false;
      if (_busy && identical(r, head)) return false;
      dropped.add(r);
      return true;
    });
    if (dropped.isEmpty) return;
    for (final r in dropped) {
      _completeLocal(
        r,
        JsonRpcResponse(id: r.id, error: const JsonRpcError(code: 4001, message: 'User rejected the request')),
      );
    }
    _notify();
  }

  /// คำขอเซ็น/ส่งธุรกรรมจากหน้าเว็บในเบราว์เซอร์ → ผล (ลายเซ็น / tx hash) หลังผู้ใช้ยืนยันบนการ์ด
  /// throws [EvmRequestError] เมื่อปฏิเสธ / ผิดรูป / กระเป๋าไม่ตรง (รหัสเดียวกับที่ WalletConnect ตอบ)
  /// ★ ไม่เรียก [onRequestReceived] — เบราว์เซอร์เปิดการ์ดเอง (กันหน้าแรก push ซ้อน)
  Future<String> submitLocalRequest({
    required String origin,
    required int id,
    required String method,
    required dynamic params,
    required int chainId,
  }) {
    final topic = localTopicFor(origin);
    if (!_localSessions.containsKey(topic) || _walletProvider == null) {
      return Future.error(const EvmRequestError(4100, 'Unauthorized'));
    }
    final caipChain = 'eip155:$chainId';
    final intake = WcRequestRules.decideIntake(
      method: method,
      params: params,
      supportedChainIds: _supportedChainIds,
      activeAddress: _walletProvider?.address,
      chainId: caipChain,
      checkSession: true,
      sessionAccounts: _sessionAccounts(topic),
    );
    switch (intake) {
      case WcAutoReject(:final code, :final message):
        return Future.error(EvmRequestError(code, message));
      case WcAutoOk():
        // สลับ/เพิ่มเชน เบราว์เซอร์ตอบเอง — มาถึงตรงนี้ = เมธอดผิดทาง
        return Future.error(const EvmRequestError(4200, 'Unsupported method'));
      case WcAskUser():
        break;
    }
    if (_requests.length >= _maxQueuedRequests) {
      return Future.error(const EvmRequestError(-32005, 'Too many pending requests'));
    }
    final event = SessionRequestEvent(id, topic, method, caipChain, params, TransportType.relay);
    final waiter = Completer<String>();
    _localWaiters[event] = waiter;
    _feeQuotes.remove(id);
    _requests.add(event);
    _ensureTpixDexConfig(caipChain);
    _notify();
    return waiter.future;
  }

  void _completeLocal(SessionRequestEvent event, JsonRpcResponse response) {
    final waiter = _localWaiters[event];
    if (waiter == null || waiter.isCompleted) return;
    final error = response.error;
    if (error != null) {
      waiter.completeError(EvmRequestError(error.code ?? -32603, error.message ?? 'Internal error'));
    } else {
      waiter.complete('${response.result}');
    }
  }

  /// คำขอที่ผู้ใช้ยืนยัน → ลายเซ็น / tx hash (ตัวเดียวกับเบราว์เซอร์ในแอป — [EvmRequestExecutor])
  Future<String> _execute(SessionRequestEvent request, WalletProvider wallet) => EvmRequestExecutor.execute(
        method: request.method,
        params: request.params,
        chainId: request.chainId,
        wallet: wallet,
      );

  /// error ที่ส่งกลับให้เว็บ — ไม่ส่ง toString() ดิบ (อาจมี URL ของ RPC / path ภายใน)
  static JsonRpcError _errorFor(Object e) {
    final error = EvmRequestExecutor.errorFor(e);
    return JsonRpcError(code: error.code, message: error.message);
  }

  /// ข้อความที่ผู้ใช้เห็นในแอป — ห้ามมี Exception ดิบ
  static WcNotice _noticeFor(Object e) {
    if (e is InsufficientGasException) return const WcNotice('send.errGas');
    if (e is RpcUnavailableException) return const WcNotice('wc.errNetwork');
    if (e is RpcException) {
      final m = e.message.toLowerCase();
      if (m.contains('insufficient funds') || m.contains('exceeds balance')) {
        return const WcNotice('send.insufficientBalance');
      }
      // ข้อความจากโหนด (เช่น execution reverted) — ไม่มี URL/ข้อมูลลับ แสดงต่อท้ายได้
      return WcNotice('wc.requestFailed', const {}, EvmRequestExecutor.nodeMessage(e));
    }
    return const WcNotice('wc.requestFailed');
  }

  /// digest ของ EIP-712 สำหรับคำขอบนเชน [chainId] ("eip155:56")
  /// ใช้ไม่ได้ = [Eip712Exception] (ตอบเว็บเป็น -32602 ใน [_errorFor])
  @visibleForTesting
  static Uint8List typedDataDigestFor(String json, String chainId) =>
      EvmRequestExecutor.typedDataDigestFor(json, chainId);

  // ================================================================
  //  Session Management
  // ================================================================

  void _dropSession(String? topic) {
    if (topic != null) _requests.removeWhere((r) => r.topic == topic);
    _notify();
  }

  /// Disconnect a specific session.
  Future<void> disconnectSession(String topic) async {
    final kit = _walletKit;
    if (kit == null) return;

    try {
      await kit.disconnectSession(
        topic: topic,
        reason: Errors.getSdkError(Errors.USER_DISCONNECTED).toSignError(),
      );
      _requests.removeWhere((r) => r.topic == topic);
      _notify();
      debugPrint('[WC] Session disconnected: $topic');
    } catch (e) {
      debugPrint('[WC] Disconnect failed: ${e.runtimeType}');
    }
  }

  /// Disconnect all sessions.
  Future<void> disconnectAll() async {
    for (final session in sessions) {
      await disconnectSession(session.topic);
    }
  }

  /// Get human-readable info about a session's peer dApp.
  Map<String, String> getPeerInfo(SessionData session) {
    final peer = session.peer.metadata;
    return {
      'name': peer.name,
      'url': peer.url,
      'icon': peer.icons.isNotEmpty ? peer.icons.first : '',
      'description': peer.description,
    };
  }

  // ================================================================
  //  Helpers
  // ================================================================

  /// สิ่งที่โชว์บนการ์ดคำขอตัวหน้าสุดของคิว — ส่งธุรกรรม = อ่าน calldata ว่าทำอะไรจริง (กระเป๋าที่เปิดอยู่เป็นผู้เซ็น)
  WcRequestView? get pendingRequestView {
    final request = pendingRequest;
    if (request == null) return null;
    final wallet = _walletProvider;
    // router ของ TPIX DEX มาจากทะเบียนของเซิร์ฟเวอร์ (ไม่อยู่ใน ChainConfig) — ใช้ตัวที่โหลดไว้แล้ว
    final hints = TpixDexService.decoderHints(int.tryParse(request.chainId.split(':').last) ?? -1);
    return WcRequestView.build(
      method: request.method,
      params: request.params,
      chainId: request.chainId,
      userTokens: wallet?.tokens ?? const [],
      signer: wallet?.address,
      signerName: wallet?.activeWallet?.name,
      knownContracts: hints.contracts,
      wrappedNatives: hints.wrapped,
    );
  }

  /// คำขอบนเชน TPIX แต่ยังไม่เคยโหลดทะเบียน DEX → โหลดเบื้องหลัง แล้ววาดการ์ดใหม่
  /// (ไม่งั้นสวอปจากเว็บ tpix.online ขึ้น "router ที่ไม่รู้จัก" / แดงเมื่อจ่ายเป็น TPIX)
  void _ensureTpixDexConfig(String chainId) {
    if (chainId != 'eip155:${ChainConfig.tpix.chainId}' || TpixDexService.lastConfig != null) return;
    unawaited(TpixDexService.loadConfig().then((_) => _notify(), onError: (_) {}));
  }

  /// ค่าธรรมเนียมสูงสุดของคำขอส่งธุรกรรมตัวหน้าสุด — ประเมินครั้งเดียวต่อคำขอต่อกระเป๋า (ใหม่เมื่อเก่ากว่า [_feeQuoteTtl])
  /// (การ์ดวาดใหม่บ่อย ห้ามยิง RPC ทุกรอบ) · null = ไม่ใช่คำขอส่งธุรกรรม / ไม่มีกระเป๋าเปิดอยู่
  Future<TxFeeQuote>? get pendingFeeQuote {
    final request = pendingRequest;
    final wallet = _walletProvider;
    final from = wallet?.address;
    if (request == null || request.method != 'eth_sendTransaction' || wallet == null || from == null) return null;
    _feeQuotes.removeWhere((id, _) => !_requests.any((r) => r.id == id));
    final now = _clock();
    final cached = _feeQuotes[request.id];
    if (cached != null && cached.from == from.toLowerCase() && now.difference(cached.at) < _feeQuoteTtl) {
      return cached.quote;
    }
    final quote = _quoteFee(request, wallet, from);
    _feeQuotes[request.id] = (from: from.toLowerCase(), at: now, quote: quote);
    return quote;
  }

  Future<TxFeeQuote> _quoteFee(SessionRequestEvent request, WalletProvider wallet, String from) {
    final chainId = int.tryParse(request.chainId.split(':').last);
    final tx = WcTxParams.parse(request.params);
    if (chainId == null || tx == null || !_supportedChainIds.contains(chainId)) {
      return Future.value(const TxFeeQuote(TxFeeState.unknown));
    }
    final chain = ChainConfig.byId(chainId);
    // ประเมินแบบเดียวกับที่ _handleSendTransaction จะส่ง (gas ของเว็บถ้าอยู่ในช่วง · ราคาของโหนด)
    return TxFeeQuote.fetch(
      () => wallet.quoteEvmFee(
        rpcUrl: chain.rpcUrl,
        chainId: chainId,
        from: from,
        toAddress: tx.to,
        value: tx.value,
        data: tx.data.isEmpty ? null : tx.data,
        maxGas: tx.gas,
      ),
      gasless: chain.isGasless,
    );
  }

  /// ที่มาของคำขอตัวหน้าสุดตาม WalletConnect Verify (SDK ตรวจทุกคำขอ แบบเดียวกับตอนขอเชื่อมต่อ)
  /// ★ เดิมการ์ดโชว์ "คำขอจาก {host}" จาก metadata ที่เว็บตั้งเอง — ไม่ได้บอกว่าคำขอนี้มาจากไหนจริง
  /// null = ไม่รู้จัก session ของคำขอ
  WcOrigin? get pendingRequestOrigin {
    final request = pendingRequest;
    if (request == null) return null;
    final local = _localSessions[request.topic];
    if (local != null) {
      // origin มาจาก WebView เอง (เฟรมหลักของหน้าที่เปิดอยู่) — เว็บปลอมตัวไม่ได้ = ยืนยันแล้ว
      final host = Uri.tryParse(local.origin)?.host ?? '';
      return WcOrigin(WcOriginLevel.verified, host: host, claimedHost: host);
    }
    final peer = peerOf(request.topic);
    if (peer == null) return null;
    return WcOrigin.check(_requestVerify[request], peer.url);
  }

  /// SDK บันทึกคำขอ (พร้อมผลตรวจ) ก่อนส่ง event มา — อ่านตอนนี้ครั้งเดียวแล้วเก็บไว้กับคำขอ
  /// id ซ้ำได้ (เว็บตั้งเอง) — ใช้ผลตรวจเฉพาะเมื่อ topic + method ตรงกัน · ไม่เจอ = ไม่มีผลตรวจ ("ตรวจไม่ได้")
  void _captureVerify(ReownWalletKit kit, SessionRequestEvent event) {
    try {
      final stored = kit.pendingRequests.get(event.id.toString());
      if (stored != null && stored.topic == event.topic && stored.method == event.method) {
        _requestVerify[event] = stored.verifyContext;
      }
    } catch (_) {
      // อ่านคลังไม่ได้ = ไม่มีผลตรวจ — การ์ดขึ้น "ตรวจที่มาไม่ได้"
    }
  }

  /// เทสต์: ใส่ผลตรวจ Verify ให้คำขอที่ใส่ด้วย [debugAddRequest]
  @visibleForTesting
  void debugSetRequestVerify(SessionRequestEvent event, VerifyContext context) {
    _requestVerify[event] = context;
    _notify();
  }

  /// เว็บเจ้าของคำขอ (ชื่อ / ที่อยู่) — null = ไม่รู้จัก session นั้น
  PairingMetadata? peerOf(String topic) {
    final local = _localSessions[topic];
    if (local != null) {
      final host = Uri.tryParse(local.origin)?.host ?? local.origin;
      return PairingMetadata(
        name: local.title.isEmpty ? host : local.title,
        description: '',
        url: local.origin,
        icons: [if (local.icon != null) local.icon!],
      );
    }
    try {
      return _walletKit?.sessions.get(topic)?.peer.metadata;
    } catch (_) {
      return null;
    }
  }

  /// เทสต์: ใส่คำขอเชื่อมต่อเข้าคิวเหมือน SDK ส่งมา (ไม่ต้องมี relay จริง)
  @visibleForTesting
  void debugAddProposal(SessionProposalEvent event) => _handleSessionProposal(event);

  /// เทสต์: ใส่คำขอเซ็นเข้าคิวตรง ๆ (ข้ามการตรวจตอนรับ — ต้องใช้ SDK) ไว้ดูการ์ดคำขอ
  @visibleForTesting
  void debugAddRequest(SessionRequestEvent event) {
    _requests.add(event);
    _notify();
  }

  // ================================================================
  //  Cleanup
  // ================================================================

  @override
  void dispose() {
    _disposed = true;
    _visitTimer?.cancel();
    _signInWaitTimer?.cancel();
    _lifecycle?.dispose();
    for (final waiter in _initWaiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
    _initWaiters.clear();
    final kit = _walletKit;
    kit?.onSessionProposal.unsubscribeAll();
    kit?.onProposalExpire.unsubscribeAll();
    kit?.onSessionRequest.unsubscribeAll();
    kit?.onSessionDelete.unsubscribeAll();
    kit?.onSessionExpire.unsubscribeAll();
    super.dispose();
  }
}

/// หน้าเว็บในเบราว์เซอร์ของแอปที่ขอเซ็นได้ — [origin] จาก WebView ("https://tpix.online")
/// [accounts] = ที่อยู่ที่ผู้ใช้อนุญาตให้เว็บนี้ (อ่านสดทุกครั้ง — ถอนสิทธิ์แล้วเซ็นไม่ได้ทันที)
class WcLocalSession {
  final String origin;
  final String title;
  final String? icon;
  final List<String> Function() accounts;

  const WcLocalSession({required this.origin, required this.accounts, this.title = '', this.icon});
}

/// ข้อความถึงผู้ใช้บนหน้าเชื่อมต่อ — [key] ของ LocaleProvider + ค่าแทนที่ {ชื่อ}
/// [detail] = ข้อความสั้นจากโหนด (ต่อท้าย ไม่ต้องแปล) — ห้ามใส่ toString() ของ Exception
@immutable
class WcNotice {
  final String key;
  final Map<String, String> params;
  final String? detail;

  const WcNotice(this.key, [this.params = const {}, this.detail]);
}

/// จับคู่ไม่สำเร็จ — [reason] ไว้ debug เท่านั้น ห้ามมี URI (มี symKey)
class WalletConnectPairException implements Exception {
  final String reason;
  const WalletConnectPairException(this.reason);

  @override
  String toString() => 'WalletConnectPairException($reason)';
}
