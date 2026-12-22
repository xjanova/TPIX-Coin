import 'dart:typed_data';
import 'package:hex/hex.dart';
import '../models/chain_config.dart';
import 'rpc_client.dart';
import 'tpix_dex_service.dart' show TpixDexMath;

/// ขอราคาไม่ได้ — แยก "ไม่มีสภาพคล่อง" ออกจาก "ติดต่อเชนไม่ได้" (หน้าจอบอกผู้ใช้คนละอย่าง)
enum SwapQuoteError { noLiquidity, unreachable }

class SwapQuoteException implements Exception {
  const SwapQuoteException(this.code);
  final SwapQuoteError code;

  @override
  String toString() => 'SwapQuoteException(${code.name})';
}

/// ราคาจาก router ของ BSC/Polygon/Ethereum พร้อมเส้นทางและราคากลางไว้วัดผลกระทบต่อราคา
class SwapQuote {
  const SwapQuote({
    required this.amountIn,
    required this.amountOut,
    required this.path,
    this.viaSymbol,
    this.refIn,
    this.refOut,
  });

  final BigInt amountIn;
  final BigInt amountOut;

  /// เส้นทางที่ได้ราคาดีที่สุด — ธุรกรรมต้องใช้เส้นทางเดียวกับที่ขอราคา
  final List<String> path;

  /// เหรียญคั่นกลาง (WBNB/USDT/...) — null = คู่ตรง
  final String? viaSymbol;

  /// ราคากลางของเส้นทางนี้ — null = วัดผลกระทบไม่ได้ (ห้ามส่ง)
  final BigInt? refIn;
  final BigInt? refOut;

  bool get impactKnown => refIn != null && refOut != null;

  int? get impactBps => impactKnown
      ? TpixDexMath.impactBps(amountIn: amountIn, amountOut: amountOut, refIn: refIn!, refOut: refOut!)
      : null;

  /// เกินเพดาน 10% — กติกาเดียวกับ TPIX DEX
  bool get exceedsImpactLimit =>
      impactKnown &&
      TpixDexMath.exceedsImpact(amountIn: amountIn, amountOut: amountOut, refIn: refIn!, refOut: refOut!);

  bool get sendable => impactKnown && !exceedsImpactLimit && amountOut > BigInt.zero;
}

/// DEX swap service — UniswapV2-compatible routers
/// Supports PancakeSwap (BSC), QuickSwap (Polygon), Uniswap V2 (ETH)
class SwapService {
  // UniswapV2Router02 function selectors
  static const _getAmountsOut = '0xd06ca61f';
  static const _swapExactTokensForTokens = '0x38ed1739';
  static const _swapExactETHForTokens = '0x7ff36ab5';
  static const _swapExactTokensForETH = '0x18cbafe5';

  // ERC-20 function selectors
  static const _approve = '0x095ea7b3';
  static const _allowance = '0xdd62ed3e';
  static const _balanceOf = '0x70a08231';

  // ================================================================
  // Quote
  // ================================================================

  /// ขอราคาจาก router: ลองคู่ตรง + ผ่าน wrapped native / USDT / USDC แล้วเลือกเส้นทางที่ได้มากสุด
  ///
  /// throws [SwapQuoteException] — ไม่มีเส้นทางเลย = noLiquidity · ถามได้ไม่ครบทุกเส้นทาง = unreachable
  static Future<SwapQuote> getQuote({
    required ChainConfig chain,
    required String tokenIn,
    required String tokenOut,
    required BigInt amountIn,
  }) async {
    final router = chain.dexRouterAddress;
    if (router == null || amountIn <= BigInt.zero) throw const SwapQuoteException(SwapQuoteError.noLiquidity);

    // null = revert (ไม่มีพูลบนเส้นทางนี้) · โหนดไม่ได้ตอบราคาจริง = ลองซ้ำหนึ่งครั้งแล้ว throw unreachable
    // ★ ห้ามข้ามเส้นทางที่ "ยังไม่รู้": เส้นทางที่เหลืออาจแย่กว่ามาก และวัดผลกระทบเทียบกับตัวมันเองไม่เห็น
    Future<List<BigInt>?> ask(BigInt amount, List<String> path, {bool retry = true}) async {
      try {
        return await _amountsOut(chain, router, amount, path);
      } on RpcException catch (e) {
        if (e.isRevert) return null;
      } on RpcUnavailableException {
        throw const SwapQuoteException(SwapQuoteError.unreachable); // ลองครบทุก RPC แล้ว
      } on FormatException {
        // ผลผิดรูป — ลองซ้ำแบบเดียวกัน
      }
      if (!retry) throw const SwapQuoteException(SwapQuoteError.unreachable);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      return ask(amount, path, retry: false);
    }

    final routes = _routes(chain, tokenIn, tokenOut);
    final results = await Future.wait(routes.map((r) => ask(amountIn, r.path)));
    var best = -1;
    for (var i = 0; i < routes.length; i++) {
      final out = results[i]?.last;
      if (out == null || out <= BigInt.zero) continue;
      if (best < 0 || out > results[best]!.last) best = i;
    }
    if (best < 0) throw const SwapQuoteException(SwapQuoteError.noLiquidity);

    final path = routes[best].path;
    final ref = await probeReference(amountIn, (amount) => ask(amount, path));
    return SwapQuote(
      amountIn: amountIn,
      amountOut: results[best]!.last,
      path: path,
      viaSymbol: routes[best].via,
      refIn: ref?.refIn,
      refOut: ref?.refOut,
    );
  }

  /// ราคากลางจาก quote ก้อนจิ๋ว (1/1000 ของไม้) — null = วัดไม่ได้
  ///
  /// router ปัดเศษลงทุกฮอป: ก้อนที่เล็กจนได้ไม่กี่หน่วยทำให้ราคากลางต่ำเกินจริง = ผลกระทบดูน้อยกว่าจริง
  /// → ผลน้อยกว่า 1000 หน่วยใช้ก้อนใหญ่ขึ้น และชดเชยเศษที่ถูกปัดเสมอ (คลาดไปทางเตือนมากกว่า)
  static Future<({BigInt refIn, BigInt refOut})?> probeReference(
    BigInt amountIn,
    Future<List<BigInt>?> Function(BigInt amount) amountsOut,
  ) async {
    ({BigInt refIn, BigInt refOut})? ref;
    for (final divisor in const [1000, 100, 10]) {
      final probe = amountIn ~/ BigInt.from(divisor);
      if (probe <= BigInt.zero) continue;
      final amounts = await amountsOut(probe);
      if (amounts == null || amounts.length < 2) return null;
      final hops = amounts.skip(1);
      if (hops.any((a) => a <= BigInt.zero)) continue;
      var out = amounts.last;
      for (final a in hops) {
        out = (out * (a + BigInt.one) + a - BigInt.one) ~/ a;
      }
      ref = (refIn: probe, refOut: out);
      if (hops.every((a) => a >= BigInt.from(1000))) break;
    }
    return ref;
  }

  static Future<List<BigInt>> _amountsOut(
      ChainConfig chain, String router, BigInt amountIn, List<String> path) async {
    // getAmountsOut(uint256 amountIn, address[] path)
    final amountHex = amountIn.toRadixString(16).padLeft(64, '0');
    const pathOffset = '0000000000000000000000000000000000000000000000000000000000000040';
    final result = await RpcClient.forChain(chain)
        .ethCall(router, '$_getAmountsOut$amountHex$pathOffset${_encodePath(path)}');
    final raw = result?.replaceFirst('0x', '') ?? '';
    // offset(32) + length(32) + สมาชิกละ 32 — ต้องครบเท่าจำนวนเหรียญในเส้นทาง
    if (raw.length < 128 + 64 * path.length ||
        BigInt.parse(raw.substring(64, 128), radix: 16) != BigInt.from(path.length)) {
      throw const FormatException('getAmountsOut: unexpected result');
    }
    return [
      for (var i = 0; i < path.length; i++)
        BigInt.parse(raw.substring(128 + 64 * i, 192 + 64 * i), radix: 16),
    ];
  }

  static String _encodePath(List<String> path) =>
      path.length.toRadixString(16).padLeft(64, '0') +
      path.map((a) => a.toLowerCase().replaceFirst('0x', '').padLeft(64, '0')).join();

  // ================================================================
  // Allowance & Approval
  // ================================================================

  /// allowance ที่ให้ router — อ่านไม่ได้ = throw (เดาเป็น 0 จะชวนอนุมัติซ้ำ เสียค่าแก๊สฟรี)
  static Future<BigInt> checkAllowance({
    required ChainConfig chain,
    required String tokenAddress,
    required String ownerAddress,
  }) async {
    if (chain.dexRouterAddress == null) return BigInt.zero;
    final owner = ownerAddress.toLowerCase().replaceFirst('0x', '').padLeft(64, '0');
    final spender = chain.dexRouterAddress!.toLowerCase().replaceFirst('0x', '').padLeft(64, '0');
    return _readUint(chain, tokenAddress, '$_allowance$owner$spender');
  }

  /// Build approval transaction data
  static Uint8List buildApproveData(String spenderAddress, BigInt amount) {
    final spender = spenderAddress.toLowerCase().replaceFirst('0x', '').padLeft(64, '0');
    final amountHex = amount.toRadixString(16).padLeft(64, '0');
    final hex = '${_approve.replaceFirst('0x', '')}$spender$amountHex';
    return Uint8List.fromList(HEX.decode(hex));
  }

  // ================================================================
  // Swap Execution
  // ================================================================

  /// Build swap transaction data — [path] ต้องเป็นเส้นทางของ quote ที่ผู้ใช้ยืนยัน
  static Uint8List buildSwapData({
    required List<String> path,
    required String tokenIn,
    required String tokenOut,
    required BigInt amountIn,
    required BigInt amountOutMin,
    required String recipientAddress,
  }) {
    final isFromNative = tokenIn.toLowerCase() == TokenDef.nativeAddress.toLowerCase();
    final isToNative = tokenOut.toLowerCase() == TokenDef.nativeAddress.toLowerCase();
    final deadline = (DateTime.now().millisecondsSinceEpoch ~/ 1000 + 1200).toRadixString(16).padLeft(64, '0'); // 20 min

    String selector;
    String params;

    if (isFromNative) {
      // swapExactETHForTokens(uint amountOutMin, address[] path, address to, uint deadline)
      selector = _swapExactETHForTokens.replaceFirst('0x', '');
      final amountOutHex = amountOutMin.toRadixString(16).padLeft(64, '0');
      const pathOffset = '0000000000000000000000000000000000000000000000000000000000000080';
      final toAddr = recipientAddress.toLowerCase().replaceFirst('0x', '').padLeft(64, '0');
      params = '$amountOutHex$pathOffset$toAddr$deadline${_encodePath(path)}';
    } else if (isToNative) {
      // swapExactTokensForETH(uint amountIn, uint amountOutMin, address[] path, address to, uint deadline)
      selector = _swapExactTokensForETH.replaceFirst('0x', '');
      final amountInHex = amountIn.toRadixString(16).padLeft(64, '0');
      final amountOutHex = amountOutMin.toRadixString(16).padLeft(64, '0');
      const pathOffset = '00000000000000000000000000000000000000000000000000000000000000a0';
      final toAddr = recipientAddress.toLowerCase().replaceFirst('0x', '').padLeft(64, '0');
      params = '$amountInHex$amountOutHex$pathOffset$toAddr$deadline${_encodePath(path)}';
    } else {
      // swapExactTokensForTokens(uint amountIn, uint amountOutMin, address[] path, address to, uint deadline)
      selector = _swapExactTokensForTokens.replaceFirst('0x', '');
      final amountInHex = amountIn.toRadixString(16).padLeft(64, '0');
      final amountOutHex = amountOutMin.toRadixString(16).padLeft(64, '0');
      const pathOffset = '00000000000000000000000000000000000000000000000000000000000000a0';
      final toAddr = recipientAddress.toLowerCase().replaceFirst('0x', '').padLeft(64, '0');
      params = '$amountInHex$amountOutHex$pathOffset$toAddr$deadline${_encodePath(path)}';
    }

    return Uint8List.fromList(HEX.decode('$selector$params'));
  }

  /// Calculate minimum output with slippage
  static BigInt applySlippage(BigInt amountOut, double slippagePercent) {
    final factor = ((1 - slippagePercent / 100) * 10000).round();
    return amountOut * BigInt.from(factor) ~/ BigInt.from(10000);
  }

  /// ยอดเหรียญหลัก — อ่านไม่ได้ = throw (ห้ามคืน 0: ผู้ใช้จะเห็นเหมือนเงินหาย) · สลับ RPC สำรองให้เอง
  static Future<BigInt> getNativeBalance(ChainConfig chain, String address) =>
      RpcClient.forChain(chain).getBalance(address);

  /// ยอด ERC-20 — อ่านไม่ได้ = throw เหมือนกัน
  static Future<BigInt> getTokenBalance(ChainConfig chain, String tokenAddress, String walletAddress) {
    final owner = walletAddress.toLowerCase().replaceFirst('0x', '').padLeft(64, '0');
    return _readUint(chain, tokenAddress, '$_balanceOf$owner');
  }

  /// ราคาแก๊ส — อ่านไม่ได้ = 0 (ผู้เรียกถือว่า "ไม่รู้" แล้วให้ตัวส่งถามโหนดเอง)
  static Future<BigInt> getGasPrice(ChainConfig chain) async {
    if (chain.isGasless) return BigInt.zero;
    try {
      return await RpcClient.forChain(chain).getGasPrice();
    } catch (_) {
      return BigInt.zero;
    }
  }

  // ================================================================
  // Helpers
  // ================================================================

  /// เส้นทางที่ลอง: คู่ตรง แล้วผ่านเหรียญสภาพคล่องหลักของเชน (wrapped native · USDT · USDC)
  static List<({List<String> path, String? via})> _routes(ChainConfig chain, String tokenIn, String tokenOut) {
    final wrapped = chain.wrappedNativeAddress?.toLowerCase();
    String? leg(String t) => t.toLowerCase() == TokenDef.nativeAddress ? wrapped : t.toLowerCase();
    final a = leg(tokenIn);
    final b = leg(tokenOut);
    if (a == null || b == null || a == b) return const [];
    final mids = <String, String>{
      ?wrapped: 'W${chain.symbol}',
      for (final t in chain.knownTokens) t.address.toLowerCase(): t.symbol,
    };
    return [
      (path: [a, b], via: null),
      for (final m in mids.entries)
        if (m.key != a && m.key != b) (path: [a, m.key, b], via: m.value),
    ];
  }

  static Future<BigInt> _readUint(ChainConfig chain, String to, String data) async {
    final out = await RpcClient.forChain(chain).ethCall(to, data);
    if (out == null || out.length < 66) throw const FormatException('eth_call: empty result');
    return BigInt.parse(out.substring(2, 66), radix: 16);
  }

  /// Format BigInt amount to human-readable double
  static double formatAmount(BigInt amount, int decimals) {
    if (amount == BigInt.zero) return 0.0;
    final divisor = BigInt.from(10).pow(decimals);
    final whole = amount ~/ divisor;
    final frac = amount % divisor;
    final fracStr = frac.toString().padLeft(decimals, '0');
    final displayDecimals = fracStr.length < 8 ? fracStr.length : 8;
    return double.parse('$whole.${fracStr.substring(0, displayDecimals)}');
  }

  /// Parse human-readable amount to BigInt
  static BigInt parseAmount(String amount, int decimals) {
    if (amount.isEmpty) return BigInt.zero;
    final parts = amount.split('.');
    final whole = BigInt.parse(parts[0].isEmpty ? '0' : parts[0]);
    final frac = parts.length > 1 ? parts[1].padRight(decimals, '0').substring(0, decimals) : '0'.padRight(decimals, '0');
    return whole * BigInt.from(10).pow(decimals) + BigInt.parse(frac);
  }
}
