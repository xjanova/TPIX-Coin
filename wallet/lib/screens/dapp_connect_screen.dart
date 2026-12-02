import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import '../core/themes/tokens.dart';
import 'package:provider/provider.dart';
import 'package:tpix_wallet/core/locale_provider.dart';
import 'package:tpix_wallet/core/theme.dart';
import 'package:tpix_wallet/core/themes/theme_bundle.dart';
import 'package:tpix_wallet/models/chain_config.dart';
import 'package:tpix_wallet/services/tx_decoder.dart';
import 'package:tpix_wallet/services/walletconnect_service.dart';
import 'package:tpix_wallet/services/wc_request_rules.dart';
import 'package:tpix_wallet/widgets/bridge_widgets.dart' show BridgeAckTile;
import 'package:tpix_wallet/widgets/dapp_icon.dart';
import 'package:tpix_wallet/widgets/obsidian/obsidian.dart';
import 'package:tpix_wallet/widgets/qr_scanner_screen.dart';
import 'package:tpix_wallet/widgets/tx_auth.dart' show authorizeTransaction;
import 'package:tpix_wallet/widgets/tx_warnings_box.dart';

// หน้าตาธีม Obsidian (ใช้สถานะ/ตัวจัดการเดิมของหน้านี้ร่วมกัน)
part 'dapp_connect_obsidian.dart';

/// Screen for managing WalletConnect dApp connections.
///
/// Entry points:
/// 1. Home screen "Connect" action button → opens QR scanner
/// 2. Deep link wc: / tpixwallet://wc?uri= → auto-pairs and shows approval card
/// 3. Settings → shows active sessions list
///
/// เปิดได้ทีละหน้า: คำขอเชื่อมต่อ/คำขอเซ็นที่เข้ามาตอนหน้านี้เปิดอยู่แล้ว ไม่ push หน้าซ้ำ
/// (หน้าเดิมวาดใหม่จาก [WalletConnectService] เอง) — ดู [isOpen] / [pairInOpenScreen]
class DAppConnectScreen extends StatefulWidget {
  /// If provided, auto-pair with this WC URI (from deep link or direct input).
  final String? initialUri;

  /// เปิดจากเบราว์เซอร์ในแอป: ตอบคำขอครบ (ไม่มีอะไรค้าง / ไม่มีข้อความให้อ่าน) = ปิดกลับไปหน้าเว็บเอง
  final bool closeWhenAnswered;

  const DAppConnectScreen({super.key, this.initialUri, this.closeWhenAnswered = false});

  /// มีหน้านี้เปิดค้างอยู่ไหม (ทุกทางเข้า: หน้าแรก / ตั้งค่า / ลิงก์)
  static bool get isOpen => _DAppConnectScreenState._live.isNotEmpty;

  /// ส่ง wc: URI ให้หน้าที่เปิดอยู่จับคู่แทนการ push หน้าซ้ำ — false = ไม่มีหน้าเปิดอยู่
  static bool pairInOpenScreen(String uri) {
    final live = _DAppConnectScreenState._live;
    if (live.isEmpty) return false;
    live.last._pairWithUri(uri);
    return true;
  }

  @override
  State<DAppConnectScreen> createState() => _DAppConnectScreenState();
}

class _DAppConnectScreenState extends State<DAppConnectScreen> {
  /// หน้าที่ mount อยู่ตอนนี้ (ปกติมีไม่เกินหนึ่ง)
  static final List<_DAppConnectScreenState> _live = [];

  late final WalletConnectService _wc;

  /// จับคู่ที่กำลังวิ่งอยู่ (ลิงก์ใหม่มาระหว่างรอได้)
  int _pairing = 0;
  bool get _isPairing => _pairing > 0;
  String? _error;

  /// ปุ่มที่กำลังทำงาน — วงหมุนขึ้นที่ปุ่มนั้น และกดปุ่มอื่นซ้ำไม่ได้
  String? _action;

  /// คำขอส่งธุรกรรมเสี่ยงสูงที่ผู้ใช้ติ๊ก "ตรวจแล้ว" (id|กระเป๋า) — คำขอใหม่ / สลับกระเป๋า ต้องติ๊กใหม่
  String? _ackedTx;

  /// กล่องข้อความที่จะเซ็น (ใช้ร่วมสองธีม) — ★ เดิมตัดที่ 10 บรรทัด + "…" แต่เซ็นทั้งข้อความ (เซ็นสิ่งที่มองไม่เห็น)
  /// ตอนนี้โชว์ครบในกล่องเลื่อนได้ · ข้อความยาวเกินกล่อง = ต้องเลื่อนอ่านจนจบก่อนปุ่มยืนยันกดได้
  final ScrollController _msgScroll = ScrollController();

  /// id คำขอที่ผู้ใช้อ่านข้อความครบแล้ว (สั้นพอดีกล่อง หรือเลื่อนถึงท้าย) — คำขอใหม่ต้องอ่านใหม่
  int? _msgReadId;

  /// id คำขอที่ข้อความยาวเกินกล่อง (โชว์บรรทัด "เลื่อนอ่านให้จบ")
  int? _msgOverflowId;

  /// กันแตะพลาด: คำขอใหม่ขึ้นมาแทนที่ (ตำแหน่งปุ่มยืนยันเดิม) → ปุ่มยืนยันกดไม่ได้ [armDelay] แรก
  /// ★ แตะสองทีรัว ๆ ไม่ให้ทีที่สองไปยืนยันคำขอถัดไปที่ผู้ใช้ยังไม่ทันเห็น
  static const armDelay = Duration(milliseconds: 700);
  int? _shownRequestId;
  int? _armedRequestId;
  Timer? _armTimer;

  /// คำขอ (ตัววัตถุ) ที่การ์ดโชว์อยู่ — ดู [_syncCard]
  Object? _cardRequest;

  @override
  void initState() {
    super.initState();
    _live.add(this);
    _wc = context.read<WalletConnectService>();
    if (widget.initialUri != null) {
      _pairWithUri(widget.initialUri!);
    }
    if (widget.closeWhenAnswered) _wc.addListener(_closeIfAnswered);
  }

  bool _closing = false;

  /// ไม่ปิดระหว่างรอ PIN / กำลังส่ง / มีข้อความผิดพลาดให้ผู้ใช้อ่าน
  void _closeIfAnswered() {
    if (!mounted || _closing) return;
    final wc = _wc;
    if (wc.hasPendingRequest || wc.hasPendingProposal || wc.busy || wc.notice != null || _action != null) return;
    _closing = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).maybePop();
    });
  }

  @override
  void dispose() {
    if (widget.closeWhenAnswered) _wc.removeListener(_closeIfAnswered);
    _live.remove(this);
    // ข้อความค้างจากรอบนี้ไม่ต้องโผล่ตอนเปิดหน้าครั้งหน้า (ไม่แจ้ง listener — ต้นไม้กำลังถูกรื้อ)
    if (_live.isEmpty) _wc.clearNotice(notify: false);
    _msgScroll.dispose();
    _armTimer?.cancel();
    super.dispose();
  }

  Future<void> _pairWithUri(String uri) async {
    setState(() {
      _pairing++;
      _error = null;
    });

    try {
      await _wc.pair(uri);
      // Proposal will arrive via onProposalReceived callback
    } catch (e) {
      // ห้ามโชว์ Exception ดิบ — บอกสิ่งที่ผู้ใช้ทำต่อได้ (QR หมดอายุ → สร้างใหม่บนเว็บ)
      debugPrint('WalletConnect pair failed: ${e.runtimeType}');
      if (!mounted) return;
      setState(() {
        _error = context.read<LocaleProvider>().t('wc.pairFailed');
      });
    } finally {
      if (mounted) {
        setState(() => _pairing--);
      }
    }
  }

  void _openScanner() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => QRScannerScreen(
          onScanned: (value) {
            Navigator.pop(context);
            if (value.startsWith('wc:')) {
              // สแกนเองในแอป (เช่น QR บนคอม) — ไม่ใช่ลิงก์จากเบราว์เซอร์ในเครื่อง ห้ามพากลับเบราว์เซอร์
              _wc.endBrowserVisit();
              _pairWithUri(value);
            } else {
              if (!mounted) return;
              setState(() {
                _error = context.read<LocaleProvider>().t('wc.invalidQr');
              });
            }
          },
          titleKey: 'wc.scanTitle',
        ),
      ),
    );
  }

  /// รันคำสั่งของปุ่ม (อนุมัติ/ปฏิเสธ) ทีละอัน — แตะรัวไม่ส่งซ้ำ
  Future<void> _run(String action, Future<void> Function() task) async {
    if (_action != null) return;
    setState(() => _action = action);
    try {
      await task();
    } finally {
      if (mounted) setState(() => _action = null);
      if (widget.closeWhenAnswered) _closeIfAnswered();
    }
  }

  /// ยืนยันคำขอที่การ์ดโชว์อยู่ (ใช้ร่วมสองธีม)
  /// ส่งธุรกรรม = เงินออกจริง → ยืนยันตัวตน (PIN/สแกนนิ้ว) ก่อนเหมือนหน้าโอน · เซ็นข้อความไม่ต้อง
  /// ไม่ผ่าน/ยกเลิก = ไม่ทำอะไร: การ์ดยังอยู่ ไม่ตอบเว็บ (ผู้ใช้กดปฏิเสธเองได้)
  /// ★ ผูกกับ "ตัววัตถุ" คำขอที่การ์ดโชว์ตอนกด ([shown]) ไม่ใช่แค่ id: ระหว่างใส่ PIN หัวคิวเปลี่ยนได้
  ///   (เว็บตัด session → คำขอนั้นถูกลบ) และ id ส่งซ้ำได้ → ห้ามไปยืนยันคำขออื่นที่ id ตรงกัน
  void _approveRequest(WalletConnectService wc, Object shown, int requestId, String method) =>
      _run('approveRequest', () async {
        if (method == 'eth_sendTransaction') {
          final authed = await authorizeTransaction(context, reason: context.read<LocaleProvider>().t('wc.authReason'));
          if (!authed || !mounted) return;
        }
        if (!identical(wc.pendingRequest, shown)) return;
        await wc.approveRequest(requestId, shown: shown);
      });

  bool _locked(WalletConnectService wc) => wc.busy || _action != null;

  /// เรียกตอนเริ่มวาดการ์ดคำขอ (สองธีม): คำขอ "คนละตัว" กับที่โชว์ล่าสุด = ล้างสถานะของการ์ดทั้งหมด
  /// ★ id ของคำขอเป็นเลขที่เว็บตั้งเอง ส่งซ้ำได้ — สถานะด้านล่างจำตาม id จึงติดไปถึงคำขอใหม่ที่ใช้ id เดิม:
  ///   ข้อความยาวขึ้นมาเป็น "อ่านจบแล้ว" ปุ่มยืนยันพร้อมกดทันที ช่อง "ตรวจแล้ว" ติ๊กค้าง
  ///   (เซ็นคำขอแรกแล้วแอปถูกพับลงเบื้องหลัง การ์ดเดิมยังอยู่ในหน้าจอ เว็บส่งคำขอใหม่ id เดิมตามมาได้)
  ///   เทียบที่ตัววัตถุแทน — คำขอที่ค้างในคิวเป็นวัตถุเดิมตลอด คำขอที่ส่งมาใหม่เป็นวัตถุใหม่เสมอ
  /// (เรียกระหว่าง build ได้: แค่ตั้งค่าตัวแปรก่อนการ์ดอ่าน ไม่ setState)
  void _syncCard(Object request) {
    if (identical(request, _cardRequest)) return;
    _cardRequest = request;
    _ackedTx = null;
    _msgReadId = null;
    _msgOverflowId = null;
    _shownRequestId = null;
    _armedRequestId = null;
    _armTimer?.cancel();
    _armTimer = null;
  }

  /// ปุ่มยืนยันของคำขอ [requestId] พร้อมกดหรือยัง — เห็นคำขอนี้ครั้งแรก = เริ่มนับ [armDelay]
  /// (เรียกระหว่าง build ได้: ไม่ setState ตรงนี้ ตัวจับเวลาค่อย setState ทีหลัง)
  bool _armed(int requestId) {
    if (_shownRequestId != requestId) {
      _shownRequestId = requestId;
      _armTimer?.cancel();
      _armTimer = Timer(armDelay, () {
        if (mounted) setState(() => _armedRequestId = requestId);
      });
    }
    return _armedRequestId == requestId;
  }

  /// คำขอเซ็นข้อความ/typed data ต้องอ่านข้อความครบก่อน (ธุรกรรมใช้ช่องติ๊ก "ตรวจแล้ว" ตามความเสี่ยงแทน)
  bool _messageUnread(int requestId, TxDescription? tx) => tx == null && _msgReadId != requestId;

  /// วัดกล่องข้อความหลังวาด/เลื่อน: พอดีกล่อง หรือเลื่อนถึงท้าย = อ่านครบ
  void _measureMessage(int requestId) {
    if (!mounted || !_msgScroll.hasClients) return;
    final p = _msgScroll.position;
    if (!p.hasContentDimensions) return;
    final overflow = p.maxScrollExtent > 0;
    final read = !overflow || p.pixels >= p.maxScrollExtent - 4;
    final overflowId = overflow ? requestId : null;
    final readId = read ? requestId : _msgReadId;
    if (overflowId == _msgOverflowId && readId == _msgReadId) return;
    setState(() {
      _msgOverflowId = overflowId;
      _msgReadId = readId;
    });
  }

  /// ข้อความเต็มในกล่องสูงจำกัด + แถบเลื่อนที่เห็นตลอด · key ตาม id = คำขอใหม่เริ่มที่บนสุดเสมอ
  Widget _messageBox(int requestId, String text, TextStyle style) {
    WidgetsBinding.instance.addPostFrameCallback((_) => _measureMessage(requestId));
    // key ตามตัวคำขอ (ไม่ใช่ id): คำขอใหม่ที่ id ซ้ำต้องได้กล่องใหม่ เริ่มที่บนสุด —
    // ไม่งั้นตำแหน่งเลื่อนของข้อความก่อนหน้า (เลื่อนถึงท้ายแล้ว) ติดมา ข้อความใหม่จะนับว่า "อ่านจบ" ทันที
    return KeyedSubtree(
      key: ObjectKey(_cardRequest),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 220),
        child: NotificationListener<ScrollNotification>(
          onNotification: (_) {
            _measureMessage(requestId);
            return false;
          },
          child: Scrollbar(
            controller: _msgScroll,
            thumbVisibility: true,
            child: SingleChildScrollView(
              key: ValueKey('wc-msg-$requestId'),
              controller: _msgScroll,
              child: Padding(
                padding: const EdgeInsets.only(right: 10), // ไม่ให้ตัวอักษรอยู่ใต้แถบเลื่อน
                child: Text(text, key: const ValueKey('wc-msg-text'), style: style),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// "ข้อความยาว 1,234 ตัวอักษร — เลื่อนอ่านให้จบก่อนยืนยัน" · null = ข้อความพอดีกล่อง
  String? _messageHint(LocaleProvider l, int requestId, String text) =>
      _msgOverflowId == requestId ? _fill(l.t('wc.msgScrollHint'), {'n': '${text.runes.length}'}) : null;

  /// "เซ็นด้วย: กระเป๋าหลัก · 0x…" — ทุกคำขอ ให้เห็นว่ากระเป๋าใบไหนจะเซ็น
  String? _signWithText(LocaleProvider l, WcRequestView view) {
    final signer = view.signer;
    if (signer == null) return null;
    return _fill(l.t('wc.signWith'), {'name': view.signerName ?? '—', 'address': signer});
  }

  String _ackKey(int requestId, WcRequestView view) => '$requestId|${view.signer?.toLowerCase()}';

  /// ธุรกรรมเสี่ยงสูง (อนุญาตไม่จำกัดให้สัญญาแปลกหน้า / สิทธิ์ NFT ทั้งคอลเลกชัน / สวอปเข้ากระเป๋าอื่น)
  /// = ปุ่มยืนยันกดได้หลังติ๊ก "ตรวจแล้ว" เท่านั้น
  bool _needsAck(WcRequestView view) => view.decoded?.risk == TxRisk.danger;

  bool _isAcked(int requestId, WcRequestView view) => _ackedTx == _ackKey(requestId, view);

  void _setAck(String? key) => setState(() => _ackedTx = key);

  void _dismissError() => setState(() => _error = null);

  // ── ข้อความ (ใช้ร่วมสองธีม) ──

  static String _fill(String template, Map<String, String> params) {
    var text = template;
    params.forEach((k, v) => text = text.replaceAll('{$k}', v));
    return text;
  }

  String _noticeText(LocaleProvider l, WcNotice notice) {
    final text = _fill(l.t(notice.key), notice.params);
    final detail = notice.detail;
    return detail == null || detail.isEmpty ? text : '$text ($detail)';
  }

  String _originText(LocaleProvider l, WcOrigin origin) => switch (origin.level) {
        WcOriginLevel.verified => _fill(l.t('wc.originVerified'), {'host': origin.host}),
        WcOriginLevel.unknown => _fill(l.t('wc.originUnknown'), {'host': origin.displayHost}),
        WcOriginLevel.mismatch =>
          _fill(l.t('wc.originMismatch'), {'origin': origin.host, 'claimed': origin.claimedHost}),
        WcOriginLevel.invalid => l.t('wc.originInvalid'),
        WcOriginLevel.scam => l.t('wc.originScam'),
      };

  String _requestTitle(LocaleProvider l, WcRequestView view) => switch (view.kind) {
        WcRequestKind.signMessage => l.t('wc.reqSign'),
        WcRequestKind.sendTransaction => l.t('wc.reqSendTx'),
        WcRequestKind.signTypedData => l.t('wc.reqTypedData'),
        WcRequestKind.other => view.method,
      };

  /// สิ่งที่ธุรกรรมทำจริง (อ่านจาก calldata) — null = ไม่ใช่คำขอส่งธุรกรรม / อ่าน params ไม่ได้
  TxDescription? _txDescription(LocaleProvider l, WcRequestView view) {
    final decoded = view.decoded;
    final chain = view.chain;
    if (decoded == null || chain == null) return null;
    return TxDecoder.describe(decoded, l.t, chain: chain, signer: view.signer);
  }

  /// ส่งธุรกรรม: รายละเอียดที่อ่านได้ + ปลายทาง / จำนวน / เครือข่าย / ฟังก์ชันที่เรียก (ไม่ซ่อน data อีกต่อไป)
  String _requestBody(LocaleProvider l, WcRequestView view, [TxDescription? tx]) {
    if (view.kind != WcRequestKind.sendTransaction) return view.body;
    final decoded = view.decoded;
    final data = view.tx?.data;
    final hasData = data != null && data.isNotEmpty;
    final label = decoded?.targetName;
    return [
      ...?tx?.details,
      '${l.t(hasData ? 'txr.contract' : 'wc.to')}: ${view.to ?? '—'}${label == null ? '' : ' ($label)'}',
      '${l.t('wc.value')}: ${view.value ?? '—'}',
      if (view.chainName != null) '${l.t('wc.network')}: ${view.chainName}',
      if (hasData)
        '${l.t('txr.function')}: ${decoded?.selector ?? '—'} · ${_fill(l.t('txr.dataBytes'), {'n': '${data.length}'})}',
    ].join('\n');
  }

  /// "ค่าธรรมเนียมเครือข่ายสูงสุด: ≈ 0.000123 BNB" — [fee] ประเมินครั้งเดียวต่อคำขอ (วาดใหม่ไม่ยิง RPC ซ้ำ)
  Widget _feeLine(
    LocaleProvider l,
    Future<TxFeeQuote> fee,
    ChainConfig chain,
    Widget Function(String text, bool problem) line,
  ) =>
      FutureBuilder<TxFeeQuote>(
        future: fee,
        builder: (_, snap) {
          final quote = snap.data;
          if (quote == null) return line(l.t('txr.feeEstimating'), false);
          return line('${l.t('txr.fee')}: ${quote.text(l.t, chain)}', quote.isProblem);
        },
      );

  @override
  Widget build(BuildContext context) {
    final l = context.watch<LocaleProvider>();
    final wc = context.watch<WalletConnectService>();
    // ธีม Obsidian มีเลย์เอาต์ของตัวเอง (dapp_connect_obsidian.dart) — ธีมอื่นใช้ของเดิมด้านล่าง
    if (TpixThemeExtension.of(context).themeId == ThemeId.obsidian) return _obsBuild(l, wc);
    final c = AppColors.of(context);
    final activeSessions = wc.sessions;
    final notice = wc.notice;

    return Scaffold(
      backgroundColor: c.bg,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: Text(
          l.t('wc.title'),
          style: TextStyle(color: c.text, fontWeight: FontWeight.bold),
        ),
        leading: IconButton(
          icon: Icon(Icons.arrow_back, color: c.text),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: SafeArea(
        // เลื่อนได้ทั้งหน้า — การ์ดคำขอ + คำเตือนที่มาของเว็บ + ข้อความ ซ้อนกันแล้วจอเล็กไม่ล้น
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            // Scan QR Button
            _buildScanButton(l),
            const SizedBox(height: TpixGap.sm),

            // Error message (จับคู่ในหน้านี้) + ข้อความจาก service (คำขอ/คำตอบ) — แตะเพื่อปิด
            if (_error != null) ...[
              _buildErrorBox(l, _error!, _dismissError),
              const SizedBox(height: TpixGap.lg),
            ],
            if (notice != null) ...[
              _buildErrorBox(l, _noticeText(l, notice), wc.clearNotice),
              const SizedBox(height: TpixGap.lg),
            ],

            // Pairing indicator (รวมช่วงรอคำขอเชื่อมต่อหลังเปิดจากลิงก์ของเว็บ)
            if (_isPairing || wc.awaitingBrowserProposal) ...[
              _buildProgress(l.t('wc.pairing')),
              const SizedBox(height: TpixGap.lg),
            ],
            if (wc.awaitingBrowserRequest) ...[
              _buildProgress(l.t('wc.waitingRequest')),
              const SizedBox(height: TpixGap.lg),
            ],

            // อนุมัติแล้ว ยังเหลือขั้นยืนยันเข้าสู่ระบบ — อย่าเพิ่งออกจากแอป
            if (wc.awaitingSignIn) ...[
              _buildProgress(l.t('wc.waitingSignIn')),
              const SizedBox(height: TpixGap.lg),
            ],

            // Pending Proposal
            if (wc.hasPendingProposal) ...[
              _buildProposalCard(l, wc, c),
              const SizedBox(height: TpixGap.lg),
            ],

            // Pending Request
            if (wc.hasPendingRequest) ...[
              _buildRequestCard(l, wc, c),
              const SizedBox(height: TpixGap.lg),
            ],

            // Active Sessions
            Text(
              l.t('wc.activeSessions'),
              style: TextStyle(
                color: c.textSec,
                fontSize: 13,
                fontWeight: FontWeight.w600,
                letterSpacing: 1,
              ),
            ),
            const SizedBox(height: TpixGap.md),
            if (activeSessions.isEmpty)
              Padding(
                padding: const EdgeInsets.only(top: TpixGap.xxl),
                child: _buildEmptyState(l),
              )
            else
              for (final session in activeSessions)
                Padding(
                  padding: const EdgeInsets.only(bottom: TpixGap.sm),
                  child: _buildSessionCard(session, wc, l, c),
                ),
          ],
        ),
      ),
    );
  }

  // ================================================================
  //  Widget Builders
  // ================================================================

  Widget _buildScanButton(LocaleProvider l) {
    return GestureDetector(
      onTap: _isPairing ? null : _openScanner,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 16),
        decoration: BoxDecoration(
          gradient: AppTheme.brandGradient,
          borderRadius: BorderRadius.circular(TpixRadius.md),
          boxShadow: [
            BoxShadow(
              color: AppTheme.primary.withValues(alpha: 0.3),
              blurRadius: 16,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.qr_code_scanner_rounded, color: Colors.white, size: 24),
            const SizedBox(width: TpixGap.md),
            Text(
              l.t('wc.scanConnect'),
              style: const TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildErrorBox(LocaleProvider l, String text, VoidCallback onDismiss) {
    return GestureDetector(
      onTap: onDismiss,
      child: Semantics(
        hint: l.t('wc.dismiss'),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: AppTheme.danger.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(TpixRadius.sm),
            border: Border.all(color: AppTheme.danger.withValues(alpha: 0.3)),
          ),
          child: Text(
            text,
            style: const TextStyle(color: AppTheme.danger, fontSize: 13),
          ),
        ),
      ),
    );
  }

  Widget _buildProgress(String label) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppTheme.primary.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(TpixRadius.md),
        border: Border.all(color: AppTheme.primary.withValues(alpha: 0.2)),
      ),
      child: Row(
        children: [
          const SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: AppTheme.primary,
            ),
          ),
          const SizedBox(width: TpixGap.md),
          Expanded(
            child: Text(
              label,
              style: const TextStyle(color: AppTheme.primary, fontSize: 14),
            ),
          ),
        ],
      ),
    );
  }

  /// ที่มาของเว็บตาม WalletConnect Verify — แดง = อาจเป็นเว็บปลอม (ผู้ใช้ยังตัดสินใจเองได้)
  Widget _buildOriginInfo(LocaleProvider l, WcOrigin origin, AppColors c, {String keyPrefix = 'wc-origin'}) {
    final danger = origin.isDanger;
    final verified = origin.level == WcOriginLevel.verified;
    final color = danger
        ? AppTheme.danger
        : verified
            ? AppTheme.success
            : c.textMuted;
    final icon = danger
        ? Icons.gpp_bad_rounded
        : verified
            ? Icons.verified_rounded
            : Icons.help_outline_rounded;
    return Container(
      key: ValueKey(danger ? '$keyPrefix-warning' : '$keyPrefix-${origin.level.name}'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: danger ? 0.12 : 0.07),
        borderRadius: BorderRadius.circular(TpixRadius.sm),
        border: Border.all(color: color.withValues(alpha: danger ? 0.45 : 0.25)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: color, size: 18),
          const SizedBox(width: TpixGap.sm),
          Expanded(
            child: Text(
              _originText(l, origin),
              style: TextStyle(
                color: danger ? AppTheme.danger : c.textSec,
                fontSize: 12.5,
                height: 1.4,
                fontWeight: danger ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildProposalCard(LocaleProvider l, WalletConnectService wc, AppColors c) {
    final proposal = wc.pendingProposal!;
    final peer = proposal.params.proposer.metadata;
    final origin = WcOrigin.check(proposal.verifyContext, peer.url);
    final scam = origin.level == WcOriginLevel.scam;
    final locked = _locked(wc);

    final reject = _actionButton(
      label: l.t('wc.reject'),
      color: AppTheme.danger,
      // เว็บหลอกลวง → ปฏิเสธคือปุ่มหลัก (ทึบ) ส่วนอนุมัติถอยเป็นปุ่มรอง
      filled: scam,
      loading: _action == 'rejectProposal',
      onTap: locked ? null : () => _run('rejectProposal', () => wc.rejectProposal(proposal.id)),
    );
    final approve = _actionButton(
      label: l.t(scam ? 'wc.approveAnyway' : 'wc.approve'),
      color: scam ? c.textMuted : AppTheme.success,
      filled: !scam,
      loading: _action == 'approveProposal',
      onTap: locked ? null : () => _run('approveProposal', () => wc.approveProposal(proposal.id)),
    );

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(TpixRadius.md),
        border: Border.all(color: (origin.isDanger ? AppTheme.danger : AppTheme.primary).withValues(alpha: 0.3)),
        boxShadow: [
          BoxShadow(
            color: AppTheme.primary.withValues(alpha: 0.1),
            blurRadius: 20,
          ),
        ],
      ),
      child: Column(
        children: [
          // dApp icon
          if (peer.icons.isNotEmpty)
            DappIcon(
              url: peer.icons.first,
              size: 48,
              radius: TpixRadius.sm,
              placeholder: Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: AppTheme.primary.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(TpixRadius.sm),
                ),
                child: const Icon(Icons.language, color: AppTheme.primary),
              ),
            ),
          const SizedBox(height: TpixGap.md),
          Text(
            peer.name,
            style: TextStyle(
              color: c.text,
              fontSize: 18,
              fontWeight: FontWeight.bold,
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: TpixGap.xs),
          Text(
            peer.url,
            style: TextStyle(color: c.textSec, fontSize: 13),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: TpixGap.md),
          _buildOriginInfo(l, origin, c),
          const SizedBox(height: TpixGap.md),
          Text(
            l.t('wc.wantsToConnect'),
            style: TextStyle(color: c.textMuted, fontSize: 13),
          ),
          const SizedBox(height: TpixGap.lg),
          // Approve / Reject buttons — ปุ่มหลักอยู่ขวาเสมอ
          Row(
            children: [
              Expanded(child: scam ? approve : reject),
              const SizedBox(width: TpixGap.md),
              Expanded(child: scam ? reject : approve),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildRequestCard(LocaleProvider l, WalletConnectService wc, AppColors c) {
    final request = wc.pendingRequest!;
    _syncCard(request); // คำขอคนละตัว (แม้ id ซ้ำ) = อ่านใหม่ / หน่วงปุ่มใหม่ / ติ๊กใหม่
    final view = wc.pendingRequestView!;
    final origin = wc.pendingRequestOrigin;
    final more = wc.pendingRequestCount - 1;
    final locked = _locked(wc);
    final tx = _txDescription(l, view);
    final danger = tx?.risk == TxRisk.danger;
    final needsAck = _needsAck(view);
    final acked = _isAcked(request.id, view);
    final fee = wc.pendingFeeQuote;
    final chain = view.chain;
    final warnColor = danger ? AppTheme.danger : AppTheme.warm;
    final body = _requestBody(l, view, tx);
    final bodyStyle = TextStyle(color: c.textSec, fontSize: 12, fontFamily: 'monospace');
    final hint = tx == null ? _messageHint(l, request.id, body) : null;
    final unread = _messageUnread(request.id, tx);
    final signWith = _signWithText(l, view);
    final armed = _armed(request.id);

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(TpixRadius.md),
        border: Border.all(color: warnColor.withValues(alpha: 0.3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.edit_note_rounded, color: AppTheme.warm, size: 20),
              const SizedBox(width: TpixGap.sm),
              Expanded(
                child: Text(
                  _requestTitle(l, view),
                  style: TextStyle(
                    color: c.text,
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          if (origin != null) ...[
            const SizedBox(height: TpixGap.sm),
            _buildOriginInfo(l, origin, c, keyPrefix: 'wc-req-origin'),
          ],
          if (signWith != null) ...[
            const SizedBox(height: TpixGap.xs),
            Text(signWith, key: const ValueKey('wc-sign-with'), style: TextStyle(color: c.textSec, fontSize: 12.5)),
          ],
          // สิ่งที่ธุรกรรมทำจริง — อ่านจาก data ไม่ใช่จากที่เว็บบอก (approve ไม่จำกัดต้องไม่ดูเหมือน "ส่ง 0 BNB")
          if (tx != null) ...[
            const SizedBox(height: TpixGap.sm),
            Text(l.t('txr.whatItDoes'), style: TextStyle(color: c.textMuted, fontSize: 11.5)),
            const SizedBox(height: TpixGap.hair),
            Text(
              tx.title,
              key: const ValueKey('wc-tx-action'),
              style: TextStyle(
                color: danger ? AppTheme.danger : c.text,
                fontSize: 15,
                height: 1.35,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
          const SizedBox(height: TpixGap.sm),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(TpixRadius.xs),
            ),
            // ธุรกรรมโชว์ครบทุกบรรทัด (ที่อยู่ยาวขึ้นบรรทัดใหม่ได้ ห้ามตัดทิ้ง) · ข้อความเซ็น = ครบในกล่องเลื่อน
            child: tx == null ? _messageBox(request.id, body, bodyStyle) : Text(body, style: bodyStyle),
          ),
          if (hint != null) ...[
            const SizedBox(height: TpixGap.xs),
            Text(
              hint,
              key: const ValueKey('wc-msg-hint'),
              style: TextStyle(color: unread ? AppTheme.warm : c.textMuted, fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ],
          if (tx != null && tx.warnings.isNotEmpty) ...[
            const SizedBox(height: TpixGap.sm),
            TxWarningsBox(key: const ValueKey('wc-tx-warnings'), warnings: tx.warnings, danger: danger),
          ],
          if (fee != null && chain != null) ...[
            const SizedBox(height: TpixGap.sm),
            _feeLine(
              l,
              fee,
              chain,
              (text, problem) => Text(
                text,
                key: const ValueKey('wc-tx-fee'),
                style: TextStyle(
                  color: problem ? AppTheme.danger : c.textSec,
                  fontSize: 12.5,
                  fontWeight: problem ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
          ],
          if (needsAck) ...[
            const SizedBox(height: TpixGap.xs),
            BridgeAckTile(
              key: const ValueKey('wc-tx-ack'),
              value: acked,
              onChanged: locked ? null : (v) => _setAck(v ? _ackKey(request.id, view) : null),
              text: l.t('txr.ack'),
            ),
          ],
          if (more > 0) ...[
            const SizedBox(height: TpixGap.sm),
            Text(
              _fill(l.t('wc.moreRequests'), {'n': '$more'}),
              style: TextStyle(color: c.textMuted, fontSize: 12),
            ),
          ],
          const SizedBox(height: TpixGap.md),
          Row(
            children: [
              Expanded(
                child: _actionButton(
                  label: l.t('wc.reject'),
                  color: AppTheme.danger,
                  loading: _action == 'rejectRequest',
                  onTap: locked ? null : () => _run('rejectRequest', () => wc.rejectRequest(request.id)),
                ),
              ),
              const SizedBox(width: TpixGap.md),
              Expanded(
                child: _actionButton(
                  label: l.t('wc.confirm'),
                  color: AppTheme.success,
                  filled: true,
                  loading: _action == 'approveRequest',
                  // เสี่ยงสูง = ต้องติ๊ก "ตรวจแล้ว" ของคำขอนี้ก่อน · ข้อความเซ็น = ต้องอ่านจนจบก่อน
                  onTap: locked || (needsAck && !acked) || unread || !armed
                      ? null
                      : () => _approveRequest(wc, request, request.id, request.method),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSessionCard(dynamic session, WalletConnectService wc, LocaleProvider l, AppColors c) {
    final peer = wc.getPeerInfo(session);

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(TpixRadius.md),
        border: Border.all(color: c.border),
      ),
      child: Row(
        children: [
          // dApp icon
          DappIcon(
            url: peer['icon'],
            size: 40,
            radius: TpixRadius.sm,
            placeholder: ClipRRect(
              borderRadius: BorderRadius.circular(TpixRadius.sm),
              child: _iconPlaceholder(),
            ),
          ),
          const SizedBox(width: TpixGap.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  peer['name'] ?? 'Unknown dApp',
                  style: TextStyle(
                    color: c.text,
                    fontWeight: FontWeight.w600,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: TpixGap.hair),
                Text(
                  peer['url'] ?? '',
                  style: TextStyle(color: c.textMuted, fontSize: 12),
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          IconButton(
            icon: const Icon(Icons.link_off_rounded, color: AppTheme.danger, size: 20),
            onPressed: () => _confirmDisconnect(session.topic, peer['name'] ?? '', l, wc),
            tooltip: l.t('wc.disconnect'),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState(LocaleProvider l) {
    final c = AppColors.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.link_off_rounded, size: 48, color: c.textMuted.withValues(alpha: 0.4)),
          const SizedBox(height: TpixGap.md),
          Text(
            l.t('wc.noSessions'),
            style: TextStyle(color: c.textMuted, fontSize: 14),
          ),
          const SizedBox(height: TpixGap.xs),
          Text(
            l.t('wc.noSessionsDesc'),
            style: TextStyle(color: c.textMuted.withValues(alpha: 0.6), fontSize: 12),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }

  Widget _iconPlaceholder() {
    return Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        color: AppTheme.primary.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(TpixRadius.sm),
      ),
      child: const Icon(Icons.language, color: AppTheme.primary, size: 20),
    );
  }

  /// [onTap] null = ปิดอยู่ (กำลังส่งคำตอบ) · [loading] = วงหมุนแทนป้าย
  Widget _actionButton({
    required String label,
    required Color color,
    required VoidCallback? onTap,
    bool filled = false,
    bool loading = false,
  }) {
    final fg = filled ? Colors.white : color;
    return Opacity(
      opacity: onTap == null && !loading ? 0.5 : 1,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 12),
          decoration: BoxDecoration(
            color: filled ? color : Colors.transparent,
            borderRadius: BorderRadius.circular(TpixRadius.sm),
            border: Border.all(color: color.withValues(alpha: 0.5)),
          ),
          child: loading
              ? Center(
                  child: SizedBox(
                    width: 17,
                    height: 17,
                    child: CircularProgressIndicator(strokeWidth: 2, color: fg),
                  ),
                )
              : Text(
                  label,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: fg,
                    fontWeight: FontWeight.w600,
                    fontSize: 14,
                  ),
                ),
        ),
      ),
    );
  }

  void _confirmDisconnect(String topic, String name, LocaleProvider l, WalletConnectService wc) {
    if (TpixThemeExtension.of(context).themeId == ThemeId.obsidian) {
      showObsidianConfirmDialog(
        context,
        title: l.t('wc.disconnectTitle'),
        body: '${l.t('wc.disconnectMsg')} $name?',
        confirmLabel: l.t('wc.disconnect'),
        cancelLabel: l.t('common.cancel'),
        danger: true,
      ).then((ok) {
        if (ok) wc.disconnectSession(topic);
      });
      return;
    }
    final c = AppColors.of(context);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: c.card,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(TpixRadius.md)),
        title: Text(l.t('wc.disconnectTitle'), style: TextStyle(color: c.text)),
        content: Text(
          '${l.t('wc.disconnectMsg')} $name?',
          style: TextStyle(color: c.textSec),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l.t('common.cancel'), style: TextStyle(color: c.textMuted)),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
              wc.disconnectSession(topic);
            },
            child: Text(l.t('wc.disconnect'), style: const TextStyle(color: AppTheme.danger)),
          ),
        ],
      ),
    );
  }
}
