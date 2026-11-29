/// TPIX Wallet — กติกาของคำขอ WalletConnect (pure — ไม่แตะ SDK / กุญแจ / UI)
///
/// - อ่าน params ของ personal_sign / eth_sign (ทั้ง [ข้อความ, ที่อยู่] และแบบสลับ)
///   ข้อความ 0x-hex = ไบต์ดิบ — ห้ามถอด UTF-8 แล้วเข้ารหัสกลับ (ไบต์ที่ไม่ใช่ UTF-8 จะเพี้ยน ลายเซ็นผิด)
/// - คำขอที่ตอบเองได้โดยไม่ต้องถามผู้ใช้: เปลี่ยน/เพิ่มเชน, เมธอดที่ไม่รองรับ, params เสีย,
///   และเว็บขอให้ "กระเป๋าอื่น" เซ็น (wallet_changed — ห้ามเซ็นด้วยใบที่เปิดอยู่แทน)
/// - ที่มาของเว็บจาก WalletConnect Verify (กันเว็บปลอม)
///
/// Developed by Xman Studio
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:reown_walletkit/reown_walletkit.dart' show Validation, VerifyContext;
import 'package:web3dart/crypto.dart' show bytesToHex, hexToBytes;

import '../models/chain_config.dart';
import '../models/token_info.dart';
import '../utils/units.dart';
import 'tx_decoder.dart';

final _addressShape = RegExp(r'^0x[0-9a-fA-F]{40}$');
final _hexBytes = RegExp(r'^0x(?:[0-9a-fA-F]{2})*$');
final _hexDigits = RegExp(r'^[0-9a-fA-F]*$');

/// 0x1234…abcd — โชว์ที่อยู่แบบสั้นในข้อความเตือน
String wcShortAddress(String address) =>
    address.length <= 12 ? address : '${address.substring(0, 6)}…${address.substring(address.length - 4)}';

// ================================================================
//  personal_sign / eth_sign
// ================================================================

class WcSignParams {
  /// ไบต์ที่จะเซ็นจริง (prefix ของ EIP-191 ใส่ตอนเซ็น)
  final Uint8List message;

  /// ที่อยู่ที่เว็บขอให้เซ็น — null = ไม่ได้ระบุ
  final String? address;

  const WcSignParams(this.message, this.address);

  /// ethers v6 ส่ง [0x<UTF-8 hex>, <ที่อยู่ตัวเล็ก>] · บางเว็บส่ง [ที่อยู่, ข้อความ] (ลำดับของ eth_sign)
  /// null = อ่านไม่ออก (ไม่ใช่ list ของ string / ตัวที่เป็นที่อยู่ผิดรูป) → ตอบ invalid params
  static WcSignParams? parse(String method, dynamic params) {
    if (params is! List || params.isEmpty) return null;
    final first = params[0];
    if (first is! String) return null;
    if (params.length == 1) return WcSignParams(messageBytes(first), null);

    final second = params[1];
    if (second is! String) return null;
    final firstIsAddress = _addressShape.hasMatch(first);
    final secondIsAddress = _addressShape.hasMatch(second);
    final bool messageFirst;
    if (secondIsAddress && !firstIsAddress) {
      messageFirst = true;
    } else if (firstIsAddress && !secondIsAddress) {
      messageFirst = false; // สลับลำดับมา
    } else if (firstIsAddress && secondIsAddress) {
      // ข้อความหน้าตาเหมือนที่อยู่ (เช่น เซ็นที่อยู่) → ยึดลำดับมาตรฐานของเมธอด
      messageFirst = method != 'eth_sign';
    } else {
      return null; // ไม่มีตัวไหนเป็นที่อยู่เลย
    }
    return WcSignParams(messageBytes(messageFirst ? first : second), messageFirst ? second : first);
  }

  /// ข้อความ 0x-hex (ความยาวคู่) = ไบต์ดิบ · อย่างอื่น = ไบต์ UTF-8 ของตัวอักษรตามที่เห็น
  static Uint8List messageBytes(String message) {
    if (_hexBytes.hasMatch(message)) return Uint8List.fromList(hexToBytes(message.substring(2)));
    return Uint8List.fromList(utf8.encode(message));
  }

  /// ข้อความไว้โชว์ผู้ใช้ — ถอด UTF-8 ได้ครบและไม่มีตัวควบคุมแปลก ๆ = ข้อความ, ไม่งั้นโชว์ hex ตามจริง
  String get displayText {
    try {
      final text = utf8.decode(message);
      final hasControl = text.runes.any((r) => (r < 0x20 && r != 0x09 && r != 0x0a && r != 0x0d) || r == 0x7f);
      return hasControl ? bytesToHex(message, include0x: true) : text;
    } on FormatException {
      return bytesToHex(message, include0x: true);
    }
  }
}

// ================================================================
//  eth_signTypedData / eth_signTypedData_v4
// ================================================================

/// params ของ typed data — มาตรฐาน [ที่อยู่, typedData] · บางเว็บสลับเป็น [typedData, ที่อยู่]
/// ★ [json] คือข้อความเดียวกับที่การ์ดโชว์ และเป็นตัวที่ถูกถอดไปคำนวณ digest ของ EIP-712 —
///   ของที่ผู้ใช้อ่านกับของที่เซ็นมาจากสตริงเดียวกันเสมอ
class WcTypedDataParams {
  final String json;

  /// ที่อยู่ที่เว็บขอให้เซ็น — null = ไม่ได้ระบุ
  final String? address;

  const WcTypedDataParams(this.json, this.address);

  static WcTypedDataParams parse(dynamic params) {
    if (params is! List) return WcTypedDataParams(_text(params), null);
    if (params.isEmpty) return const WcTypedDataParams('', null);
    if (params.length == 1) return WcTypedDataParams(_text(params[0]), null);
    final first = params[0];
    final second = params[1];
    final firstIsAddress = first is String && _addressShape.hasMatch(first);
    final secondIsAddress = second is String && _addressShape.hasMatch(second);
    if (secondIsAddress && !firstIsAddress) return WcTypedDataParams(_text(first), second);
    return WcTypedDataParams(_text(second), firstIsAddress ? first : null);
  }

  static String _text(dynamic data) => data is String ? data : jsonEncode(data);
}

// ================================================================
//  ที่อยู่ที่เว็บขอ vs กระเป๋าที่เปิดอยู่
// ================================================================

class WcRequestRules {
  WcRequestRules._();

  /// เมธอดที่ให้ผู้ใช้กดยืนยันได้จริง (ที่เหลือที่ลงทะเบียนไว้ตอบปฏิเสธเอง)
  static const userMethods = {
    'personal_sign',
    'eth_sign',
    'eth_sendTransaction',
    'eth_signTypedData',
    'eth_signTypedData_v4',
  };

  /// EIP-1193: provider disconnected from the requested account — เว็บเช็กคำว่า wallet_changed
  static const walletChangedCode = 4100;

  /// ไม่ใส่ที่อยู่ของกระเป๋าที่เปิดอยู่ลงไป — ห้ามเผยกระเป๋าใบอื่นของผู้ใช้ให้เว็บรู้
  static const walletChangedMessage = 'wallet_changed: the active wallet is not the requested account';

  static const unrecognizedChainCode = 4902;

  /// ที่อยู่ที่เว็บระบุในคำขอ — address null = ไม่ได้ระบุ, invalid = ระบุมาแต่ผิดรูป/อ่านไม่ออก
  static ({String? address, bool invalid}) requestedAddress(String method, dynamic params) {
    switch (method) {
      case 'personal_sign':
      case 'eth_sign':
        final parsed = WcSignParams.parse(method, params);
        return parsed == null ? (address: null, invalid: true) : (address: parsed.address, invalid: false);
      case 'eth_sendTransaction':
        if (params is! List || params.isEmpty || params[0] is! Map) return (address: null, invalid: true);
        final from = (params[0] as Map)['from'];
        if (from == null) return (address: null, invalid: false);
        if (from is! String || !_addressShape.hasMatch(from)) return (address: null, invalid: true);
        return (address: from, invalid: false);
      case 'eth_signTypedData':
      case 'eth_signTypedData_v4':
        // มาตรฐาน [ที่อยู่, typedData] — เว็บรุ่นเก่าบางตัวสลับ
        if (params is! List) return (address: null, invalid: false);
        for (final p in params.take(2)) {
          if (p is String && _addressShape.hasMatch(p)) return (address: p, invalid: false);
        }
        return (address: null, invalid: false);
      default:
        return (address: null, invalid: false);
    }
  }

  /// เว็บขอให้กระเป๋าอื่นเซ็น → คืนที่อยู่ที่เว็บรอ (ไม่สนตัวพิมพ์) · null = ผ่าน / เว็บไม่ได้ระบุ
  static String? walletChangedExpected({required String? requested, required String? active}) {
    if (requested == null) return null;
    if (active == null || requested.toLowerCase() != active.toLowerCase()) return requested;
    return null;
  }

  /// ที่อยู่จากบัญชีแบบ CAIP-10 ("eip155:56:0xabc…") — ไม่ใช่ eip155 / ผิดรูป = null
  static String? caipAddress(String account) {
    final parts = account.split(':');
    if (parts.length != 3 || parts[0] != 'eip155') return null;
    return _addressShape.hasMatch(parts[2]) ? parts[2] : null;
  }

  /// กระเป๋า [signer] เซ็นคำขอของ session นี้ได้ไหม — ต้องเป็นหนึ่งในบัญชี eip155 ที่ session อนุมัติไว้
  /// ★ เดิมคำขอที่ไม่ระบุที่อยู่ (personal_sign พารามิเตอร์เดียว / ส่งธุรกรรมไม่มี from) เซ็นด้วยใบที่เปิดอยู่
  ///   "ตอนนี้" เสมอ ทั้งที่ session อนุมัติไว้กับอีกใบ — เว็บที่เชื่อมไว้กับใบเล็ก ๆ ได้ลายเซ็นของใบหลักไป
  /// [sessionAccounts] null/ว่าง = ไม่เจอ session → ไม่ผ่าน · [expected] = ใบที่ session รอ (null = ไม่รู้)
  static ({bool allowed, String? expected}) sessionAllows({
    required Iterable<String>? sessionAccounts,
    required String? signer,
  }) {
    final addresses = <String>[
      for (final a in sessionAccounts ?? const <String>[]) ?caipAddress(a),
    ];
    final expected = addresses.isEmpty ? null : addresses.first;
    if (signer == null || addresses.isEmpty) return (allowed: false, expected: expected);
    final s = signer.toLowerCase();
    if (addresses.any((a) => a.toLowerCase() == s)) return (allowed: true, expected: null);
    return (allowed: false, expected: expected);
  }

  /// ตัดสินคำขอที่เพิ่งเข้ามา: ตอบเอง หรือเข้าคิวให้ผู้ใช้ยืนยัน
  /// [chainId] = เชนของคำขอ (eip155:56) — ส่งธุรกรรมบนเชนที่แอปไม่รองรับ ตอบปฏิเสธเลย (null = ไม่ตรวจเชน)
  /// [checkSession] true = กระเป๋าที่เปิดอยู่ต้องอยู่ใน [sessionAccounts] (ดู [sessionAllows])
  static WcIntake decideIntake({
    required String method,
    required dynamic params,
    required Set<int> supportedChainIds,
    required String? activeAddress,
    String? chainId,
    bool checkSession = false,
    Iterable<String>? sessionAccounts,
  }) {
    final chainAnswer = chainAutoAnswer(method, params, supportedChainIds);
    if (chainAnswer != null) return chainAnswer;
    if (!userMethods.contains(method)) {
      return const WcAutoReject(code: 4200, message: 'Unsupported method');
    }
    final requested = requestedAddress(method, params);
    if (requested.invalid) return const WcAutoReject(code: -32602, message: 'Invalid params');
    final expected = walletChangedExpected(requested: requested.address, active: activeAddress);
    if (expected != null) {
      return WcAutoReject(code: walletChangedCode, message: walletChangedMessage, walletExpected: expected);
    }
    if (checkSession) {
      final bound = sessionAllows(sessionAccounts: sessionAccounts, signer: activeAddress);
      if (!bound.allowed) {
        return WcAutoReject(code: walletChangedCode, message: walletChangedMessage, walletExpected: bound.expected);
      }
    }
    // ธุรกรรมที่อ่านไม่ออก (ไม่มีปลายทาง / ตัวเลขหรือ data ผิดรูป) — ตอบเว็บเลย ไม่ขึ้นการ์ดที่ผู้ใช้ตรวจไม่ได้
    if (method == 'eth_sendTransaction') {
      if (WcTxParams.parse(params) == null) return const WcAutoReject(code: -32602, message: 'Invalid params');
      // เชนที่แอปไม่รู้จัก = การ์ดอ่านธุรกรรมไม่ได้ และส่งไม่ได้อยู่ดี (EIP-1193 4901 chain disconnected)
      final id = chainId == null ? null : int.tryParse(chainId.split(':').last);
      if (chainId != null && (id == null || !supportedChainIds.contains(id))) {
        return const WcAutoReject(code: 4901, message: 'Chain not supported');
      }
    }
    return const WcAskUser();
  }

  /// wallet_switchEthereumChain / wallet_addEthereumChain — ตอบเองไม่ต้องมีการ์ดยืนยัน
  /// null = เมธอดอื่น
  static WcIntake? chainAutoAnswer(String method, dynamic params, Set<int> supportedChainIds) {
    final isSwitch = method == 'wallet_switchEthereumChain';
    if (!isSwitch && method != 'wallet_addEthereumChain') return null;
    final raw = params is List && params.isNotEmpty && params[0] is Map ? (params[0] as Map)['chainId'] : null;
    final chainId = parseChainId(raw);
    if (chainId == null) return const WcAutoReject(code: -32602, message: 'Invalid params');
    if (!supportedChainIds.contains(chainId)) {
      return WcAutoReject(
        code: unrecognizedChainCode,
        message: 'Unrecognized chain ID "0x${chainId.toRadixString(16)}"',
      );
    }
    // เพิ่มเชนที่มีอยู่แล้ว = สำเร็จเฉย ๆ · สลับเชน = สำเร็จ + แจ้ง chainChanged
    return WcAutoOk(chainChanged: isSwitch ? chainId : null);
  }

  /// chainId ของ EIP-3326/3085 เป็น 0x-hex — รับเลขฐานสิบด้วยเผื่อเว็บส่งผิดสเปก
  static int? parseChainId(dynamic raw) {
    int? id;
    if (raw is int) {
      id = raw;
    } else if (raw is String) {
      final s = raw.trim();
      id = s.toLowerCase().startsWith('0x') ? int.tryParse(s.substring(2), radix: 16) : int.tryParse(s);
    }
    return id != null && id > 0 ? id : null;
  }
}

/// ผลการตัดสินคำขอที่เข้ามา
sealed class WcIntake {
  const WcIntake();
}

/// ตอบสำเร็จเอง (result = null) — [chainChanged] = เชนที่ต้องแจ้งเว็บว่าสลับแล้ว
final class WcAutoOk extends WcIntake {
  final int? chainChanged;
  const WcAutoOk({this.chainChanged});
}

/// ปฏิเสธเอง — [walletExpected] != null = เว็บรอกระเป๋าใบนั้น (ต้องบอกผู้ใช้ในแอปด้วย)
final class WcAutoReject extends WcIntake {
  final int code;
  final String message;
  final String? walletExpected;
  const WcAutoReject({required this.code, required this.message, this.walletExpected});
}

/// เข้าคิวให้ผู้ใช้ตรวจแล้วกดยืนยัน/ปฏิเสธ
final class WcAskUser extends WcIntake {
  const WcAskUser();
}

// ================================================================
//  ที่มาของเว็บ (WalletConnect Verify)
// ================================================================

enum WcOriginLevel {
  /// Verify ยืนยันโดเมนแล้ว และตรงกับที่เว็บอ้าง
  verified,

  /// ตรวจไม่ได้ (เว็บไม่ได้ลงทะเบียน Verify / เน็ตล่ม) — โน้ตกลาง ๆ
  unknown,

  /// ที่มาจริงไม่ตรงกับโดเมนที่เว็บอ้าง
  mismatch,

  /// Verify บอกว่าไม่ผ่าน
  invalid,

  /// Verify บอกว่าเป็นเว็บหลอกลวง — ปุ่มหลักต้องเป็น "ปฏิเสธ"
  scam,
}

class WcOrigin {
  final WcOriginLevel level;

  /// โดเมนที่คำขอมาจากจริง (ตาม Verify) — ว่าง = อ่านไม่ได้
  final String host;

  /// โดเมนที่เว็บอ้างใน metadata
  final String claimedHost;

  const WcOrigin(this.level, {required this.host, required this.claimedHost});

  bool get isDanger =>
      level == WcOriginLevel.mismatch || level == WcOriginLevel.invalid || level == WcOriginLevel.scam;

  /// โดเมนที่ควรโชว์บนการ์ด (ที่มาจริงก่อน — ไม่มีค่อยใช้ที่เว็บอ้าง)
  String get displayHost => host.isNotEmpty ? host : claimedHost;

  static WcOrigin check(VerifyContext? context, String metadataUrl) {
    final claimed = _hostOf(metadataUrl);
    final origin = _hostOf(context?.origin);
    WcOrigin of(WcOriginLevel level) => WcOrigin(level, host: origin, claimedHost: claimed);

    if (context?.validation == Validation.SCAM || context?.isScam == true) return of(WcOriginLevel.scam);
    if (context?.validation == Validation.INVALID) return of(WcOriginLevel.invalid);
    // เว็บไม่บอกที่อยู่ของตัวเอง (หรืออ่านไม่ได้) = ไม่รู้ว่าเป็นเว็บไหน ถือว่าไม่ผ่าน
    if (claimed.isEmpty) return of(WcOriginLevel.invalid);
    // อ้างโดเมนหนึ่งแต่มาจากอีกโดเมน = น่าสงสัยเสมอ ต่อให้ Verify ไม่ได้ฟันธง
    if (origin.isNotEmpty && origin != claimed) return of(WcOriginLevel.mismatch);
    if (context?.validation == Validation.VALID && origin.isNotEmpty) return of(WcOriginLevel.verified);
    return of(WcOriginLevel.unknown);
  }

  /// "https://tpix.online/x" → "tpix.online" · ไม่มี scheme (link mode ส่งมาแบบนี้) ก็อ่านได้
  static String _hostOf(String? raw) {
    final s = (raw ?? '').trim();
    if (s.isEmpty) return '';
    var uri = Uri.tryParse(s);
    if (uri != null && uri.host.isEmpty && !s.contains('://')) uri = Uri.tryParse('https://$s');
    return (uri?.host ?? '').toLowerCase();
  }
}

// ================================================================
//  eth_sendTransaction
// ================================================================

/// params[0] ของ eth_sendTransaction ที่อ่านผ่านแล้ว
///
/// ★ การ์ดคำขอกับตัวส่งจริงอ่านผ่านตัวนี้ทั้งคู่ — สิ่งที่ผู้ใช้เห็นต้องเป็นไบต์เดียวกับที่ส่งขึ้นเชน
///   (เดิมการ์ดอ่าน value ที่ไม่มี 0x เป็นฐานสิบ แต่ตัวส่งอ่านเป็นฐานสิบหก · การ์ดไม่ได้อ่าน data เลย)
/// ไม่อ่าน gasPrice / maxFeePerGas ของเว็บ — ราคาแก๊สใช้ของโหนดเสมอ (เว็บตั้งราคาสูงลิ่วเผาเงินผู้ใช้ได้)
class WcTxParams {
  final String? from;
  final String to;
  final BigInt value;

  /// calldata — ว่าง = ไม่มี (ส่งเหรียญหลักเฉย ๆ)
  final Uint8List data;

  /// gas ที่เว็บเสนอ ถ้าอยู่ในช่วง [minGas]..[maxGas] — null = แอปประเมินเอง
  final int? gas;

  const WcTxParams({this.from, required this.to, required this.value, required this.data, this.gas});

  /// ต่ำกว่านี้ส่งไม่ได้แน่ · สูงกว่านี้เพดานค่าธรรมเนียมบาน (ล็อกเหรียญหลักไว้เกินจำเป็น) — แอปประเมินเองแทน
  static const minGas = 21000;
  static const maxGas = 15000000;

  /// null = params ผิดรูป (ไม่มีปลายทาง / ที่อยู่ผิด / ตัวเลขหรือ hex อ่านไม่ได้ / data กับ input ไม่ตรงกัน)
  static WcTxParams? parse(dynamic params) {
    if (params is! List || params.isEmpty || params[0] is! Map) return null;
    final tx = params[0] as Map;
    final from = tx['from'];
    if (from != null && (from is! String || !_addressShape.hasMatch(from))) return null;
    final to = tx['to'];
    if (to is! String || !_addressShape.hasMatch(to)) return null;
    final value = tx['value'] == null ? BigInt.zero : _quantity(tx['value']);
    if (value == null) return null;
    // สเปก JSON-RPC ปัจจุบันใช้ชื่อ input · เว็บรุ่นเก่าใช้ data — ส่งมาทั้งคู่ต้องเป็นไบต์เดียวกัน (กติกาเดียวกับ geth)
    final data = _bytes(tx['data']);
    final input = _bytes(tx['input']);
    if (data == null || input == null) return null;
    if (tx['data'] != null && tx['input'] != null && !_same(data, input)) return null;
    final rawGas = tx['gas'] ?? tx['gasLimit'];
    final gas = rawGas == null ? null : _quantity(rawGas);
    if (rawGas != null && gas == null) return null;
    final gasOk = gas != null && gas >= BigInt.from(minGas) && gas <= BigInt.from(maxGas);
    return WcTxParams(
      from: from as String?,
      to: to,
      value: value,
      data: data.isNotEmpty ? data : input,
      gas: gasOk ? gas.toInt() : null,
    );
  }

  /// QUANTITY ของ JSON-RPC = "0x" + ฐานสิบหก (หรือ int) — สตริงไม่มี 0x ไม่รับ เพราะเดาไม่ได้ว่าฐานสิบหรือสิบหก
  static BigInt? _quantity(dynamic raw) {
    if (raw is int) return raw < 0 ? null : BigInt.from(raw);
    if (raw is! String) return null;
    final s = raw.trim();
    if (!s.startsWith('0x') && !s.startsWith('0X')) return null;
    final digits = s.substring(2);
    if (digits.isEmpty) return BigInt.zero;
    return _hexDigits.hasMatch(digits) ? BigInt.parse(digits, radix: 16) : null;
  }

  /// DATA เป็นคู่ hex (มี/ไม่มี 0x ก็ได้) · ไม่ส่งมา = ว่าง · null = ผิดรูป
  static Uint8List? _bytes(dynamic raw) {
    if (raw == null) return Uint8List(0);
    if (raw is! String) return null;
    final s = raw.trim();
    final digits = s.startsWith('0x') || s.startsWith('0X') ? s.substring(2) : s;
    if (digits.length.isOdd || !_hexDigits.hasMatch(digits)) return null;
    return digits.isEmpty ? Uint8List(0) : Uint8List.fromList(hexToBytes(digits));
  }

  static bool _same(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

// ================================================================
//  สิ่งที่โชว์บนการ์ดคำขอ
// ================================================================

enum WcRequestKind { signMessage, sendTransaction, signTypedData, other }

class WcRequestView {
  final WcRequestKind kind;
  final String method;

  /// ข้อความที่จะเซ็น / typed data / params ดิบ (สำหรับ sendTransaction ใช้ [to] + [value] แทน)
  final String body;
  final String? to;

  /// มูลค่าเป็นหน่วยเหรียญหลักของเชน (เช่น "0.5 BNB") — null = อ่านไม่ออก
  final String? value;

  /// ชื่อเชนของคำขอ — null = เชนที่แอปไม่รู้จัก
  final String? chainName;

  /// เชนของคำขอ — null = เชนที่แอปไม่รู้จัก
  final ChainConfig? chain;

  /// sendTransaction: params ที่อ่านผ่านแล้ว (ตัวเดียวกับที่ส่งจริง) — null = ผิดรูป / คำขอแบบอื่น
  final WcTxParams? tx;

  /// sendTransaction: สิ่งที่ธุรกรรมทำจริง อ่านจาก calldata — null = คำขอแบบอื่น / params เสีย / เชนไม่รู้จัก
  final TxDecoded? decoded;

  /// กระเป๋าที่จะเซ็น (ใบที่เปิดอยู่)
  final String? signer;

  /// ชื่อของกระเป๋าที่จะเซ็น — โชว์บนการ์ดทุกคำขอ ("เซ็นด้วย: …") · null = ไม่รู้ชื่อ
  final String? signerName;

  const WcRequestView({
    required this.kind,
    required this.method,
    required this.body,
    this.to,
    this.value,
    this.chainName,
    this.chain,
    this.tx,
    this.decoded,
    this.signer,
    this.signerName,
  });

  /// [userTokens] = โทเค็นที่ผู้ใช้เพิ่มไว้ (ชื่อ/ทศนิยมของสัญญาที่แอปไม่ได้ติดมา) · [signer] = กระเป๋าที่เปิดอยู่
  /// [knownContracts] / [wrappedNatives] = ส่งต่อให้ [TxDecoder.decode] (เช่น router ของ TPIX DEX)
  static WcRequestView build({
    required String method,
    required dynamic params,
    required String chainId,
    Iterable<TokenInfo> userTokens = const [],
    String? signer,
    String? signerName,
    Map<String, String> knownContracts = const {},
    Set<String> wrappedNatives = const {},
  }) {
    final id = int.tryParse(chainId.split(':').last);
    final chain = id == null ? null : _chainOrNull(id);
    switch (method) {
      case 'personal_sign':
      case 'eth_sign':
        final parsed = WcSignParams.parse(method, params);
        return WcRequestView(
          kind: WcRequestKind.signMessage,
          method: method,
          body: parsed?.displayText ?? '',
          chainName: chain?.name,
          chain: chain,
          signer: signer,
          signerName: signerName,
        );
      case 'eth_sendTransaction':
        final tx = WcTxParams.parse(params);
        final raw = params is List && params.isNotEmpty && params[0] is Map ? params[0] as Map : const {};
        return WcRequestView(
          kind: WcRequestKind.sendTransaction,
          method: method,
          body: '',
          to: tx?.to ?? raw['to']?.toString(),
          value: tx == null ? null : '${Units.format(tx.value, chain?.decimals ?? 18)} ${chain?.symbol ?? ''}'.trim(),
          chainName: chain?.name,
          chain: chain,
          tx: tx,
          signer: signer,
          signerName: signerName,
          decoded: tx == null || chain == null
              ? null
              : TxDecoder.decode(
                  chainId: chain.chainId,
                  to: tx.to,
                  value: tx.value,
                  data: tx.data,
                  signer: signer,
                  userTokens: userTokens,
                  knownContracts: knownContracts,
                  wrappedNatives: wrappedNatives,
                ),
        );
      case 'eth_signTypedData':
      case 'eth_signTypedData_v4':
        return WcRequestView(
          kind: WcRequestKind.signTypedData,
          method: method,
          // ตัวเดียวกับที่ _handleSignTypedData เอาไปคำนวณ digest (รวมกรณีเว็บสลับลำดับ params)
          body: WcTypedDataParams.parse(params).json,
          chainName: chain?.name,
          chain: chain,
          signer: signer,
          signerName: signerName,
        );
      default:
        return WcRequestView(
          kind: WcRequestKind.other,
          method: method,
          body: jsonEncode(params),
          chainName: chain?.name,
          chain: chain,
          signer: signer,
          signerName: signerName,
        );
    }
  }

  static ChainConfig? _chainOrNull(int id) {
    for (final c in ChainConfig.all) {
      if (c.chainId == id) return c;
    }
    return null;
  }
}
