import 'package:web3dart/web3dart.dart' show EthereumAddress;

import '../models/chain_config.dart';
import '../models/explorer_token_list.dart';
import '../models/token_info.dart';
import '../models/token_list.dart';
import 'public_token_list_service.dart';
import 'token_list_service.dart';

/// ความน่าเชื่อถือของโทเค็นบน TPIX Chain
enum TokenTrust {
  /// อยู่ในรายการที่แอดมินอนุมัติ (tokenlist.json) หรือค่าในตัวแอป
  verified,

  /// ไม่อยู่ในรายการที่แอดมินอนุมัติ แต่ explorer ยืนยันซอร์สโค้ดแล้ว + ไม่ถูกทำเครื่องหมาย scam
  /// + ไม่มีชื่อซ้ำ (ยกเว้นพูล TPIX DEX ที่พิสูจน์บนเชนแล้ว — ทุกพูลชื่อเดียวกัน)
  /// — ซอร์สโค้ดตรงกับสัญญา ≠ เหรียญปลอดภัย (บน explorer นี้ใครจ่ายค่าบริการก็
  /// ยืนยันได้) จึงไม่ได้ป้าย "ยืนยันแล้ว" ยังเตือนให้ตรวจที่อยู่ และไม่ขึ้นรายการเพิ่มทีเดียว
  /// (ต้องรอแอดมินอนุมัติ — ระหว่างนั้นวางที่อยู่สัญญาเพิ่มเองได้)
  sourceVerified,

  /// ไม่อยู่ในรายการ — ใครก็สร้างโทเค็นชื่ออะไรก็ได้ ให้ผู้ใช้ระวัง
  unverified,

  /// ไม่อยู่ในรายการ แต่ชื่อ/สัญลักษณ์เหมือนตัวที่ยืนยันแล้ว = น่าจะเป็นของปลอม
  /// (รวมถึงชื่อซ้ำกับเหรียญอื่นบน explorer — ยืนยันซอร์สโค้ดทั้งคู่ก็ไม่รู้ว่าตัวไหนจริง)
  lookalike,
}

/// ช่องข้อมูลที่ "บนสัญญา" กับ "ในรายการ" ไม่ตรงกัน
enum TokenMetaField { name, symbol, decimals }

class TokenTrustResult {
  final TokenTrust trust;

  /// ข้อมูลตัวที่ยืนยันแล้วของที่อยู่นี้ (verified เท่านั้น)
  final TokenDef? listed;

  /// ช่องที่บนสัญญาไม่ตรงกับ [listed] — บนสัญญาชนะเสมอ แต่ต้องเตือน
  final Set<TokenMetaField> mismatches;

  /// ตัวที่ยืนยันแล้วซึ่งชื่อ/สัญลักษณ์ซ้ำ (lookalike เท่านั้น)
  final List<TokenDef> lookalikes;

  /// ข้อมูลของที่อยู่นี้ในรายการจาก explorer (null = ไม่อยู่ / ไม่ได้ส่งรายการมา)
  final ExplorerToken? explorer;

  /// เหรียญอื่นบน explorer (คนละที่อยู่) ที่ชื่อ/สัญลักษณ์ซ้ำ — lookalike เท่านั้น
  final List<ExplorerToken> explorerTwins;

  /// ตรวจกับรายการจากเซิร์ฟเวอร์ได้ไหม (false = เทียบได้แค่ค่าในตัวแอป)
  final bool listAvailable;

  const TokenTrustResult({
    required this.trust,
    required this.listAvailable,
    this.listed,
    this.mismatches = const {},
    this.lookalikes = const [],
    this.explorer,
    this.explorerTwins = const [],
  });

  bool get isVerified => trust == TokenTrust.verified;

  /// เพิ่มจากรายการได้ในทีเดียว: ยืนยันแล้ว และบนสัญญาตรงกับข้อมูลที่ประกาศ
  /// (ผู้เรียกต้องเช็ก [TokenTrustService.isPickable] ด้วย — ค่าในตัวแอปก็ได้ "ยืนยันแล้ว"
  /// แต่ไม่นับเป็นการอนุมัติของแอดมิน)
  bool get canQuickAdd => trust == TokenTrust.verified && mismatches.isEmpty;

  /// โลโก้ที่ให้ใช้ได้ — ตัวไม่ยืนยัน/เลียนแบบห้ามยืมโลโก้ของใคร (กันปลอมตัว)
  String? get trustedLogo => switch (trust) {
        TokenTrust.verified => listed?.logoUrl ?? explorer?.logoUri,
        TokenTrust.sourceVerified => explorer?.logoUri,
        TokenTrust.unverified || TokenTrust.lookalike => null,
      };
}

/// ตัดสินว่าโทเค็นยืนยันแล้ว/ไม่ยืนยัน/เลียนแบบ + เลือกโลโก้ (pure — เทสต์ได้)
class TokenTrustService {
  static const _tpixChainId = TokenListService.chainId;

  /// เหรียญหลักของเชน — ERC-20 ที่ตั้งชื่อว่า "TPIX" คือของปลอมแน่นอน
  static const nativeTpix = TokenDef(
    address: TokenDef.nativeAddress,
    name: 'TPIX',
    symbol: 'TPIX',
    decimals: 18,
  );

  /// ตัวที่ยืนยันแล้วทั้งหมด: รายการจากเซิร์ฟเวอร์ ∪ ค่าในตัวแอป (ที่อยู่ซ้ำ → รายการชนะ)
  static List<TokenDef> verifiedTokens(TokenList? list) {
    final byAddr = <String, TokenDef>{
      for (final t in ChainConfig.tpix.knownTokens) t.address.toLowerCase(): t,
    };
    for (final e in list?.tokens ?? const <TokenListEntry>[]) {
      byAddr[e.key] = e.toTokenDef();
    }
    return byAddr.values.toList();
  }

  /// ขึ้นรายการเพิ่มทีเดียวได้ไหม — ต้องผ่านทั้งสองด่าน:
  /// 1. แอดมินอนุมัติ: อยู่ใน tokenlist.json ชุดที่ยังไม่หมดอายุ ([TokenListService.approved])
  ///    ค่าในตัวแอปไม่นับ — แอดมินถอนเหรียญออกจากรายการแล้วต้องหายจากทุกเครื่อง
  /// 2. explorer: อยู่ในหน้า /tokens + ยืนยันซอร์สโค้ด + ไม่ถูกทำเครื่องหมาย scam ([explorer])
  /// ด่านไหนไม่มีข้อมูล (null) = ไม่ผ่าน
  static bool isPickable(String address, {TokenList? approved, ExplorerTokenList? explorer}) =>
      (approved?.contains(address) ?? false) && (explorer?.contains(address) ?? false);

  /// ข้อมูลที่ยืนยันแล้วของที่อยู่นี้ (null = ไม่อยู่ในรายการ)
  static TokenDef? verifiedFor(String address, TokenList? list) {
    final key = address.toLowerCase();
    final listed = list?.byAddress(key);
    if (listed != null) return listed.toTokenDef();
    for (final t in ChainConfig.tpix.knownTokens) {
      if (t.address.toLowerCase() == key) return t;
    }
    return null;
  }

  /// จัดประเภทโทเค็นบน TPIX Chain จากข้อมูลที่อ่านจากสัญญา
  ///
  /// ลำดับ: รายการที่แอดมินอนุมัติ/ค่าในตัวแอป (ยืนยันแล้ว) → พูล TPIX DEX ที่พิสูจน์บนเชนแล้ว
  /// (ยืนยันซอร์สโค้ด) → ชื่อซ้ำตัวที่ยืนยันแล้ว หรือซ้ำเหรียญอื่นบน explorer (เลียนแบบ)
  /// → อยู่ใน [explorer] (ยืนยันซอร์สโค้ด) → ไม่ยืนยัน
  /// การยืนยันซอร์สโค้ดบน explorer ไม่ลบล้างคำเตือนของปลอม
  static TokenTrustResult classify({
    required String address,
    required String name,
    required String symbol,
    required int decimals,
    TokenList? list,
    ExplorerTokenList? explorer,
  }) {
    final listAvailable = list != null;
    final onExplorer = explorer?.byAddress(address);
    final listed = verifiedFor(address, list);
    if (listed != null) {
      return TokenTrustResult(
        trust: TokenTrust.verified,
        listAvailable: listAvailable,
        listed: listed,
        explorer: onExplorer,
        mismatches: {
          if (_norm(listed.name) != _norm(name)) TokenMetaField.name,
          if (_norm(listed.symbol) != _norm(symbol)) TokenMetaField.symbol,
          if (listed.decimals != decimals) TokenMetaField.decimals,
        },
      );
    }

    // พูลของ TPIX DEX ที่พิสูจน์บนเชนแล้ว: ชื่อ "TPIX LP Token" ตายตัวในโค้ดของพูล ทุกพูลจึงชื่อซ้ำกัน
    // — ไม่ใช่ของเลียนแบบ (ของปลอมชื่อเดียวกันพิสูจน์ไม่ผ่าน เพราะ factory ตัวจริงไม่ชี้มาที่มัน)
    if (onExplorer != null && onExplorer.dexPool) {
      return _sourceVerified(onExplorer, name, symbol, listAvailable);
    }

    final skeletons = {skeleton(name), skeleton(symbol)}..remove('');
    final index = _skeletonIndex(list);
    final lookalikes = <TokenDef>{for (final s in skeletons) ...?index[s]}.toList();
    // ตัวที่อยู่ใน lookalikes แล้วไม่ต้องบอกซ้ำ
    final known = {for (final t in lookalikes) t.address.toLowerCase()};
    final twinIndex = _explorerSkeletonIndex(explorer);
    final twins = <ExplorerToken>{
      for (final s in skeletons)
        for (final t in twinIndex[s] ?? const <ExplorerToken>[])
          if (t.key != address.toLowerCase() && !known.contains(t.key)) t,
    }.toList();
    if (lookalikes.isNotEmpty || twins.isNotEmpty) {
      return TokenTrustResult(
        trust: TokenTrust.lookalike,
        listAvailable: listAvailable,
        lookalikes: lookalikes,
        explorer: onExplorer,
        explorerTwins: twins,
      );
    }
    if (onExplorer != null) return _sourceVerified(onExplorer, name, symbol, listAvailable);
    return TokenTrustResult(trust: TokenTrust.unverified, listAvailable: listAvailable);
  }

  // ================================================================
  // เชนอื่น (Ethereum / BSC / Polygon)
  // ================================================================

  /// เหรียญที่ยอมรับแล้วบนเชนอื่น: ค่าในตัวแอปของเชนนั้น (USDT/USDC + wTPIX ของเรา)
  /// ∪ รายการมาตรฐาน [publicList] (Uniswap) — ที่อยู่ซ้ำ → ค่าในตัวแอปชนะ (โลโก้ยืมจากรายการได้)
  /// ค่าในตัวแอปมาก่อนเสมอ (ขึ้นต้นรายการในหน้าเพิ่มโทเค็น)
  // หน้าโฮมเรียกทุกแถวทุกครั้งที่วาด → คำนวณครั้งเดียวต่อ (เชน, รายการชุดนั้น)
  static final Map<int, (TokenList?, List<TokenDef>, List<(TokenDef, Set<String>)>)> _acceptedMemo = {};

  static (List<TokenDef>, List<(TokenDef, Set<String>)>) _acceptedIndexed(int chainId, TokenList? publicList) {
    final hit = _acceptedMemo[chainId];
    if (hit != null && identical(hit.$1, publicList)) return (hit.$2, hit.$3);
    final accepted = _buildAccepted(chainId, publicList);
    final refs = [
      if (chainId != _tpixChainId) ChainConfig.byId(chainId).nativeToken,
      // โทเค็นชื่อ "TPIX" บนเชนนี้ที่ไม่ใช่ wTPIX ตัวจริง = ของปลอม
      if (ChainConfig.wtpixChainIds.contains(chainId) && chainId != _tpixChainId)
        const TokenDef(address: ChainConfig.wtpixAddress, name: 'TPIX', symbol: 'TPIX', decimals: 18),
      ...accepted,
    ];
    final indexed = [
      for (final r in refs) (r, {skeleton(r.name), skeleton(r.symbol)}..remove('')),
    ];
    _acceptedMemo[chainId] = (publicList, accepted, indexed);
    return (accepted, indexed);
  }

  static List<TokenDef> acceptedTokens(int chainId, TokenList? publicList) =>
      _acceptedIndexed(chainId, publicList).$1;

  static List<TokenDef> _buildAccepted(int chainId, TokenList? publicList) {
    final chain = ChainConfig.byId(chainId);
    if (chain.chainId != chainId || chainId == _tpixChainId) return const [];
    final byAddr = <String, TokenDef>{};
    for (final t in [...ChainConfig.autoTokensFor(chainId), ...chain.knownTokens]) {
      final key = t.address.toLowerCase();
      if (byAddr.containsKey(key)) continue;
      final listed = publicList?.byAddress(key);
      byAddr[key] = TokenDef(
        address: t.address,
        name: t.name,
        symbol: t.symbol,
        decimals: t.decimals,
        logoUrl: t.logoUrl ?? listed?.logoUri ?? _builtInLogos(chainId, key).whereType<String>().firstOrNull,
      );
    }
    // รายการภายนอกลบล้างเหรียญในตัวแอปไม่ได้: ชื่อซ้ำ USDT/USDC/wTPIX/เหรียญหลักของเชน
    // แต่คนละที่อยู่ = ไม่นับเป็น "ยอมรับแล้ว" (ถ้ารายการถูกแทรกของปลอม ก็ยังโดนจับว่าเลียนแบบ)
    final reserved = <String>{
      for (final t in [chain.nativeToken, ...byAddr.values]) ...{skeleton(t.symbol), skeleton(t.name)},
    }..remove('');
    for (final e in publicList?.tokens ?? const <TokenListEntry>[]) {
      if (e.chainId != chainId || byAddr.containsKey(e.key)) continue;
      if (reserved.contains(skeleton(e.symbol)) || reserved.contains(skeleton(e.name))) continue;
      byAddr[e.key] = e.toTokenDef();
    }
    return byAddr.values.toList();
  }

  /// ข้อมูลที่ยอมรับแล้วของที่อยู่นี้บนเชนอื่น (null = ไม่อยู่ในรายการ)
  static TokenDef? acceptedFor(int chainId, String address, TokenList? publicList) {
    final key = address.toLowerCase();
    for (final t in acceptedTokens(chainId, publicList)) {
      if (t.address.toLowerCase() == key) return t;
    }
    return null;
  }

  /// จัดประเภทโทเค็นบนเชนอื่น — กติกาเดียวกับ TPIX Chain แต่ไม่มีด่าน explorer:
  /// อยู่ในรายการที่ยอมรับ (ยืนยันแล้ว) → ชื่อซ้ำตัวที่ยอมรับ, เหรียญหลักของเชน หรือ "TPIX"
  /// บนเชนที่มี wTPIX ของเรา (เลียนแบบ) → ไม่ยืนยัน
  /// TPIX Chain ใช้ [classify] (มีรายการที่แอดมินอนุมัติ + explorer) — ส่ง 4289 มาที่นี่ = ไม่ยืนยันเสมอ
  static TokenTrustResult classifyOnChain({
    required int chainId,
    required String address,
    required String name,
    required String symbol,
    required int decimals,
    TokenList? publicList,
  }) {
    final listAvailable = publicList != null;
    final (accepted, indexed) = _acceptedIndexed(chainId, publicList);
    final key = address.toLowerCase();
    final listed = accepted.where((t) => t.address.toLowerCase() == key).firstOrNull;
    if (listed != null) {
      return TokenTrustResult(
        trust: TokenTrust.verified,
        listAvailable: listAvailable,
        listed: listed,
        mismatches: {
          if (_norm(listed.name) != _norm(name)) TokenMetaField.name,
          if (_norm(listed.symbol) != _norm(symbol)) TokenMetaField.symbol,
          if (listed.decimals != decimals) TokenMetaField.decimals,
        },
      );
    }
    final skeletons = {skeleton(name), skeleton(symbol)}..remove('');
    final lookalikes = <TokenDef>[
      for (final (ref, refSkeletons) in indexed)
        if (refSkeletons.any(skeletons.contains)) ref,
    ];
    return TokenTrustResult(
      trust: lookalikes.isEmpty ? TokenTrust.unverified : TokenTrust.lookalike,
      listAvailable: listAvailable,
      lookalikes: lookalikes,
    );
  }

  /// explorer อ่านชื่อจากสัญญาเอง — ไม่ตรงกัน = ข้อมูลเก่าหรือสัญญาเปลี่ยน ต้องให้ผู้ใช้เห็น
  /// (ทศนิยมไม่เทียบ: ไม่ใช้ค่าจาก explorer เลย)
  static TokenTrustResult _sourceVerified(
          ExplorerToken onExplorer, String name, String symbol, bool listAvailable) =>
      TokenTrustResult(
        trust: TokenTrust.sourceVerified,
        listAvailable: listAvailable,
        explorer: onExplorer,
        mismatches: {
          if (_norm(onExplorer.name) != _norm(name)) TokenMetaField.name,
          if (_norm(onExplorer.symbol) != _norm(symbol)) TokenMetaField.symbol,
        },
      );

  /// ประเภทของเหรียญในรายการจาก explorer (ป้ายในหน้าเพิ่มโทเค็น — ใช้ชื่อตามที่ explorer ประกาศ)
  static TokenTrust trustOfExplorer(ExplorerToken token, {TokenList? list, required ExplorerTokenList explorer}) =>
      classify(
        address: token.address,
        name: token.name,
        symbol: token.symbol,
        // ทศนิยมมีผลแค่การเทียบ mismatch ไม่มีผลกับประเภท
        decimals: verifiedFor(token.address, list)?.decimals ?? 0,
        list: list,
        explorer: explorer,
      ).trust;

  /// ประเภทของโทเค็นที่บันทึกไว้แล้ว (ใช้ติดป้ายในรายการโทเค็น)
  /// เชนอื่น: กติกาเดียวกับหน้าเพิ่มโทเค็น ([classifyOnChain] + รายการมาตรฐานของเชนนั้น)
  /// — เหรียญที่ผู้ใช้กด "เพิ่มต่อ" ทั้งที่เลียนแบบ ต้องมีโล่แดงบนหน้าโฮมเหมือนบน TPIX Chain
  static TokenTrust trustOf(TokenInfo token, TokenList? list, {ExplorerTokenList? explorer}) {
    if (token.chainId != _tpixChainId) {
      return classifyOnChain(
        chainId: token.chainId,
        address: token.contractAddress,
        name: token.name,
        symbol: token.symbol,
        decimals: token.decimals,
        publicList: PublicTokenListService.forChain(token.chainId),
      ).trust;
    }
    return classify(
      address: token.contractAddress,
      name: token.name,
      symbol: token.symbol,
      decimals: token.decimals,
      list: list,
      explorer: explorer,
    ).trust;
  }

  /// โลโก้ของเหรียญในรายการจาก explorer: รายการที่แอดมินอนุมัติ → explorer → ค่าในตัวแอป
  /// ตัวเลียนแบบไม่ได้โลโก้ (แม้ explorer จะมี — ใครก็อัปโหลดโลโก้ USDT ให้เหรียญตัวเองได้)
  static String? explorerLogo(ExplorerToken token, TokenTrust trust, TokenList? list) {
    if (trust == TokenTrust.lookalike || trust == TokenTrust.unverified) return null;
    for (final url in [
      list?.byAddress(token.key)?.logoUri,
      token.logoUri,
      verifiedFor(token.key, null)?.logoUrl,
    ]) {
      if (isHttpsUrl(url)) return url;
    }
    return null;
  }

  // โครงชื่อของเหรียญบน explorer → เหรียญนั้น (คำนวณครั้งเดียวต่อรายการ)
  static ExplorerTokenList? _explorerIndexed;
  static Map<String, List<ExplorerToken>> _explorerIndex = const {};

  static Map<String, List<ExplorerToken>> _explorerSkeletonIndex(ExplorerTokenList? explorer) {
    if (explorer == null) return const {};
    if (identical(explorer, _explorerIndexed)) return _explorerIndex;
    final index = <String, List<ExplorerToken>>{};
    for (final t in explorer.tokens) {
      for (final s in {skeleton(t.name), skeleton(t.symbol)}) {
        if (s.isNotEmpty) (index[s] ??= []).add(t);
      }
    }
    _explorerIndexed = explorer;
    return _explorerIndex = index;
  }

  static String _norm(String s) => s.trim().toLowerCase();

  // โครงชื่อของตัวที่ยืนยันแล้ว → ตัวนั้น (คำนวณครั้งเดียวต่อรายการ — หน้าโฮมเรียกทุกครั้งที่วาด)
  static TokenList? _indexedList;
  static bool _indexBuilt = false;
  static Map<String, List<TokenDef>> _index = const {};

  static Map<String, List<TokenDef>> _skeletonIndex(TokenList? list) {
    if (_indexBuilt && identical(list, _indexedList)) return _index;
    final index = <String, List<TokenDef>>{};
    for (final ref in [nativeTpix, ...verifiedTokens(list)]) {
      for (final s in {skeleton(ref.name), skeleton(ref.symbol)}) {
        if (s.isNotEmpty) (index[s] ??= []).add(ref);
      }
    }
    _indexedList = list;
    _indexBuilt = true;
    return _index = index;
  }

  /// ตัวอักษรหน้าตาเหมือนอักษรละติน (ซีริลลิก/กรีก/สัญลักษณ์) → ตัวละติน
  static const _confusables = <int, String>{
    // ซีริลลิก (ตัวเล็ก — เทียบหลัง toLowerCase)
    0x0430: 'a', 0x0432: 'b', 0x0435: 'e', 0x043A: 'k', 0x043C: 'm',
    0x043D: 'h', 0x043E: 'o', 0x0440: 'p', 0x0441: 'c', 0x0442: 't',
    0x0443: 'y', 0x0445: 'x', 0x0455: 's', 0x0456: 'l', 0x0458: 'j',
    0x0501: 'd', 0x04BB: 'h',
    // กรีก
    0x03B1: 'a', 0x03B2: 'b', 0x03B5: 'e', 0x03B9: 'l', 0x03BA: 'k',
    0x03BD: 'v', 0x03BF: 'o', 0x03C1: 'p', 0x03C4: 't', 0x03C5: 'u',
    0x03C7: 'x',
    // ตัวเลข/สัญลักษณ์ที่ใช้แทนตัวอักษร
    0x30: 'o', // 0
    0x31: 'l', // 1
    0x69: 'l', // i (ให้ i/l/1 เป็นตัวเดียวกัน)
    0x24: 's', // $
    0x20AE: 't', // ₮ (USD₮)
  };

  /// ช่องว่าง/เครื่องหมายคั่น/อักขระซ่อน — ตัดทิ้งก่อนเทียบ
  static final _ignorable = RegExp(
    r'[\s\-_.\u00B7\u2022\u00AD\u200B-\u200F\u202A-\u202E\u2060-\u2064\u2066-\u2069\uFEFF]',
  );

  /// "โครง" ของชื่อสำหรับจับของเลียนแบบ — "USDT", "usdt", "U S D T", "USDТ" (T ซีริลลิก),
  /// "ＵＳＤＴ" (เต็มความกว้าง), "U$DT" ได้ค่าเดียวกันหมด
  static String skeleton(String input) {
    final s = input.toLowerCase().replaceAll(_ignorable, '');
    final out = StringBuffer();
    for (var r in s.runes) {
      if (r >= 0xFF01 && r <= 0xFF5E) {
        r -= 0xFEE0; // อักษรเต็มความกว้าง → ASCII
        if (r >= 0x41 && r <= 0x5A) r += 0x20;
      }
      out.write(_confusables[r] ?? String.fromCharCode(r));
    }
    return out.toString();
  }

  // ================================================================
  // โลโก้
  // ================================================================

  /// โลโก้ของโทเค็น ตามลำดับ (https เท่านั้น):
  /// 1. อยู่ในรายการที่ยืนยันแล้ว → โลโก้จากรายการ (แอดมินเปลี่ยนโลโก้ = ทุกกระเป๋าเห็นทันที
  ///    แม้จะบันทึกลิงก์เก่าไว้กับโทเค็นตอนเพิ่ม)
  /// 2. โลโก้ที่บันทึกไว้กับโทเค็น
  /// 3. คู่เทรด DEX
  /// 4. ค่าในตัวแอป (+ Trust Wallet CDN ของเชนอื่น)
  static String? resolveLogo(
    TokenInfo token, {
    TokenList? list,
    Map<String, String> dexLogos = const {},
  }) {
    final key = token.contractAddress.toLowerCase();
    final onTpix = token.chainId == _tpixChainId;
    for (final url in [
      if (onTpix) list?.byAddress(key)?.logoUri,
      token.logoUrl,
      if (onTpix) dexLogos[key],
      ..._builtInLogos(token.chainId, key),
    ]) {
      if (isHttpsUrl(url)) return url;
    }
    return null;
  }

  static Iterable<String?> _builtInLogos(int chainId, String key) sync* {
    final chain = ChainConfig.all.where((c) => c.chainId == chainId).firstOrNull;
    if (chain == null) return;
    for (final t in chain.knownTokens) {
      if (t.address.toLowerCase() == key) yield t.logoUrl;
    }
    // Trust Wallet ใช้ที่อยู่แบบ checksum ในพาธ — ที่อยู่ในฐานข้อมูลเป็นตัวเล็ก
    if (chain.trustWalletSlug != null) {
      try {
        yield chain.tokenLogoUrl(EthereumAddress.fromHex(key).hexEip55);
      } catch (_) {}
    }
  }

  static bool isHttpsUrl(String? url) =>
      url != null && url.startsWith('https://') && url.length > 'https://'.length;
}
