import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import '../models/chain_config.dart';
import '../models/wallet_info.dart';
import '../models/token_info.dart';
import '../models/token_list.dart';
import '../models/tx_record.dart';
import '../services/biometric_service.dart';
import '../services/db_service.dart';
import '../services/explorer_token_service.dart';
import '../services/fiat_auto_detect.dart';
import '../services/fiat_service.dart';
import '../services/price_service.dart';
import '../services/public_token_list_service.dart';
import '../services/rpc_client.dart';
import '../services/swap_service.dart';
import '../services/token_list_service.dart';
import '../services/token_service.dart';
import '../services/token_trust.dart';
import '../services/wallet_auth_service.dart';
import '../services/wallet_service.dart';
import '../utils/address_format.dart';
import '../utils/units.dart';

class WalletProvider extends ChangeNotifier {
  /// [walletService] ให้เทสต์ส่งตัวปลอมเข้ามาได้ — แอปจริงใช้ค่าเริ่มต้น
  WalletProvider({WalletService? walletService})
      : _walletService = walletService ?? WalletService();

  final WalletService _walletService;
  bool _disposed = false;

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  /// Sanitize error messages to prevent leaking RPC URLs, file paths, or stack traces
  static String _sanitizeError(Object e) {
    final msg = e.toString().replaceFirst(RegExp(r'^Exception:\s*'), '');
    // Strip URLs that might reveal RPC endpoints
    final sanitized = msg.replaceAll(RegExp(r'https?://[^\s]+'), '[server]');
    // Limit length to prevent stack traces reaching UI
    return sanitized.length > 200 ? '${sanitized.substring(0, 200)}...' : sanitized;
  }

  bool _isLoading = false;
  bool _isUnlocked = false;
  bool _hasWallet = false;
  String? _address;
  String? _mnemonic;
  String? _error;
  String? _lastTxHash;
  List<TxRecord> _txHistory = [];
  bool _isScanning = false;

  // ── ยอด TPIX ──
  // เก็บเป็น wei (BigInt) — null = ยังไม่เคยดึงสำเร็จ (ไม่ใช่ "0")
  // ดึงไม่สำเร็จ → คงค่าเดิม + ติดป้าย stale ห้ามทับด้วย 0
  BigInt? _balanceWei;
  bool _balanceStale = false;
  DateTime? _balanceUpdatedAt;

  // ── โทเค็น ──
  // ★ คีย์ทั้งสามชุดคือ TokenInfo.key (chainId:ที่อยู่) — wTPIX ใช้ที่อยู่เดียวกันทั้งบน TPIX Chain และ BSC
  List<TokenInfo> _tokens = [];
  Map<String, BigInt> _tokenBalancesRaw = {}; // TokenInfo.key → หน่วยย่อย
  Set<String> _staleTokenBalances = {}; // ดึงรอบล่าสุดไม่สำเร็จ (โชว์ค่าเดิม + ป้าย)
  Set<String> _missingContracts = {}; // สัญญาไม่มีบนเชนแล้ว (ซ่อนจากยอด)
  Map<String, String> _defaultTokenLogos = {}; // โลโก้จาก TPIX DEX

  // Multi-chain state
  int _activeChainId = 4289; // default: TPIX Chain
  Map<int, BigInt> _chainBalances = {}; // chainId → native balance (wei)

  // ── ราคา ── null = ยังไม่เคยได้ราคาจริงเลย (ห้ามเดา)
  PriceQuote? _priceQuote;
  bool _priceStale = false;

  Timer? _balanceTimer;
  Timer? _txPollTimer;
  Timer? _mnemonicClearTimer; // auto-clear mnemonic from memory
  String? _pendingTxHash;
  int _pollCount = 0;
  static const int _maxPolls = 100; // 100 x 3s = 5 min max
  bool _isRefreshing = false; // guard against overlapping balance refreshes
  bool _isPolling = false; // guard against overlapping tx polls

  // Getters
  bool get isLoading => _isLoading;
  bool get isUnlocked => _isUnlocked;
  bool get hasWallet => _hasWallet;
  String? get address => _address;
  String? get mnemonic => _mnemonic;
  String? get error => _error;
  String? get lastTxHash => _lastTxHash;

  /// ที่อยู่สำหรับโชว์ / คัดลอก / QR — แบบ checksum EIP-55 (กระดานเทรดบางเจ้าไม่รับตัวเล็กล้วน)
  /// ใช้ [address] (ตัวเล็ก) ต่อสำหรับเทียบ / คีย์ข้อมูลเหมือนเดิม — ดู utils/address_format.dart
  String? get displayAddress {
    final a = address; // ผ่าน getter (เทสต์ override ได้)
    if (a == null) return null;
    if (_displayAddressOf != a) {
      _displayAddressOf = a;
      _displayAddress = checksumAddress(a);
    }
    return _displayAddress;
  }

  String? _displayAddressOf;
  String? _displayAddress;

  String get shortAddress {
    final a = displayAddress;
    if (a == null || a.length < 12) return a ?? '';
    return '${a.substring(0, 6)}...${a.substring(a.length - 4)}';
  }
  List<TxRecord> get txHistory => _txHistory;
  bool get isScanning => _isScanning;

  /// ยอด TPIX แบบทศนิยม (แสดงผล) — ยังไม่รู้ยอด = 0 (ดู [hasBalance] ก่อนเสมอ)
  double get balance =>
      _balanceWei == null ? 0 : Units.toDouble(_balanceWei!, 18);

  /// ยอด TPIX หน่วย wei — ใช้เทียบ/ส่งเงิน (ไม่ผ่าน double)
  BigInt? get balanceWei => _balanceWei;

  /// เคยดึงยอดสำเร็จแล้วหรือยัง
  bool get hasBalance => _balanceWei != null;

  /// ยอดที่โชว์อยู่ไม่ใช่ล่าสุด (ดึงรอบหลังไม่สำเร็จ)
  bool get isBalanceStale => _balanceStale;
  DateTime? get balanceUpdatedAt => _balanceUpdatedAt;

  // Multi-wallet getters
  List<WalletInfo> get wallets => _walletService.wallets;
  int get walletCount => _walletService.walletCount;
  int get activeSlot => _walletService.activeSlot;
  WalletInfo? get activeWallet => _walletService.activeWallet;

  // Token getters
  /// โทเค็นทั้งหมดที่บันทึกไว้ (รวมตัวที่สัญญาหายแล้ว — ใช้ในส่วนจัดการโทเค็น)
  List<TokenInfo> get tokens => _tokens;

  /// โทเค็นที่ใช้งานได้ (สัญญายังอยู่) — ใช้แสดงยอด/เลือกส่ง
  List<TokenInfo> get activeTokens =>
      _tokens.where((t) => !_missingContracts.contains(t.key)).toList();

  /// โทเค็นที่สัญญาไม่มีบนเชนแล้ว (ต้องติดป้าย + ให้ลบได้แบบยืนยัน)
  List<TokenInfo> get missingContractTokens =>
      _tokens.where((t) => _missingContracts.contains(t.key)).toList();

  bool isTokenContractMissing(String contractAddress, {int chainId = 4289}) =>
      _missingContracts.contains(TokenInfo.keyOf(chainId, contractAddress));

  /// TokenInfo.key → ยอดแบบทศนิยม (เฉพาะตัวที่รู้ยอด)
  Map<String, double> get tokenBalances => {
        for (final t in activeTokens)
          if (_tokenBalancesRaw[t.key] case final raw?) t.key: Units.toDouble(raw, t.decimals),
      };

  double getTokenBalance(String contractAddress, {int chainId = 4289}) {
    final key = TokenInfo.keyOf(chainId, contractAddress);
    final raw = _tokenBalancesRaw[key];
    if (raw == null || _missingContracts.contains(key)) return 0;
    final t = _tokens.where((t) => t.key == key).firstOrNull;
    return t == null ? 0 : Units.toDouble(raw, t.decimals);
  }

  /// ยอดโทเค็นหน่วยย่อย — null = ยังไม่รู้
  BigInt? getTokenBalanceRaw(String contractAddress, {int chainId = 4289}) =>
      _tokenBalancesRaw[TokenInfo.keyOf(chainId, contractAddress)];

  bool isTokenBalanceStale(String contractAddress, {int chainId = 4289}) =>
      _staleTokenBalances.contains(TokenInfo.keyOf(chainId, contractAddress));

  /// รายการโทเค็นที่ยืนยันแล้วของ TPIX Chain (null = ยังไม่มี/ดึงไม่ได้)
  TokenList? get tokenList => TokenListService.current;

  /// โลโก้ของโทเค็น: รายการที่ยืนยันแล้ว (ถ้าอยู่ในรายการ) → ที่บันทึกไว้ → TPIX DEX → ค่าในตัวแอป
  String? tokenLogo(TokenInfo token) => TokenTrustService.resolveLogo(
        token,
        list: TokenListService.current,
        dexLogos: _defaultTokenLogos,
      );

  /// ยืนยันแล้ว / ยืนยันซอร์สโค้ด / ไม่ยืนยัน / ชื่อเลียนแบบ (ใช้ติดป้าย)
  /// — กฎเดียวกับหน้าเพิ่มโทเค็น: เหรียญที่เพิ่มจากรายการของ explorer ได้ป้ายเดียวกันบนหน้าโฮม
  TokenTrust tokenTrust(TokenInfo token) => TokenTrustService.trustOf(
        token,
        TokenListService.current,
        explorer: ExplorerTokenService.current,
      );

  // Chain getters
  int get activeChainId => _activeChainId;
  ChainConfig get activeChain => ChainConfig.byId(_activeChainId);
  Map<int, BigInt> get chainBalances => _chainBalances;

  /// Get native balance for a specific chain in human-readable format
  double getChainBalance(int chainId) {
    final bal = _chainBalances[chainId];
    if (bal == null || bal == BigInt.zero) return 0.0;
    final chain = ChainConfig.byId(chainId);
    return SwapService.formatAmount(bal, chain.decimals);
  }

  // Price getters
  /// ราคา TPIX/USD — null = ยังไม่เคยได้ราคาจริง (UI ต้องโชว์ "ไม่พร้อมใช้งาน")
  double? get tpixPrice => _priceQuote?.price;

  /// เปลี่ยนแปลงราคา TPIX 24 ชม. (%) จากเซิร์ฟเวอร์ — null = ไม่รู้ (ห้ามเดา)
  double? get tpixChange24h => _priceQuote?.change24h;

  /// ราคาที่โชว์เป็นราคาเก่า (ดึงล่าสุดไม่สำเร็จ)
  bool get isPriceStale => _priceStale;
  DateTime? get priceUpdatedAt => _priceQuote?.fetchedAt;

  /// มูลค่า TPIX ในกระเป๋าเป็น USD — null เมื่อยังไม่รู้ยอดหรือไม่รู้ราคา
  double? get portfolioValueUSD {
    final price = tpixPrice;
    if (price == null || _balanceWei == null) return null;
    return balance * price;
  }

  // ── มูลค่าเป็นเงิน fiat (ตั้งค่าได้ ค่าเริ่มต้นบาท) ──

  FiatCurrency get fiatCurrency => FiatService.currency;

  Future<void> setFiatCurrency(String code) async {
    if (code == FiatService.currency.code) return;
    await FiatService.setCurrency(code);
    if (_disposed) return;
    notifyListeners();
    // สกุลใหม่อาจยังไม่มีอัตรา (เช่นเปิดแอปครั้งแรกแบบออฟไลน์) → ลองดึง
    if (FiatService.usdRate == null && await FiatService.refresh(force: true) && !_disposed) {
      notifyListeners();
    }
  }

  /// USD → สกุลที่เลือก — null = ยังไม่มีอัตราจริง (ห้ามเดา)
  double? toFiat(double? usd) => FiatService.fromUsd(usd);

  String formatFiat(double value) => FiatService.format(value);

  /// ราคา USD ต่อ 1 เหรียญของโทเค็น — รู้เฉพาะ TPIX/wTPIX ตัวจริง (ราคา TPIX)
  /// และ USDT/USDC ตัวทางการ (1 USD) · อื่น ๆ = null (ไม่นับมูลค่า ไม่เดา)
  double? tokenUsdPrice(TokenInfo token) {
    if (ChainConfig.isTpixFamily(token.chainId, token.contractAddress)) return tpixPrice;
    if (ChainConfig.isOfficialStable(token.chainId, token.contractAddress)) return 1;
    return null;
  }

  /// มูลค่า USD ของโทเค็นในกระเป๋า — null เมื่อไม่รู้ยอดหรือไม่รู้ราคา
  double? tokenValueUsd(TokenInfo token) {
    final price = tokenUsdPrice(token);
    final raw = _tokenBalancesRaw[token.key];
    if (price == null || raw == null || _missingContracts.contains(token.key)) return null;
    return Units.toDouble(raw, token.decimals) * price;
  }

  /// มูลค่า USD ของเหรียญหลักบนเชนนั้น — null เมื่อไม่รู้ยอดหรือไม่รู้ราคา
  double? nativeValueUsd(int chainId) {
    if (chainId == ChainConfig.tpix.chainId) {
      // ยอด TPIX เป็น 0 = มูลค่า 0 จริง ไม่ต้องรอราคา (ไม่งั้นยอดรวมทั้งกระเป๋าติด "≥" ตลอด)
      return _balanceWei == BigInt.zero ? 0 : portfolioValueUSD;
    }
    final bal = _chainBalances[chainId];
    if (bal == BigInt.zero) return 0; // ไม่มีเหรียญ = 0 จริง ไม่ต้องรู้ราคา
    final price = FiatService.nativeUsd(ChainConfig.byId(chainId).symbol);
    if (bal == null || price == null) return null;
    return getChainBalance(chainId) * price;
  }

  /// มูลค่ารวม USD บนเชนนั้น (เหรียญหลัก + โทเค็นที่รู้ราคา)
  /// ไม่รู้ยอด/ราคาเหรียญหลัก = null (ไม่โชว์ยอดรวมที่ขาดไปครึ่งหนึ่ง)
  /// โทเค็นที่ไม่รู้ราคา (เหรียญอื่นที่ผู้ใช้เพิ่มเอง) ไม่นับ
  double? chainValueUsd(int chainId) {
    final native = nativeValueUsd(chainId);
    if (native == null) return null;
    var total = native;
    for (final t in activeTokens) {
      if (t.chainId != chainId) continue;
      total += tokenValueUsd(t) ?? 0;
    }
    return total;
  }

  /// มูลค่ารวม USD ของเหรียญทั้งกระเป๋า (ทุกเชน: เหรียญหลัก + โทเค็นที่รู้ราคา)
  /// complete=false = มีเชนที่ยังไม่รู้มูลค่า (ยอด/ราคายังไม่มา) → ยอดจริงอย่างน้อยเท่านี้
  /// ยังไม่รู้สักเชน = null (ไม่โชว์ 0 หลอก)
  ({double usd, bool complete})? get walletValueUsd {
    var sum = 0.0;
    var known = 0;
    for (final c in ChainConfig.all) {
      final v = chainValueUsd(c.chainId);
      if (v == null) continue;
      sum += v;
      known++;
    }
    if (known == 0) return null;
    return (usd: sum, complete: known == ChainConfig.all.length);
  }

  /// ยอดย่อสำหรับแสดงผล — ยังไม่เคยดึงสำเร็จ = "—" (ไม่ใช่ 0 ที่ทำให้ตกใจ)
  String get formattedBalance {
    if (_balanceWei == null) return '—';
    final b = balance;
    if (b >= 1000000) return '${(b / 1000000).toStringAsFixed(2)}M';
    if (b >= 1000) return '${(b / 1000).toStringAsFixed(2)}K';
    return b.toStringAsFixed(4);
  }

  /// Initialize — check if wallet exists + load last real price
  Future<void> init() async {
    _hasWallet = await _walletService.hasWallet();
    // ราคาจริงล่าสุดที่เคยได้ (ถ้ามี) — ติดป้ายว่าเก่าจนกว่าจะดึงใหม่สำเร็จ
    await PriceService.loadLastPrice();
    _priceQuote = PriceService.lastQuote;
    _priceStale = _priceQuote != null;
    await FiatService.load(); // สกุลเงินที่เลือก (ค่าเริ่มต้นบาท) + อัตราล่าสุดที่บันทึกไว้
    notifyListeners();
    // เปิดแอปครั้งแรก: ตั้งสกุลเงินตามประเทศที่อยู่ (GPS) — ไม่รอ ไม่บล็อกหน้าจอ
    unawaited(_autoPickFiat());
  }

  Future<void> _autoPickFiat() async {
    final code = await FiatAutoDetect.runOnce(hasExistingWallet: _hasWallet);
    if (code == null || _disposed) return;
    notifyListeners();
    // สกุลใหม่ยังไม่มีอัตรา → ดึงเลย (ไม่งั้นมูลค่าขึ้น "—" จนกว่าจะถึงรอบรีเฟรช)
    if (FiatService.usdRate == null && await FiatService.refresh(force: true) && !_disposed) {
      notifyListeners();
    }
  }

  /// ล้างข้อมูลที่ผูกกับกระเป๋าใบปัจจุบัน — เรียกทุกครั้งที่เปลี่ยน/ลบ/ล็อกกระเป๋า
  ///
  /// ★ ไม่ล้าง = หลังสลับกระเป๋า ถ้าดึงยอดใบใหม่ไม่สำเร็จ ระบบ "คงยอดเดิม"
  ///   ซึ่งเป็นยอดของอีกใบ — ผู้ใช้เห็นเงินผิดกระเป๋า
  void _clearWalletScopedState() {
    _balanceWei = null;
    _balanceStale = false;
    _balanceUpdatedAt = null;
    _tokens = [];
    _tokenBalancesRaw = {};
    _staleTokenBalances = {};
    _missingContracts = {};
    _chainBalances = {};
    _txHistory = [];
  }

  /// Clear mnemonic from memory after a timeout (for security)
  void _scheduleMnemonicClear() {
    _mnemonicClearTimer?.cancel();
    _mnemonicClearTimer = Timer(const Duration(seconds: 120), () {
      _mnemonic = null;
      notifyListeners();
    });
  }

  /// Create new wallet
  Future<Map<String, String>> createWallet({String? name}) async {
    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      final result = await _walletService.createWallet(name: name);
      _mnemonic = result['mnemonic'];
      _address = result['address'];
      _clearWalletScopedState();
      _scheduleMnemonicClear();
      return result;
    } catch (e) {
      _error = _sanitizeError(e);
      rethrow;
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  /// ย้อนกลับมาหน้าแรกก่อนตั้ง PIN (ยังไม่มีกระเป๋าบันทึกในเครื่อง) → ทิ้งกระเป๋าที่ยังไม่บันทึก
  /// เรียกจากหน้าเริ่มต้นก่อนสร้าง/นำเข้าทุกครั้ง · มีกระเป๋าในเครื่องแล้ว = ไม่ทำอะไร
  Future<void> discardUnsavedWallets({bool keepGeneratedSeed = false}) async {
    try {
      final discarded = await _walletService.discardUnsavedWallets(keepGeneratedSeed: keepGeneratedSeed);
      if (!discarded) return;
      _mnemonicClearTimer?.cancel();
      _mnemonic = null;
      _address = null;
      _clearWalletScopedState();
      notifyListeners();
    } catch (e) {
      debugPrint('discardUnsavedWallets: ${e.runtimeType}');
    }
  }

  /// Import from mnemonic
  Future<void> importFromMnemonic(String mnemonic, {String? name}) async {
    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      _address = await _walletService.importFromMnemonic(mnemonic, name: name);
      _mnemonic = mnemonic;
      _clearWalletScopedState();
      _scheduleMnemonicClear();
    } catch (e) {
      _error = _sanitizeError(e);
      rethrow;
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  /// Import from private key
  Future<void> importFromPrivateKey(String key, {String? name}) async {
    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      _address = await _walletService.importFromPrivateKey(key, name: name);
      _clearWalletScopedState();
    } catch (e) {
      _error = _sanitizeError(e);
      rethrow;
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  /// Save wallet with PIN
  Future<void> saveWallet(String pin) async {
    await _walletService.saveWallet(pin);
    _hasWallet = true;
    _isUnlocked = true;
    notifyListeners();
    _startBalanceRefresh();
  }

  /// Unlock wallet with PIN
  Future<bool> unlock(String pin) async {
    if (_isLoading) return false; // double-tap guard
    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      final success = await _walletService.unlockWallet(pin);
      if (success) {
        _isUnlocked = true;
        _address = _walletService.address;
        _mnemonic = _walletService.mnemonic;
        // Load data in background — don't block navigation
        _loadDataInBackground(pin: pin);
      } else {
        _error = 'Invalid PIN';
      }
      return success;
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  /// Unlock wallet using biometric token
  Future<bool> unlockWithBiometric() async {
    if (_isLoading) return false; // double-tap guard
    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      final success = await _walletService.unlockWithBiometric();
      if (success) {
        _isUnlocked = true;
        _address = _walletService.address;
        _mnemonic = _walletService.mnemonic;
        // Load data in background — don't block navigation
        _loadDataInBackground();
      }
      return success;
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  /// Load balance, TX history, tokens in background after unlock
  void _loadDataInBackground({String? pin}) async {
    final slot = _walletService.activeSlot; // capture current slot
    // Save biometric token if PIN was provided
    if (pin != null) {
      final bioService = BiometricService();
      if (await bioService.isEnabled()) {
        await _walletService.saveBiometricToken(pin);
      }
    }
    // Abort if wallet was switched during biometric save
    if (_walletService.activeSlot != slot || _disposed) return;
    // Load data concurrently — each notifies listeners when done
    await Future.wait([
      refreshBalance(),
      loadTxHistory(),
      loadTokens(),
    ]);
    if (_walletService.activeSlot != slot || _disposed) return;
    loadChainBalances();
    _startBalanceRefresh();
  }

  /// Save biometric token after successful PIN unlock
  Future<void> saveBiometricToken(String pin) async {
    await _walletService.saveBiometricToken(pin);
  }

  /// Clear biometric token
  Future<void> clearBiometricToken() async {
    await _walletService.clearBiometricToken();
  }

  /// Refresh balance + price (ไม่ throw — ล้มแล้วคงค่าเดิม + ติดป้าย)
  Future<void> refreshBalance() async {
    await Future.wait([_refreshNativeBalance(), refreshPrice()]);
  }

  Future<void> _refreshNativeBalance() async {
    final address = _walletService.address;
    if (address == null) return;
    try {
      final wei = await _walletService.getBalanceWei();
      // สลับกระเป๋าระหว่างรอ → ยอดนี้เป็นของอีกใบ ทิ้ง
      if (_walletService.address != address || _disposed) return;
      _balanceWei = wei;
      _balanceStale = false;
      _balanceUpdatedAt = DateTime.now();
    } catch (e) {
      if (_walletService.address != address || _disposed) return;
      // ★ คงยอดเดิมไว้ — แค่ติดป้ายว่าไม่อัปเดต (ห้ามกลายเป็น 0)
      _balanceStale = true;
      debugPrint('refreshBalance failed: ${e.runtimeType}');
    }
    notifyListeners();
  }

  /// ดึงราคาใหม่ — ไม่ได้ก็ใช้ราคาจริงล่าสุด + ติดป้ายว่าเก่า (ห้ามเดาราคา)
  Future<void> refreshPrice() async {
    // อัตราแลกเปลี่ยน/ราคาเหรียญหลักเชนอื่น มีแคชของตัวเอง (ไม่ยิงทุกรอบ)
    final (quote, _) = await (PriceService.fetchPrice(), FiatService.refresh()).wait;
    if (_disposed) return;
    if (quote != null) {
      _priceQuote = quote;
      _priceStale = false;
    } else {
      _priceQuote ??= PriceService.lastQuote;
      _priceStale = _priceQuote != null;
    }
    notifyListeners();
  }

  /// Send TPIX — [amountWei] หน่วย wei (BigInt), [expectedFrom] = ที่อยู่ที่ผู้ใช้ยืนยัน
  Future<String> sendTPIX(
    String toAddress,
    BigInt amountWei, {
    String? expectedFrom,
  }) async {
    _isLoading = true;
    _error = null;
    _lastTxHash = null;
    notifyListeners();

    try {
      final txHash = await _walletService.sendTPIX(
        toAddress: toAddress,
        amountWei: amountWei,
        expectedFrom: expectedFrom,
      );
      _lastTxHash = txHash;
      // ขึ้นเชนแล้ว — งานรีเฟรชหลังจากนี้ล้มต้องไม่กลายเป็น "ส่งไม่สำเร็จ" (ผู้ใช้จะกดส่งซ้ำ)
      await _afterBroadcast(() async {
        await refreshBalance();
        await loadTxHistory();
      });
      _startTxPolling(txHash);
      return txHash;
    } catch (e) {
      _error = _sanitizeError(e);
      rethrow;
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  /// ส่งโทเค็น ERC-20 — [amount] หน่วยย่อยของโทเค็น
  Future<String> sendToken(
    TokenInfo token,
    String toAddress,
    BigInt amount, {
    String? expectedFrom,
  }) async {
    _isLoading = true;
    _error = null;
    _lastTxHash = null;
    notifyListeners();

    try {
      final txHash = await _walletService.sendToken(
        tokenAddress: token.contractAddress,
        tokenSymbol: token.symbol,
        tokenDecimals: token.decimals,
        toAddress: toAddress,
        amount: amount,
        chainId: token.chainId,
        expectedFrom: expectedFrom,
      );
      _lastTxHash = txHash;
      await _afterBroadcast(() async {
        await refreshTokenBalances();
        await loadTxHistory();
      });
      _startTxPolling(txHash, chainId: token.chainId);
      return txHash;
    } catch (e) {
      _error = _sanitizeError(e);
      rethrow;
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  /// งานหลังส่งขึ้นเชนแล้ว — log อย่างเดียว ห้ามโยนต่อ
  Future<void> _afterBroadcast(Future<void> Function() work) async {
    try {
      await work();
    } catch (e) {
      debugPrint('post-broadcast refresh failed: ${e.runtimeType}');
    }
  }

  // ═══════════════════════════════════════════════════════════
  //  Cross-Chain EVM Transactions
  // ═══════════════════════════════════════════════════════════

  /// Sign and send a transaction on any EVM chain (BSC, Polygon, ETH, etc.)
  /// Used by swap screens for DEX interactions and bridge for fund transfers
  /// [historyAs] = แถวประวัติที่ควรโชว์แทนค่าเริ่มต้น (ดู [TxHistoryOverride])
  Future<String> sendEvmTransaction({
    required String rpcUrl,
    required int chainId,
    required String toAddress,
    BigInt? value,
    Uint8List? data,
    int? maxGas,
    BigInt? gasPrice,
    String? expectedFrom,
    TxHistoryOverride? historyAs,
  }) async {
    return _walletService.sendEvmTransaction(
      rpcUrl: rpcUrl,
      chainId: chainId,
      toAddress: toAddress,
      value: value,
      data: data,
      maxGas: maxGas,
      gasPrice: gasPrice,
      expectedFrom: expectedFrom,
      historyAs: historyAs,
    );
  }

  /// ค่าธรรมเนียมสูงสุดก่อนยืนยันคำขอจากเว็บ/แอปอื่น (WalletConnect / sign-tx) — ดู [WalletService.quoteEvmFee]
  Future<({BigInt gasPrice, int gas, bool affordable})> quoteEvmFee({
    required String rpcUrl,
    required int chainId,
    required String from,
    required String toAddress,
    BigInt? value,
    Uint8List? data,
    int? maxGas,
  }) =>
      _walletService.quoteEvmFee(
        rpcUrl: rpcUrl,
        chainId: chainId,
        from: from,
        toAddress: toAddress,
        value: value,
        data: data,
        maxGas: maxGas,
      );

  /// Check transaction status on any EVM chain
  /// รู้ผลแล้ว → อัปเดตแถวในประวัติด้วย (ธุรกรรมที่หน้าจออื่นรอผลเองไม่ผ่าน [_startTxPolling])
  Future<String?> checkEvmTxStatus(String rpcUrl, String txHash) async {
    final status = await _walletService.checkEvmTxStatus(rpcUrl, txHash);
    if (status != null) {
      // เขียนประวัติเบื้องหลัง — ช้า/ล้มต้องไม่กระทบผลของธุรกรรม
      unawaited(_afterBroadcast(() async {
        await _walletService.updateTxStatus(txHash, status);
        if (!_disposed) await loadTxHistory();
      }));
    }
    return status;
  }

  /// Sign a personal message (EIP-191) for wallet verification
  /// Used by WalletAuthService challenge-sign-verify flow
  Future<String> signPersonalMessage(String message) async =>
      _walletService.signPersonalMessage(message);

  /// เซ็นไบต์ดิบแบบ EIP-191 (personal_sign / eth_sign ของ WalletConnect)
  /// [expectedAddress] ไม่ตรงกับกระเป๋าที่เปิดอยู่ → WalletChangedException ไม่เซ็น
  Future<String> signPersonalMessageBytes(Uint8List message, {String? expectedAddress}) async =>
      _walletService.signPersonalMessageBytes(message, expectedAddress: expectedAddress);

  /// เซ็น digest ของ EIP-712 (ไม่มี prefix) — digest ต้องมาจาก [Eip712TypedData.digest] ที่แอปคำนวณเอง
  /// [expectedAddress] ไม่ตรงกับกระเป๋าที่เปิดอยู่ → WalletChangedException ไม่เซ็น
  Future<String> signTypedDataDigest(Uint8List digest, {required String expectedAddress}) async =>
      _walletService.signTypedDataDigest(digest, expectedAddress: expectedAddress);

  // ═══════════════════════════════════════════════════════════
  //  Multi-Chain Operations
  // ═══════════════════════════════════════════════════════════

  /// Switch active chain
  Future<void> switchChain(int chainId) async {
    _activeChainId = chainId;
    notifyListeners();
    await loadChainBalances();
  }

  /// Load native balances for all supported chains in parallel
  /// ดึงไม่ได้ → คงยอดเดิมของเชนนั้น (ห้ามทับด้วย 0)
  Future<void> loadChainBalances() async {
    final address = _address;
    if (address == null) return;
    final chains = ChainConfig.all.where((c) => c.chainId != 4289).toList();
    final results = await Future.wait(
      chains.map((chain) async {
        try {
          return MapEntry(chain.chainId, await RpcClient.forChain(chain).getBalance(address));
        } catch (_) {
          return null;
        }
      }),
    );
    if (_address != address) return; // สลับกระเป๋าระหว่างรอ
    for (final entry in results) {
      if (entry != null) _chainBalances[entry.key] = entry.value;
    }
    notifyListeners();
  }

  // ═══════════════════════════════════════════════════════════
  //  Multi-Wallet Operations
  // ═══════════════════════════════════════════════════════════

  /// Switch to another wallet
  Future<void> switchWallet(int slot) async {
    _isLoading = true;
    notifyListeners();

    try {
      WalletAuthService.clearSession(); // Clear auth on wallet switch
      await _walletService.switchWallet(slot);
      _address = _walletService.address;
      _clearWalletScopedState();
      notifyListeners();
      await refreshBalance();
      await loadTxHistory();
      await loadTokens();
      unawaited(loadChainBalances());
    } catch (e) {
      _error = _sanitizeError(e);
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  /// Add a new wallet from HD seed
  Future<Map<String, String>> addWallet({String? name}) async {
    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      final result = await _walletService.createWallet(name: name);
      _address = result['address'];
      _clearWalletScopedState();
      // เพิ่งสร้าง 12 คำชุดใหม่ (เครื่องนี้ไม่เคยมี seed) → ให้สถานะเท่ากับตอนปลดล็อก (unlock เก็บ 12 คำไว้ทั้งรอบ)
      // หน้าตั้งค่าจึงเปิดสำรอง 12 คำชุดนี้ได้ทันทีหลังใส่ PIN
      // ★ ไม่ตั้งเวลาล้างแบบ createWallet: ล้างแล้วหน้าตั้งค่าจะบอกว่า "ไม่มี Seed Phrase (นำเข้าด้วยคีย์)"
      //   จนกว่าจะปลดล็อกใหม่ ทั้งที่ผู้ใช้อาจยังจดคำชุดใหม่ไม่เสร็จ
      if (result['freshSeed'] == 'true') {
        _mnemonicClearTimer?.cancel();
        _mnemonic = result['mnemonic'];
      }
      await _walletService.persistWallets(); // Save wallet list (PIN already set)
      // กระเป๋า (และ 12 คำชุดใหม่ ถ้ามี) บันทึกลงเครื่องแล้ว → คืนผลให้ผู้เรียกทันที แล้วโหลดยอด/ประวัติเบื้องหลัง
      // ★ เดิมรอเน็ต (ยอด + ราคา) ก่อนคืนผล: ผู้ใช้ปิดแผ่นรายการกระเป๋าระหว่างรอได้ → ไม่มีใครแจ้งเรื่อง 12 คำชุดใหม่
      //   และถ้าโหลดล้ม หน้ารายการขึ้นว่า "ไม่สำเร็จ" ทั้งที่กระเป๋าถูกสร้างไปแล้ว
      unawaited(_loadAfterWalletAdded());
      return result;
    } catch (e) {
      _error = _sanitizeError(e);
      rethrow;
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  /// โหลดข้อมูลของกระเป๋าที่เพิ่งเพิ่ม — ล้มก็ไม่กระทบการสร้าง (รอบรีเฟรชถัดไปดึงใหม่เอง)
  Future<void> _loadAfterWalletAdded() async {
    try {
      await refreshBalance();
      await loadTxHistory();
      await loadTokens();
    } catch (e) {
      debugPrint('addWallet: load after add failed ${e.runtimeType}');
    } finally {
      if (!_disposed) notifyListeners();
    }
  }

  /// Rename a wallet
  Future<void> renameWallet(int slot, String newName) async {
    await _walletService.renameWallet(slot, newName);
    notifyListeners();
  }

  /// Delete a wallet
  Future<void> deleteWalletBySlot(int slot) async {
    WalletAuthService.clearSession(); // Clear auth on slot delete
    final previousAddress = _address;
    await _walletService.deleteWalletBySlot(slot);
    // ช่องนี้จะถูกแจกให้กระเป๋าใบใหม่ซ้ำ → ล้างโทเค็นของช่อง + บันทึก "เคยเพิ่มเหรียญมาตรฐานแล้ว"
    // (ไม่ล้าง = กระเป๋าใหม่ได้รายการเหรียญของใบเก่า และไม่ได้เหรียญที่ใบเก่าเคยลบ)
    // ล้มก็ไม่ขวางการลบกระเป๋า — แค่ log ไว้
    try {
      await DbService.deleteTokensForSlot(slot);
      await TokenService.forgetDefaultTokens(slot);
    } catch (e) {
      debugPrint('deleteWallet: token cleanup failed ${e.runtimeType}');
    }
    _address = _walletService.address;
    if (_address != previousAddress) _clearWalletScopedState();
    if (_walletService.walletCount > 0) {
      await refreshBalance();
      await loadTxHistory();
      await loadTokens();
    } else {
      _clearWalletScopedState();
    }
    _hasWallet = _walletService.walletCount > 0;
    notifyListeners();
  }

  // ═══════════════════════════════════════════════════════════
  //  Transaction History
  // ═══════════════════════════════════════════════════════════

  /// Load tx history from local storage
  Future<void> loadTxHistory() async {
    final slot = _walletService.activeSlot;
    final list = await _walletService.getActiveTxHistory();
    if (_walletService.activeSlot != slot) return;
    _txHistory = list;
    notifyListeners();
  }

  /// ดึงประวัติจาก explorer (ถอยไปสแกนบล็อกถ้า explorer ใช้ไม่ได้)
  Future<void> scanTransactions({int blockCount = 50}) async {
    if (_isScanning) return;
    _isScanning = true;
    notifyListeners();

    // explorer เห็นแค่เชน TPIX — แถวที่ยังรอ (สวอป/โอนบน BSC/Polygon/ETH) ต้องถามใบเสร็จจากเชนเอง
    await Future.wait([
      _afterBroadcast(() async {
        if (await _walletService.resolvePendingTxs()) await loadTxHistory();
      }),
      _afterBroadcast(() async {
        await _walletService.syncHistory(blockCount: blockCount);
        await loadTxHistory();
      }),
    ]);
    if (_disposed) return;

    _isScanning = false;
    notifyListeners();
  }

  // ═══════════════════════════════════════════════════════════
  //  Custom Tokens
  // ═══════════════════════════════════════════════════════════

  /// Load tokens from SQLite (+ โทเค็นมาตรฐานของ TPIX Chain ครั้งแรก, ตรวจสัญญาที่หายไป)
  Future<void> loadTokens() async {
    final slot = _walletService.activeSlot;
    final list = await DbService.getTokensForSlot(slot);
    if (_walletService.activeSlot != slot || _disposed) return;
    _tokens = list;
    notifyListeners();
    // งานที่ต้องรอเน็ต ทำเบื้องหลัง — ไม่ให้รายการโทเค็นรอ API
    unawaited(refreshTokenBalances());
    unawaited(_syncTokensInBackground(slot));
    unawaited(refreshTokenList());
  }

  /// โหลดรายการโทเค็นที่ยืนยันแล้ว (แคชในเครื่องก่อน เก่าเกิน 6 ชม.ค่อยดึงใหม่)
  /// + รายการจาก explorer ตามแคช 1 ชม. ของมันเอง (ไม่บังคับดึงใหม่จากตรงนี้ — ปุ่มลองใหม่อยู่ที่หน้าเพิ่มโทเค็น)
  /// — ได้ชุดใหม่ก็วาดโลโก้/ป้ายใหม่ · ไม่ผูกกับกระเป๋าใบไหน · ไม่ throw
  Future<void> refreshTokenList({bool force = false}) async {
    final list = TokenListService.current, explorer = ExplorerTokenService.current;
    // มีเหรียญบนเชนอื่น → ต้องมีรายการมาตรฐานของเชนนั้นไว้ติดป้าย (แคช 24 ชม. — ไม่มีก็ยังใช้เหรียญในตัวแอป)
    final otherChains = {for (final t in _tokens) if (t.chainId != TokenListService.chainId) t.chainId};
    final publicBefore = [for (final c in otherChains) PublicTokenListService.forChain(c)];
    final (listAfter, explorerAfter, _) = await (
      TokenListService.load(forceRefresh: force),
      ExplorerTokenService.load(),
      otherChains.isEmpty ? Future<void>.value() : PublicTokenListService.load(),
    ).wait;
    final publicAfter = [for (final c in otherChains) PublicTokenListService.forChain(c)];
    final publicSame = [for (var i = 0; i < publicBefore.length; i++) identical(publicBefore[i], publicAfter[i])]
        .every((same) => same);
    if (_disposed || (identical(list, listAfter) && identical(explorer, explorerAfter) && publicSame)) return;
    notifyListeners();
  }

  Future<void> _syncTokensInBackground(int slot) async {
    try {
      // 1. เพิ่ม USDT ฯลฯ ของ TPIX Chain ให้ครั้งเดียวต่อกระเป๋า
      final before = _tokens.length;
      final defaults = await TokenService.ensureDefaultTokens(slot);
      if (_walletService.activeSlot != slot || _disposed) return;
      _defaultTokenLogos = {
        for (final d in defaults)
          if (d.logoUrl != null) d.address.toLowerCase(): d.logoUrl!,
      };
      final list = await DbService.getTokensForSlot(slot);
      if (_walletService.activeSlot != slot || _disposed) return;
      _tokens = list;

      // 2. ตรวจว่าสัญญายังอยู่ไหม — ตัวที่ตรวจไม่ได้คงสถานะเดิม
      final check = await TokenService.checkContracts(list);
      if (_walletService.activeSlot != slot || _disposed) return;
      // checkContracts ตรวจเฉพาะ TPIX Chain และคืนเป็นที่อยู่ → แปลงเป็นคีย์ของเชนนั้น
      String key(String addr) => TokenInfo.keyOf(ChainConfig.tpix.chainId, addr);
      _missingContracts = {
        ..._missingContracts.difference(check.present.map(key).toSet()),
        ...check.missing.map(key),
      };
      notifyListeners();
      if (list.length != before || check.missing.isNotEmpty) {
        await refreshTokenBalances();
      }
    } catch (e) {
      debugPrint('syncTokens: ${e.runtimeType}');
    }
  }

  /// Refresh all token balances — ตัวที่ดึงไม่ได้คงยอดเดิม + ติดป้าย stale
  Future<void> refreshTokenBalances() async {
    final address = _walletService.address;
    final targets = activeTokens;
    if (address == null || targets.isEmpty) return;
    final result = await TokenService.getBalances(targets, address);
    if (_walletService.address != address || _disposed) return;
    _tokenBalancesRaw = {..._tokenBalancesRaw, ...result.balances};
    _staleTokenBalances = result.failed;
    notifyListeners();
  }

  /// Remove a token (UI ต้องถามยืนยันก่อนเรียกเสมอ)
  /// [chainId] ต้องเป็นเชนของโทเค็นนั้น — ของเดิมลบได้แค่บน TPIX Chain (โทเค็นเชนอื่นลบไม่ออก)
  Future<void> removeToken(String contractAddress, {int chainId = 4289}) async {
    await DbService.removeToken(contractAddress, _walletService.activeSlot, chainId: chainId);
    final key = TokenInfo.keyOf(chainId, contractAddress);
    _tokenBalancesRaw.remove(key);
    _staleTokenBalances.remove(key);
    _missingContracts.remove(key);
    await loadTokens();
  }

  // ═══════════════════════════════════════════════════════════
  //  TX Status Polling
  // ═══════════════════════════════════════════════════════════

  /// [chainId] = เชนที่ธุรกรรมนี้ขึ้นจริง (โทเค็นบน BSC/Polygon/ETH ต้องถามเชนนั้น)
  void _startTxPolling(String txHash, {int chainId = 4289}) {
    _txPollTimer?.cancel();
    _pendingTxHash = txHash;
    _pollCount = 0;
    final pollSlot = _walletService.activeSlot; // capture slot at send time

    _txPollTimer = Timer.periodic(
      const Duration(seconds: 3),
      (_) async {
        if (_isPolling) return; // prevent overlapping polls
        _isPolling = true;
        try {
          _pollCount++;
          if (_pollCount > _maxPolls || _pendingTxHash == null) {
            _txPollTimer?.cancel();
            return;
          }

          final status =
              await _walletService.checkTransactionStatus(_pendingTxHash!, chainId: chainId);
          if (status != null) {
            await _walletService.updateTxStatus(_pendingTxHash!, status, slot: pollSlot);
            await loadTxHistory();
            await refreshBalance();
            await refreshTokenBalances();
            _txPollTimer?.cancel();
            _pendingTxHash = null;
          }
        } finally {
          _isPolling = false;
        }
      },
    );
  }

  /// Lock wallet
  void lock() {
    _walletService.lock();
    WalletAuthService.clearSession(); // Clear auth on lock
    _isUnlocked = false;
    _mnemonic = null; // clear sensitive data immediately
    _balanceTimer?.cancel();
    _txPollTimer?.cancel();
    _mnemonicClearTimer?.cancel();
    _pendingTxHash = null;
    _clearWalletScopedState();
    _activeChainId = 4289;
    notifyListeners();
  }

  /// Delete ALL wallets
  Future<void> deleteWallet() async {
    WalletAuthService.clearSession(); // Clear auth on delete
    await _walletService.deleteWallet();
    // เครื่องหมาย "เพิ่มเหรียญมาตรฐานแล้ว" อยู่ใน prefs ต่อช่อง — ไม่ล้าง = กระเป๋าใหม่ไม่ได้ TPIX/USDT
    try {
      await TokenService.forgetAllDefaultTokens();
    } catch (e) {
      debugPrint('deleteWallet: token marker cleanup failed ${e.runtimeType}');
    }
    _hasWallet = false;
    _isUnlocked = false;
    _address = null;
    _mnemonic = null;
    _clearWalletScopedState();
    _activeChainId = 4289;
    _balanceTimer?.cancel();
    _txPollTimer?.cancel();
    _pendingTxHash = null;
    notifyListeners();
  }

  void _startBalanceRefresh() {
    _balanceTimer?.cancel();
    _balanceTimer = Timer.periodic(
      const Duration(seconds: 15),
      (_) async {
        if (_isRefreshing) return; // prevent overlapping refreshes
        _isRefreshing = true;
        try {
          await refreshBalance();
          await refreshTokenBalances();
        } finally {
          _isRefreshing = false;
        }
      },
    );
  }

  @override
  void dispose() {
    _disposed = true;
    _balanceTimer?.cancel();
    _txPollTimer?.cancel();
    _mnemonicClearTimer?.cancel();
    _walletService.dispose();
    super.dispose();
  }
}
