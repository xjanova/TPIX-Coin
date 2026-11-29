import 'package:flutter/material.dart';

/// Token definition for pre-loaded known tokens
class TokenDef {
  final String address;
  final String name;
  final String symbol;
  final int decimals;
  final String? logoUrl;

  const TokenDef({
    required this.address,
    required this.name,
    required this.symbol,
    required this.decimals,
    this.logoUrl,
  });

  bool get isNative => address == nativeAddress;
  static const nativeAddress = '0x0000000000000000000000000000000000000000';
}

/// Chain configuration for multi-chain support
class ChainConfig {
  final int chainId;
  final String name;
  final String shortName;
  final String symbol;
  final int decimals;
  final String rpcUrl;
  final List<String> fallbackRpcs;
  final String explorerUrl;
  final String? dexRouterAddress;
  final String? wrappedNativeAddress;
  final String? bridgeAddress;
  final bool isGasless;
  final Color color;
  final String? trustWalletSlug; // for icon CDN
  final List<TokenDef> knownTokens;

  const ChainConfig({
    required this.chainId,
    required this.name,
    required this.shortName,
    required this.symbol,
    this.decimals = 18,
    required this.rpcUrl,
    this.fallbackRpcs = const [],
    required this.explorerUrl,
    this.dexRouterAddress,
    this.wrappedNativeAddress,
    this.bridgeAddress,
    this.isGasless = false,
    required this.color,
    this.trustWalletSlug,
    this.knownTokens = const [],
  });

  /// Native token as a TokenDef
  TokenDef get nativeToken => TokenDef(
        address: TokenDef.nativeAddress,
        name: name,
        symbol: symbol,
        decimals: decimals,
        logoUrl: chainLogoUrl,
      );

  /// All available tokens (native + known)
  List<TokenDef> get allTokens => [nativeToken, ...knownTokens];

  /// RPC ทั้งหมดตามลำดับที่ควรลอง: ตัวหลักก่อน แล้วค่อยสำรอง (ไม่ซ้ำ)
  /// RpcClient ใช้ลิสต์นี้สลับเองเมื่อตัวหลักติดต่อไม่ได้
  List<String> get rpcUrls => [
        rpcUrl,
        ...fallbackRpcs.where((u) => u != rpcUrl),
      ];

  /// Chain logo URL from Trust Wallet CDN
  String? get chainLogoUrl => trustWalletSlug != null
      ? 'https://raw.githubusercontent.com/trustwallet/assets/master/blockchains/$trustWalletSlug/info/logo.png'
      : null;

  /// Token logo URL from Trust Wallet CDN
  String? tokenLogoUrl(String contractAddress) => trustWalletSlug != null
      ? 'https://raw.githubusercontent.com/trustwallet/assets/master/blockchains/$trustWalletSlug/assets/$contractAddress/logo.png'
      : null;

  /// Whether swap is supported on this chain
  bool get hasSwap => dexRouterAddress != null;

  /// Whether bridge is supported
  bool get hasBridge => bridgeAddress != null;

  // ================================================================
  // Static chain registry
  // ================================================================

  static ChainConfig byId(int chainId) =>
      all.firstWhere((c) => c.chainId == chainId, orElse: () => tpix);

  static final List<ChainConfig> all = [tpix, bsc, polygon, ethereum];

  /// USDT บน TPIX Chain (สัญญาหลัง re-genesis — 6 ทศนิยมเหมือน USDT ตัวจริง)
  static const tpixUsdtAddress = '0x0A4Ee87551eF041f3EecFBBfdcfFC1B46a4878f1';

  /// Wrapped TPIX — ที่อยู่เดียวกันทั้งบน TPIX Chain (WTPIX, WETH9) และ BSC (wTPIX BEP-20 ของสะพาน)
  /// ตรวจสดบนเชน 2026-11-29: ทั้งสองตัว 18 ทศนิยม ชื่อ "Wrapped TPIX"
  /// ★ ที่อยู่ซ้ำข้ามเชน → ทุกที่ที่เก็บยอด/สถานะโทเค็นต้องใช้คีย์ chainId + ที่อยู่ ([TokenInfo.keyOf])
  static const wtpixAddress = '0x0A3dB168aF6b85e61D81CA78C608BDadAC832DFF';

  /// เชนที่มี wTPIX (เหรียญ TPIX ของเราบนเชนนั้น)
  static const wtpixChainIds = {4289, 56};

  /// โทเค็นที่ทุกกระเป๋าได้อัตโนมัติ (เพิ่มครั้งเดียวต่อกระเป๋า ลบเองแล้วไม่โผล่กลับ)
  /// = เหรียญ TPIX ของเราบนเชนนั้น (wTPIX) + USDT · TPIX native แสดงเป็นแถวเหรียญหลักอยู่แล้ว
  static List<TokenDef> autoTokensFor(int chainId) {
    final chain = byId(chainId);
    if (chain.chainId != chainId) return const [];
    final usdt = chain.knownTokens.where((t) => t.symbol == 'USDT');
    return [
      if (wtpixChainIds.contains(chainId))
        TokenDef(
          address: wtpixAddress,
          name: 'Wrapped TPIX',
          symbol: chainId == 4289 ? 'WTPIX' : 'wTPIX',
          decimals: 18,
        ),
      ...usdt,
    ];
  }

  /// เหรียญตระกูล TPIX (TPIX native บน TPIX Chain หรือ wTPIX ตัวจริงของเรา)
  /// ใช้ตัดสินป้ายมงกุฎ/ยืนยัน และราคา (= ราคา TPIX) — ดูที่อยู่ ไม่ดูชื่อ (ชื่อปลอมได้)
  static bool isTpixFamily(int chainId, String address) {
    final a = address.toLowerCase();
    if (chainId == 4289 && a == TokenDef.nativeAddress) return true;
    return wtpixChainIds.contains(chainId) && a == wtpixAddress.toLowerCase();
  }

  /// USDT/USDC ตัวทางการของเชนนั้น (ไม่ใช่สัญญาที่ตั้งชื่อเลียนแบบ)
  static bool isOfficialStable(int chainId, String address) {
    final a = address.toLowerCase();
    return byId(chainId).chainId == chainId &&
        byId(chainId).knownTokens.any(
              (t) => (t.symbol == 'USDT' || t.symbol == 'USDC') && t.address.toLowerCase() == a,
            );
  }

  // --- TPIX Chain ---
  static const tpix = ChainConfig(
    chainId: 4289,
    name: 'TPIX Chain',
    shortName: 'TPIX',
    symbol: 'TPIX',
    // ตัวหลักอยู่หลัง Cloudflare ซึ่งบางครั้งบล็อกบางเครื่อง
    // rpc1 ไม่มีตัวกรอง → ใช้เป็นตัวสำรอง (RpcClient สลับให้เอง)
    rpcUrl: 'https://rpc.tpix.online',
    fallbackRpcs: ['https://rpc1.tpix.online'],
    explorerUrl: 'https://explorer.tpix.online',
    isGasless: true,
    color: Color(0xFF00D4FF),
    // ค่าเริ่มต้นในตัวแอป (แบบเดียวกับ USDT/USDC ของเชนอื่น) — ใช้เมื่อดึง
    // รายการเหรียญจริงจาก /api/v1/dex/pairs ไม่ได้ (ดู TokenService.tpixChainTokens)
    knownTokens: [
      TokenDef(
        address: tpixUsdtAddress,
        name: 'Tether USD',
        symbol: 'USDT',
        decimals: 6,
        logoUrl:
            'https://assets-cdn.trustwallet.com/blockchains/ethereum/assets/0xdAC17F958D2ee523a2206206994597C13D831ec7/logo.png',
      ),
    ],
  );

  // --- BNB Smart Chain ---
  static const bsc = ChainConfig(
    chainId: 56,
    name: 'BNB Smart Chain',
    shortName: 'BSC',
    symbol: 'BNB',
    rpcUrl: 'https://bsc-dataseed1.binance.org',
    fallbackRpcs: [
      'https://bsc-dataseed2.binance.org',
      'https://bsc-dataseed1.defibit.io',
    ],
    explorerUrl: 'https://bscscan.com',
    dexRouterAddress: '0x10ED43C718714eb63d5aA57B78B54704E256024E', // PancakeSwap V2
    wrappedNativeAddress: '0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c', // WBNB
    color: Color(0xFFF0B90B),
    trustWalletSlug: 'smartchain',
    knownTokens: [
      TokenDef(
        address: '0x55d398326f99059fF775485246999027B3197955',
        name: 'Tether USD',
        symbol: 'USDT',
        decimals: 18,
        logoUrl:
            'https://raw.githubusercontent.com/trustwallet/assets/master/blockchains/smartchain/assets/0x55d398326f99059fF775485246999027B3197955/logo.png',
      ),
      TokenDef(
        address: '0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d',
        name: 'USD Coin',
        symbol: 'USDC',
        decimals: 18,
        logoUrl:
            'https://raw.githubusercontent.com/trustwallet/assets/master/blockchains/smartchain/assets/0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d/logo.png',
      ),
    ],
  );

  // --- Polygon ---
  static const polygon = ChainConfig(
    chainId: 137,
    name: 'Polygon',
    shortName: 'POL',
    symbol: 'POL',
    // ตรวจสด 2026-10-12: polygon-rpc.com ต้องมีคีย์แล้ว (ตอบ 403 "API key disabled")
    // → ใช้ตัวฟรีที่ยังตอบได้ (ชุดเดียวกับที่สะพานฝั่งเซิร์ฟเวอร์ใช้)
    rpcUrl: 'https://polygon-bor-rpc.publicnode.com',
    fallbackRpcs: [
      'https://polygon.drpc.org',
      'https://rpc-mainnet.matic.quiknode.pro',
    ],
    explorerUrl: 'https://polygonscan.com',
    dexRouterAddress: '0xa5E0829CaCEd8fFDD4De3c43696c57F7D7A678ff', // QuickSwap
    wrappedNativeAddress: '0x0d500B1d8E8eF31E21C99d1Db9A6444d3ADf1270', // WMATIC
    color: Color(0xFF8247E5),
    trustWalletSlug: 'polygon',
    knownTokens: [
      TokenDef(
        address: '0xc2132D05D31c914a87C6611C10748AEb04B58e8F',
        name: 'Tether USD',
        symbol: 'USDT',
        decimals: 6,
        logoUrl:
            'https://raw.githubusercontent.com/trustwallet/assets/master/blockchains/polygon/assets/0xc2132D05D31c914a87C6611C10748AEb04B58e8F/logo.png',
      ),
      TokenDef(
        address: '0x3c499c542cEF5E3811e1192ce70d8cC03d5c3359',
        name: 'USD Coin',
        symbol: 'USDC',
        decimals: 6,
        logoUrl:
            'https://raw.githubusercontent.com/trustwallet/assets/master/blockchains/polygon/assets/0x3c499c542cEF5E3811e1192ce70d8cC03d5c3359/logo.png',
      ),
    ],
  );

  // --- Ethereum ---
  static const ethereum = ChainConfig(
    chainId: 1,
    name: 'Ethereum',
    shortName: 'ETH',
    symbol: 'ETH',
    // ตรวจสด 2026-10-12: eth.llamarpc.com ตอบ 525 / rpc.ankr.com ต้องมีคีย์ → ส่งธุรกรรมบน ETH ไม่ได้เลย
    rpcUrl: 'https://ethereum-rpc.publicnode.com',
    fallbackRpcs: [
      'https://eth.drpc.org',
      'https://rpc.mevblocker.io',
    ],
    explorerUrl: 'https://etherscan.io',
    dexRouterAddress: '0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D', // Uniswap V2
    wrappedNativeAddress: '0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2', // WETH
    color: Color(0xFF627EEA),
    trustWalletSlug: 'ethereum',
    knownTokens: [
      TokenDef(
        address: '0xdAC17F958D2ee523a2206206994597C13D831ec7',
        name: 'Tether USD',
        symbol: 'USDT',
        decimals: 6,
        logoUrl:
            'https://raw.githubusercontent.com/trustwallet/assets/master/blockchains/ethereum/assets/0xdAC17F958D2ee523a2206206994597C13D831ec7/logo.png',
      ),
      TokenDef(
        address: '0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48',
        name: 'USD Coin',
        symbol: 'USDC',
        decimals: 6,
        logoUrl:
            'https://raw.githubusercontent.com/trustwallet/assets/master/blockchains/ethereum/assets/0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48/logo.png',
      ),
    ],
  );
}
