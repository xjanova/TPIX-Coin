/// TPIX Wallet — อ่านว่าธุรกรรมที่เว็บ/แอปอื่นขอให้เซ็น "ทำอะไรจริง" จาก calldata
///
/// ใช้ร่วมกัน 2 ทาง: การ์ดคำขอ WalletConnect (eth_sendTransaction) และลิงก์ tpixwallet://sign-tx
/// ★ เดิมทั้งสองทางโชว์แค่ปลายทาง + จำนวนเหรียญหลัก (sign-tx โชว์ data แค่ 4 ไบต์แรก)
///   approve แบบไม่จำกัดให้กระเป๋ามิจฉาชีพจึงหน้าตาเหมือน "ส่ง 0 BNB" — ผู้ใช้ไม่มีทางรู้ว่ากำลัง
///   ยกสิทธิ์ถอนเหรียญทั้งหมดให้คนอื่น
///
/// อ่านเฉพาะฟังก์ชันที่รู้จัก: ERC-20 (transfer / transferFrom / approve / increaseAllowance),
/// NFT (setApprovalForAll / safeTransferFrom) และ router สวอปแบบ Uniswap V2 (PancakeSwap, QuickSwap,
/// TPIXRouter ใช้ชื่อฟังก์ชันชุดเดียวกัน) · อ่านไม่ออก/รูปแบบผิด = [TxActionKind.contractCall] + คำเตือน
/// ไม่เดา ไม่โยน error (ข้อมูลจากภายนอก = ไม่เชื่อจนกว่าอ่านผ่าน)
///
/// Developed by Xman Studio
library;

import 'dart:typed_data';

import 'package:web3dart/crypto.dart' show bytesToHex, keccakAscii;
import 'package:web3dart/web3dart.dart' show EthereumAddress;

import '../models/chain_config.dart';
import '../models/token_info.dart';
import '../utils/units.dart';
import 'rpc_client.dart' show RpcException;

/// สิ่งที่ธุรกรรมทำ
enum TxActionKind {
  /// ไม่มี data — ส่งเหรียญหลักของเชน
  nativeTransfer,
  tokenTransfer,
  tokenTransferFrom,
  approve,
  increaseAllowance,
  approvalForAll,
  nftTransfer,
  swap,

  /// data ที่แอปอ่านไม่ออก (หรือรูปแบบผิด)
  contractCall,
}

/// ความรุนแรงรวมของคำขอ — [danger] = ต้องติ๊ก "ตรวจแล้ว" ก่อนปุ่มยืนยันกดได้
enum TxRisk { none, caution, danger }

/// คำเตือนบนการ์ด
enum TxWarning {
  /// อนุญาตไม่จำกัดให้สัญญาที่แอปไม่รู้จัก — วิธีที่มิจฉาชีพดึงเหรียญทั้งกระเป๋า
  unlimitedApproval(TxRisk.danger),

  /// อนุญาตไม่จำกัดให้สัญญาที่แอปรู้จัก (DEX/สะพานที่แอปใช้เอง) — ยังควรรู้
  unlimitedApprovalKnown(TxRisk.caution),

  /// ให้สิทธิ์ (จำนวนจำกัด) กับสัญญาที่แอปไม่รู้จัก
  unknownSpender(TxRisk.caution),

  /// ให้สิทธิ์จัดการ NFT ทั้งคอลเลกชัน
  approvalForAll(TxRisk.danger),

  /// เหรียญที่สวอปได้ไปที่อื่น ไม่ใช่กระเป๋าที่เซ็น
  swapToOther(TxRisk.danger),

  /// สวอปผ่าน router ที่แอปไม่รู้จัก
  unknownRouter(TxRisk.caution),

  /// อ่านไม่ออกว่าทำอะไร
  unknownFunction(TxRisk.caution),

  /// data อ่านตามฟังก์ชันที่อ้างไม่ได้
  malformed(TxRisk.caution),

  /// ส่งเหรียญหลักไปพร้อมธุรกรรมที่ไม่ใช่การสวอปด้วยเหรียญหลัก
  valueWithCall(TxRisk.caution);

  const TxWarning(this.risk);
  final TxRisk risk;
}

/// โทเค็นที่ธุรกรรมอ้างถึง — [symbol]/[decimals] null = แอปไม่รู้จักสัญญานี้
class TxToken {
  final String address;
  final String? symbol;
  final int? decimals;

  const TxToken(this.address, {this.symbol, this.decimals});

  bool get known => symbol != null && decimals != null;
}

/// ผลการอ่าน — ตัวเลขทั้งหมดเป็นหน่วยย่อย (BigInt) ไม่ผ่าน double
class TxDecoded {
  final TxActionKind kind;

  /// ฟังก์ชันที่เรียก ("0x" + 8 hex) — null = ไม่มี data
  final String? selector;
  final int dataLength;

  /// สัญญา/ที่อยู่ที่ธุรกรรมส่งไป (= to ของธุรกรรม)
  final String target;

  /// ชื่อของ [target] เมื่อเป็นสัญญาที่แอปรู้จัก (เช่น "PancakeSwap V2")
  final String? targetLabel;

  /// เหรียญหลักที่ส่งไปพร้อมธุรกรรม
  final BigInt value;

  /// โทเค็นของการโอน/อนุญาต (= [target]) · สวอป: โทเค็นที่จ่าย
  final TxToken? token;

  /// สวอป: โทเค็นที่ได้
  final TxToken? tokenOut;

  /// ผู้รับ (โอน / NFT / ผู้รับผลสวอป) หรือผู้ได้สิทธิ์ (approve / operator)
  final String? counterparty;
  final String? counterpartyLabel;

  /// transferFrom / NFT: ย้ายจากที่อยู่นี้
  final String? from;

  /// จำนวนโทเค็น · สวอป: จ่าย (หรือจ่ายไม่เกิน เมื่อ [exactOut])
  final BigInt? amount;

  /// สวอป: ได้อย่างน้อย (หรือได้ตรงตัว เมื่อ [exactOut]) · NFT แบบ ERC-1155: จำนวนชิ้น
  final BigInt? amountOut;

  /// หมายเลข NFT
  final BigInt? nftId;

  /// สวอปแบบระบุจำนวนที่ได้ (…ForExact…)
  final bool exactOut;

  /// approve / increaseAllowance แบบไม่จำกัด
  final bool unlimited;

  /// setApprovalForAll: true = ให้สิทธิ์ · false = ยกเลิกสิทธิ์
  final bool? approved;

  final List<TxWarning> warnings;

  const TxDecoded({
    required this.kind,
    required this.target,
    required this.value,
    this.selector,
    this.dataLength = 0,
    this.targetLabel,
    this.token,
    this.tokenOut,
    this.counterparty,
    this.counterpartyLabel,
    this.from,
    this.amount,
    this.amountOut,
    this.nftId,
    this.exactOut = false,
    this.unlimited = false,
    this.approved,
    this.warnings = const [],
  });

  TxRisk get risk {
    var r = TxRisk.none;
    for (final w in warnings) {
      if (w.risk.index > r.index) r = w.risk;
    }
    return r;
  }

  /// ชื่อของสัญญาปลายทาง: DEX/สะพานที่แอปรู้จัก หรือโทเค็นที่รู้จัก (approve/transfer เรียกที่สัญญาโทเค็นเอง)
  /// null = สัญญาที่แอปไม่รู้จัก
  String? get targetName {
    if (targetLabel != null) return targetLabel;
    final t = token;
    if (t != null && t.known && t.address.toLowerCase() == target.toLowerCase()) return t.symbol;
    return null;
  }
}

/// ข้อความที่โชว์บนการ์ด/หน้ายืนยัน (แปลตามภาษาแอปแล้ว)
class TxDescription {
  /// บรรทัดหลัก: สิ่งที่ธุรกรรมนี้ทำ
  final String title;

  /// บรรทัดรอง (สวอป: จ่าย / ได้ / ผู้รับ)
  final List<String> details;

  /// คำเตือนเรียงตามลำดับที่ควรอ่าน
  final List<String> warnings;
  final TxRisk risk;

  const TxDescription({
    required this.title,
    this.details = const [],
    this.warnings = const [],
    this.risk = TxRisk.none,
  });
}

class TxDecoder {
  TxDecoder._();

  /// approve ตั้งแต่ค่านี้ขึ้นไป = "ไม่จำกัด" (2^96 หน่วยย่อย ≈ 7.9e10 เหรียญ 18 ทศนิยม — เกินยอดที่ใครมีจริง)
  /// ★ เดิม 2^128: มิจฉาชีพขอ uint128.max (2^128−1) หรือ 1e30 ก็หลบคำเตือนแดง + ช่องติ๊กได้ ทั้งที่ดึงได้หมดกระเป๋าเหมือนกัน
  ///   เหรียญมีม (supply ระดับล้านล้าน) อนุญาตจำนวนมากจริงจะขึ้นแดงด้วย — ยอมได้ ผู้ใช้ติ๊กแล้วไปต่อได้
  static final BigInt unlimitedThreshold = BigInt.two.pow(96);

  /// ชื่อ DEX router ที่แอปใช้เอง (ที่อยู่อยู่ใน [ChainConfig.dexRouterAddress])
  static const _dexNames = {56: 'PancakeSwap V2', 137: 'QuickSwap', 1: 'Uniswap V2'};

  static final Map<String, _Fn> _bySelector = {
    for (final f in _Fn.values) bytesToHex(keccakAscii(f.signature).sublist(0, 4)): f,
  };

  /// selector ของฟังก์ชันตามลายเซ็น (เช่น "approve(address,uint256)" → "0x095ea7b3")
  static String selectorOf(String signature) => '0x${bytesToHex(keccakAscii(signature).sublist(0, 4))}';

  /// อ่านธุรกรรม — [signer] = กระเป๋าที่จะเซ็น (ใช้ตรวจว่าผลสวอปเข้ากระเป๋านี้ไหม · null = ไม่ตรวจ)
  /// [userTokens] = โทเค็นที่ผู้ใช้เพิ่มไว้ (ชื่อ/ทศนิยม ของสัญญาที่แอปไม่ได้ติดมาให้)
  static TxDecoded decode({
    required int chainId,
    required String to,
    required BigInt value,
    Uint8List? data,
    String? signer,
    Iterable<TokenInfo> userTokens = const [],
  }) {
    final bytes = data ?? Uint8List(0);
    final targetLabel = contractLabel(chainId, to);
    if (bytes.isEmpty) {
      return TxDecoded(
        kind: TxActionKind.nativeTransfer,
        target: to,
        targetLabel: targetLabel,
        value: value,
        counterparty: to,
        counterpartyLabel: targetLabel,
      );
    }

    final selector = bytes.length >= 4 ? '0x${bytesToHex(bytes.sublist(0, 4))}' : null;
    TxDecoded unknown({bool malformed = false}) => TxDecoded(
          kind: TxActionKind.contractCall,
          selector: selector,
          dataLength: bytes.length,
          target: to,
          targetLabel: targetLabel,
          value: value,
          warnings: [
            malformed ? TxWarning.malformed : TxWarning.unknownFunction,
            if (value > BigInt.zero) TxWarning.valueWithCall,
          ],
        );

    if (selector == null) return unknown(malformed: true);
    final fn = _bySelector[selector.substring(2)];
    if (fn == null) return unknown();
    final args = _Abi(Uint8List.sublistView(bytes, 4));
    TxToken tokenAt(String address) => _token(chainId, address, userTokens);
    final valueWarn = [if (value > BigInt.zero && !fn.nativeIn) TxWarning.valueWithCall];

    switch (fn) {
      case _Fn.transfer:
        final recipient = args.address(0);
        final amount = args.uint(1);
        if (recipient == null || amount == null) return unknown(malformed: true);
        return TxDecoded(
          kind: TxActionKind.tokenTransfer,
          selector: selector,
          dataLength: bytes.length,
          target: to,
          targetLabel: targetLabel,
          value: value,
          token: tokenAt(to),
          counterparty: recipient,
          counterpartyLabel: contractLabel(chainId, recipient),
          amount: amount,
          warnings: valueWarn,
        );

      case _Fn.transferFrom:
        final src = args.address(0);
        final recipient = args.address(1);
        final amount = args.uint(2);
        if (src == null || recipient == null || amount == null) return unknown(malformed: true);
        return TxDecoded(
          kind: TxActionKind.tokenTransferFrom,
          selector: selector,
          dataLength: bytes.length,
          target: to,
          targetLabel: targetLabel,
          value: value,
          token: tokenAt(to),
          from: src,
          counterparty: recipient,
          counterpartyLabel: contractLabel(chainId, recipient),
          amount: amount,
          warnings: valueWarn,
        );

      case _Fn.approve:
      case _Fn.increaseAllowance:
        final spender = args.address(0);
        final amount = args.uint(1);
        if (spender == null || amount == null) return unknown(malformed: true);
        final spenderLabel = contractLabel(chainId, spender);
        final unlimited = amount >= unlimitedThreshold;
        // 0 = ยกเลิกสิทธิ์ (ไม่ต้องเตือน) · ไม่จำกัด = แดงเมื่อผู้ได้สิทธิ์ไม่ใช่สัญญาที่แอปรู้จัก
        final TxWarning? approvalWarning = amount == BigInt.zero
            ? null
            : unlimited
                ? (spenderLabel == null ? TxWarning.unlimitedApproval : TxWarning.unlimitedApprovalKnown)
                : (spenderLabel == null ? TxWarning.unknownSpender : null);
        return TxDecoded(
          kind: fn == _Fn.approve ? TxActionKind.approve : TxActionKind.increaseAllowance,
          selector: selector,
          dataLength: bytes.length,
          target: to,
          targetLabel: targetLabel,
          value: value,
          token: tokenAt(to),
          counterparty: spender,
          counterpartyLabel: spenderLabel,
          amount: amount,
          unlimited: unlimited,
          warnings: [?approvalWarning, ...valueWarn],
        );

      case _Fn.setApprovalForAll:
        final operator = args.address(0);
        final approved = args.boolean(1);
        if (operator == null || approved == null) return unknown(malformed: true);
        return TxDecoded(
          kind: TxActionKind.approvalForAll,
          selector: selector,
          dataLength: bytes.length,
          target: to,
          targetLabel: targetLabel,
          value: value,
          token: tokenAt(to),
          counterparty: operator,
          counterpartyLabel: contractLabel(chainId, operator),
          approved: approved,
          warnings: [if (approved) TxWarning.approvalForAll, ...valueWarn],
        );

      case _Fn.safeTransferFrom721:
      case _Fn.safeTransferFrom721Data:
      case _Fn.safeTransferFrom1155:
        final src = args.address(0);
        final recipient = args.address(1);
        final id = args.uint(2);
        final count = fn == _Fn.safeTransferFrom1155 ? args.uint(3) : null;
        if (src == null || recipient == null || id == null) return unknown(malformed: true);
        if (fn == _Fn.safeTransferFrom1155 && count == null) return unknown(malformed: true);
        return TxDecoded(
          kind: TxActionKind.nftTransfer,
          selector: selector,
          dataLength: bytes.length,
          target: to,
          targetLabel: targetLabel,
          value: value,
          token: tokenAt(to),
          from: src,
          counterparty: recipient,
          counterpartyLabel: contractLabel(chainId, recipient),
          nftId: id,
          amountOut: count,
          warnings: valueWarn,
        );

      default:
        // router สวอปแบบ Uniswap V2
        // จ่ายเป็นเหรียญหลัก: (a, path, to, deadline) · จ่ายเป็นโทเค็น: (a, b, path, to, deadline)
        final a = args.uint(0);
        final b = fn.nativeIn ? null : args.uint(1);
        final path = args.addressArray(fn.nativeIn ? 1 : 2);
        final recipient = args.address(fn.nativeIn ? 2 : 3);
        if (a == null || (!fn.nativeIn && b == null) || path == null || path.length < 2 || recipient == null) {
          return unknown(malformed: true);
        }
        final chain = ChainConfig.byId(chainId);
        final native = TxToken(TokenDef.nativeAddress, symbol: chain.symbol, decimals: chain.decimals);
        final BigInt pay;
        final BigInt get;
        if (fn.nativeIn) {
          pay = value; // จ่ายไม่เกิน (exactOut) หรือจ่ายเท่านี้ — ส่วนที่เหลือ router คืนให้
          get = a;
        } else if (fn.exactOut) {
          get = a; // amountOut
          pay = b!; // amountInMax
        } else {
          pay = a; // amountIn
          get = b!; // amountOutMin
        }
        return TxDecoded(
          kind: TxActionKind.swap,
          selector: selector,
          dataLength: bytes.length,
          target: to,
          targetLabel: targetLabel,
          value: value,
          token: fn.nativeIn ? native : tokenAt(path.first),
          tokenOut: fn.nativeOut ? native : tokenAt(path.last),
          counterparty: recipient,
          counterpartyLabel: contractLabel(chainId, recipient),
          amount: pay,
          amountOut: get,
          exactOut: fn.exactOut,
          warnings: [
            if (signer != null && recipient.toLowerCase() != signer.toLowerCase()) TxWarning.swapToOther,
            if (targetLabel == null) TxWarning.unknownRouter,
            ...valueWarn,
          ],
        );
    }
  }

  /// ชื่อของสัญญาที่แอปรู้จักบนเชนนั้น — null = ไม่รู้จัก
  static String? contractLabel(int chainId, String address) {
    final chain = ChainConfig.byId(chainId);
    if (chain.chainId != chainId) return null;
    final a = address.toLowerCase();
    if (chain.dexRouterAddress?.toLowerCase() == a) return _dexNames[chainId] ?? 'DEX router';
    if (chain.bridgeAddress?.toLowerCase() == a) return 'TPIX Bridge';
    return null;
  }

  /// โทเค็นตามที่อยู่ — ตัวที่แอปติดมา (USDT/USDC/wTPIX) ก่อน แล้วค่อยตัวที่ผู้ใช้เพิ่มไว้
  static TxToken _token(int chainId, String address, Iterable<TokenInfo> userTokens) {
    final a = address.toLowerCase();
    final chain = ChainConfig.byId(chainId);
    if (chain.chainId == chainId) {
      for (final t in [...chain.knownTokens, ...ChainConfig.autoTokensFor(chainId)]) {
        if (t.address.toLowerCase() == a) return TxToken(address, symbol: t.symbol, decimals: t.decimals);
      }
      if (chain.wrappedNativeAddress?.toLowerCase() == a) {
        return TxToken(address, symbol: 'W${chain.symbol}', decimals: chain.decimals);
      }
    }
    for (final t in userTokens) {
      if (t.chainId == chainId && t.contractAddress.toLowerCase() == a) {
        return TxToken(address, symbol: t.symbol, decimals: t.decimals);
      }
    }
    return TxToken(address);
  }

  // ================================================================
  //  ข้อความ
  // ================================================================

  /// ข้อความตามภาษาแอป — [t] = ตัวแปลข้อความ (LocaleProvider.t) · [signer] = กระเป๋าที่จะเซ็น
  static TxDescription describe(
    TxDecoded d,
    String Function(String key) t, {
    required ChainConfig chain,
    String? signer,
  }) {
    String fill(String key, Map<String, String> v) {
      var s = t(key);
      v.forEach((k, value) => s = s.replaceAll('{$k}', value));
      return s;
    }

    String addr(String? address, [String? label]) {
      if (address == null) return '—';
      final shown = _checksum(address);
      if (signer != null && address.toLowerCase() == signer.toLowerCase()) return '$shown (${t('txr.thisWallet')})';
      return label == null ? shown : '$shown ($label)';
    }

    String tokenName(TxToken? token) =>
        token == null ? '—' : (token.known ? token.symbol! : fill('txr.unknownToken', {'address': _checksum(token.address)}));

    String amountOf(BigInt amount, TxToken? token) {
      if (token != null && token.known) return '${Units.format(amount, token.decimals!)} ${token.symbol}';
      return fill('txr.rawUnits', {'n': '$amount', 'token': tokenName(token)});
    }

    final native = '${Units.format(d.value, chain.decimals)} ${chain.symbol}';
    final warnings = <String>[
      for (final w in d.warnings)
        switch (w) {
          TxWarning.unlimitedApproval => t('txr.warn.unlimited'),
          TxWarning.unlimitedApprovalKnown => fill('txr.warn.unlimitedKnown', {'name': d.counterpartyLabel ?? ''}),
          TxWarning.unknownSpender => t('txr.warn.unknownSpender'),
          TxWarning.approvalForAll => t('txr.warn.approvalForAll'),
          TxWarning.swapToOther => fill('txr.warn.swapToOther', {'to': _checksum(d.counterparty ?? '')}),
          TxWarning.unknownRouter => t('txr.warn.unknownRouter'),
          TxWarning.unknownFunction => t('txr.warn.unknownFunction'),
          TxWarning.malformed => t('txr.warn.malformed'),
          TxWarning.valueWithCall => fill('txr.warn.valueWithCall', {'amount': native}),
        },
    ];

    final String title;
    final details = <String>[];
    switch (d.kind) {
      case TxActionKind.nativeTransfer:
        title = fill('txr.act.native', {'amount': native, 'to': addr(d.target, d.targetLabel)});
      case TxActionKind.tokenTransfer:
        title = fill('txr.act.transfer', {'amount': amountOf(d.amount!, d.token), 'to': addr(d.counterparty, d.counterpartyLabel)});
      case TxActionKind.tokenTransferFrom:
        title = fill('txr.act.transferFrom', {
          'amount': amountOf(d.amount!, d.token),
          'from': addr(d.from),
          'to': addr(d.counterparty, d.counterpartyLabel),
        });
      case TxActionKind.approve:
      case TxActionKind.increaseAllowance:
        final spender = addr(d.counterparty, d.counterpartyLabel);
        // approve(0) = ยกเลิกสิทธิ์ · increaseAllowance(0) = เพิ่ม 0 (ไม่ได้ยกเลิกอะไร — ใช้หัวข้อปกติ)
        if (d.amount == BigInt.zero && d.kind == TxActionKind.approve) {
          title = fill('txr.act.revoke', {'token': tokenName(d.token), 'spender': spender});
        } else if (d.unlimited) {
          title = fill('txr.act.approveUnlimited', {'token': tokenName(d.token), 'spender': spender});
        } else {
          title = fill(d.kind == TxActionKind.approve ? 'txr.act.approve' : 'txr.act.increaseAllowance',
              {'amount': amountOf(d.amount!, d.token), 'spender': spender});
        }
      case TxActionKind.approvalForAll:
        title = fill(d.approved == true ? 'txr.act.approvalForAll' : 'txr.act.approvalForAllOff',
            {'token': _checksum(d.target), 'operator': addr(d.counterparty, d.counterpartyLabel)});
      case TxActionKind.nftTransfer:
        title = fill('txr.act.nftTransfer', {
          'id': '${d.nftId}',
          'token': _checksum(d.target),
          'to': addr(d.counterparty, d.counterpartyLabel),
        });
        if (d.amountOut != null) details.add(fill('txr.nftCount', {'n': '${d.amountOut}'}));
      case TxActionKind.swap:
        title = fill('txr.act.swap', {'router': addr(d.target, d.targetLabel)});
        details
          ..add(fill(d.exactOut ? 'txr.swapPayMax' : 'txr.swapPay', {'amount': amountOf(d.amount!, d.token)}))
          ..add(fill(d.exactOut ? 'txr.swapGetExact' : 'txr.swapGetMin', {'amount': amountOf(d.amountOut!, d.tokenOut)}))
          ..add(fill('txr.swapRecipient', {'to': addr(d.counterparty, d.counterpartyLabel)}));
      case TxActionKind.contractCall:
        title = fill('txr.act.call', {'selector': d.selector ?? '—', 'to': addr(d.target, d.targetLabel)});
    }
    return TxDescription(title: title, details: details, warnings: warnings, risk: d.risk);
  }

  /// ค่าธรรมเนียมเครือข่ายสูงสุดแบบอ่านง่าย — ปัดขึ้นที่ทศนิยม 6 ตำแหน่ง (เป็นเพดาน ไม่ใช่ราคาจริง)
  static String feeText(BigInt wei, ChainConfig chain) {
    if (wei <= BigInt.zero) return '0 ${chain.symbol}';
    final decimals = chain.decimals;
    if (decimals <= 6) return '${Units.format(wei, decimals)} ${chain.symbol}';
    final scale = BigInt.from(10).pow(decimals - 6);
    final micro = (wei + scale - BigInt.one) ~/ scale;
    return '${Units.format(micro, 6)} ${chain.symbol}';
  }

  static String _checksum(String address) {
    try {
      return EthereumAddress.fromHex(address).hexEip55;
    } catch (_) {
      return address;
    }
  }
}

/// ผลการประเมินค่าธรรมเนียมก่อนผู้ใช้ยืนยัน
enum TxFeeState { free, ok, revert, insufficient, unknown }

class TxFeeQuote {
  final TxFeeState state;

  /// ราคาแก๊ส × gas สูงสุด (หน่วยย่อยของเหรียญหลัก) — มีค่าเมื่อประเมินได้ ([TxFeeState.ok] / ยอดไม่พอจ่าย)
  final BigInt? maxFeeWei;

  const TxFeeQuote(this.state, [this.maxFeeWei]);

  /// ประเมินผ่าน [quote] — ไม่โยน (ประเมินไม่ได้/ช้าเกิน 15 วิ = [TxFeeState.unknown])
  static Future<TxFeeQuote> fetch(
    Future<({BigInt gasPrice, int gas, bool affordable})> Function() quote, {
    required bool gasless,
  }) async {
    if (gasless) return const TxFeeQuote(TxFeeState.free);
    try {
      final q = await quote().timeout(const Duration(seconds: 15));
      final fee = q.gasPrice * BigInt.from(q.gas);
      return TxFeeQuote(q.affordable ? TxFeeState.ok : TxFeeState.insufficient, fee);
    } on RpcException catch (e) {
      final m = e.message.toLowerCase();
      if (m.contains('insufficient funds') || m.contains('exceeds balance')) {
        return const TxFeeQuote(TxFeeState.insufficient);
      }
      if (m.contains('revert')) return const TxFeeQuote(TxFeeState.revert);
      return const TxFeeQuote(TxFeeState.unknown);
    } catch (_) {
      return const TxFeeQuote(TxFeeState.unknown);
    }
  }

  /// โหนดบอกว่าธุรกรรมนี้จะล้ม / ยอดไม่พอ — ควรโชว์เป็นคำเตือน
  bool get isProblem => state == TxFeeState.revert || state == TxFeeState.insufficient;

  /// ข้อความต่อท้าย "ค่าธรรมเนียมเครือข่ายสูงสุด:"
  String text(String Function(String key) t, ChainConfig chain) => switch (state) {
        TxFeeState.free => t('txr.feeFree'),
        TxFeeState.ok => '≈ ${TxDecoder.feeText(maxFeeWei!, chain)}',
        TxFeeState.revert => t('txr.feeRevert'),
        TxFeeState.insufficient => maxFeeWei == null
            ? t('send.insufficientBalance')
            : '${t('send.insufficientBalance')} (≈ ${TxDecoder.feeText(maxFeeWei!, chain)})',
        TxFeeState.unknown => t('txr.feeUnknown'),
      };
}

/// ฟังก์ชันที่อ่านออก — selector คิดจากลายเซ็นตอนรัน (ไม่พิมพ์เลข hex เอง กันพิมพ์ผิด)
enum _Fn {
  transfer('transfer(address,uint256)'),
  transferFrom('transferFrom(address,address,uint256)'),
  approve('approve(address,uint256)'),
  increaseAllowance('increaseAllowance(address,uint256)'),
  setApprovalForAll('setApprovalForAll(address,bool)'),
  safeTransferFrom721('safeTransferFrom(address,address,uint256)'),
  safeTransferFrom721Data('safeTransferFrom(address,address,uint256,bytes)'),
  safeTransferFrom1155('safeTransferFrom(address,address,uint256,uint256,bytes)'),
  swapExactTokensForTokens('swapExactTokensForTokens(uint256,uint256,address[],address,uint256)'),
  swapTokensForExactTokens('swapTokensForExactTokens(uint256,uint256,address[],address,uint256)', exactOut: true),
  swapExactTokensForETH('swapExactTokensForETH(uint256,uint256,address[],address,uint256)', nativeOut: true),
  swapTokensForExactETH('swapTokensForExactETH(uint256,uint256,address[],address,uint256)',
      exactOut: true, nativeOut: true),
  swapExactTokensForTokensFee(
      'swapExactTokensForTokensSupportingFeeOnTransferTokens(uint256,uint256,address[],address,uint256)'),
  swapExactTokensForETHFee(
      'swapExactTokensForETHSupportingFeeOnTransferTokens(uint256,uint256,address[],address,uint256)',
      nativeOut: true),
  swapExactETHForTokens('swapExactETHForTokens(uint256,address[],address,uint256)', nativeIn: true),
  swapETHForExactTokens('swapETHForExactTokens(uint256,address[],address,uint256)', nativeIn: true, exactOut: true),
  swapExactETHForTokensFee('swapExactETHForTokensSupportingFeeOnTransferTokens(uint256,address[],address,uint256)',
      nativeIn: true);

  const _Fn(this.signature, {this.exactOut = false, this.nativeIn = false, this.nativeOut = false});

  final String signature;

  /// ระบุจำนวนที่ได้ตรงตัว (…ForExact…)
  final bool exactOut;

  /// จ่ายเป็นเหรียญหลัก (msg.value)
  final bool nativeIn;

  /// ได้เป็นเหรียญหลัก
  final bool nativeOut;
}

/// อ่านพารามิเตอร์ ABI (ช่องละ 32 ไบต์) แบบตรวจขอบเขตทุกครั้ง — อ่านไม่ได้ = null ไม่โยน
class _Abi {
  final Uint8List b;
  _Abi(this.b);

  BigInt? uint(int slot) => _wordAt(slot * 32);

  BigInt? _wordAt(int offset) {
    if (offset < 0 || offset + 32 > b.length) return null;
    return BigInt.parse(bytesToHex(b.sublist(offset, offset + 32)), radix: 16);
  }

  /// ที่อยู่ = 20 ไบต์ท้ายของช่อง · 12 ไบต์หน้าต้องเป็น 0 (ไม่งั้นไม่ใช่ address ตาม ABI)
  String? address(int slot) => _addressAt(slot * 32);

  String? _addressAt(int offset) {
    if (offset < 0 || offset + 32 > b.length) return null;
    for (var i = 0; i < 12; i++) {
      if (b[offset + i] != 0) return null;
    }
    return '0x${bytesToHex(b.sublist(offset + 12, offset + 32))}';
  }

  bool? boolean(int slot) {
    final v = uint(slot);
    if (v == BigInt.zero) return false;
    if (v == BigInt.one) return true;
    return null;
  }

  /// address[] แบบ dynamic: ช่อง [slot] เก็บตำแหน่งเริ่ม → ความยาว → สมาชิก (ไม่เกิน 8 ตัว)
  List<String>? addressArray(int slot) {
    final start = uint(slot);
    if (start == null || start > BigInt.from(b.length) || start % BigInt.from(32) != BigInt.zero) return null;
    final at = start.toInt();
    final length = _wordAt(at);
    if (length == null || length > BigInt.from(8)) return null;
    final out = <String>[];
    for (var i = 0; i < length.toInt(); i++) {
      final a = _addressAt(at + 32 + i * 32);
      if (a == null) return null;
      out.add(a);
    }
    return out;
  }
}
