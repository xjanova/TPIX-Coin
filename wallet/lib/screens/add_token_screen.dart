import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../core/locale_provider.dart';
import '../core/theme.dart';
import '../core/themes/theme_bundle.dart';
import '../core/themes/tokens.dart';
import '../core/themes/widgets/screen_background.dart';
import '../models/chain_config.dart';
import '../models/token_info.dart';
import '../models/token_list.dart';
import '../providers/wallet_provider.dart';
import '../services/db_service.dart';
import '../services/explorer_token_service.dart';
import '../services/public_token_list_service.dart';
import '../services/token_list_service.dart';
import '../services/token_service.dart';
import '../services/token_trust.dart';
import '../services/wallet_service.dart';
import '../widgets/obsidian/obsidian.dart';
import '../widgets/qr_scanner_screen.dart';
import '../widgets/token_badges.dart';
import '../widgets/tpix_coin_logo.dart';

// หน้าตาธีม Obsidian (ใช้สถานะ/ตัวจัดการเดิมของหน้านี้ร่วมกัน)
part 'add_token_obsidian.dart';

/// เพิ่มโทเค็น — เลือกเชนได้ (TPIX Chain / BSC / Polygon / Ethereum · เริ่มที่เชนที่เปิดอยู่)
///
/// - พิมพ์ชื่อ/สัญลักษณ์ = ค้นหาในรายการด้านล่าง (ตรงตัวเดียว + กดค้นหา = เปิดตัวนั้นเลย)
/// - สแกน QR ที่อยู่สัญญาได้จากปุ่มในช่องที่อยู่ (QR แบบ ethereum:0x…@56 สลับเชนให้ด้วย)
/// - เชนอื่น: รายการ = เหรียญในตัวแอป (USDT/USDC/wTPIX) + รายการมาตรฐานของ Uniswap
///   (PublicTokenListService) · ตรวจของปลอมด้วยกติกาเดียวกัน (TokenTrustService.classifyOnChain)
/// - TPIX Chain: กติกาเดิมทั้งหมดด้านล่าง
///
/// - ใส่ที่อยู่สัญญา → อ่านชื่อ/สัญลักษณ์/ทศนิยมจากสัญญาเสมอ (ข้อมูลบนเชนชนะ)
/// - อยู่ในรายการที่ยืนยันแล้ว → โชว์ข้อมูล/โลโก้จากรายการทันที + ป้าย "ยืนยันแล้ว"
///   ถ้าบนสัญญาไม่ตรงกับรายการ → ใช้ของสัญญา + เตือน
/// - ไม่อยู่ในรายการ → ยังเพิ่มได้ แต่เตือนชัดๆ · ชื่อซ้ำตัวที่ยืนยันแล้ว → เตือนของปลอม
///   และต้องกดยืนยันอีกชั้นก่อนเพิ่ม
/// - รายการ "โทเค็นบน TPIX Chain" ด้านล่าง: ต้องผ่านสองด่าน (TokenTrustService.isPickable)
///   1. แอดมินอนุมัติแล้ว — อยู่ใน tokenlist.json (หน้าแอดมินของ tpix.online)
///   2. explorer — อยู่ในหน้า /tokens + ยืนยันซอร์สโค้ด + ไม่ถูกทำเครื่องหมาย scam (ExplorerTokenService)
///   แตะ + เพิ่มได้ในทีเดียว · เหรียญที่ verify แล้วแต่แอดมินยังไม่อนุมัติไม่ขึ้นรายการ
///   (วางที่อยู่สัญญาเพิ่มเองได้ พร้อมป้าย "ยืนยันซอร์สโค้ด" และคำเตือน)
class AddTokenScreen extends StatefulWidget {
  const AddTokenScreen({super.key});

  /// เชนที่ QR แบบ EIP-681 (ethereum:0x…@56) ระบุ — ไม่ระบุ = null (รวมเชนที่แอปไม่รองรับ)
  static int? qrChainId(String raw) {
    final m = RegExp(r'^ethereum:(?:pay-)?0x[0-9a-f]{40}@(\d+)', caseSensitive: false).firstMatch(raw.trim());
    return m == null ? null : int.tryParse(m.group(1)!);
  }

  /// เชนจาก QR — คืนเฉพาะเชนที่แอปรู้จัก
  static int? chainFromQr(String raw) {
    final id = qrChainId(raw);
    if (id == null || ChainConfig.byId(id).chainId != id) return null;
    return id;
  }

  @override
  State<AddTokenScreen> createState() => _AddTokenScreenState();
}

/// แถวในรายการเหรียญที่เพิ่มได้ทันที
/// TPIX Chain: แอดมินอนุมัติ + ผ่านกฎของ explorer · เชนอื่น: เหรียญที่ยอมรับแล้ว
class _PickerItem {
  final String address;
  final String name;
  final String symbol;
  final TokenTrust trust;
  final String? logoUrl;

  const _PickerItem({
    required this.address,
    required this.name,
    required this.symbol,
    required this.trust,
    this.logoUrl,
  });

  String get key => address.toLowerCase();
}

class _AddTokenScreenState extends State<AddTokenScreen> {
  /// แสดงในรายการได้ไม่เกินนี้ — ที่เหลือพิมพ์ค้นหาเอา
  static const _pickerLimit = 30;

  /// ช่องที่อยู่ใช้ฟอนต์ monospace ซึ่งบางเครื่องไม่มีอักษรไทย → ระบุฟอนต์ไทยสำรองเอง
  /// (Android: Noto Sans Thai · iOS: Thonburi · Windows: Leelawadee UI/Tahoma)
  /// ไม่งั้น hint "หรือชื่อโทเค็น" และชื่อไทยที่พิมพ์ค้นหาอาจกลายเป็นกล่องสี่เหลี่ยม
  static const thaiFontFallback = [
    'Noto Sans Thai',
    'Thonburi',
    'Leelawadee UI',
    'Tahoma',
    'sans-serif',
  ];

  final _controller = TextEditingController();
  bool _isLoading = false;
  bool _isAdding = false;
  TokenInfo? _foundToken; // ข้อมูลจากสัญญา (+ โลโก้จากรายการเมื่อยืนยันแล้ว)
  TokenTrustResult? _trust;
  TokenDef? _prefill; // ข้อมูลจากรายการ — โชว์ระหว่างรออ่านสัญญา
  String? _errorMsg;
  double? _balance;
  String _query = '';
  String? _quickAdding; // ที่อยู่ที่กำลังเพิ่มจากรายการ (ตัวเล็ก)

  /// กำลังโหลดรายการ (explorer + รายการที่แอดมินอนุมัติ) — มีชุดในเครื่องอยู่แล้วก็โชว์ชุดนั้นไปก่อน
  /// ไม่ขึ้นตัวหมุน
  bool _explorerLoading = false;

  /// ทุกการค้นหาได้เลขใหม่ — ผลของการค้นหาเก่าที่กลับมาช้าถูกทิ้ง
  int _searchSeq = 0;
  String? _searchedInput;

  /// เชนที่จะเพิ่มโทเค็น — เริ่มที่เชนที่เปิดอยู่ในหน้าโฮม
  late int _chainId;

  /// กำลังโหลดรายการเหรียญมาตรฐานของเชนอื่น (ระหว่างนั้นโชว์เหรียญในตัวแอปไปก่อน)
  bool _publicLoading = false;

  bool get _onTpix => _chainId == TokenListService.chainId;
  ChainConfig get _chain => ChainConfig.byId(_chainId);
  TokenList? get _publicList => PublicTokenListService.forChain(_chainId);

  @override
  void initState() {
    super.initState();
    final active = context.read<WalletProvider>().activeChainId;
    _chainId = ChainConfig.byId(active).chainId;
    // โหลดเบื้องหลัง (มีแคชในเครื่องก็ได้ทันที) — ไม่บล็อกหน้าจอ
    _explorerLoading = true;
    unawaited(_loadExplorer());
    _publicLoading = true;
    unawaited(_loadPublic());
    // ต้องเรียกหลัง _loadExplorer: งานโหลดที่ค้างอยู่ใช้ร่วมกัน ตัวแรกเป็นคนกำหนดอายุแคช (1 ชม.)
    // ตัวนี้แค่ให้หน้าโฮมวาดป้าย/โลโก้ใหม่เมื่อได้ชุดใหม่
    unawaited(context.read<WalletProvider>().refreshTokenList());
  }

  /// รายการจาก explorer + รายการที่แอดมินอนุมัติ (แคช 1 ชม. ทั้งคู่ — อนุมัติ/ถอนแล้วเห็นผลภายในชั่วโมง)
  /// ออกจากหน้าระหว่างโหลดก็ไม่พัง งานโหลดเดินต่อจนแคชเสร็จ
  Future<void> _loadExplorer({bool force = false}) async {
    await (
      ExplorerTokenService.load(forceRefresh: force),
      TokenListService.load(forceRefresh: force, maxAge: TokenListService.approvalTtl),
    ).wait;
    if (!mounted) return;
    setState(() => _explorerLoading = false);
  }

  /// รายการเหรียญมาตรฐานของเชนอื่น (แคช 24 ชม.) — โหลดไม่ได้ก็ยังมีเหรียญในตัวแอป
  Future<void> _loadPublic({bool force = false}) async {
    await PublicTokenListService.load(forceRefresh: force);
    if (!mounted) return;
    setState(() => _publicLoading = false);
  }

  /// TPIX Chain: มีข้อมูลครบทั้งสองด่านให้สร้างรายการได้ (ไม่ครบ = กล่องสถานะ + ลองใหม่ ไม่ใช่รายการว่าง)
  /// เชนอื่น: พร้อมเสมอ (มีเหรียญในตัวแอปอย่างน้อย)
  bool get _pickerReady =>
      !_onTpix || (ExplorerTokenService.current != null && TokenListService.approved != null);

  void _retryExplorer() {
    if (!_onTpix) {
      if (_publicLoading) return; // กดรัว = โหลดรอบเดียว
      setState(() => _publicLoading = true);
      unawaited(_loadPublic(force: true));
      return;
    }
    if (_explorerLoading) return; // กดรัว = โหลดรอบเดียว
    setState(() => _explorerLoading = true);
    unawaited(_loadExplorer(force: true));
  }

  /// เปลี่ยนเชน: ผลค้นหาเดิมเป็นของเชนก่อน → ทิ้ง · ช่องมีที่อยู่ครบ = ค้นใหม่บนเชนนี้ให้เลย
  void _selectChain(int chainId) {
    if (chainId == _chainId) return;
    setState(() {
      _chainId = chainId;
      _searchSeq++;
      _searchedInput = null;
      _isLoading = false;
      _clearResult();
    });
    if (WalletService.isValidAddress(_controller.text.trim())) unawaited(_search());
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _clearResult() {
    _foundToken = null;
    _trust = null;
    _prefill = null;
    _balance = null;
    _errorMsg = null;
  }

  void _onInputChanged(String value) {
    final q = value.trim();
    setState(() {
      _query = q;
      // แก้ข้อความหลังค้นหาแล้ว → ผลที่โชว์อยู่ไม่ใช่ของที่อยู่นี้แล้ว
      if (_searchedInput != null && q.toLowerCase() != _searchedInput) {
        _searchSeq++;
        _searchedInput = null;
        _isLoading = false;
        _clearResult();
      } else if (_errorMsg != null && _foundToken == null) {
        _errorMsg = null;
      }
    });
  }

  void _setInput(String text) {
    _controller.text = text;
    _query = text.trim();
  }

  /// วางที่อยู่จากคลิปบอร์ดแล้วค้นหาทันที — ลิงก์ ethereum:0x…@56 อ่านแบบเดียวกับตอนสแกน
  /// (เดิมวางลิงก์แล้วขึ้นว่าที่อยู่ผิด ทั้งที่สแกน QR เดียวกันได้)
  Future<void> _pasteFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    final text = data?.text?.trim();
    if (text == null || text.isEmpty) return;
    _applyAddressText(text);
  }

  void _scanQR() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => QRScannerScreen(
          titleKey: 'import.scanQR',
          onScanned: (value) {
            Navigator.pop(context);
            if (!mounted) return;
            _applyAddressText(value);
          },
        ),
      ),
    );
  }

  /// ข้อความจาก QR หรือคลิปบอร์ด: ที่อยู่ตรง ๆ / ชื่อเหรียญ / ลิงก์ EIP-681 (ethereum:[pay-]0x…[@เชน])
  /// ลิงก์ระบุเชน → สลับไปเชนนั้นก่อนค้น
  void _applyAddressText(String value) {
    final addr = WalletService.parseAddressFromQR(value) ?? value.trim();
    final qrChain = AddTokenScreen.chainFromQr(value);
    // ลิงก์ระบุเชนที่แอปไม่รองรับ → บอกตรง ๆ ไม่แอบค้นที่อยู่นี้บนเชนที่เลือกอยู่
    final unsupported = AddTokenScreen.qrChainId(value) != null && qrChain == null;
    final int? newChain = qrChain != null && qrChain != _chainId ? qrChain : null;
    // _setInput ไม่ผ่าน onChanged ของช่องกรอก → ล้างผล/การค้นที่ค้างของข้อความเดิมเองตรงนี้
    // (ไม่งั้นผลของที่อยู่เก่าที่มาช้าโชว์ทับข้อความใหม่ วงหมุนค้าง · รายการด้านล่างไม่กรองตามชื่อที่วาง)
    final otherInput = _searchedInput != null && addr.toLowerCase() != _searchedInput;
    _setInput(addr);
    setState(() {
      if (unsupported || newChain != null || otherInput) {
        if (newChain != null) _chainId = newChain;
        _searchSeq++;
        _searchedInput = null;
        _isLoading = false;
        _clearResult();
      }
      if (unsupported) _errorMsg = context.read<LocaleProvider>().t('token.qrChainUnsupported');
    });
    if (!unsupported) unawaited(_search());
  }

  Future<void> _search() async {
    final input = _controller.text.trim();
    if (input.isEmpty) return;
    final l = context.read<LocaleProvider>();
    final wallet = context.read<WalletProvider>();

    // Validate address format (+ checksum EIP-55 ถ้าเป็นตัวพิมพ์ผสม — กันพิมพ์ผิด)
    if (!WalletService.isValidAddress(input)) {
      // พิมพ์ชื่อ/สัญลักษณ์ → ค้นในรายการด้านล่าง ไม่ใช่ข้อผิดพลาด
      // (ไม่เจอ = รายการบอกว่าไม่พบ · รายการโหลดไม่ได้ = กล่องสถานะบอกเหตุผล)
      // ข้อความที่ขึ้นต้น ethereum: แต่อ่านที่อยู่ไม่ออก = ที่อยู่ผิด ต้องบอก (เดิมเงียบ ไม่มีข้อความ)
      final lower = input.toLowerCase();
      if (!lower.startsWith('0x') && !lower.startsWith('ethereum:')) {
        // เจอตัวเดียว (หรือสัญลักษณ์ตรงตัวเดียว) → เปิดตัวนั้นให้เลย ผู้ใช้ไม่ต้องไปหาที่อยู่เอง
        final pick = _singleMatch(input);
        if (pick != null) {
          _setInput(pick.address);
          return _search();
        }
        FocusScope.of(context).unfocus();
        return;
      }
      setState(() {
        _clearResult();
        _errorMsg = l.t('token.invalidAddress');
      });
      return;
    }

    final seq = ++_searchSeq;
    final slot = wallet.activeSlot;
    // อ่านที่อยู่คู่กับช่องตั้งแต่ก่อน await — สลับกระเป๋าระหว่างรอ ห้ามเอายอดใบใหม่มาโชว์บนผลของใบเก่า
    final walletAddress = wallet.address;
    final chainId = _chainId;
    final onTpix = _onTpix;
    _searchedInput = input.toLowerCase();
    setState(() {
      _isLoading = true;
      _clearResult();
      // อยู่ในรายการที่ยืนยันแล้ว → โชว์ข้อมูลจากรายการไปก่อนระหว่างอ่านสัญญา
      _prefill = onTpix
          ? TokenTrustService.verifiedFor(input, wallet.tokenList)
          : TokenTrustService.acceptedFor(chainId, input, _publicList);
    });
    // สลับกระเป๋าระหว่างค้น = ผลเป็นของใบเก่า → ทิ้ง และปิดสถานะโหลดเอง (ไม่งั้นวงหมุนค้าง
    // เพราะทั้ง fail และผลสำเร็จถูกข้ามหมด) · ค้นใหม่ได้ทันที
    bool stale() {
      if (!mounted || seq != _searchSeq) return true;
      if (wallet.activeSlot == slot) return false;
      _searchSeq++;
      setState(() {
        _isLoading = false;
        _prefill = null;
        _searchedInput = null;
      });
      return true;
    }

    void fail(String key) {
      if (stale()) return;
      setState(() {
        _isLoading = false;
        _prefill = null;
        _errorMsg = l.t(key);
      });
    }

    // Check if already added (ต่อเชน — ที่อยู่เดียวกันบนคนละเชนคือคนละเหรียญ)
    if (await DbService.tokenExists(input, slot, chainId: chainId)) return fail('token.alreadyAdded');

    // รายการที่ยืนยันแล้ว: ปกติมีในเครื่องอยู่แล้ว — ถ้าต้องรอเน็ต รอไม่เกิน 3 วิ
    final listFuture = onTpix
        ? TokenListService.load().timeout(
            const Duration(seconds: 3),
            onTimeout: () => TokenListService.current,
          )
        : PublicTokenListService.load()
            .timeout(const Duration(seconds: 3), onTimeout: () {})
            .then((_) => PublicTokenListService.forChain(chainId));

    // อ่านจากสัญญาบนเชนที่เลือกเสมอ — เน็ตล่ม ≠ "ไม่ใช่โทเค็น" (แยกข้อความ ไม่งั้นผู้ใช้คิดว่าที่อยู่ผิด)
    final TokenInfo? onChain;
    try {
      onChain = await TokenService.fetchTokenInfo(input, slot, chainId: chainId);
    } catch (_) {
      return fail('token.networkError');
    }
    final list = await listFuture;
    if (stale()) return;
    if (onChain == null) return fail('token.notFound');

    final trust = _classify(onChain, chainId, list);
    final token = _withTrustedLogo(onChain, trust);

    // Fetch balance (ดึงไม่ได้ = ไม่โชว์ ไม่ใช่ 0)
    double? bal;
    if (walletAddress != null) {
      bal = await TokenService.getFormattedBalance(token.contractAddress, walletAddress, token.decimals, chainId: chainId);
    }
    if (stale()) return;
    setState(() {
      _isLoading = false;
      _prefill = null;
      _foundToken = token;
      _trust = trust;
      _balance = bal;
    });
  }

  /// จัดประเภทตามเชน: TPIX Chain = รายการที่แอดมินอนุมัติ + explorer (ชุดในเครื่อง ไม่รอเน็ต
  /// — ไม่มี = ตรวจแบบเดิม ไม่อ่อนลง) · เชนอื่น = เหรียญในตัวแอป + รายการมาตรฐาน
  static TokenTrustResult _classify(TokenInfo onChain, int chainId, TokenList? list) =>
      chainId == TokenListService.chainId
          ? TokenTrustService.classify(
              address: onChain.contractAddress,
              name: onChain.name,
              symbol: onChain.symbol,
              decimals: onChain.decimals,
              list: list,
              explorer: ExplorerTokenService.current,
            )
          : TokenTrustService.classifyOnChain(
              chainId: chainId,
              address: onChain.contractAddress,
              name: onChain.name,
              symbol: onChain.symbol,
              decimals: onChain.decimals,
              publicList: list,
            );

  /// โลโก้ให้เฉพาะตัวที่ยืนยันแล้ว/ยืนยันซอร์สโค้ด — ตัวไม่ยืนยันห้ามยืมโลโก้ของใคร (กันปลอมตัว)
  static TokenInfo _withTrustedLogo(TokenInfo t, TokenTrustResult trust) {
    final logo = trust.trustedLogo;
    if (!TokenTrustService.isHttpsUrl(logo)) return t;
    return TokenInfo(
      contractAddress: t.contractAddress,
      name: t.name,
      symbol: t.symbol,
      decimals: t.decimals,
      walletSlot: t.walletSlot,
      chainId: t.chainId,
      logoUrl: logo,
    );
  }

  Future<void> _addToken() async {
    final token = _foundToken;
    if (token == null || _isAdding) return; // double-tap guard
    if (_trust?.trust == TokenTrust.lookalike && !await _confirmLookalike(token)) return;
    if (!mounted) return;
    final l = context.read<LocaleProvider>();
    // ค้นหาตอนอยู่กระเป๋าใบอื่น → ไม่เพิ่มให้ผิดใบ (ผลค้นหาผูกกับช่องตอนค้นหา)
    if (context.read<WalletProvider>().activeSlot != token.walletSlot) {
      setState(() {
        _searchSeq++;
        _searchedInput = null;
        _clearResult();
        _errorMsg = l.t('token.walletChanged');
      });
      return;
    }
    setState(() => _isAdding = true);

    final messenger = ScaffoldMessenger.of(context);
    try {
      await DbService.addToken(token);
      if (!mounted) return;

      // Refresh token list in provider
      context.read<WalletProvider>().loadTokens();

      messenger.showSnackBar(
        SnackBar(
          content: Text('${l.t('token.added')} ${token.symbol}'),
          backgroundColor: AppTheme.success,
          duration: const Duration(seconds: 2),
        ),
      );
      Navigator.pop(context);
    } catch (_) {
      messenger.showSnackBar(SnackBar(content: Text(l.t('common.error'))));
    } finally {
      if (mounted) setState(() => _isAdding = false);
    }
  }

  /// ชื่อซ้ำตัวที่ยืนยันแล้ว → ต้องยืนยันอีกชั้น (ปุ่มยกเลิกเป็นทางหลัก)
  Future<bool> _confirmLookalike(TokenInfo token) async {
    final l = context.read<LocaleProvider>();
    // ธีม Obsidian: ข้อความชุดเดียวกัน — ปุ่มหลักคือ "ยกเลิก" (ปุ่มเพิ่มต่อเป็นป้ายแดงบนปุ่มเข้ม)
    if (TpixThemeExtension.of(context).themeId == ThemeId.obsidian) {
      return showObsidianConfirmDialog(
        context,
        title: l.t('token.lookalikeConfirmTitle'),
        body: '${token.name} (${token.symbol})\n${token.contractAddress}\n\n'
            '${l.t('token.lookalikeConfirmBody').replaceAll('{symbol}', token.symbol)}',
        confirmLabel: l.t('token.addAnyway'),
        cancelLabel: l.t('common.cancel'),
        danger: true,
      );
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final dc = AppColors.of(ctx);
        return AlertDialog(
          backgroundColor: dc.card,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(TpixRadius.lg)),
          title: Text(l.t('token.lookalikeConfirmTitle'), style: const TextStyle(color: AppTheme.danger)),
          content: Text(
            '${token.name} (${token.symbol})\n${token.contractAddress}\n\n'
            '${l.t('token.lookalikeConfirmBody').replaceAll('{symbol}', token.symbol)}',
            style: TextStyle(color: dc.textSec),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(l.t('common.cancel'), style: TextStyle(color: dc.text, fontWeight: FontWeight.w700)),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(l.t('token.addAnyway'), style: const TextStyle(color: AppTheme.danger)),
            ),
          ],
        );
      },
    );
    return ok == true;
  }

  /// แตะ + ในรายการ: อ่านสัญญา → ยังผ่านทั้งสองด่าน + ยืนยันแล้ว + ตรงกับที่ประกาศ = เพิ่มเลย
  /// ไม่ตรง / ชื่อซ้ำ / หลุดจากรายการระหว่างรอ (แอดมินถอน, explorer ถอน) = เปิดหน้าตรวจละเอียด
  /// (ผู้ใช้ต้องเห็นคำเตือนก่อน)
  Future<void> _quickAdd(_PickerItem item) async {
    final key = item.key;
    if (_quickAdding != null || _isAdding) return; // double-tap guard
    final l = context.read<LocaleProvider>();
    final wallet = context.read<WalletProvider>();
    final messenger = ScaffoldMessenger.of(context);
    final slot = wallet.activeSlot;
    final chainId = _chainId;
    final onTpix = _onTpix;
    setState(() => _quickAdding = key);

    void toast(String text, {bool ok = false}) => messenger.showSnackBar(SnackBar(
          content: Text(text),
          backgroundColor: ok ? AppTheme.success : null,
          duration: const Duration(seconds: 2),
        ));

    try {
      if (await DbService.tokenExists(key, slot, chainId: chainId)) {
        await wallet.loadTokens();
        return;
      }
      final TokenInfo? onChain;
      try {
        onChain = await TokenService.fetchTokenInfo(key, slot, chainId: chainId);
      } catch (_) {
        if (mounted) toast(l.t('token.networkError'));
        return;
      }
      if (!mounted) return;
      if (onChain == null) {
        toast(l.t('token.notFound'));
        return;
      }
      // ทศนิยมจากสัญญาเสมอ · รายการใช้ชุดล่าสุด (หลุดระหว่างรอ = ไม่ผ่าน)
      final TokenTrustResult trust;
      final bool pickable;
      if (onTpix) {
        final explorer = ExplorerTokenService.current;
        trust = TokenTrustService.classify(
          address: onChain.contractAddress,
          name: onChain.name,
          symbol: onChain.symbol,
          decimals: onChain.decimals,
          list: wallet.tokenList,
          explorer: explorer,
        );
        pickable = TokenTrustService.isPickable(key, approved: TokenListService.approved, explorer: explorer);
      } else {
        final publicList = PublicTokenListService.forChain(chainId);
        trust = _classify(onChain, chainId, publicList);
        pickable = TokenTrustService.acceptedFor(chainId, key, publicList) != null;
      }
      if (!pickable || !trust.canQuickAdd) {
        // เปลี่ยนเชนระหว่างรอ → ไม่เปิดหน้าตรวจของเชนเก่าบนเชนใหม่
        if (_chainId != chainId) return;
        _setInput(item.address);
        unawaited(_search());
        return;
      }
      // สลับกระเป๋าระหว่างรอ → ไม่เพิ่มให้ผิดใบ
      if (wallet.activeSlot != slot) {
        toast(l.t('token.walletChanged'));
        return;
      }
      // ฐานข้อมูลกันซ้ำอีกชั้น (UNIQUE ที่อยู่+ช่อง+เชน)
      await DbService.addToken(_withTrustedLogo(onChain, trust));
      if (!mounted) return;
      // รอรายการโทเค็นอัปเดตก่อนปลดปุ่ม — แถวเป็น "เพิ่มแล้ว" ทันที ไม่มีช่วงให้กดซ้ำ
      await wallet.loadTokens();
      if (!mounted) return;
      toast('${l.t('token.added')} ${onChain.symbol}', ok: true);
    } catch (_) {
      if (mounted) toast(l.t('common.error'));
    } finally {
      if (mounted) setState(() => _quickAdding = null);
    }
  }

  static bool _matches(String q, String symbol, String name, String key) =>
      q.isEmpty || symbol.toLowerCase().contains(q) || name.toLowerCase().contains(q) || key.startsWith(q);

  /// รายการที่เพิ่มได้ทันทีของเชนที่เลือก กรองตามคำค้น ([all] = ไม่กรอง)
  /// - TPIX Chain: ผ่านทั้งสองด่าน (แอดมินอนุมัติ + explorer) — ค่าในตัวแอปไม่ปน
  ///   ตัวที่ชื่อซ้ำ/เลียนแบบไปอยู่ท้ายรายการ
  /// - เชนอื่น: เหรียญในตัวแอป (ขึ้นก่อน) + รายการมาตรฐาน — สัญลักษณ์ที่ขึ้นต้นด้วยคำค้นมาก่อน
  List<_PickerItem> _pickerEntries({bool all = false}) {
    final q = all ? '' : _query.toLowerCase();
    if (!_onTpix) {
      final items = [
        for (final t in TokenTrustService.acceptedTokens(_chainId, _publicList))
          if (_matches(q, t.symbol, t.name, t.address.toLowerCase()))
            _PickerItem(
              address: t.address,
              name: t.name,
              symbol: t.symbol,
              trust: TokenTrust.verified,
              logoUrl: TokenTrustService.isHttpsUrl(t.logoUrl) ? t.logoUrl : null,
            ),
      ];
      if (q.isEmpty) return items;
      return [
        ...items.where((i) => i.symbol.toLowerCase().startsWith(q)),
        ...items.where((i) => !i.symbol.toLowerCase().startsWith(q)),
      ];
    }
    final explorer = ExplorerTokenService.current;
    final list = TokenListService.approved;
    if (explorer == null || list == null) return const [];
    final items = <_PickerItem>[];
    for (final t in explorer.tokens) {
      if (!TokenTrustService.isPickable(t.key, approved: list, explorer: explorer)) continue;
      if (!_matches(q, t.symbol, t.name, t.key)) continue;
      final trust = TokenTrustService.trustOfExplorer(t, list: list, explorer: explorer);
      items.add(_PickerItem(
        address: t.address,
        name: t.name,
        symbol: t.symbol,
        trust: trust,
        logoUrl: TokenTrustService.explorerLogo(t, trust, list),
      ));
    }
    return [
      ...items.where((i) => i.trust != TokenTrust.lookalike),
      ...items.where((i) => i.trust == TokenTrust.lookalike),
    ];
  }

  /// คำค้นที่ชี้ได้ตัวเดียว: สัญลักษณ์ตรงตัวเดียว หรือผลค้นหามีตัวเดียว (ไม่นับตัวเลียนแบบ)
  _PickerItem? _singleMatch(String input) {
    final q = input.trim().toLowerCase();
    final found = _pickerEntries().where((i) => i.trust != TokenTrust.lookalike).toList();
    final exact = found.where((i) => i.symbol.toLowerCase() == q).toList();
    if (exact.length == 1) return exact.first;
    return found.length == 1 ? found.first : null;
  }

  /// ที่อยู่ของโทเค็นบนเชนที่เลือกที่กระเป๋าใบนี้มีแล้ว (ตัวเล็ก)
  Set<String> _addedKeys(WalletProvider wallet) => {
        for (final t in wallet.tokens)
          if (t.chainId == _chainId) t.contractAddress.toLowerCase(),
      };

  /// แถว "รายการ X · สัญญา Y" ของช่องที่ไม่ตรง — เทียบกับรายการที่อนุมัติ หรือข้อมูลจาก explorer
  List<String> _mismatchRows(TokenTrustResult trust, TokenInfo token, LocaleProvider l) {
    final refName = trust.listed?.name ?? trust.explorer?.name;
    final refSymbol = trust.listed?.symbol ?? trust.explorer?.symbol;
    final refDecimals = trust.listed?.decimals;
    String row(String label, String fromList, String fromChain) => l
        .t('token.mismatchRow')
        .replaceAll('{field}', label)
        .replaceAll('{listed}', fromList)
        .replaceAll('{chain}', fromChain);
    return [
      if (trust.mismatches.contains(TokenMetaField.name) && refName != null)
        row(l.t('token.fieldName'), refName, token.name),
      if (trust.mismatches.contains(TokenMetaField.symbol) && refSymbol != null)
        row(l.t('token.fieldSymbol'), refSymbol, token.symbol),
      if (trust.mismatches.contains(TokenMetaField.decimals) && refDecimals != null)
        row(l.t('token.decimalsLabel'), '$refDecimals', '${token.decimals}'),
    ];
  }

  // ── ข้อความที่ขึ้นกับเชน (TPIX Chain = รายการที่ TPIX อนุมัติ · เชนอื่น = รายการเหรียญที่ยอมรับ) ──

  String get _unverifiedBodyKey => _onTpix ? 'token.unverifiedBody' : 'token.unverifiedBodyPublic';
  String get _verifiedHintKey => _onTpix ? 'token.verifiedHint' : 'token.verifiedHintPublic';

  String _listTitle(LocaleProvider l) =>
      _onTpix ? l.t('token.listTitle') : l.t('token.listTitleChain').replaceAll('{chain}', _chain.name);

  String _listSubtitle(LocaleProvider l) => l.t(_onTpix ? 'token.listSubtitle' : 'token.listSubtitlePublic');

  /// รายการว่างหลังกรอง: ไม่มีอะไรเลย / ไม่ตรงคำค้น
  String _listEmptyText(LocaleProvider l) {
    if (_query.isNotEmpty && _pickerEntries(all: true).isNotEmpty) {
      return l.t(_onTpix ? 'token.listNoMatch' : 'token.listNoMatchPublic');
    }
    return l.t(_onTpix ? 'token.explorerEmpty' : 'token.listNoMatchPublic');
  }

  /// รายการที่โชว์อาจไม่ล่าสุด (ดึงรอบล่าสุดไม่สำเร็จ)
  bool get _listStale =>
      _onTpix ? (ExplorerTokenService.isStale || TokenListService.isStale) : PublicTokenListService.isStale;

  /// เชนอื่นที่ยังไม่มีรายการมาตรฐาน: กำลังโหลด / โหลดไม่ได้ (ยังมีเหรียญในตัวแอปให้เลือก)
  String? _publicStatusText(LocaleProvider l) {
    if (_onTpix || _publicList != null) return null;
    return l.t(_publicLoading ? 'token.publicListLoading' : 'token.publicListUnavailable');
  }

  /// ปุ่มเลือกเชน — ใช้ร่วมกันทั้งสองธีม (สีส่งเข้ามา)
  Widget _chainSelector({
    required Color accent,
    required Color text,
    required Color muted,
    required Color border,
    TextStyle Function(TextStyle)? font,
  }) {
    TextStyle style(TextStyle s) => font?.call(s) ?? s;
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final c in ChainConfig.all)
          Semantics(
            button: true,
            selected: c.chainId == _chainId,
            child: InkWell(
              key: ValueKey('chain-${c.chainId}'),
              borderRadius: BorderRadius.circular(999),
              onTap: () => _selectChain(c.chainId),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 150),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(999),
                  color: c.chainId == _chainId ? accent.withValues(alpha: 0.16) : Colors.transparent,
                  border: Border.all(color: c.chainId == _chainId ? accent.withValues(alpha: 0.6) : border),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(color: c.color, shape: BoxShape.circle),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      c.shortName,
                      style: style(TextStyle(
                        fontSize: 12.5,
                        fontWeight: c.chainId == _chainId ? FontWeight.w700 : FontWeight.w500,
                        color: c.chainId == _chainId ? text : muted,
                      )),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// เนื้อหาคำเตือนของปลอม: ตัวจริงที่ชื่อซ้ำ + เหรียญอื่นบน explorer ที่ชื่อซ้ำ
  List<String> _lookalikeLines(TokenTrustResult trust, LocaleProvider l) => [
        l.t('token.lookalikeBody'),
        for (final real in trust.lookalikes)
          real.isNative
              ? (_onTpix
                  ? l.t('token.lookalikeNative')
                  : l.t('token.lookalikeNativeChain').replaceAll('{symbol}', real.symbol))
              : l.t('token.lookalikeReal').replaceAll('{symbol}', real.symbol).replaceAll('{address}', real.address),
        for (final twin in trust.explorerTwins)
          l.t('token.explorerTwin').replaceAll('{symbol}', twin.symbol).replaceAll('{address}', twin.address),
        if (trust.explorer != null || trust.explorerTwins.isNotEmpty) l.t('token.twinNote'),
        if (!trust.listAvailable) l.t('token.listUnavailable'),
      ];

  @override
  Widget build(BuildContext context) {
    final l = context.watch<LocaleProvider>();
    final wallet = context.watch<WalletProvider>();
    // ธีม Obsidian มีเลย์เอาต์ของตัวเอง (add_token_obsidian.dart) — ธีมอื่นใช้ของเดิมด้านล่าง
    if (TpixThemeExtension.of(context).themeId == ThemeId.obsidian) return _obsBuild(l, wallet);
    final c = AppColors.of(context);
    final idle = _foundToken == null && _prefill == null && _errorMsg == null && !_isLoading;
    return Scaffold(
      body: TpixScreenBackground(
        child: SafeArea(
          child: Column(
            children: [
              // Header
              Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    IconButton(
                      onPressed: () => Navigator.pop(context),
                      icon: Icon(Icons.arrow_back_ios, color: c.text),
                    ),
                    const SizedBox(width: TpixGap.sm),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(l.t('token.title'), style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: c.text)),
                        Text(l.t('token.subtitle'), style: TextStyle(fontSize: 12, color: c.textMuted)),
                      ],
                    ),
                  ],
                ),
              ),

              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SizedBox(height: TpixGap.sm),

                      // เลือกเชน
                      Text(l.t('token.chainLabel'), style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: c.textSec)),
                      const SizedBox(height: TpixGap.sm),
                      _chainSelector(accent: AppTheme.primary, text: c.text, muted: c.textMuted, border: c.glassBorder),
                      const SizedBox(height: TpixGap.md),

                      // Contract address input
                      Text(l.t('token.contractAddress'), style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: c.textSec)),
                      const SizedBox(height: TpixGap.sm),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _controller,
                              style: TextStyle(
                                color: c.text,
                                fontSize: 14,
                                fontFamily: 'monospace',
                                fontFamilyFallback: thaiFontFallback,
                              ),
                              decoration: InputDecoration(
                                hintText: l.t('token.inputHint'),
                                hintStyle: TextStyle(
                                  color: c.textMuted,
                                  fontFamilyFallback: thaiFontFallback,
                                ),
                                filled: true,
                                fillColor: c.glassColor,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(TpixRadius.md),
                                  borderSide: BorderSide(color: c.glassBorder),
                                ),
                                enabledBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(TpixRadius.md),
                                  borderSide: BorderSide(color: c.glassBorder),
                                ),
                                focusedBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(TpixRadius.md),
                                  borderSide: const BorderSide(color: AppTheme.primary),
                                ),
                                contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                                suffixIcon: IconButton(
                                  onPressed: _pasteFromClipboard,
                                  icon: Icon(Icons.paste, color: c.textMuted, size: 20),
                                ),
                              ),
                              onChanged: _onInputChanged,
                              onSubmitted: (_) => _search(),
                            ),
                          ),
                          const SizedBox(width: TpixGap.sm),
                          // Scan QR button
                          GestureDetector(
                            onTap: _scanQR,
                            child: Container(
                              width: 50,
                              height: 50,
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(TpixRadius.md),
                                color: AppTheme.primary.withValues(alpha: 0.12),
                                border: Border.all(color: AppTheme.primary.withValues(alpha: 0.3)),
                              ),
                              child: const Icon(Icons.qr_code_scanner, color: AppTheme.primary, size: 24),
                            ),
                          ),
                        ],
                      ),

                      const SizedBox(height: TpixGap.md),

                      // Search button
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          onPressed: _isLoading ? null : _search,
                          icon: _isLoading
                              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(color: AppTheme.primary, strokeWidth: 2))
                              : const Icon(Icons.search, color: AppTheme.primary, size: 18),
                          label: Text(
                            _isLoading ? l.t('token.searching') : l.t('token.search'),
                            style: const TextStyle(color: AppTheme.primary, fontWeight: FontWeight.w600),
                          ),
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            side: BorderSide(color: AppTheme.primary.withValues(alpha: 0.3)),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(TpixRadius.md)),
                          ),
                        ),
                      ),

                      const SizedBox(height: TpixGap.xl),

                      // Error message
                      if (_errorMsg != null)
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(TpixRadius.md),
                            color: AppTheme.danger.withValues(alpha: 0.08),
                            border: Border.all(color: AppTheme.danger.withValues(alpha: 0.2)),
                          ),
                          child: Row(
                            children: [
                              const Icon(Icons.error_outline, color: AppTheme.danger, size: 18),
                              const SizedBox(width: TpixGap.sm),
                              Expanded(child: Text(_errorMsg!, style: const TextStyle(color: AppTheme.danger, fontSize: 13))),
                            ],
                          ),
                        ),

                      // ข้อมูลจากรายการที่ยืนยันแล้ว ระหว่างรออ่านสัญญา
                      if (_foundToken == null && _prefill != null && _isLoading)
                        _buildPrefillPreview(_prefill!, l, c),

                      // Found token preview
                      if (_foundToken != null) _buildTokenPreview(l, c),

                      const SizedBox(height: TpixGap.xxl),

                      // โทเค็นที่ยืนยันแล้ว — แตะ + เพิ่มได้ทีเดียว
                      if (idle) ...[
                        _buildVerifiedList(wallet, l, c),
                        const SizedBox(height: TpixGap.lg),
                        _buildHintSection(l, c),
                        const SizedBox(height: TpixGap.xxl),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ── การ์ดตัวอย่างโทเค็น ──

  Widget _previewCard({required List<Widget> children}) => Container(
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(TpixRadius.lg),
          gradient: LinearGradient(
            colors: [AppTheme.primary.withValues(alpha: 0.08), AppTheme.accent.withValues(alpha: 0.04)],
          ),
          border: Border.all(color: AppTheme.primary.withValues(alpha: 0.2)),
        ),
        child: Column(children: children),
      );

  List<Widget> _identity({
    required String name,
    required String symbol,
    required String? logoUrl,
    required TokenTrust? trust,
    required AppColors c,
  }) =>
      [
        TokenAvatar(symbol: symbol, logoUrl: logoUrl, size: 56, color: AppTheme.primary),
        const SizedBox(height: TpixGap.md),
        Text(name, textAlign: TextAlign.center, style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: c.text)),
        Text(symbol, style: const TextStyle(fontSize: 14, color: AppTheme.primary, fontWeight: FontWeight.w600)),
        if (trust == TokenTrust.verified) ...[
          const SizedBox(height: TpixGap.sm),
          const VerifiedTokenChip(),
        ],
        if (trust == TokenTrust.sourceVerified) ...[
          const SizedBox(height: TpixGap.sm),
          const SourceVerifiedChip(),
        ],
        const SizedBox(height: TpixGap.md),
      ];

  Widget _buildPrefillPreview(TokenDef def, LocaleProvider l, AppColors c) {
    return _previewCard(children: [
      ..._identity(name: def.name, symbol: def.symbol, logoUrl: def.logoUrl, trust: TokenTrust.verified, c: c),
      _detailRow(l.t('token.contractAddress'), _short(def.address), c),
      _detailRow(l.t('token.decimalsLabel'), '${def.decimals}', c),
      const SizedBox(height: TpixGap.md),
      Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(color: AppTheme.primary, strokeWidth: 2)),
          const SizedBox(width: TpixGap.sm),
          Flexible(child: Text(l.t('token.checkingContract'), style: TextStyle(fontSize: 12, color: c.textSec))),
        ],
      ),
    ]);
  }

  Widget _buildTokenPreview(LocaleProvider l, AppColors c) {
    final token = _foundToken!;
    final trust = _trust;
    return _previewCard(children: [
      ..._identity(
        name: token.name,
        symbol: token.symbol,
        logoUrl: token.logoUrl,
        trust: trust?.trust,
        c: c,
      ),
      // Details
      _detailRow(l.t('token.contractAddress'), token.shortAddress, c),
      _detailRow(l.t('token.decimalsLabel'), '${token.decimals}', c),
      if (_balance != null)
        _detailRow(l.t('home.balance'), '${_balance!.toStringAsFixed(4)} ${token.symbol}', c),
      if (trust != null) ..._trustNotices(trust, token, l, c),
      const SizedBox(height: TpixGap.lg),
      // Add button
      SizedBox(
        width: double.infinity,
        child: ElevatedButton.icon(
          onPressed: _isAdding ? null : _addToken,
          icon: const Icon(Icons.add_circle_outline, color: Colors.white, size: 20),
          label: Text(l.t('token.add'), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: Colors.white)),
          style: ElevatedButton.styleFrom(
            backgroundColor: AppTheme.primary,
            padding: const EdgeInsets.symmetric(vertical: 16),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(TpixRadius.md)),
          ),
        ),
      ),
    ]);
  }

  /// คำเตือนตามผลตรวจ: ข้อมูลไม่ตรงรายการ / ยืนยันแค่ซอร์สโค้ด / ไม่ยืนยัน / ชื่อเลียนแบบ
  List<Widget> _trustNotices(TokenTrustResult trust, TokenInfo token, LocaleProvider l, AppColors c) {
    final mismatch = trust.mismatches.isEmpty
        ? const <Widget>[]
        : [
            const SizedBox(height: TpixGap.md),
            _notice(
              icon: Icons.warning_amber_rounded,
              color: AppTheme.warm,
              title: l.t('token.mismatchTitle'),
              lines: [l.t('token.mismatchBody'), ..._mismatchRows(trust, token, l)],
              c: c,
            ),
          ];
    switch (trust.trust) {
      case TokenTrust.verified:
        return mismatch;
      case TokenTrust.sourceVerified:
        // ยืนยันซอร์สโค้ด ≠ TPIX ตรวจสอบ — ยังเตือนโทนเดียวกับ "ไม่ยืนยัน"
        return [
          const SizedBox(height: TpixGap.md),
          _notice(
            icon: Icons.info_outline,
            color: AppTheme.warm,
            title: l.t('token.sourceVerifiedTitle'),
            lines: [l.t('token.sourceVerifiedBody')],
            c: c,
          ),
          ...mismatch,
        ];
      case TokenTrust.unverified:
        return [
          const SizedBox(height: TpixGap.md),
          _notice(
            icon: Icons.info_outline,
            color: AppTheme.warm,
            title: l.t('token.unverifiedTitle'),
            lines: [
              l.t(_unverifiedBodyKey),
              if (!trust.listAvailable) l.t('token.listUnavailable'),
            ],
            c: c,
          ),
        ];
      case TokenTrust.lookalike:
        return [
          const SizedBox(height: TpixGap.md),
          _notice(
            icon: Icons.gpp_maybe_rounded,
            color: AppTheme.danger,
            title: l.t('token.lookalikeTitle'),
            lines: _lookalikeLines(trust, l),
            c: c,
          ),
        ];
    }
  }

  Widget _notice({
    required IconData icon,
    required Color color,
    required String title,
    required List<String> lines,
    required AppColors c,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(TpixRadius.sm),
        color: color.withValues(alpha: 0.08),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: color, size: 18),
          const SizedBox(width: TpixGap.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: color)),
                for (final line in lines) ...[
                  const SizedBox(height: TpixGap.xs),
                  Text(line, style: TextStyle(fontSize: 12, color: c.textSec, height: 1.4)),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _detailRow(String label, String value, AppColors c) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Text(label, style: TextStyle(fontSize: 12, color: c.textMuted)),
          const SizedBox(width: TpixGap.md),
          // จอแคบ/ตัวอักษรใหญ่ → ตัดท้ายแทนล้นจอ
          Expanded(
            child: Text(value, textAlign: TextAlign.end, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: c.text, fontFamily: 'monospace')),
          ),
        ],
      ),
    );
  }

  static String _short(String a) =>
      a.length > 12 ? '${a.substring(0, 6)}...${a.substring(a.length - 4)}' : a;

  // ── รายการโทเค็นที่ยืนยันแล้ว ──

  Widget _buildVerifiedList(WalletProvider wallet, LocaleProvider l, AppColors c) {
    final entries = _pickerEntries();
    final added = _addedKeys(wallet);
    final shown = entries.take(_pickerLimit).toList();
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: adaptiveGlassCard(context, borderRadius: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.verified, color: AppTheme.primary, size: 18),
              const SizedBox(width: TpixGap.sm),
              Flexible(
                child: Text(_listTitle(l), maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: c.text)),
              ),
            ],
          ),
          const SizedBox(height: TpixGap.hair),
          Text(_listSubtitle(l), style: TextStyle(fontSize: 11, color: c.textMuted)),
          const SizedBox(height: TpixGap.sm),
          if (_publicStatusText(l) case final status?)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                children: [
                  Expanded(child: Text(status, style: TextStyle(fontSize: 11, color: c.textMuted))),
                  if (!_publicLoading)
                    TextButton(
                      key: const ValueKey('public-retry'),
                      onPressed: _retryExplorer,
                      child: Text(l.t('token.retry'), style: const TextStyle(fontSize: 12, color: AppTheme.primary)),
                    ),
                ],
              ),
            ),
          // ไม่มีชุดที่ใช้ได้: กำลังโหลด (ครั้งแรก) หรือโหลดไม่ได้ → บอก + ลองใหม่ (ไม่ใช่รายการว่างเฉยๆ)
          if (!_pickerReady)
            _buildExplorerStatus(l, c)
          else ...[
            if (shown.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(_listEmptyText(l), style: TextStyle(fontSize: 12, color: c.textMuted)),
              ),
            for (final t in shown) _pickerRow(t, added.contains(t.key), l, c),
            if (entries.length > shown.length)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  l.t('token.listMore')
                      .replaceAll('{n}', '${shown.length}')
                      .replaceAll('{total}', '${entries.length}'),
                  style: TextStyle(fontSize: 11, color: c.textMuted),
                ),
              ),
            if (_listStale) _buildStaleNote(l, c),
          ],
        ],
      ),
    );
  }

  /// ข้อความตอนสร้างรายการไม่ได้ — บอกว่าด่านไหนโหลดไม่ได้
  static String _unavailableKey() =>
      ExplorerTokenService.current == null ? 'token.explorerUnavailable' : 'token.approvedUnavailable';

  Widget _buildExplorerStatus(LocaleProvider l, AppColors c) {
    if (_explorerLoading) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(
          children: [
            const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(color: AppTheme.primary, strokeWidth: 2)),
            const SizedBox(width: TpixGap.sm),
            Expanded(child: Text(l.t('token.explorerLoading'), style: TextStyle(fontSize: 12, color: c.textMuted))),
          ],
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(Icons.cloud_off_rounded, color: AppTheme.warm, size: 18),
              const SizedBox(width: TpixGap.sm),
              Expanded(
                child: Text(l.t(_unavailableKey()), style: TextStyle(fontSize: 12, color: c.textSec, height: 1.4)),
              ),
            ],
          ),
          const SizedBox(height: TpixGap.sm),
          OutlinedButton.icon(
            key: const ValueKey('explorer-retry'),
            onPressed: _retryExplorer,
            icon: const Icon(Icons.refresh_rounded, color: AppTheme.primary, size: 18),
            label: Text(l.t('token.retry'), style: const TextStyle(color: AppTheme.primary, fontWeight: FontWeight.w600)),
            style: OutlinedButton.styleFrom(
              side: BorderSide(color: AppTheme.primary.withValues(alpha: 0.3)),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(TpixRadius.md)),
            ),
          ),
        ],
      ),
    );
  }

  /// ชุดที่โชว์มาจากเครื่อง เพราะตรวจกับ explorer / รายการที่อนุมัติรอบล่าสุดไม่สำเร็จ
  Widget _buildStaleNote(LocaleProvider l, AppColors c) => Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Row(
          children: [
            Icon(Icons.schedule_rounded, size: 14, color: c.textMuted),
            const SizedBox(width: TpixGap.xs),
            Expanded(child: Text(l.t('token.explorerStale'), style: TextStyle(fontSize: 11, color: c.textMuted))),
            SizedBox(
              height: 32,
              child: (_onTpix ? _explorerLoading : _publicLoading)
                  ? const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 12),
                      child: Center(
                        child: SizedBox(width: 14, height: 14, child: CircularProgressIndicator(color: AppTheme.primary, strokeWidth: 2)),
                      ),
                    )
                  : TextButton(
                      key: const ValueKey('explorer-retry'),
                      onPressed: _retryExplorer,
                      child: Text(l.t('token.retry'), style: const TextStyle(fontSize: 12, color: AppTheme.primary)),
                    ),
            ),
          ],
        ),
      );

  Widget _pickerRow(_PickerItem t, bool isAdded, LocaleProvider l, AppColors c) {
    final busy = _quickAdding == t.key;
    return InkWell(
      // แตะที่แถว = ดูรายละเอียดก่อนเพิ่ม
      onTap: isAdded || busy
          ? null
          : () {
              _setInput(t.address);
              _search();
            },
      borderRadius: BorderRadius.circular(TpixRadius.sm),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            TokenAvatar(symbol: t.symbol, logoUrl: t.logoUrl, size: 36, color: AppTheme.accent),
            const SizedBox(width: TpixGap.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(t.symbol, maxLines: 1, overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: c.text)),
                      ),
                      const SizedBox(width: TpixGap.xs),
                      TokenTrustIcon(trust: t.trust, size: 13),
                    ],
                  ),
                  // ที่อยู่สัญญาโชว์ทุกแถว — ชื่อซ้ำกันแยกได้ด้วยที่อยู่เท่านั้น
                  Text('${t.name} · ${_short(t.address)}', maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: c.textMuted)),
                ],
              ),
            ),
            // ขนาดคงที่ทุกสถานะ (เพิ่ม / กำลังเพิ่ม / เพิ่มแล้ว) — ไม่กระตุก
            SizedBox(
              width: 64,
              height: 36,
              child: Center(
                child: isAdded
                    ? Text(l.t('token.addedShort'), style: TextStyle(fontSize: 11, color: c.textMuted, fontWeight: FontWeight.w600))
                    : busy
                        ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(color: AppTheme.primary, strokeWidth: 2))
                        : IconButton(
                            key: ValueKey('quick-add-${t.key}'),
                            tooltip: l.t('token.add'),
                            onPressed: _quickAdding == null ? () => _quickAdd(t) : null,
                            icon: const Icon(Icons.add_circle_outline, color: AppTheme.primary, size: 24),
                          ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHintSection(LocaleProvider l, AppColors c) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: adaptiveGlassCard(context, borderRadius: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.info_outline, color: AppTheme.accent, size: 18),
              const SizedBox(width: TpixGap.sm),
              Text(l.t('token.howTo'), style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: AppTheme.accent)),
            ],
          ),
          const SizedBox(height: TpixGap.md),
          Text(l.t('token.howToDesc'), style: TextStyle(fontSize: 12, color: c.textSec, height: 1.5)),
        ],
      ),
    );
  }
}
