/// TPIX Wallet — Peer Sign Service
///
/// Handles `tpixwallet://sign?...` deep links from peer apps (TPIX Trade,
/// future ecosystem apps) that need a signature from this wallet.
///
/// Flow:
///   1. Peer app opens `tpixwallet://sign?message=<m>&nonce=<n>&callback=<cb>`
///   2. We show a confirmation dialog with the source app + message preview
///   3. User confirms → wallet signs with private key → opens callback URL
///      with `?nonce=<n>&signature=0x...`
///   4. User rejects → opens callback URL with `?nonce=<n>&error=user_rejected`
///
/// Also handles `tpixwallet://sign-tx?...` — peer app ขอให้ "เซ็น + broadcast
/// ธุรกรรม" บนเชน EVM (เช่น TPIX Trade เทรดจริงบน BSC): แสดงรายละเอียด
/// ธุรกรรมให้ตรวจ → ยืนยัน → เซ็นด้วย key ของกระเป๋า → ส่งขึ้นเชน →
/// callback กลับพร้อม `?txhash=0x...`
///
/// พารามิเตอร์ `address=0x…` (ทุก host: sign / sign-typed / sign-tx) = กระเป๋าที่ TRADE ผูกไว้
///   ตรงกับใบที่เปิดอยู่ → เซ็น · ตรงกับใบอื่นในแอป → ถามผู้ใช้ก่อนสลับ
///   ไม่มีในแอป → `error=address_not_found` · รูปแบบผิด → `error=invalid_address`
///   ไม่ส่งมา (TRADE รุ่นเก่า) → เซ็นด้วยใบที่เปิดอยู่ โดยหน้ายืนยันโชว์ที่อยู่เต็มเด่นๆ
///   sign-tx: `from` ใน JSON ของ tx ต้องตรงกับ `address` (ไม่ตรง = invalid_address)
///   `from=trade` ของ URL = ชื่อแอปต้นทาง ไม่ใช่ที่อยู่ · callback สำเร็จแนบ `address` ของผู้เซ็นกลับไป
///
/// Security:
///   - Callback URL must be in allowlist (currently only tpixtrade://)
///   - Wallet must be unlocked (signed in with passcode/biometric) — otherwise reject
///   - Message preview shown to user — they can see what they're signing
///   - Nonce echoed back unmodified — prevents response spoofing
///   - sign-tx: เชนต้องอยู่ในลิสต์ที่รองรับ + to ต้องเป็น address รูปแบบถูกต้อง
///     + อ่าน data ว่าธุรกรรมทำอะไรจริง ([TxDecoder]) + ค่าธรรมเนียมสูงสุด ให้ผู้ใช้เห็นก่อนยืนยันเสมอ
///     + ชื่อแอปต้นทางมาจาก callback (แอปอื่นปลอมได้) — หน้ายืนยันบอกตรง ๆ ว่า "อ้างว่ามาจาก"
///       และ summary ของลิงก์เป็นแค่ "ข้อความจากแอปที่ขอ" (บรรทัดเดียว แทรกหัวข้อปลอมไม่ได้)
///     + เสี่ยงสูง (อนุญาตไม่จำกัดให้สัญญาแปลกหน้า / สิทธิ์ NFT ทั้งคอลเลกชัน / สวอปเข้ากระเป๋าอื่น)
///       ต้องติ๊ก "ตรวจแล้ว" ก่อนปุ่มยืนยันกดได้
///
/// Developed by Xman Studio
library;

import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import '../core/themes/tokens.dart';
import 'package:flutter/material.dart';
import 'package:hex/hex.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/locale_provider.dart';
import '../core/theme.dart';
import '../models/chain_config.dart';
import '../models/wallet_info.dart';
import '../providers/wallet_provider.dart';
import '../utils/units.dart';
import '../widgets/bridge_widgets.dart' show BridgeAckTile;
import '../widgets/tx_auth.dart' show authorizeTransaction;
import '../widgets/tx_warnings_box.dart';
import 'bug_reporter.dart';
import 'db_service.dart';
import 'tpix_dex_service.dart' show TpixDexService;
import 'tx_decoder.dart';
import 'wallet_service.dart';
import 'eip712.dart';

/// ผลการจับคู่ "ที่อยู่ที่แอปต้นทางขอให้เซ็น" กับกระเป๋าในแอป
enum SignerMatchKind {
  /// คำขอไม่ได้ระบุที่อยู่ (TPIX TRADE รุ่นเก่า) → ใช้ใบที่เปิดอยู่ + โชว์ที่อยู่เด่นๆ
  noAddress,

  /// ตรงกับใบที่เปิดอยู่
  active,

  /// ตรงกับอีกใบในแอป → ต้องถามผู้ใช้ก่อนสลับ
  otherWallet,

  /// ไม่ตรงกับใบไหนในแอปเลย → ปฏิเสธ
  notFound,
}

class SignerMatch {
  final SignerMatchKind kind;
  final WalletInfo? wallet; // มีค่าเมื่อ kind == otherWallet
  const SignerMatch(this.kind, {this.wallet});
}

/// ปุ่มยืนยันของแผ่นคำขอจากแอปอื่น กดไม่ได้ช่วงนี้หลังแผ่นขึ้น (กันแตะพลาด)
const peerArmDelay = Duration(milliseconds: 700);

/// คำขอจากภายนอกทีละอัน: เซ็น / เซ็น typed / ส่งธุรกรรม (PeerSignService) + เชื่อม TPIX Trade (PeerLinkService)
/// ★ เดิมหน้าแรกยิงสองตัวโดยไม่รอ → ลิงก์สองอันซ้อนแผ่นสองแผ่น ปุ่มยืนยันตรงตำแหน่งเดียวกัน
///   แผ่น "เชื่อมกระเป๋า" ที่ดูไม่มีพิษภัยบังแผ่น sign-tx ได้ แล้วแตะสองทีก็ยืนยันทั้งคู่
class PeerRequestGate {
  PeerRequestGate._();

  static bool _busy = false;

  /// มีคำขอจากภายนอกเปิดอยู่
  static bool get busy => _busy;

  /// รัน [task] ถ้าไม่มีคำขออื่นเปิดอยู่ — null = มีอยู่แล้ว ไม่ได้รัน · finally ปลดธงเสมอ (ค้างไม่ได้)
  static Future<T?> run<T>(Future<T> Function() task) async {
    if (_busy) return null;
    _busy = true;
    try {
      return await task();
    } finally {
      _busy = false;
    }
  }

  @visibleForTesting
  static void debugReset() => _busy = false;
}

/// ห่อปุ่มยืนยันของแผ่นที่เป็น StatelessWidget — [builder] ได้ armed = false ใน [delay] แรก
class PeerArmDelay extends StatefulWidget {
  final Widget Function(BuildContext context, bool armed) builder;
  final Duration delay;

  const PeerArmDelay({super.key, required this.builder, this.delay = peerArmDelay});

  @override
  State<PeerArmDelay> createState() => _PeerArmDelayState();
}

class _PeerArmDelayState extends State<PeerArmDelay> {
  bool _armed = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(widget.delay, () {
      if (mounted) setState(() => _armed = true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _armed);
}

class PeerSignService {
  PeerSignService._();
  static final PeerSignService _instance = PeerSignService._();
  factory PeerSignService() => _instance;

  /// Allowed callback schemes — only let signed callbacks go to peer apps
  /// we trust. Hard-coded prevents an attacker from sending sigs to arbitrary URLs.
  static const _allowedCallbackSchemes = {'tpixtrade'};

  /// Friendly source-app names by scheme — shown in the confirmation dialog.
  static const _sourceAppNames = {
    'tpixtrade': 'TPIX Trade',
  };

  /// Try to handle a deep link; returns true if it was a sign request.
  ///
  /// Handles both:
  ///   - tpixwallet://sign?...        — plain message sign
  ///   - tpixwallet://sign-typed?...  — EIP-712 typed-data sign
  ///
  /// Caller (HomeScreen._handleDeepLink) checks the return value to know
  /// whether this URI was consumed.
  Future<bool> tryHandle(BuildContext context, Uri uri) async {
    if (uri.scheme != 'tpixwallet' || !const {'sign', 'sign-typed', 'sign-tx'}.contains(uri.host)) return false;
    // มีแผ่นคำขออื่นเปิดอยู่ → ไม่ซ้อนแผ่น · callback + nonce ถูกรูป = บอกแอปที่ขอว่า busy
    if (PeerRequestGate.busy) {
      await _answerBusy(uri);
      return true;
    }
    return await PeerRequestGate.run(() => _handle(context, uri)) ?? true;
  }

  /// เวลาที่ตอบ busy ครั้งล่าสุด — ดู [_answerBusy]
  DateTime? _lastBusyAnswer;

  /// ตอบ error=busy เฉพาะคำขอที่ callback อยู่ในรายการที่เชื่อถือ + nonce ถูกรูป (ไม่งั้นเงียบ)
  /// ★ ไม่เกินหนึ่งครั้งต่อ 5 วิ: การตอบ = เปิดแอปปลายทางขึ้นมาทับกระเป๋า และลิงก์ sign แอปไหนก็ยิงรัว ๆ ได้
  ///   ไม่จำกัด = ผู้ใช้ถูกดึงออกจากหน้ายืนยัน/หน้าใส่ PIN ซ้ำไปซ้ำมา
  Future<void> _answerBusy(Uri uri) async {
    final nonce = uri.queryParameters['nonce'];
    final cbUri = Uri.tryParse(uri.queryParameters['callback'] ?? '');
    if (nonce == null || !RegExp(r'^[a-fA-F0-9]{8,64}$').hasMatch(nonce)) return;
    if (cbUri == null || !_allowedCallbackSchemes.contains(cbUri.scheme)) return;
    final now = DateTime.now();
    final last = _lastBusyAnswer;
    if (last != null && now.difference(last).abs() < const Duration(seconds: 5)) return;
    _lastBusyAnswer = now;
    await _sendCallback(cbUri, nonce: nonce, error: 'busy');
  }

  Future<bool> _handle(BuildContext context, Uri uri) async {
    if (uri.scheme != 'tpixwallet') return false;
    if (uri.host == 'sign-typed') {
      return _tryHandleTyped(context, uri);
    }
    if (uri.host == 'sign-tx') {
      return _tryHandleTx(context, uri);
    }
    if (uri.host != 'sign') return false;

    final message = uri.queryParameters['message'];
    final nonce = uri.queryParameters['nonce'];
    final callback = uri.queryParameters['callback'];

    if (message == null || message.isEmpty ||
        nonce == null || nonce.isEmpty ||
        callback == null || callback.isEmpty) {
      debugPrint('PeerSignService: missing required params');
      return true; // consumed but malformed — ignore silently
    }

    // Validate callback URL — must be a peer app we trust
    final cbUri = Uri.tryParse(callback);
    if (cbUri == null || !_allowedCallbackSchemes.contains(cbUri.scheme)) {
      debugPrint('PeerSignService: callback scheme not allowed');
      return true;
    }

    // Validate nonce format (32 hex chars from Trade)
    if (!RegExp(r'^[a-fA-F0-9]{8,64}$').hasMatch(nonce)) {
      debugPrint('PeerSignService: invalid nonce format');
      return true;
    }

    // Limit message size — prevents giant payloads being shown in dialog
    if (message.length > 2000) {
      debugPrint('PeerSignService: message too large');
      await _sendCallback(cbUri, nonce: nonce, error: 'message_too_large');
      return true;
    }

    if (!context.mounted) return true;

    final sourceName = _sourceAppNames[cbUri.scheme] ?? cbUri.scheme;

    // กระเป๋าที่จะเซ็นต้องเป็นใบที่ TRADE ผูกไว้ (ถ้า TRADE ระบุ address มา)
    final signer = await _resolveSigner(
      context,
      cbUri: cbUri,
      nonce: nonce,
      requested: requestedAddress(uri.queryParameters),
      sourceName: sourceName,
      logMessage: message,
    );
    if (signer == null || !context.mounted) return true;

    final approved = await _showConfirmDialog(
      context,
      sourceName: sourceName,
      message: message,
      signerAddress: signer.address,
      signerName: signer.name,
      addressVerified: signer.verified,
    );

    if (!context.mounted) return true;

    final wallet = context.read<WalletProvider>();
    final sourceAppName = _sourceAppNames[cbUri.scheme] ?? cbUri.scheme;

    if (!approved) {
      await _sendCallback(cbUri, nonce: nonce, error: 'user_rejected');
      await _logSign(
        wallet: wallet,
        sourceApp: sourceAppName,
        sourceScheme: cbUri.scheme,
        message: message,
        status: 'rejected',
        nonce: nonce,
      );
      return true;
    }

    // Wallet must be unlocked to sign
    if (!wallet.isUnlocked) {
      await _sendCallback(cbUri, nonce: nonce, error: 'wallet_locked');
      await _logSign(
        wallet: wallet,
        sourceApp: sourceAppName,
        sourceScheme: cbUri.scheme,
        message: message,
        status: 'wallet_locked',
        nonce: nonce,
      );
      return true;
    }

    // กระเป๋าถูกสลับระหว่างหน้ายืนยันเปิดอยู่ → ห้ามเซ็นด้วยใบที่ผู้ใช้ไม่ได้เห็น
    if (!_stillSameSigner(wallet, signer.address)) {
      await _sendCallback(cbUri, nonce: nonce, error: 'wallet_changed');
      await _logSign(
        wallet: wallet,
        sourceApp: sourceAppName,
        sourceScheme: cbUri.scheme,
        message: message,
        status: 'wallet_changed',
        nonce: nonce,
      );
      return true;
    }

    // Sign + send back
    try {
      final signature = await wallet.signPersonalMessage(message);
      await _sendCallback(cbUri, nonce: nonce, signature: signature, address: signer.address);
      await _logSign(
        wallet: wallet,
        sourceApp: sourceAppName,
        sourceScheme: cbUri.scheme,
        message: message,
        status: 'signed',
        nonce: nonce,
      );
    } catch (e) {
      debugPrint('PeerSignService.sign: ${e.runtimeType}');
      await _sendCallback(cbUri, nonce: nonce, error: 'sign_failed');
      await _logSign(
        wallet: wallet,
        sourceApp: sourceAppName,
        sourceScheme: cbUri.scheme,
        message: message,
        status: 'sign_failed',
        nonce: nonce,
      );
    }
    return true;
  }

  /// Handle tpixwallet://sign-typed — EIP-712 typed-data sign request
  ///
  /// Decodes the `typed` param as JSON, shows a structured preview,
  /// signs the real EIP-712 digest (same as eth_signTypedData_v4 in
  /// WalletConnectService._handleSignTypedData). The callback signature
  /// recovers with ecrecover(digest) — not with personal_sign of the JSON.
  Future<bool> _tryHandleTyped(BuildContext context, Uri uri) async {
    final typedJson = uri.queryParameters['typed'];
    final nonce = uri.queryParameters['nonce'];
    final callback = uri.queryParameters['callback'];

    if (typedJson == null || nonce == null || callback == null) {
      debugPrint('PeerSignService.typed: missing params');
      return true;
    }

    final cbUri = Uri.tryParse(callback);
    if (cbUri == null || !_allowedCallbackSchemes.contains(cbUri.scheme)) {
      debugPrint('PeerSignService.typed: callback scheme not allowed');
      return true;
    }
    if (!RegExp(r'^[a-fA-F0-9]{8,64}$').hasMatch(nonce)) {
      debugPrint('PeerSignService.typed: invalid nonce');
      return true;
    }
    if (typedJson.length > 4000) {
      await _sendCallback(cbUri, nonce: nonce, error: 'message_too_large');
      return true;
    }

    // Parse + validate EIP-712 structure
    Map<String, dynamic>? typedData;
    try {
      final decoded = jsonDecode(typedJson);
      if (decoded is Map<String, dynamic>) typedData = decoded;
    } catch (_) {}
    // คำนวณ digest ของ EIP-712 ก่อนโชว์ — อ่านไม่ได้ = ไม่ถามผู้ใช้ ไม่เซ็น
    Uint8List? digest;
    if (typedData != null) {
      try {
        digest = Eip712TypedData.parse(typedData).digest;
      } on Eip712Exception catch (e) {
        debugPrint('PeerSignService.typed: ${e.message}');
      }
    }
    if (typedData == null || digest == null) {
      await _sendCallback(cbUri, nonce: nonce, error: 'invalid_typed_data');
      return true;
    }

    if (!context.mounted) return true;

    final sourceName = _sourceAppNames[cbUri.scheme] ?? cbUri.scheme;

    final signer = await _resolveSigner(
      context,
      cbUri: cbUri,
      nonce: nonce,
      requested: requestedAddress(uri.queryParameters),
      sourceName: sourceName,
      logMessage: typedJson,
    );
    if (signer == null || !context.mounted) return true;

    final approved = await _showTypedConfirmDialog(
      context,
      sourceName: sourceName,
      typedData: typedData,
      signerAddress: signer.address,
      signerName: signer.name,
      addressVerified: signer.verified,
    );

    if (!context.mounted) return true;

    final wallet = context.read<WalletProvider>();

    if (!approved) {
      await _sendCallback(cbUri, nonce: nonce, error: 'user_rejected');
      await _logSign(
        wallet: wallet,
        sourceApp: sourceName,
        sourceScheme: cbUri.scheme,
        message: typedJson,
        status: 'rejected',
        nonce: nonce,
      );
      return true;
    }

    if (!wallet.isUnlocked) {
      await _sendCallback(cbUri, nonce: nonce, error: 'wallet_locked');
      await _logSign(
        wallet: wallet,
        sourceApp: sourceName,
        sourceScheme: cbUri.scheme,
        message: typedJson,
        status: 'wallet_locked',
        nonce: nonce,
      );
      return true;
    }

    if (!_stillSameSigner(wallet, signer.address)) {
      await _sendCallback(cbUri, nonce: nonce, error: 'wallet_changed');
      await _logSign(
        wallet: wallet,
        sourceApp: sourceName,
        sourceScheme: cbUri.scheme,
        message: typedJson,
        status: 'wallet_changed',
        nonce: nonce,
      );
      return true;
    }

    try {
      // EIP-712 จริง: เซ็น digest ที่คำนวณจาก typed data ตัวที่โชว์ (ไม่มี prefix ของ personal_sign)
      // ผูกกับใบที่ผู้ใช้เห็นบนแผ่นยืนยัน — สลับกระเป๋าระหว่างนั้น = WalletChangedException ไม่เซ็น
      final signature = await wallet.signTypedDataDigest(digest, expectedAddress: signer.address);
      await _sendCallback(cbUri, nonce: nonce, signature: signature, address: signer.address);
      await _logSign(
        wallet: wallet,
        sourceApp: sourceName,
        sourceScheme: cbUri.scheme,
        message: typedJson,
        status: 'signed',
        nonce: nonce,
      );
    } catch (e) {
      debugPrint('PeerSignService.typed sign: ${e.runtimeType}');
      final code = e is WalletChangedException ? 'wallet_changed' : 'sign_failed';
      await _sendCallback(cbUri, nonce: nonce, error: code);
      await _logSign(
        wallet: wallet,
        sourceApp: sourceName,
        sourceScheme: cbUri.scheme,
        message: typedJson,
        status: code,
        nonce: nonce,
      );
    }
    return true;
  }

  /// Handle tpixwallet://sign-tx — เซ็น + broadcast ธุรกรรม EVM ให้ peer app
  ///
  /// tx param เป็น JSON:
  /// `{"chainId":56,"to":"0x..","value":"0x..","data":"0x..","summary":"Buy BTC"}`
  /// สำเร็จ → callback `?nonce=..&txhash=0x..`
  /// ผิดพลาด → callback `?nonce=..&error=<code>`
  Future<bool> _tryHandleTx(BuildContext context, Uri uri) async {
    final txJson = uri.queryParameters['tx'];
    final nonce = uri.queryParameters['nonce'];
    final callback = uri.queryParameters['callback'];

    if (txJson == null || nonce == null || callback == null) {
      debugPrint('PeerSignService.tx: missing params');
      return true;
    }

    final cbUri = Uri.tryParse(callback);
    if (cbUri == null || !_allowedCallbackSchemes.contains(cbUri.scheme)) {
      debugPrint('PeerSignService.tx: callback scheme not allowed');
      return true;
    }
    if (!RegExp(r'^[a-fA-F0-9]{8,64}$').hasMatch(nonce)) {
      debugPrint('PeerSignService.tx: invalid nonce');
      return true;
    }
    if (txJson.length > 8000) {
      await _sendCallback(cbUri, nonce: nonce, error: 'message_too_large');
      return true;
    }

    // ── Parse + validate โครงสร้างธุรกรรม (ข้อมูลจากภายนอก = ไม่เชื่อจนกว่าตรวจ) ──
    Map<String, dynamic>? tx;
    try {
      final decoded = jsonDecode(txJson);
      if (decoded is Map<String, dynamic>) tx = decoded;
    } catch (_) {}
    final chainId = tx?['chainId'];
    final to = tx?['to'];
    if (tx == null ||
        chainId is! int ||
        to is! String ||
        !RegExp(r'^0x[a-fA-F0-9]{40}$').hasMatch(to)) {
      await _sendCallback(cbUri, nonce: nonce, error: 'invalid_tx');
      return true;
    }

    // เชนต้องอยู่ในลิสต์ที่กระเป๋ารองรับ (มี RPC ของตัวเอง)
    ChainConfig? chain;
    for (final c in ChainConfig.all) {
      if (c.chainId == chainId) {
        chain = c;
        break;
      }
    }
    if (chain == null) {
      await _sendCallback(cbUri, nonce: nonce, error: 'unsupported_chain');
      return true;
    }

    // value / data ที่ส่งมาแต่ไม่ใช่สตริง (เช่น ตัวเลข JSON) = ผิดรูป
    // เดิมถือเป็น 0 / ไม่มี data เงียบ ๆ — ธุรกรรมที่ส่งจึงไม่ตรงกับที่แอปขอ (สัญญากลายเป็น "ส่ง 0 BNB")
    if ((tx['value'] != null && tx['value'] is! String) || (tx['data'] != null && tx['data'] is! String)) {
      await _sendCallback(cbUri, nonce: nonce, error: 'invalid_tx');
      return true;
    }

    // value (wei hex) — optional
    BigInt value = BigInt.zero;
    final valueHex = tx['value'];
    if (valueHex is String && valueHex.isNotEmpty) {
      final cleaned = valueHex.startsWith('0x') ? valueHex.substring(2) : valueHex;
      if (!RegExp(r'^[a-fA-F0-9]{1,64}$').hasMatch(cleaned)) {
        await _sendCallback(cbUri, nonce: nonce, error: 'invalid_tx');
        return true;
      }
      value = BigInt.parse(cleaned, radix: 16);
    }

    // data (calldata hex) — optional
    Uint8List? data;
    final dataHex = tx['data'];
    if (dataHex is String && dataHex.isNotEmpty) {
      final cleaned = dataHex.startsWith('0x') ? dataHex.substring(2) : dataHex;
      if (cleaned.length.isOdd ||
          cleaned.length > 6000 ||
          !RegExp(r'^[a-fA-F0-9]*$').hasMatch(cleaned)) {
        await _sendCallback(cbUri, nonce: nonce, error: 'invalid_tx');
        return true;
      }
      data = Uint8List.fromList(HEX.decode(cleaned));
    }

    final summary = tx['summary'] is String
        ? (tx['summary'] as String).substring(
            0, (tx['summary'] as String).length.clamp(0, 200))
        : null;

    if (!context.mounted) return true;

    final sourceName = _sourceAppNames[cbUri.scheme] ?? cbUri.scheme;
    final logMessage = jsonEncode({
      'type': 'sign-tx',
      'chainId': chainId,
      'to': to,
      'value': value.toString(),
      'dataBytes': data?.length ?? 0,
      if (summary != null) 'summary': summary,
    });

    // ธุรกรรม = เงินออกจริง → ต้องออกจากกระเป๋าใบที่ TRADE ผูกไว้เท่านั้น
    final signer = await _resolveSigner(
      context,
      cbUri: cbUri,
      nonce: nonce,
      requested: requestedAddress(uri.queryParameters, tx: tx),
      sourceName: sourceName,
      logMessage: logMessage,
    );
    if (signer == null || !context.mounted) return true;

    // ── Preview: อ่านจาก data ว่าธุรกรรมทำอะไรจริง ──
    // ★ ลิงก์นี้แอปไหนในเครื่องก็ยิงได้ (callback tpixtrade:// ไม่ได้พิสูจน์ว่ามาจาก TPIX Trade จริง)
    //   เดิมหน้ายืนยันขึ้นชื่อ "TPIX Trade" + summary ที่ลิงก์บอกเอง + data แค่ 4 ไบต์แรก
    //   → approve ไม่จำกัดให้กระเป๋ามิจฉาชีพแต่งชื่อเป็น "Buy BTC" ได้
    //   ตอนนี้สิ่งที่ธุรกรรมทำมาจาก data เสมอ · summary เป็นแค่ "ข้อความจากแอปที่ขอ" (กระเป๋าไม่ได้ตรวจ)
    final l = context.read<LocaleProvider>();
    final wallet = context.read<WalletProvider>();
    final txChain = chain; // ไม่เป็น null แล้ว — closure ของค่าธรรมเนียมข้างล่างใช้ตัวแปร final นี้
    // เชน TPIX: router ของ TPIX DEX มาจากทะเบียนของเซิร์ฟเวอร์ — รอโหลดสั้น ๆ (3 วิ) ไม่ได้ = ไม่มีชื่อ
    if (chainId == ChainConfig.tpix.chainId) {
      try {
        await TpixDexService.loadConfig().timeout(const Duration(seconds: 3));
      } catch (_) {}
      if (!context.mounted) return true;
    }
    final hints = TpixDexService.decoderHints(chainId);
    final decoded = TxDecoder.decode(
      chainId: chainId,
      to: to,
      value: value,
      data: data,
      signer: signer.address,
      userTokens: wallet.tokens,
      knownContracts: hints.contracts,
      wrappedNatives: hints.wrapped,
    );
    final described = TxDecoder.describe(decoded, l.t, chain: txChain, signer: signer.address);
    // ประเมินระหว่างผู้ใช้อ่าน — ทางเดียวกับตอนส่งจริงข้างล่าง (ราคาของโหนด · เชนไม่มีค่าแก๊ส = 0)
    final fee = TxFeeQuote.fetch(
      () => wallet.quoteEvmFee(
        rpcUrl: txChain.rpcUrl,
        chainId: chainId,
        from: signer.address,
        toAddress: to,
        value: value,
        data: data,
      ),
      gasless: txChain.isGasless,
    );

    final approved = await _showConfirmDialog(
      context,
      sourceName: sourceName,
      message: _txPreview(l, described, decoded, chain: txChain, value: value, data: data, summary: summary),
      signerAddress: signer.address,
      signerName: signer.name,
      addressVerified: signer.verified,
      tx: _TxSheetInfo(
        title: l.t('peer.tx.title'),
        claimNote: l.t('peer.tx.claimed').replaceAll('{app}', sourceName),
        warnings: described.warnings,
        risk: described.risk,
        ackText: l.t('txr.ack'),
        confirmLabel: l.t('peer.tx.confirm'),
        broadcastNote: l.t('peer.tx.broadcast'),
        fee: fee,
        feeText: (q) => q == null ? l.t('txr.feeEstimating') : '${l.t('txr.fee')}: ${q.text(l.t, txChain)}',
      ),
    );

    if (!context.mounted) return true;

    // ★ เดิมยืนยันแผ่นแล้วส่งเลย — ธุรกรรมจากแอปอื่นต้องผ่านด่าน PIN/สแกนนิ้วเดียวกับหน้าโอน
    //   ไม่ผ่าน/ยกเลิก = ตอบเหมือนผู้ใช้ปฏิเสธ (ไม่มีอะไรถูกเซ็น)
    var authed = false;
    if (approved) {
      authed = await authorizeTransaction(context, reason: l.t('peer.tx.authReason'));
      if (!context.mounted) return true;
    }

    if (!approved || !authed) {
      await _sendCallback(cbUri, nonce: nonce, error: 'user_rejected');
      await _logSign(
        wallet: wallet,
        sourceApp: sourceName,
        sourceScheme: cbUri.scheme,
        message: logMessage,
        status: 'rejected',
        nonce: nonce,
      );
      return true;
    }

    if (!wallet.isUnlocked) {
      await _sendCallback(cbUri, nonce: nonce, error: 'wallet_locked');
      await _logSign(
        wallet: wallet,
        sourceApp: sourceName,
        sourceScheme: cbUri.scheme,
        message: logMessage,
        status: 'wallet_locked',
        nonce: nonce,
      );
      return true;
    }

    if (!_stillSameSigner(wallet, signer.address)) {
      await _sendCallback(cbUri, nonce: nonce, error: 'wallet_changed');
      await _logSign(
        wallet: wallet,
        sourceApp: sourceName,
        sourceScheme: cbUri.scheme,
        message: logMessage,
        status: 'wallet_changed',
        nonce: nonce,
      );
      return true;
    }

    // ── เซ็น + broadcast (gas ประเมินจากโหนด + เผื่อ 20% — path เดียวกับหน้า swap
    //    ของกระเป๋าเอง; RPC หลักใช้ไม่ได้ก็สลับไปตัวสำรองของเชนนั้น) ──
    // expectedFrom: ถ้ากระเป๋าถูกสลับระหว่างนี้ WalletService ยกเลิกเอง
    try {
      final txHash = await wallet.sendEvmTransaction(
        rpcUrl: txChain.rpcUrl,
        chainId: chainId,
        toAddress: to,
        value: value > BigInt.zero ? value : null,
        data: data,
        // เชนไม่มีค่าแก๊ส (TPIX) ส่งที่ราคา 0 เหมือนทุกทางในแอป — ตรงกับ "ไม่มีค่าธรรมเนียม" บนหน้ายืนยัน
        gasPrice: txChain.isGasless ? BigInt.zero : null,
        expectedFrom: signer.address,
        // โอนโทเค็นที่รู้จัก = "ส่ง 25 USDT ให้ผู้รับ" ไม่ใช่ "ส่ง 0 BNB ให้สัญญา"
        historyAs: decoded.historyRow,
      );
      await _sendCallback(cbUri, nonce: nonce, txHash: txHash, address: signer.address);
      await _logSign(
        wallet: wallet,
        sourceApp: sourceName,
        sourceScheme: cbUri.scheme,
        message: logMessage,
        status: 'tx_sent',
        nonce: nonce,
      );
    } catch (e) {
      debugPrint('PeerSignService.tx send: ${e.runtimeType}');
      final code = e is WalletChangedException ? 'wallet_changed' : 'tx_failed';
      await _sendCallback(cbUri, nonce: nonce, error: code);
      await _logSign(
        wallet: wallet,
        sourceApp: sourceName,
        sourceScheme: cbUri.scheme,
        message: logMessage,
        status: code,
        nonce: nonce,
      );
    }
    return true;
  }

  /// ข้อความบนหน้ายืนยัน sign-tx: สิ่งที่ทำจริง (อ่านจาก data) ก่อน → ข้อความของแอปที่ขอ → รายละเอียด
  static String _txPreview(
    LocaleProvider l,
    TxDescription described,
    TxDecoded decoded, {
    required ChainConfig chain,
    required BigInt value,
    required Uint8List? data,
    required String? summary,
  }) {
    final hasData = data != null && data.isNotEmpty;
    final label = decoded.targetName;
    final note = summary == null ? '' : _oneLine(summary);
    return [
      '═ ${l.t('txr.whatItDoes')} ═',
      '  ${described.title}',
      for (final d in described.details) '  $d',
      '',
      if (note.isNotEmpty) ...[
        '═ ${l.t('peer.tx.note')} ═',
        '  $note',
        '',
      ],
      '═ ${l.t('peer.tx.details')} ═',
      '  ${l.t('wc.network')}: ${chain.name} (${chain.chainId})',
      '  ${l.t(hasData ? 'txr.contract' : 'wc.to')}: ${decoded.target}${label == null ? '' : ' ($label)'}',
      '  ${l.t('wc.value')}: ${Units.format(value, chain.decimals)} ${chain.symbol}',
      if (hasData)
        '  ${l.t('txr.function')}: ${decoded.selector ?? '—'} · ${l.t('txr.dataBytes').replaceAll('{n}', '${data.length}')}',
    ].join('\n');
  }

  /// summary จากแอปภายนอก → บรรทัดเดียว: ตัดขึ้นบรรทัดใหม่ / ตัวควบคุมทิศทาง / เส้นหัวข้อ ═
  /// (ไม่งั้นแอปปลอมแทรกหัวข้อ "สิ่งที่ธุรกรรมนี้ทำ" ปลอมลงในหน้ายืนยันได้)
  /// + ทิ้ง surrogate ที่ขาดคู่ (ตัดที่ 200 หน่วยอาจผ่ากลางอีโมจิ — สตริง UTF-16 เสียทำให้วาดข้อความพัง)
  /// เช็กเป็นเลข code point (ไม่ใส่ตัวอักษรพวกนี้ลงในซอร์สเอง)
  static String _oneLine(String raw) {
    final out = StringBuffer();
    // runes ให้คู่ surrogate เป็นตัวเดียว (> 0xFFFF) — ที่เหลือในช่วง D800–DFFF คือตัวที่ขาดคู่
    for (final r in raw.runes) {
      if (r >= 0xD800 && r <= 0xDFFF) continue;
      final invisible = (r >= 0x200B && r <= 0x200F) || // zero-width, LRM/RLM
          (r >= 0x202A && r <= 0x202E) || // bidi embedding/override
          (r >= 0x2060 && r <= 0x2069) || // word joiner, bidi isolate
          r == 0xFEFF;
      if (invisible || r == 0x2550) continue; // 0x2550 = เส้นหัวข้อ ═ ของหน้ายืนยัน
      final control = r < 0x20 || (r >= 0x7F && r <= 0x9F) || r == 0x2028 || r == 0x2029;
      out.writeCharCode(control ? 0x20 : r);
    }
    return out.toString().replaceAll(RegExp(r' {2,}'), ' ').trim();
  }

  // ================================================================
  // กระเป๋าที่ต้องใช้เซ็น — ต้องเป็นใบที่ TPIX TRADE ผูกไว้
  // ================================================================
  //
  // ★ ของเดิมเซ็นด้วย "กระเป๋าที่เปิดอยู่" เสมอ ถ้าผู้ใช้สลับไปอีกใบหลังเชื่อมกับ TRADE
  //   ลายเซ็น/ธุรกรรมจะออกจากกระเป๋าผิดใบ (sign-tx = เงินออกผิดกระเป๋าจริง)
  //
  // โปรโตคอล (ตกลงกับฝั่ง TPIX TRADE แล้ว): ส่งที่อยู่ที่ผูกไว้มาเป็นพารามิเตอร์ `address=0x…`
  //   ทั้ง sign / sign-typed / sign-tx — เทียบแบบไม่สนตัวพิมพ์
  //   sign-tx: `from` ใน JSON ของ tx ต้องตรงกับ `address` ด้วย (ถ้ามีทั้งคู่)
  //   พารามิเตอร์ `from` ของ URL คือชื่อแอปต้นทาง (`from=trade`) — ไม่ใช้เป็นที่อยู่เด็ดขาด
  // ไม่มีที่อยู่มา (TRADE รุ่นเก่า) → ยังเซ็นได้ แต่หน้ายืนยันโชว์กระเป๋าที่จะเซ็นชัดๆ

  /// ดึงที่อยู่ที่คำขอระบุมา — คืน `invalid: true` ถ้ารูปแบบผิดหรือระบุมาหลายที่แล้วไม่ตรงกัน
  @visibleForTesting
  static ({String? address, bool invalid}) requestedAddress(
    Map<String, String> query, {
    Map<String, dynamic>? tx,
  }) {
    final candidates = <String>[];
    final explicit = query['address'];
    if (explicit != null) {
      // ส่งมาแต่ว่างเปล่า = รูปแบบผิด (ไม่ใช่ "ไม่ได้ระบุ") → ปฏิเสธ
      if (explicit.trim().isEmpty) return (address: null, invalid: true);
      candidates.add(explicit.trim());
    }
    // ★ ไม่อ่าน `from` ของ URL — นั่นคือชื่อแอปต้นทาง (from=trade) ไม่ใช่ที่อยู่
    final txFrom = tx?['from'];
    if (txFrom != null) {
      if (txFrom is! String) return (address: null, invalid: true);
      if (txFrom.isNotEmpty) candidates.add(txFrom.trim());
    }
    if (candidates.isEmpty) return (address: null, invalid: false);
    for (final c in candidates) {
      if (!WalletService.isValidAddress(c)) return (address: null, invalid: true);
    }
    final first = candidates.first.toLowerCase();
    if (candidates.any((c) => c.toLowerCase() != first)) {
      return (address: null, invalid: true); // ระบุมาหลายที่แต่ไม่ตรงกัน = ไม่เชื่อ
    }
    return (address: candidates.first, invalid: false);
  }

  /// จับคู่ที่อยู่ที่คำขอระบุ กับกระเป๋าในแอป (pure — เทสต์ได้)
  @visibleForTesting
  static SignerMatch matchSigner({
    required String? requested,
    required String? activeAddress,
    required List<WalletInfo> wallets,
  }) {
    if (requested == null) return const SignerMatch(SignerMatchKind.noAddress);
    final want = requested.toLowerCase();
    if (activeAddress != null && activeAddress.toLowerCase() == want) {
      return const SignerMatch(SignerMatchKind.active);
    }
    for (final w in wallets) {
      if (w.address.toLowerCase() == want) {
        return SignerMatch(SignerMatchKind.otherWallet, wallet: w);
      }
    }
    return const SignerMatch(SignerMatchKind.notFound);
  }

  /// ตัดสินว่าจะเซ็นด้วยกระเป๋าใบไหน — คืน null = ตอบปฏิเสธกลับไปแล้ว (ผู้เรียกจบได้เลย)
  ///
  /// - ระบุมาแล้วตรงกับใบที่เปิดอยู่ → ไปต่อ
  /// - ตรงกับอีกใบในแอป → ถามผู้ใช้ว่าจะสลับไปใบนั้นไหม (ไม่สลับเองเงียบๆ)
  /// - ไม่ตรงกับใบไหนเลย / รูปแบบผิด → ปฏิเสธพร้อมรหัส error ชัดเจน
  /// - ไม่ได้ระบุ (TRADE รุ่นเก่า) → ไปต่อด้วยใบที่เปิดอยู่ (หน้ายืนยันโชว์ที่อยู่เด่นๆ)
  Future<({String address, String? name, bool verified})?> _resolveSigner(
    BuildContext context, {
    required Uri cbUri,
    required String nonce,
    required ({String? address, bool invalid}) requested,
    required String sourceName,
    required String logMessage,
  }) async {
    final wallet = context.read<WalletProvider>();
    final isThai = context.read<LocaleProvider>().isThai;

    // ล็อกอยู่ = ยังไม่รู้รายชื่อกระเป๋า → ปล่อยให้ขั้นถัดไปตอบ wallet_locked ตามเดิม
    if (!wallet.isUnlocked || wallet.address == null) {
      return (address: wallet.address ?? '', name: null, verified: false);
    }

    Future<void> reject(String code) async {
      await _sendCallback(cbUri, nonce: nonce, error: code);
      await _logSign(
        wallet: wallet,
        sourceApp: sourceName,
        sourceScheme: cbUri.scheme,
        message: logMessage,
        status: code,
        nonce: nonce,
      );
    }

    if (requested.invalid) {
      await reject('invalid_address');
      return null;
    }

    final match = matchSigner(
      requested: requested.address,
      activeAddress: wallet.address,
      wallets: wallet.wallets,
    );

    switch (match.kind) {
      case SignerMatchKind.noAddress:
        return (address: wallet.address!, name: wallet.activeWallet?.name, verified: false);
      case SignerMatchKind.active:
        return (address: wallet.address!, name: wallet.activeWallet?.name, verified: true);
      case SignerMatchKind.notFound:
        if (context.mounted) {
          await _showInfoSheet(
            context,
            icon: Icons.person_off_rounded,
            title: isThai ? 'ไม่พบกระเป๋าที่ $sourceName เชื่อมไว้' : 'Linked wallet not found',
            body: isThai
                ? '$sourceName ขอให้เซ็นด้วยกระเป๋า\n${requested.address}\nแต่กระเป๋านี้ไม่ได้อยู่ในแอป TPIX Wallet เครื่องนี้ — ปฏิเสธคำขอแล้ว\n\nเชื่อม $sourceName ใหม่จากกระเป๋าที่ต้องการใช้'
                : '$sourceName asked to sign with\n${requested.address}\nbut that wallet is not in this TPIX Wallet app — the request was rejected.\n\nReconnect $sourceName from the wallet you want to use.',
          );
        }
        await reject('address_not_found');
        return null;
      case SignerMatchKind.otherWallet:
        final target = match.wallet!;
        if (!context.mounted) return null;
        final ok = await _askSwitchWallet(context, target: target, sourceName: sourceName, isThai: isThai);
        if (!context.mounted) return null;
        if (!ok) {
          await reject('user_rejected');
          return null;
        }
        await wallet.switchWallet(target.slot);
        if (wallet.address?.toLowerCase() != target.address.toLowerCase()) {
          await reject('switch_failed');
          return null;
        }
        return (address: wallet.address!, name: wallet.activeWallet?.name, verified: true);
    }
  }

  /// ถามผู้ใช้ก่อนสลับกระเป๋า — โชว์ชื่อ + ที่อยู่เต็มของใบปลายทาง
  Future<bool> _askSwitchWallet(
    BuildContext context, {
    required WalletInfo target,
    required String sourceName,
    required bool isThai,
  }) async {
    final c = AppColors.of(context);
    final result = await showModalBottomSheet<bool>(
      context: context,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (sheetCtx) => Container(
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(TpixRadius.lg)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Icon(Icons.swap_horiz_rounded, color: AppTheme.warm),
                const SizedBox(width: TpixGap.md),
                Expanded(
                  child: Text(
                    isThai ? 'สลับกระเป๋าเพื่อเซ็น?' : 'Switch wallet to sign?',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: c.text),
                  ),
                ),
              ],
            ),
            const SizedBox(height: TpixGap.md),
            Text(
              isThai
                  ? '$sourceName เชื่อมไว้กับกระเป๋าใบนี้ ซึ่งไม่ใช่ใบที่เปิดอยู่ตอนนี้:'
                  : '$sourceName is linked to this wallet, which is not the one currently open:',
              style: TextStyle(fontSize: 13, color: c.textSec),
            ),
            const SizedBox(height: TpixGap.md),
            _addressBox(c, name: target.name, address: target.address),
            const SizedBox(height: TpixGap.xl),
            Row(
              children: [
                Expanded(
                  child: TextButton(
                    onPressed: () => Navigator.pop(sheetCtx, false),
                    child: Text(isThai ? 'ปฏิเสธ' : 'Reject', style: TextStyle(color: c.textSec)),
                  ),
                ),
                const SizedBox(width: TpixGap.md),
                Expanded(
                  child: ElevatedButton(
                    onPressed: () => Navigator.pop(sheetCtx, true),
                    style: ElevatedButton.styleFrom(backgroundColor: AppTheme.accent),
                    child: Text(
                      isThai ? 'สลับไปใบนี้' : 'Switch',
                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    return result == true;
  }

  Future<void> _showInfoSheet(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String body,
  }) async {
    final c = AppColors.of(context);
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (sheetCtx) => Container(
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(TpixRadius.lg)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(icon, color: AppTheme.danger),
                const SizedBox(width: TpixGap.md),
                Expanded(
                  child: Text(title,
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: c.text)),
                ),
              ],
            ),
            const SizedBox(height: TpixGap.md),
            SelectableText(body, style: TextStyle(fontSize: 13, height: 1.5, color: c.textSec)),
            const SizedBox(height: TpixGap.xl),
            ElevatedButton(
              onPressed: () => Navigator.pop(sheetCtx),
              style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary),
              child: const Text('OK', style: TextStyle(color: Colors.white)),
            ),
          ],
        ),
      ),
    );
  }

  static Widget _addressBox(AppColors c, {String? name, required String address}) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppTheme.accent.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(TpixRadius.sm),
        border: Border.all(color: AppTheme.accent.withValues(alpha: 0.3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (name != null && name.isNotEmpty)
            Text(name, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: c.text)),
          SelectableText(
            address,
            style: TextStyle(fontSize: 12, fontFamily: 'monospace', color: c.textSec),
          ),
        ],
      ),
    );
  }

  /// ก่อนเซ็นจริง: กระเป๋าที่เปิดอยู่ต้องยังเป็นใบที่ผู้ใช้เห็นในหน้ายืนยัน
  /// (ระหว่างหน้ายืนยันเปิดอยู่ ผู้ใช้อาจสลับกระเป๋าจากที่อื่น)
  static bool _stillSameSigner(WalletProvider wallet, String shownAddress) =>
      wallet.address != null &&
      wallet.address!.toLowerCase() == shownAddress.toLowerCase();

  /// Pretty-print EIP-712 typed-data for the confirmation dialog
  Future<bool> _showTypedConfirmDialog(
    BuildContext context, {
    required String sourceName,
    required Map<String, dynamic> typedData,
    required String signerAddress,
    String? signerName,
    bool addressVerified = false,
  }) async {
    final primaryType = typedData['primaryType'] as String? ?? '?';
    final message = typedData['message'];
    final domain = typedData['domain'];

    final lines = <String>[];
    if (domain is Map) {
      lines.add('═ Domain ═');
      domain.forEach((k, v) => lines.add('  $k: $v'));
    }
    lines.add('');
    lines.add('═ $primaryType ═');
    if (message is Map) {
      message.forEach((k, v) => lines.add('  $k: $v'));
    }

    final l = context.read<LocaleProvider>();
    final c = AppColors.of(context);
    final isThai = l.isThai;

    final result = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _SignConfirmSheet(
        sourceName: sourceName,
        claimNote: l.t('peer.tx.claimed').replaceAll('{app}', sourceName),
        message: jsonEncode(typedData),
        preview: lines.join('\n'),
        isThai: isThai,
        bgColor: c.surface,
        textColor: c.text,
        textSecondary: c.textSec,
        signerAddress: signerAddress,
        signerName: signerName,
        addressVerified: addressVerified,
      ),
    );
    return result == true;
  }

  /// Write a row to the local sign history log. Best-effort — failures are
  /// silently ignored because we shouldn't fail a sign over a logging glitch.
  Future<void> _logSign({
    required WalletProvider wallet,
    required String sourceApp,
    required String sourceScheme,
    required String message,
    required String status,
    String? nonce,
  }) async {
    try {
      final hash = sha256.convert(utf8.encode(message)).toString();
      await DbService.logSign(
        sourceApp: sourceApp,
        sourceScheme: sourceScheme,
        message: message,
        messageHash: hash,
        status: status,
        walletSlot: wallet.activeSlot,
        nonce: nonce,
      );
      // Keep log small — prune periodically
      await DbService.pruneSignHistory(wallet.activeSlot);
    } catch (e) {
      debugPrint('PeerSignService.logSign: ${e.runtimeType}');
    }
  }

  /// Open the callback URL — wallet→peer app handoff
  ///
  /// สำเร็จ → แนบ `address` = กระเป๋าที่เซ็นจริง ให้ TRADE ตรวจซ้ำได้ว่าตรงกับที่ผูกไว้
  Future<void> _sendCallback(
    Uri callback, {
    required String nonce,
    String? signature,
    String? txHash,
    String? error,
    String? address,
  }) async {
    final params = <String, String>{
      'nonce': nonce,
      if (signature != null) 'signature': signature,
      if (txHash != null) 'txhash': txHash,
      if (error != null) 'error': error,
      if (address != null && error == null) 'address': address,
    };
    // Reuse callback's host (e.g., 'sign-result') and append our params
    final outUri = callback.replace(queryParameters: {
      ...callback.queryParameters,
      ...params,
    });
    final outcome = signature != null ? 'signature' : (txHash != null ? 'txhash' : 'error=$error');
    BugReporter.I.breadcrumb('peer callback → ${callback.scheme}://${callback.host} $outcome');
    try {
      final opened = await launchUrl(outUri, mode: LaunchMode.externalApplication);
      if (!opened) {
        BugReporter.I.report(
          title: 'ส่งผลกลับ ${callback.scheme} ไม่ได้ (launchUrl=false)',
          description: 'เซ็น/ปฏิเสธเสร็จแล้วแต่เปิดแอปปลายทางไม่ได้ ผลลัพธ์: $outcome',
        );
      }
    } catch (e) {
      debugPrint('PeerSignService.sendCallback: ${e.runtimeType}');
      BugReporter.I.report(
        title: 'ส่งผลกลับ ${callback.scheme} ล้มเหลว: ${e.runtimeType}',
        description: 'launchUrl โยน ${e.runtimeType} ผลลัพธ์: $outcome',
      );
    }
  }

  /// Bottom sheet asking user to confirm/reject the signature
  /// [tx] = คำขอส่งธุรกรรม (sign-tx): หัวข้อ/คำเตือน/ค่าธรรมเนียม/ช่องติ๊กยืนยัน — null = เซ็นข้อความ
  Future<bool> _showConfirmDialog(
    BuildContext context, {
    required String sourceName,
    required String message,
    required String signerAddress,
    String? signerName,
    bool addressVerified = false,
    _TxSheetInfo? tx,
  }) async {
    final l = context.read<LocaleProvider>();
    final c = AppColors.of(context);
    final isThai = l.isThai;

    // Try to detect if message is a structured login challenge — show prettier preview
    final preview = _safePreview(message);

    final result = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (sheetCtx) => _SignConfirmSheet(
        sourceName: sourceName,
        claimNote: tx?.claimNote ?? l.t('peer.tx.claimed').replaceAll('{app}', sourceName),
        message: message,
        preview: preview,
        isThai: isThai,
        bgColor: c.surface,
        textColor: c.text,
        textSecondary: c.textSec,
        signerAddress: signerAddress,
        signerName: signerName,
        addressVerified: addressVerified,
        tx: tx,
      ),
    );
    return result == true;
  }

  /// Attempt to JSON-decode message and pretty-print it; falls back to raw.
  /// Sign challenges are typically:
  ///   "Sign in to TPIX Trade\nNonce: abc123\nIssued: 2026-04-17T..."
  String _safePreview(String message) {
    try {
      final decoded = jsonDecode(message);
      if (decoded is Map) {
        return decoded.entries
            .map((e) => '${e.key}: ${e.value}')
            .join('\n');
      }
    } catch (_) {/* not JSON, that's fine */}
    return message;
  }
}

/// ส่วนเพิ่มของหน้ายืนยันเมื่อเป็นคำขอส่งธุรกรรม (sign-tx) — ข้อความแปลแล้วจาก [PeerSignService._tryHandleTx]
class _TxSheetInfo {
  /// หัวข้อแทน "X ขอลายเซ็น"
  final String title;

  /// ใต้หัวข้อ: อ้างว่ามาจากแอปไหน (กระเป๋าตรวจไม่ได้ว่าจริง)
  final String claimNote;

  final List<String> warnings;
  final TxRisk risk;
  final String ackText;
  final String confirmLabel;
  final String broadcastNote;

  /// ค่าธรรมเนียมที่ประเมิน (เริ่มก่อนเปิดหน้านี้ — วาดใหม่ไม่ยิง RPC ซ้ำ)
  final Future<TxFeeQuote> fee;

  /// ข้อความค่าธรรมเนียม — [quote] null = ยังประเมินอยู่
  final String Function(TxFeeQuote? quote) feeText;

  const _TxSheetInfo({
    required this.title,
    required this.claimNote,
    required this.warnings,
    required this.risk,
    required this.ackText,
    required this.confirmLabel,
    required this.broadcastNote,
    required this.fee,
    required this.feeText,
  });

  /// เสี่ยงสูง = ปุ่มยืนยันกดได้หลังติ๊ก "ตรวจแล้ว" เท่านั้น
  bool get needsAck => risk == TxRisk.danger;
}

class _SignConfirmSheet extends StatefulWidget {
  final String sourceName;

  /// "อ้างว่ามาจาก {app}" — ชื่อแอปมาจาก scheme ของ callback ในลิงก์ แอปไหนในเครื่องก็ใส่ได้
  final String claimNote;
  final String message;
  final String preview;
  final bool isThai;
  final Color bgColor;
  final Color textColor;
  final Color textSecondary;

  /// กระเป๋าที่จะใช้เซ็น — โชว์เด่นๆ ทุกครั้ง
  final String signerAddress;
  final String? signerName;

  /// TRADE ระบุที่อยู่มาและตรงกับใบนี้ (false = TRADE รุ่นเก่าไม่ได้ระบุ → เตือนให้ตรวจเอง)
  final bool addressVerified;

  /// คำขอส่งธุรกรรม — null = เซ็นข้อความ (หน้าตาเดิม)
  final _TxSheetInfo? tx;

  const _SignConfirmSheet({
    required this.sourceName,
    required this.claimNote,
    required this.message,
    required this.preview,
    required this.isThai,
    required this.bgColor,
    required this.textColor,
    required this.textSecondary,
    required this.signerAddress,
    this.signerName,
    this.addressVerified = false,
    this.tx,
  });

  @override
  State<_SignConfirmSheet> createState() => _SignConfirmSheetState();
}

class _SignConfirmSheetState extends State<_SignConfirmSheet> {
  /// ติ๊ก "ตรวจแล้ว" ของธุรกรรมเสี่ยงสูง — เปิดหน้าใหม่ต้องติ๊กใหม่
  bool _acked = false;

  /// กันแตะพลาด: ปุ่มยืนยันกดไม่ได้ [peerArmDelay] แรกหลังแผ่นขึ้น
  /// (แผ่นใหม่ขึ้นตรงที่นิ้วกำลังแตะอยู่ — แตะสองทีรัว ๆ ต้องไม่ยืนยันแผ่นที่ยังไม่ทันอ่าน)
  bool _armed = false;
  Timer? _armTimer;

  @override
  void initState() {
    super.initState();
    _armTimer = Timer(peerArmDelay, () {
      if (mounted) setState(() => _armed = true);
    });
  }

  @override
  void dispose() {
    _armTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isThai = widget.isThai;
    final textColor = widget.textColor;
    final textSecondary = widget.textSecondary;
    final sourceName = widget.sourceName;
    final signerName = widget.signerName;
    final signerAddress = widget.signerAddress;
    final addressVerified = widget.addressVerified;
    final tx = widget.tx;
    final canConfirm = _armed && (tx == null || !tx.needsAck || _acked);
    final named = signerName != null && signerName.isNotEmpty ? ' "$signerName"' : '';

    // ── กระเป๋าที่จะเซ็น (ที่อยู่เต็ม ไม่ย่อ) ──
    final signerBox = Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: (addressVerified ? AppTheme.success : AppTheme.warm)
            .withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(TpixRadius.sm),
        border: Border.all(
          color: (addressVerified ? AppTheme.success : AppTheme.warm)
              .withValues(alpha: 0.35),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                addressVerified
                    ? Icons.verified_user_rounded
                    : Icons.account_balance_wallet_rounded,
                size: 16,
                color: addressVerified ? AppTheme.success : AppTheme.warm,
              ),
              const SizedBox(width: TpixGap.sm),
              Expanded(
                child: Text(
                  isThai ? 'เซ็นด้วยกระเป๋า$named' : 'Signing with wallet$named',
                  style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: textColor),
                ),
              ),
            ],
          ),
          const SizedBox(height: TpixGap.xs),
          SelectableText(
            signerAddress,
            style: TextStyle(
                fontSize: 13, fontFamily: 'monospace', color: textColor),
          ),
          if (!addressVerified) ...[
            const SizedBox(height: TpixGap.xs),
            Text(
              isThai
                  ? '$sourceName ไม่ได้ระบุกระเป๋ามา — ตรวจให้แน่ใจว่าตรงกับกระเป๋าที่เชื่อมไว้'
                  : '$sourceName did not say which wallet — make sure this is the linked one',
              style: const TextStyle(fontSize: 11, color: AppTheme.warm),
            ),
          ],
        ],
      ),
    );

    // แอปที่ "อ้างว่า" ขอ — กระเป๋าตรวจไม่ได้ (ทุกชนิดคำขอ ไม่ใช่แค่ sign-tx)
    final claimRow = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Icon(Icons.info_outline_rounded, size: 16, color: AppTheme.warm),
        const SizedBox(width: TpixGap.xs),
        Expanded(
          child: Text(
            widget.claimNote,
            style: TextStyle(fontSize: 12, height: 1.45, color: textColor),
          ),
        ),
      ],
    );

    final previewText = SelectableText(
      widget.preview,
      style: TextStyle(
        fontSize: 13,
        height: 1.5,
        color: textColor,
        fontFamily: 'monospace',
      ),
    );
    Widget previewBox(Widget child) => Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: textSecondary.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(TpixRadius.sm),
            border: Border.all(
                color: textSecondary.withValues(alpha: 0.15)),
          ),
          child: child,
        );

    return Container(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.8,
      ),
      decoration: BoxDecoration(
        color: widget.bgColor,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(TpixRadius.lg)),
      ),
      padding: EdgeInsets.only(
        top: 16,
        left: 24,
        right: 24,
        bottom: 24 + MediaQuery.of(context).viewInsets.bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Handle bar
          Center(
            child: Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: textSecondary.withValues(alpha: 0.3),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          const SizedBox(height: TpixGap.xl),
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: AppTheme.accent.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(TpixRadius.sm),
                ),
                child: Icon(tx == null ? Icons.draw_rounded : Icons.receipt_long_rounded,
                    color: AppTheme.accent, size: 20),
              ),
              const SizedBox(width: TpixGap.md),
              Expanded(
                child: Text(
                  // ไม่ขึ้น "TPIX Trade ขอ…" เป็นหัวข้อ — ชื่อนั้นมาจากลิงก์ ปลอมได้ (บอกใต้หัวข้อว่า "อ้างว่ามาจาก")
                  tx?.title ?? (isThai ? 'คำขอเซ็นข้อความ' : 'Signature request'),
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: textColor,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: TpixGap.md),
          if (tx == null) ...[
            claimRow,
            const SizedBox(height: TpixGap.sm),
            Text(
              isThai
                  ? 'ตรวจข้อความก่อนเซ็น — อย่าเซ็นถ้าไม่แน่ใจ'
                  : 'Review the message before signing — do not sign if unsure',
              style: TextStyle(fontSize: 12, color: textSecondary),
            ),
            const SizedBox(height: TpixGap.md),
            signerBox,
            const SizedBox(height: TpixGap.lg),
            Flexible(child: previewBox(SingleChildScrollView(child: previewText))),
          ] else
            // ธุรกรรม: เลื่อนทั้งก้อน (คำเตือน/ค่าธรรมเนียม/ช่องติ๊กต้องไม่ถูกเบียดหายบนจอเล็ก) — ปุ่มอยู่ล่างเสมอ
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    claimRow,
                    const SizedBox(height: TpixGap.md),
                    signerBox,
                    if (tx.warnings.isNotEmpty) ...[
                      const SizedBox(height: TpixGap.md),
                      TxWarningsBox(warnings: tx.warnings, danger: tx.risk == TxRisk.danger),
                    ],
                    const SizedBox(height: TpixGap.md),
                    previewBox(previewText),
                    const SizedBox(height: TpixGap.sm),
                    FutureBuilder<TxFeeQuote>(
                      future: tx.fee,
                      builder: (_, snap) {
                        final problem = snap.data?.isProblem ?? false;
                        return Text(
                          tx.feeText(snap.data),
                          style: TextStyle(
                            fontSize: 12.5,
                            color: problem ? AppTheme.danger : textSecondary,
                            fontWeight: problem ? FontWeight.w600 : FontWeight.w400,
                          ),
                        );
                      },
                    ),
                    const SizedBox(height: TpixGap.xs),
                    Text('⚠ ${tx.broadcastNote}', style: TextStyle(fontSize: 12, color: textSecondary)),
                    if (tx.needsAck) ...[
                      const SizedBox(height: TpixGap.sm),
                      BridgeAckTile(
                        value: _acked,
                        onChanged: (v) => setState(() => _acked = v),
                        text: tx.ackText,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          const SizedBox(height: TpixGap.xl),
          Row(
            children: [
              Expanded(
                child: TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(TpixRadius.sm),
                      side: BorderSide(
                          color: textSecondary.withValues(alpha: 0.3)),
                    ),
                  ),
                  child: Text(
                    isThai ? 'ปฏิเสธ' : 'Reject',
                    style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: textSecondary),
                  ),
                ),
              ),
              const SizedBox(width: TpixGap.md),
              Expanded(
                child: ElevatedButton(
                  // ธุรกรรมเสี่ยงสูง = กดได้หลังติ๊ก "ตรวจแล้ว"
                  onPressed: canConfirm ? () => Navigator.pop(context, true) : null,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppTheme.accent,
                    disabledBackgroundColor: AppTheme.accent.withValues(alpha: 0.35),
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(TpixRadius.sm),
                    ),
                  ),
                  child: Text(
                    tx?.confirmLabel ?? (isThai ? 'เซ็นชื่อ' : 'Sign'),
                    style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: Colors.white),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
