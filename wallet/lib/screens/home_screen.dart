import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import '../core/themes/tokens.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import '../core/locale_provider.dart';
import '../core/theme.dart';
import '../core/themes/widgets/screen_background.dart';
import '../core/themes/theme_bundle.dart';
import '../core/themes/widgets/luxe_texture.dart';
import '../providers/wallet_provider.dart';
import '../services/synth_service.dart';
import '../services/token_trust.dart';
import '../services/wallet_service.dart';
import '../widgets/price_chart.dart';
import '../models/chain_config.dart';
import '../models/token_info.dart';
import '../widgets/token_badges.dart';
import '../widgets/token_selector.dart';
import '../widgets/tpix_coin_logo.dart';
import 'send_screen.dart';
import 'receive_screen.dart';
import 'tx_history_screen.dart';
import 'wallet_list_sheet.dart';
import 'identity_screen.dart';
import 'settings_screen.dart';
import 'add_token_screen.dart';
import 'masternode_screen.dart';
import 'swap_screen.dart';
import 'bridge_screen.dart';
import 'dapp_connect_screen.dart';
import 'dapp_browser_screen.dart';
import '../services/dapp_browser/browser_url.dart';
import '../widgets/obsidian/browser_glyph.dart';
import 'obsidian_tabs.dart';
import '../services/walletconnect_service.dart';
import '../services/wc_deep_link.dart';
import '../services/bug_reporter.dart';
import '../services/peer_link_service.dart';
import '../services/peer_sign_service.dart';
import '../services/update_service.dart';
import '../providers/update_provider.dart';
import '../widgets/peer_app_card.dart';
import '../widgets/action_button.dart';
import '../widgets/liquid_nav_bar.dart';
import '../widgets/qr_scanner_screen.dart';
import 'package:app_links/app_links.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';
import '../models/tx_record.dart';
import '../services/identity_service.dart';
import '../utils/activity_feed.dart';
import '../widgets/obsidian/obsidian.dart';
import '../utils/eip681.dart';

// หน้าแรกธีม Obsidian (ใช้ตัวจัดการเดิมของหน้านี้ร่วมกัน)
part 'home_obsidian.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with TickerProviderStateMixin {
  late AnimationController _balanceController;
  late AnimationController _orbController;
  late Animation<double> _balanceScale;
  String _appVersion = '';
  StreamSubscription? _deepLinkSub;
  // ใช้เลื่อนกลับบนสุดเมื่อกดเมนู "หน้าหลัก" ตอนอยู่หน้านี้อยู่แล้ว
  final ScrollController _scrollCtrl = ScrollController();

  /// ระดับการปกป้องตัวตน 0-3 (ธีม Obsidian โชว์ใต้ชื่อกระเป๋า) — null = ยังอ่านไม่เสร็จ
  int? _identityLevel;

  /// กำลังเปิดหน้าใหม่อยู่ — กันแตะรัว ๆ แล้วหน้าเดิมซ้อนสองชั้น
  bool _routeBusy = false;

  /// ลิงก์ ethereum: ล่าสุดที่เปิดหน้าส่งไปแล้ว + เวลา — app_links อาจส่งลิงก์เดียวกันมาสองทาง
  /// (getInitialLink + uriLinkStream) ห้ามเปิดหน้าส่งซ้อนสองชั้น
  String? _lastPayLink;
  DateTime? _lastPayLinkAt;

  /// ลิงก์ที่จัดการไปแล้วในโปรเซสนี้ (static — อยู่รอดตอนหน้าแรกถูกสร้างใหม่)
  /// ใช้กันเฉพาะทาง getInitialLink ที่คืนลิงก์เดิมซ้ำ ส่วนลิงก์ใหม่ทาง stream รับเสมอ
  static final Set<String> _handledLinks = {};

  /// ลิงก์ WalletConnect ล่าสุด + เวลา — เปิดแอปเย็นจากลิงก์ app_links ส่งลิงก์เดียวกันมาสองทาง
  /// (getInitialLink + uriLinkStream) ห้ามจับคู่ซ้ำ/เปิดหน้าเชื่อมต่อซ้อนสองชั้น
  String? _lastWcLink;
  DateTime? _lastWcLinkAt;

  /// หน้าเชื่อมต่อ dApp ที่หน้านี้ push เอง — ก่อนหน้าใหม่ build เสร็จ DAppConnectScreen.isOpen ยังเป็น false
  Route<void>? _dappRoute;

  @override
  void initState() {
    super.initState();
    _balanceController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 800),
    )..forward();

    _orbController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 10),
    )..repeat();

    _balanceScale = Tween<double>(begin: 0.8, end: 1.0).animate(
      CurvedAnimation(parent: _balanceController, curve: Curves.elasticOut),
    );

    _loadVersion();
    _loadIdentityLevel();
    _initWalletConnect();
    _initDeepLinks();
    _checkForUpdate();
  }

  /// Initialize WalletConnect service after wallet is ready.
  void _initWalletConnect() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final wp = context.read<WalletProvider>();
      final wc = context.read<WalletConnectService>();

      if (wp.address != null && !wc.initialized) {
        wc.init(wp);
      }

      // Show dApp approval card when proposal / request arrives
      // เปิดอยู่แล้ว = ไม่ push ซ้ำ (หน้าเดิมวาดคิวใหม่จาก service เอง) — เดิมซ้อนหน้าเหมือนกันทีละชั้น
      wc.onProposalReceived = (_) => _showDAppConnect();
      wc.onRequestReceived = (_) => _showDAppConnect();
    });
  }

  /// เปิดหน้าเชื่อมต่อ dApp ถ้ายังไม่มีหน้าเปิดอยู่ — มีแล้วและมี [pairUri] = ให้หน้านั้นจับคู่ต่อ
  void _showDAppConnect({String? pairUri}) {
    if (!mounted) return;
    if (DAppConnectScreen.isOpen || (_dappRoute?.isActive ?? false)) {
      if (pairUri != null && !DAppConnectScreen.pairInOpenScreen(pairUri)) {
        // หน้าที่เพิ่ง push ยังไม่ทัน build — ส่งให้หลังเฟรมนี้
        WidgetsBinding.instance.addPostFrameCallback((_) => DAppConnectScreen.pairInOpenScreen(pairUri));
      }
      return;
    }
    final route = MaterialPageRoute<void>(builder: (_) => DAppConnectScreen(initialUri: pairUri));
    _dappRoute = route;
    Navigator.push(context, route);
  }

  /// เปิดเว็บในเบราว์เซอร์ dApp — เปิดอยู่แล้ว = โหลดในหน้าเดิม (ไม่ซ้อนหน้า)
  void _openBrowser(Uri url) {
    if (!mounted) return;
    if (DappBrowserScreen.openInExisting(url)) return;
    Navigator.push(context, MaterialPageRoute<void>(builder: (_) => DappBrowserScreen(initialUrl: url)));
  }

  /// ลิงก์ WalletConnect เดิมซ้ำภายใน 5 วิ (ทาง getInitialLink + stream ตอนเปิดแอปเย็น) → ข้าม
  bool _isRepeatedWcLink(String link) {
    final now = DateTime.now();
    final last = _lastWcLinkAt;
    final repeated = _lastWcLink == link && last != null && now.difference(last) < const Duration(seconds: 5);
    _lastWcLink = link;
    _lastWcLinkAt = now;
    return repeated;
  }

  /// tpixwallet://wc… จากเว็บบนมือถือ (ดู wc_deep_link.dart) — ทุกแบบที่ใช้ได้นับว่า "มาจากเบราว์เซอร์"
  /// ตอบเสร็จแล้วแอปถอยกลับไปให้เบราว์เซอร์ขึ้นมาเอง · จับคู่ได้จาก ?uri=wc:… เท่านั้น
  void _handleWcBrowserLink(WcDeepLink link) {
    final wc = context.read<WalletConnectService>();
    wc.beginBrowserVisit(link);
    switch (link) {
      case WcPairLink(:final uri):
        _showDAppConnect(pairUri: uri);
      case WcRequestLink():
      case WcOpenLink():
        // ไม่จับคู่ — คำขออาจอยู่ในคิวแล้ว หรือกำลังวิ่งมาทาง relay (หน้าเชื่อมต่อโชว์ "กำลังรอ…")
        _showDAppConnect();
      case WcInvalidLink():
        wc.showNotice(const WcNotice('wc.invalidLink'));
        _showDAppConnect();
    }
  }

  /// Handle WalletConnect deep links (wc: URI scheme).
  void _initDeepLinks() {
    // สภาพกระเป๋าที่แนบไปกับทุกรายงานบั๊ก — ห้ามมี mnemonic/กุญแจ/PIN โดยเด็ดขาด
    BugReporter.I.snapshot = () {
      final w = context.read<WalletProvider>();
      final a = w.address;
      return {
        'unlocked': w.isUnlocked,
        'has_wallet': a != null,
        'address': a == null ? null : '${a.substring(0, 6)}…${a.substring(a.length - 4)}',
        'chain': w.activeChainId,
      };
    };

    final appLinks = AppLinks();

    // Handle link that opened the app
    appLinks.getInitialLink().then((uri) {
      if (uri == null || !mounted) return;
      // getInitialLink คืนลิงก์ที่ "เปิดแอป" เดิมทุกครั้งที่หน้านี้ถูกสร้างใหม่ (เช่น ล็อกแล้วปลดล็อก)
      // ห้ามทำซ้ำ — ไม่งั้นคำขอชำระเงินเก่าเด้งกลับมาเปิดหน้าส่งอีกรอบ
      // (ปลั๊กอินจำลิงก์แรกที่เข้ามาไว้เป็น "initial" ด้วย แม้มาทาง stream ตอนแอปเปิดอยู่แล้ว)
      if (!_handledLinks.add(uri.toString())) return;
      _handleDeepLink(uri);
    });

    // Handle links while app is running — store subscription for cleanup
    _deepLinkSub = appLinks.uriLinkStream.listen((uri) {
      if (!mounted) return;
      _handledLinks.add(uri.toString());
      _handleDeepLink(uri);
    });
  }

  void _handleDeepLink(Uri uri) {
    final uriStr = uri.toString();
    // scheme+host เท่านั้น — wc: URI มี symKey, sign มีข้อความ ห้ามลง breadcrumb
    BugReporter.I.breadcrumb('deeplink ${uri.scheme}://${uri.host}');
    if (uriStr.startsWith('wc:')) {
      // WalletConnect URI — open dApp connect screen
      if (!mounted || _isRepeatedWcLink(uriStr)) return;
      _showDAppConnect(pairUri: uriStr);
      return;
    }

    // ethereum:<0xที่อยู่>@4289?value=<wei> — คำขอชำระเงินจากร้าน (เช่นปุ่ม "เปิดกระเป๋า" ในแอป Thai Prompt)
    // เปิดหน้าส่งพร้อมเติมผู้รับ+ยอดเป๊ะ เท่านั้น — ไม่ส่งเอง ผู้ใช้ยังต้องยืนยันตัวตน + กดยืนยันตามปกติ
    // (มาถึงตรงนี้ได้ต้องผ่านหน้า PIN แล้ว เพราะหน้านี้เปิดหลังปลดล็อกเท่านั้น)
    if (uri.scheme.toLowerCase() == 'ethereum') {
      final now = DateTime.now();
      final last = _lastPayLinkAt;
      if (_lastPayLink == uriStr && last != null && now.difference(last) < const Duration(seconds: 5)) {
        return;
      }
      _lastPayLink = uriStr;
      _lastPayLinkAt = now;
      _openPaymentUri(uriStr);
      return;
    }

    // ลิงก์เว็บจากแอปอื่น (กระเป๋าเป็นเบราว์เซอร์หลัก) · tpixwallet://browser?url=… · tpixwallet://dapp/<เว็บ>
    // → เปิดในเบราว์เซอร์ dApp ของแอป (มาถึงตรงนี้ = ปลดล็อกแล้ว) · https เท่านั้น
    final webLink = BrowserUrl.fromExternal(uri);
    if (webLink != null) {
      _openBrowser(webLink);
      return;
    }

    // tpixwallet://wc — WalletConnect จากเว็บบนมือถือ (จับคู่ / เว็บเพิ่งส่งคำขอ / เปิดหน้าเชื่อมต่อ)
    final wcLink = WcDeepLink.classify(uri);
    if (wcLink != null) {
      if (!mounted || _isRepeatedWcLink(uriStr)) return;
      _handleWcBrowserLink(wcLink);
      return;
    }

    if (uri.scheme == 'tpixwallet') {
      // tpixwallet://sign / sign-typed / sign-tx — peer-app requests
      // (เช่น TPIX Trade ขอลายเซ็น หรือขอเซ็น+ส่งธุรกรรมเทรดจริงบน BSC)
      // หมายเหตุ: เดิมเช็คแค่ host == 'sign' ทำให้ sign-typed หลุดเงียบๆ
      if (uri.host.startsWith('sign')) {
        if (!mounted) return;
        // Fire-and-forget — PeerSignService handles UI + callback internally
        PeerSignService().tryHandle(context, uri);
        return;
      }
      // tpixwallet://connect — TPIX Trade ขอเชื่อมกระเป๋า
      // เดิมไม่มีใครรับ host นี้ แอปเปิดขึ้นมาเฉยๆ ผู้ใช้เข้าใจว่าค้าง
      // → ยืนยันหนึ่งครั้งแล้วส่ง address + ลายเซ็นยืนยันกลับให้ Trade ในฮอปเดียว
      if (uri.host == 'connect') {
        if (!mounted) return;
        PeerLinkService().handleConnect(context, uri);
        return;
      }
      // tpixwallet://open — peer app re-launch (from Trade's "Open Wallet"
      // banner button). App is already foregrounded via deep link; no
      // further action needed — just return silently.
      if (uri.host == 'open') return;
    }
  }

  /// Background check — ไม่ block UI, เก็บผลไว้ใน UpdateProvider
  /// Banner จะโผล่บน home ถ้ามี update (cache 6 ชม.)
  void _checkForUpdate() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      context.read<UpdateProvider>().checkInBackground();
    });
  }

  /// อ่านระดับการปกป้องตัวตนจาก secure storage (คำถามกันลืม / พิกัด / Recovery PIN)
  Future<void> _loadIdentityLevel() async {
    try {
      final status = await IdentityService().getStatus();
      if (!mounted) return;
      setState(() => _identityLevel = (status['level'] as int?) ?? 0);
    } catch (e) {
      // อ่านไม่ได้ → ไม่โชว์สถานะเลย (ดีกว่าบอกผิด ๆ ว่ายังไม่ได้ป้องกัน)
      debugPrint('identity status: ${e.runtimeType}');
    }
  }

  /// เปิดหน้าใหม่ทีละหน้า — แตะซ้ำระหว่างหน้ากำลังเปิด/ยังเปิดอยู่ ไม่ push ซ้อน
  ///
  /// หน้าแท็บ (กิจกรรม/ตั้งค่า) มีแถบเมนูล่างของตัวเอง กดแท็บอื่น = ปิดตัวเองพร้อมคืน
  /// [ObsidianTab] มา → หน้าแรกพาไปต่อ ([fade] = สลับแท็บแบบจางเข้า ไม่เลื่อนทั้งหน้า)
  Future<void> _obsOpen(Widget page, {bool fade = false}) async {
    if (_routeBusy) return;
    _routeBusy = true;
    Object? result;
    try {
      result = await Navigator.push<Object?>(
        context,
        fade
            ? PageRouteBuilder<Object?>(
                transitionDuration: const Duration(milliseconds: 220),
                reverseTransitionDuration: const Duration(milliseconds: 180),
                pageBuilder: (_, _, _) => page,
                transitionsBuilder: (_, anim, _, child) => FadeTransition(opacity: anim, child: child),
              )
            : MaterialPageRoute<Object?>(builder: (_) => page),
      );
    } finally {
      _routeBusy = false;
    }
    if (result is ObsidianTab && mounted) _obsGoTab(result);
  }

  /// ผู้ใช้กดแท็บบนแถบเมนูของหน้าแท็บ → เปิดปลายทางจากหน้าแรก
  void _obsGoTab(ObsidianTab tab) {
    switch (tab) {
      case ObsidianTab.home:
        break; // ปิดหน้าแท็บแล้ว = อยู่หน้าแรกแล้ว
      case ObsidianTab.activity:
        _obsOpen(const TxHistoryScreen(), fade: true);
      case ObsidianTab.settings:
        _obsOpen(const SettingsScreen(), fade: true);
      case ObsidianTab.browser:
        _obsOpen(const DappBrowserScreen());
      case ObsidianTab.wallet:
        WalletListSheet.show(context);
      case ObsidianTab.scan:
        _onScanTap(); // แผ่นเลือก "สแกนจ่าย / รับเงิน" เดิม
    }
  }

  /// หน้าตั้งค่าตัวตน → กลับมาแล้วอ่านระดับใหม่ (ผู้ใช้อาจเพิ่ง ตั้ง/ลบ)
  Future<void> _openIdentity() async {
    await _obsOpen(const IdentityScreen());
    if (!mounted) return;
    await _loadIdentityLevel();
  }

  /// ลากลงเพื่อรีเฟรช (ธีม Obsidian): ยอด TPIX + ราคา + ยอดทุกเชน + ยอดโทเค็น
  /// ตัวที่ดึงไม่ได้คงยอดเดิม + ติดป้าย (ไม่ throw ขึ้นมาถึง UI)
  Future<void> _obsRefreshAll(WalletProvider wallet) async {
    try {
      await Future.wait([
        wallet.refreshBalance(),
        wallet.loadChainBalances(),
        wallet.refreshTokenBalances(),
      ]);
    } catch (e) {
      debugPrint('home refresh: ${e.runtimeType}');
    }
  }

  Future<void> _loadVersion() async {
    final info = await PackageInfo.fromPlatform();
    if (!mounted) return;
    setState(() => _appVersion = info.version);
  }

  @override
  void dispose() {
    _deepLinkSub?.cancel();
    _balanceController.dispose();
    _orbController.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.watch<LocaleProvider>();
    // ธีม Obsidian มีเลย์เอาต์ของตัวเอง (home_obsidian.dart) — ธีมอื่นใช้ของเดิมด้านล่าง
    if (TpixThemeExtension.of(context).themeId == ThemeId.obsidian) {
      return _buildObsidianHome(l);
    }
    return Scaffold(
      // ให้เนื้อหาไหลลอดใต้แถบเมนูที่ลอยอยู่ (แถบโปร่ง ไม่ใช่ทึบเต็มความกว้าง)
      extendBody: true,
      bottomNavigationBar: _buildNavBar(l),
      body: Consumer<WalletProvider>(
        builder: (context, wallet, _) => TpixScreenBackground(
          child: SafeArea(
            child: RefreshIndicator(
              onRefresh: wallet.refreshBalance,
              color: AppTheme.primary,
              child: SingleChildScrollView(
                controller: _scrollCtrl,
                physics: const AlwaysScrollableScrollPhysics(),
                // เว้นล่างไว้ให้แถบเมนู + ปุ่มสแกนที่ยกนูน
                // ที่ว่างท้ายเนื้อหา = ความสูงจริงของแถบเมนูล่าง + safe area
                // (เดิมฮาร์ดโค้ด 132 ซึ่งสั้นกว่าแถบจริง และไม่ขยายตามขนาดตัวอักษรของเครื่อง)
                padding: EdgeInsets.fromLTRB(20, 20, 20,
                    LiquidNavBar.heightFor(context) +
                        MediaQuery.paddingOf(context).bottom +
                        16),
                child: Column(
                  children: [
                    _buildHeader(wallet, l),
                    const SizedBox(height: TpixGap.lg),
                    // Update banner (ถ้ามี version ใหม่)
                    _buildUpdateBanner(l),
                    // Peer app card (ถ้า TPIX Trade ติดตั้งในเครื่อง)
                    const PeerAppCard(),
                    // Wallet selector (when multiple wallets)
                    if (wallet.walletCount > 1) ...[
                      _buildWalletSelector(wallet, l),
                      const SizedBox(height: TpixGap.lg),
                    ],
                    _buildBalanceCard(wallet, l),
                    const SizedBox(height: TpixGap.xl),
                    // Price chart
                    PriceChartWidget(
                      currentPrice: wallet.tpixPrice,
                      isPriceStale: wallet.isPriceStale,
                      balanceTPIX: wallet.hasBalance ? wallet.balance : null,
                    ),
                    const SizedBox(height: TpixGap.xl),
                    _buildActionButtons(context, l),
                    const SizedBox(height: TpixGap.xxl),
                    _buildTokenList(wallet, l),
                    const SizedBox(height: TpixGap.xxl),
                    _buildIdentityCard(l),
                    const SizedBox(height: TpixGap.xxl),
                    _buildRecentTx(wallet, l),
                    const SizedBox(height: TpixGap.xxl),
                    _buildInfoCards(l),
                    const SizedBox(height: TpixGap.xxl),
                    _buildQuickLinks(l),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ── แถบเมนูล่าง 3D + ปุ่มสแกนกลาง ──

  Widget _buildNavBar(LocaleProvider l) {
    return LiquidNavBar(
      currentIndex: 0, // อยู่หน้าหลักเสมอ (หน้าอื่นเปิดซ้อนขึ้นมา)
      scanLabel: l.t('nav.scan'),
      onScanTap: _onScanTap,
      items: [
        LiquidNavItem(
          icon: Icons.home_outlined,
          activeIcon: Icons.home_rounded,
          assetIcon: 'assets/images/icons/home.png',
          label: l.t('nav.home'),
          // อยู่หน้านี้แล้ว — เลื่อนกลับบนสุดแทน (ไม่ push ซ้ำ)
          onTap: () => _scrollCtrl.hasClients
              ? _scrollCtrl.animateTo(0,
                  duration: const Duration(milliseconds: 400),
                  curve: Curves.easeOutCubic)
              : null,
        ),
        LiquidNavItem(
          icon: Icons.receipt_long_outlined,
          activeIcon: Icons.receipt_long_rounded,
          assetIcon: 'assets/images/icons/history.png',
          label: l.t('home.history'),
          onTap: () => Navigator.push(context,
              MaterialPageRoute(builder: (_) => const TxHistoryScreen())),
        ),
        LiquidNavItem(
          icon: Icons.swap_horiz_outlined,
          activeIcon: Icons.swap_horiz_rounded,
          assetIcon: 'assets/images/icons/swap.png',
          label: l.t('home.swap'),
          onTap: () => Navigator.push(
              context, MaterialPageRoute(builder: (_) => const SwapScreen())),
        ),
        LiquidNavItem(
          icon: Icons.settings_outlined,
          activeIcon: Icons.settings_rounded,
          assetIcon: 'assets/images/icons/settings.png',
          label: l.t('nav.settings'),
          onTap: () => Navigator.push(context,
              MaterialPageRoute(builder: (_) => const SettingsScreen())),
        ),
      ],
    );
  }

  /// กดปุ่มสแกนกลาง → เลือกก่อนว่าจะ "จ่าย" (สแกน QR เขา) หรือ "รับ" (โชว์ QR เรา)
  Future<void> _onScanTap() async {
    final l = context.read<LocaleProvider>();
    final action = await showScanActionSheet(
      context,
      title: l.t('scanSheet.title'),
      scanLabel: l.t('scanSheet.pay'),
      scanSub: l.t('scanSheet.paySub'),
      receiveLabel: l.t('scanSheet.receive'),
      receiveSub: l.t('scanSheet.receiveSub'),
    );
    if (!mounted || action == null) return;

    if (action == ScanSheetAction.showMyQr) {
      Navigator.push(
          context, MaterialPageRoute(builder: (_) => const ReceiveScreen()));
      return;
    }

    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => QRScannerScreen(
          titleKey: 'send.scanQR',
          onScanned: (value) {
            // ปิดสแกนเนอร์ก่อน แล้วค่อยเปิดหน้าปลายทาง (กันซ้อนหน้าค้าง)
            Navigator.pop(context);
            _routeScannedValue(value);
          },
          // ธีม Obsidian มีแท็บสลับไป "QR รับเงิน" ในหน้าสแกน (ธีมอื่นไม่โชว์)
          onShowMyQr: () => Navigator.pushReplacement(
              context, MaterialPageRoute(builder: (_) => const ReceiveScreen())),
        ),
      ),
    );
  }

  /// ตัดสินใจจาก QR ที่สแกนได้ว่าเป็นการเชื่อม dApp หรือการจ่ายเงิน
  void _routeScannedValue(String value) {
    if (!mounted) return;
    final trimmed = value.trim();

    // WalletConnect — เชื่อมกับเว็บ/dApp (เช่น tpix.online บนคอม)
    // สแกนเองในแอป = ไม่ได้มาจากเบราว์เซอร์ในเครื่อง → ห้ามพากลับเบราว์เซอร์หลังอนุมัติ
    if (trimmed.startsWith('wc:')) {
      context.read<WalletConnectService>().endBrowserVisit();
      _showDAppConnect(pairUri: trimmed);
      return;
    }

    // URI จ่ายเงิน (ethereum:…) → เปิดหน้าส่งพร้อมผู้รับ + ยอดเป๊ะตามคำขอของร้าน
    if (Eip681.parse(trimmed).error != Eip681Error.notEip681) {
      _openPaymentUri(trimmed);
      return;
    }

    // ที่อยู่กระเป๋าล้วน → เปิดหน้าส่งพร้อมเติมที่อยู่ให้เลย
    final address = WalletService.parseAddressFromQR(trimmed);
    if (address != null) {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => SendScreen(initialAddress: address),
        ),
      );
      return;
    }

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(context.read<LocaleProvider>().t('scan.invalid'))),
    );
  }

  /// เปิดหน้าส่งจากคำขอชำระเงิน EIP-681 (สแกน QR ที่หน้าแรก หรือลิงก์ ethereum: จากแอปอื่น)
  ///
  /// อ่านไม่ผ่าน / เครือข่ายไม่ใช่ TPIX Chain → เตือนอย่างเดียว ไม่เปิดหน้าส่ง
  void _openPaymentUri(String raw) {
    if (!mounted) return;
    final l = context.read<LocaleProvider>();
    void warn(String msg) => ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(msg), backgroundColor: AppTheme.danger),
        );
    final res = Eip681.parse(raw);
    final request = res.request;
    if (request == null) {
      warn(paymentRequestParseError(res.error!, l));
      return;
    }
    final chainError = paymentRequestChainError(request, l);
    if (chainError != null) {
      warn(chainError);
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => SendScreen(initialRequest: request)),
    );
  }

  /// Update banner — แสดงเมื่อมี version ใหม่ (ไม่ dismissed)
  Widget _buildUpdateBanner(LocaleProvider l) {
    return Consumer<UpdateProvider>(
      builder: (_, update, __) {
        if (!update.hasUpdate) return const SizedBox.shrink();
        final result = update.result!;

        return Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: InkWell(
            borderRadius: BorderRadius.circular(TpixRadius.md),
            onTap: () =>
                UpdateService.showUpdateDialog(context, result, update.service),
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppTheme.primary.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(TpixRadius.md),
                border: Border.all(
                  color: AppTheme.primary.withValues(alpha: 0.35),
                  width: 1,
                ),
                boxShadow: [
                  BoxShadow(
                    color: AppTheme.primary.withValues(alpha: 0.15),
                    blurRadius: 12,
                    spreadRadius: 1,
                  ),
                ],
              ),
              child: Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: AppTheme.primary.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(TpixRadius.sm),
                    ),
                    child: const Icon(Icons.system_update_rounded,
                        color: AppTheme.primary, size: 18),
                  ),
                  const SizedBox(width: TpixGap.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l.t('update.available'),
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: AppColors.of(context).text,
                          ),
                        ),
                        Text(
                          'v${result.currentVersion} → v${result.latestVersion}',
                          style: const TextStyle(
                            fontSize: 11,
                            color: AppTheme.primary,
                            fontFamily: 'monospace',
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: Icon(Icons.close_rounded,
                        color: AppColors.of(context).textSec, size: 18),
                    onPressed: () => update.dismiss(),
                    tooltip: l.t('common.later'),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildHeader(WalletProvider wallet, LocaleProvider l) {
    final c = AppColors.of(context);
    return Row(
      children: [
        // Avatar with glow — tap to open wallet list
        GestureDetector(
          onTap: () => WalletListSheet.show(context),
          child: Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              boxShadow: [
                BoxShadow(color: AppTheme.primary.withValues(alpha: 0.3), blurRadius: 12),
              ],
            ),
            child: ClipOval(
              // ถอดรหัสที่ 132px (44 logical x 3 dpr) ไม่ใช่ 512px เต็มไฟล์
              child: Image.asset(
                'assets/images/logowallet.png',
                fit: BoxFit.cover,
                cacheWidth: 132,
                cacheHeight: 132,
              ),
            ),
          ),
        ),
        const SizedBox(width: TpixGap.md),
        // Expanded — ชื่อกระเป๋าที่ผู้ใช้ตั้งเองยาวแค่ไหนก็ได้
        // ไม่ครอบไว้ = ดันปุ่มภาษา/ฟันเฟืองตกขอบขวา (วัดได้ 80px บน iPhone 13 Pro)
        Expanded(
          child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            GestureDetector(
              onTap: () => WalletListSheet.show(context),
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      wallet.activeWallet?.name ?? 'TPIX Wallet',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: c.text),
                    ),
                  ),
                  if (wallet.walletCount > 1) ...[
                    const SizedBox(width: TpixGap.xs),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(6),
                        color: AppTheme.accent.withValues(alpha: 0.15),
                      ),
                      child: Text(
                        '${wallet.walletCount}',
                        style: const TextStyle(fontSize: 10, color: AppTheme.accent, fontWeight: FontWeight.w700),
                      ),
                    ),
                    const SizedBox(width: TpixGap.hair),
                    Icon(Icons.expand_more, size: 18, color: AppTheme.textMuted),
                  ],
                  if (_appVersion.isNotEmpty) ...[
                    const SizedBox(width: TpixGap.sm),
                    Text('v$_appVersion', style: const TextStyle(fontSize: 11, color: AppTheme.textMuted)),
                  ],
                ],
              ),
            ),
            GestureDetector(
              onTap: () {
                final a = wallet.displayAddress; // แบบ checksum — ดู utils/address_format.dart
                if (a != null) {
                  Clipboard.setData(ClipboardData(text: a));
                  SynthService.playTap();
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text(l.t('home.copied')), backgroundColor: AppTheme.success, duration: const Duration(seconds: 1)),
                  );
                }
              },
              child: Row(
                children: [
                  Text(wallet.shortAddress, style: const TextStyle(fontSize: 13, color: AppTheme.primary, fontFamily: 'monospace')),
                  const SizedBox(width: TpixGap.xs),
                  const Icon(Icons.copy, size: 12, color: AppTheme.textMuted),
                ],
              ),
            ),
          ],
          ),
        ),
        const SizedBox(width: TpixGap.sm),
        // Language toggle
        GestureDetector(
          onTap: () => l.toggle(),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(TpixRadius.sm),
              color: AppTheme.accent.withValues(alpha: 0.1),
              border: Border.all(color: AppTheme.accent.withValues(alpha: 0.3)),
            ),
            child: Text(l.isThai ? 'TH' : 'EN', style: const TextStyle(fontSize: 11, color: AppTheme.accent, fontWeight: FontWeight.w700)),
          ),
        ),
        const SizedBox(width: TpixGap.sm),
        // Settings gear
        GestureDetector(
          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SettingsScreen())),
          child: Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: c.glassColor,
            ),
            child: Icon(Icons.settings_rounded, color: c.textSec, size: 18),
          ),
        ),
        const SizedBox(width: TpixGap.sm),
        // Network badge — tap to show chain info
        GestureDetector(
          onTap: () => _showChainInfo(wallet),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(TpixRadius.lg),
              color: wallet.activeChain.color.withValues(alpha: 0.1),
              border: Border.all(color: wallet.activeChain.color.withValues(alpha: 0.3)),
              boxShadow: [
                BoxShadow(
                  color: wallet.activeChain.color.withValues(alpha: 0.15),
                  blurRadius: 8,
                  spreadRadius: -2,
                ),
              ],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                ChainLogo(chain: wallet.activeChain, size: 14),
                const SizedBox(width: TpixGap.xs),
                Text(
                  wallet.activeChain.shortName,
                  style: TextStyle(fontSize: 11, color: wallet.activeChain.color, fontWeight: FontWeight.w600),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// Horizontal wallet selector — shows all wallets as scrollable chips
  Widget _buildWalletSelector(WalletProvider wallet, LocaleProvider l) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              l.t('wallets.title'),
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppTheme.textMuted),
            ),
            const SizedBox(width: TpixGap.sm),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(6),
                color: AppTheme.primary.withValues(alpha: 0.1),
              ),
              child: Text(
                '${wallet.walletCount}',
                style: const TextStyle(fontSize: 11, color: AppTheme.primary, fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
        const SizedBox(height: TpixGap.sm),
        SizedBox(
          height: 42,
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            itemCount: wallet.wallets.length,
            itemBuilder: (_, index) {
              final w = wallet.wallets[index];
              final isActive = w.slot == wallet.activeSlot;
              return Padding(
                padding: EdgeInsets.only(right: index < wallet.wallets.length - 1 ? 8 : 0),
                child: GestureDetector(
                  onTap: isActive
                      ? null
                      : () async {
                          SynthService.playTap();
                          await wallet.switchWallet(w.slot);
                        },
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(TpixRadius.md),
                      color: isActive
                          ? AppTheme.primary.withValues(alpha: 0.15)
                          : Colors.white.withValues(alpha: 0.04),
                      border: Border.all(
                        color: isActive
                            ? AppTheme.primary.withValues(alpha: 0.4)
                            : Colors.white.withValues(alpha: 0.08),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 22,
                          height: 22,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            gradient: isActive
                                ? const LinearGradient(colors: [AppTheme.primary, AppTheme.accent])
                                : null,
                            color: isActive ? null : AppTheme.bgSurface,
                          ),
                          alignment: Alignment.center,
                          child: Text(
                            '${w.slot}',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              color: isActive ? Colors.white : AppTheme.textMuted,
                            ),
                          ),
                        ),
                        const SizedBox(width: TpixGap.sm),
                        Text(
                          w.name,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: isActive ? FontWeight.w700 : FontWeight.w500,
                            color: isActive ? AppTheme.primary : AppTheme.textSecondary,
                          ),
                        ),
                        if (isActive) ...[
                          const SizedBox(width: TpixGap.xs),
                          const Icon(Icons.check_circle, color: AppTheme.success, size: 14),
                        ],
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildBalanceCard(WalletProvider wallet, LocaleProvider l) {
    final c = AppColors.of(context);
    return AnimatedBuilder(
      animation: _balanceScale,
      builder: (_, child) => Transform.scale(scale: _balanceScale.value, child: child),
      child: Container(
        width: double.infinity,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(TpixRadius.hero(context)),
          gradient: c.balanceGradient,
          border: Border.all(color: c.brandPrimary.withValues(alpha: 0.25)),
          boxShadow: c.elevatedShadow,
        ),
        // ย้าย padding เข้าไปที่เนื้อหาข้างใน เพื่อให้ชั้นลายกินเต็มการ์ดถึงขอบ
        // (ถ้าปล่อย padding ไว้ที่ Container ลายจะหยุดห่างขอบ 28px เป็นกรอบสี่เหลี่ยม)
        child: ClipRRect(
          borderRadius: BorderRadius.circular(TpixRadius.hero(context)),
          child: Stack(
            children: [
              // ลายเส้นสานบนผิวการ์ด — ให้ดูเป็นวัสดุมีเนื้อ ไม่ใช่แผ่นไล่สีเรียบ
              Positioned.fill(
                child: LuxeTexture(
                  isDark: Theme.of(context).brightness == Brightness.dark,
                  lineColor: Colors.white,
                  scale: LuxeTextureScale.card,
                ),
              ),
            // Inner top-left glow for 3D depth
            Positioned(
              left: -30,
              top: -30,
              child: Container(
                width: 120,
                height: 120,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      AppTheme.primary.withValues(alpha: 0.15),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),
            // Orbiting decoration
            Positioned(
              right: -10,
              top: -10,
              child: AnimatedBuilder(
                animation: _orbController,
                builder: (_, __) => Transform.rotate(
                  angle: _orbController.value * 2 * pi,
                  child: SizedBox(
                    width: 100,
                    height: 100,
                    child: CustomPaint(painter: _OrbPainter()),
                  ),
                ),
              ),
            ),
            // เหรียญเจลลี่ลอยขึ้นลง — เฉพาะธีมลิควิด (สไตล์ภาพผูกกับธีมนี้)
            if (TpixThemeExtension.of(context).themeId == ThemeId.liquid)
              Positioned(
                right: 0,
                top: -4,
                child: AnimatedBuilder(
                  animation: _orbController,
                  builder: (_, child) => Transform.translate(
                    offset: Offset(0, sin(_orbController.value * 2 * pi) * 5),
                    child: child,
                  ),
                  // ขนาดพอดีมุมขวาบน — ไม่ล้ำเข้าไปทับตัวเลขยอดเงิน
                  child: Image.asset(
                    'assets/images/liquid_coin.png',
                    width: 74,
                    height: 74,
                    errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                  ),
                ),
              ),
            // Bottom-right ambient glow
            Positioned(
              right: -20,
              bottom: -20,
              child: Container(
                width: 80,
                height: 80,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      AppTheme.accent.withValues(alpha: 0.08),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),

            Padding(
              padding: const EdgeInsets.all(28),
              child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(l.t('home.balance'), style: TextStyle(fontSize: 14, color: c.textSec)),
                const SizedBox(height: TpixGap.sm),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    // FittedBox — ยอดเงินเยอะ ๆ ต้อง "ย่อลง" ไม่ใช่ "ดันจนล้น"
                    // กระเป๋าคริปโตที่ตัวเลขยอดเงินทำเลย์เอาต์แตก = ดูเชื่อถือไม่ได้ทันที
                    Flexible(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(
                          wallet.formattedBalance,
                          maxLines: 1,
                          style: const TextStyle(fontSize: 42, fontWeight: FontWeight.w800, color: Colors.white, height: 1),
                        ),
                      ),
                    ),
                    const SizedBox(width: TpixGap.sm),
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          // โลโก้เหรียญ TPIX (ไม่ใช่ไอคอนแอป)
                          const TpixCoinLogo(size: 22),
                          const SizedBox(width: TpixGap.xs),
                          const Text('TPIX', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: AppTheme.primary)),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: TpixGap.md),
                // มูลค่าเหรียญทั้งกระเป๋า (ทุกเชน) เป็นสกุลเงินที่ตั้งไว้ — ป้ายบอกชัด + ตัวเลขใหญ่
                // ไม่รู้ราคาหรือยอด = "—" ไม่เดามูลค่า · รู้ไม่ครบทุกเชน = "≥"
                Text(l.t('obs.walletValue'), style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.textMuted)),
                const SizedBox(height: 2),
                Builder(builder: (_) {
                  final whole = wallet.walletValueUsd;
                  final fiat = whole == null ? null : wallet.toFiat(whole.usd);
                  return FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      fiat == null ? '—' : '${whole!.complete ? '≈' : '≥'} ${wallet.formatFiat(fiat)}',
                      maxLines: 1,
                      style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700, color: Colors.white, height: 1.1),
                    ),
                  );
                }),
                // ดึงยอดรอบล่าสุดไม่สำเร็จ — บอกตรงๆ ว่าเป็นยอดเก่า / ยังไม่มียอด
                // (ไม่โชว์ระหว่างโหลดครั้งแรก กันข้อความกะพริบ — รอให้ล้มจริงก่อน)
                if (wallet.isBalanceStale)
                  Padding(
                    padding: const EdgeInsets.only(top: TpixGap.xs),
                    child: Row(
                      children: [
                        const Icon(Icons.cloud_off_rounded, size: 13, color: AppTheme.warm),
                        const SizedBox(width: TpixGap.xs),
                        Flexible(
                          child: Text(
                            l.t(wallet.hasBalance ? 'home.balanceStale' : 'home.balanceUnavailable'),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11, color: AppTheme.warm),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
              ),
            ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildActionButtons(BuildContext context, LocaleProvider l) {
    final c = AppColors.of(context);
    return Column(
      children: [
        // Primary actions row
        Row(
          children: [
            Expanded(child: TpixActionButton(
              icon: Icons.arrow_upward_rounded,
              assetIcon: 'assets/images/icons/send.png',
              label: l.t('home.send'),
              sublabel: l.t('home.sendSub'),
              color: c.brandPrimary,
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SendScreen())),
            )),
            const SizedBox(width: TpixGap.md),
            Expanded(child: TpixActionButton(
              icon: Icons.arrow_downward_rounded,
              assetIcon: 'assets/images/icons/receive.png',
              label: l.t('home.receive'),
              sublabel: l.t('home.receiveSub'),
              color: c.brandSuccess,
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ReceiveScreen())),
            )),
            const SizedBox(width: TpixGap.md),
            Expanded(child: TpixActionButton(
              icon: Icons.receipt_long_rounded,
              assetIcon: 'assets/images/icons/history.png',
              label: l.t('home.history'),
              sublabel: l.t('home.historySub'),
              color: c.brandSecondary,
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const TxHistoryScreen())),
            )),
          ],
        ),
        const SizedBox(height: TpixGap.md),
        // DeFi actions row
        Row(
          children: [
            Expanded(child: TpixActionButton(
              icon: Icons.swap_horiz_rounded,
              assetIcon: 'assets/images/icons/swap.png',
              label: l.t('home.swap'),
              sublabel: l.t('home.swapSub'),
              color: c.brandWarm,
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SwapScreen())),
            )),
            const SizedBox(width: TpixGap.md),
            Expanded(child: TpixActionButton(
              icon: Icons.account_tree_rounded,
              assetIcon: 'assets/images/icons/bridge.png',
              label: l.t('home.bridge'),
              sublabel: l.t('home.bridgeSub'),
              color: Color.lerp(c.brandPrimary, c.brandSecondary, 0.35)!,
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const BridgeScreen())),
            )),
            const SizedBox(width: TpixGap.md),
            Expanded(child: TpixActionButton(
              icon: Icons.qr_code_scanner_rounded,
              assetIcon: 'assets/images/icons/connect.png',
              label: l.t('home.connect'),
              sublabel: l.t('home.connectSub'),
              color: c.brandSecondary,
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const DAppConnectScreen())),
            )),
          ],
        ),
      ],
    );
  }

  /// Token balances list with add button
  ///
  /// ส่วนนี้คือ "การจัดการโทเค็น" ของกระเป๋า: เพิ่ม (ปุ่มบน) / ลบ (กดค้าง หรือปุ่มลบ
  /// ของโทเค็นที่สัญญาหายไปแล้ว) — ลบทุกครั้งต้องผ่านกล่องยืนยัน
  Widget _buildTokenList(WalletProvider wallet, LocaleProvider l) {
    final missing = wallet.missingContractTokens;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: adaptiveGlassCard(context, borderRadius: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(l.t('token.myTokens'), style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: AppColors.of(context).text)),
              const Spacer(),
              GestureDetector(
                onTap: () async {
                  await Navigator.push(context, MaterialPageRoute(builder: (_) => const AddTokenScreen()));
                  // Refresh tokens when returning
                  if (mounted) wallet.loadTokens();
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(TpixRadius.sm),
                    color: AppTheme.primary.withValues(alpha: 0.12),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.add, color: AppTheme.primary, size: 16),
                      const SizedBox(width: TpixGap.xs),
                      Text(l.t('token.add'), style: const TextStyle(fontSize: 12, color: AppTheme.primary, fontWeight: FontWeight.w600)),
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: TpixGap.md),
          // TPIX native — always first
          _buildTokenRow(
            symbol: 'TPIX',
            name: 'TPIX Chain',
            balance: wallet.formattedBalance,
            isNative: true,
            isStale: wallet.isBalanceStale,
            l: l,
          ),
          // ERC-20 ที่สัญญายังอยู่ — แสดงยอดตามทศนิยมของแต่ละเหรียญ
          ...wallet.activeTokens.map((token) {
            final raw = wallet.getTokenBalanceRaw(token.contractAddress, chainId: token.chainId);
            final bal = wallet.getTokenBalance(token.contractAddress, chainId: token.chainId);
            return _buildTokenRow(
              symbol: token.symbol,
              // รายการนี้รวมทุกเชน — บอกเชนของเหรียญที่ไม่ได้อยู่บน TPIX Chain
              name: token.chainId == 4289
                  ? token.name
                  : '${token.name} · ${ChainConfig.byId(token.chainId).shortName}',
              logoUrl: wallet.tokenLogo(token),
              trust: wallet.tokenTrust(token),
              // ยังไม่เคยดึงยอดได้ = "—" ไม่ใช่ 0
              balance: raw == null
                  ? '—'
                  : bal >= 1000
                      ? '${(bal / 1000).toStringAsFixed(2)}K'
                      : bal.toStringAsFixed(4),
              isStale: wallet.isTokenBalanceStale(token.contractAddress, chainId: token.chainId),
              l: l,
              // แตะ = ส่งเหรียญนี้ (เลือกไว้ให้เลย), กดค้าง = ลบ (มีกล่องยืนยัน)
              onTap: token.chainId == 4289
                  ? () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => SendScreen(initialTokenAddress: token.contractAddress),
                        ),
                      )
                  : null,
              onLongPress: () => _confirmRemoveToken(token, wallet, l),
            );
          }),
          // โทเค็นที่สัญญาไม่มีบนเชนแล้ว (เช่นเพิ่มไว้ก่อน re-genesis) —
          // ไม่นับยอด ติดป้ายชัดๆ และให้ลบได้ (ต้องยืนยันก่อน ไม่ลบเองเงียบๆ)
          ...missing.map((token) => _buildMissingTokenRow(token, wallet, l)),
        ],
      ),
    );
  }

  Widget _buildTokenRow({
    required String symbol,
    required String name,
    required String balance,
    required LocaleProvider l,
    bool isNative = false,
    bool isStale = false,
    String? logoUrl,
    TokenTrust? trust,
    VoidCallback? onTap,
    VoidCallback? onLongPress,
  }) {
    final c = AppColors.of(context);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      onLongPress: onLongPress,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            // Logo — เหรียญ TPIX ใช้โลโก้เหรียญ, โทเค็นใช้โลโก้จาก URL (ไม่มีก็ตัวอักษรแรก)
            isNative
                ? const TpixCoinLogo(size: 36)
                : TokenAvatar(symbol: symbol, logoUrl: logoUrl, size: 36, color: AppTheme.accent),
            const SizedBox(width: TpixGap.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(symbol, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: c.text)),
                      ),
                      // ยืนยันแล้ว = ติ๊กฟ้า · ชื่อเลียนแบบตัวที่ยืนยันแล้ว = โล่เตือนสีแดง
                      if (trust != null && trust != TokenTrust.unverified) ...[
                        const SizedBox(width: TpixGap.xs),
                        TokenTrustIcon(trust: trust),
                      ],
                    ],
                  ),
                  Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: c.textMuted)),
                ],
              ),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(balance, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: c.text)),
                if (isStale)
                  Text(l.t('token.balanceStale'), style: const TextStyle(fontSize: 10, color: AppTheme.warm)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// แถวของโทเค็นที่สัญญาหายไปแล้ว — ป้ายเตือน + ปุ่มลบ (ไม่มียอด)
  Widget _buildMissingTokenRow(TokenInfo token, WalletProvider wallet, LocaleProvider l) {
    final c = AppColors.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Opacity(
            opacity: 0.5,
            child: TokenAvatar(symbol: token.symbol, logoUrl: wallet.tokenLogo(token), size: 36, color: c.textMuted),
          ),
          const SizedBox(width: TpixGap.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${token.symbol} · ${token.shortAddress}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: c.textMuted),
                ),
                Row(
                  children: [
                    const Icon(Icons.warning_amber_rounded, size: 12, color: AppTheme.warm),
                    const SizedBox(width: TpixGap.xs),
                    Flexible(
                      child: Text(
                        l.t('token.contractMissing'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 11, color: AppTheme.warm, fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
                Text(
                  l.t('token.contractMissingHint'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 10, color: c.textMuted),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: () => _confirmRemoveToken(token, wallet, l),
            style: TextButton.styleFrom(
              foregroundColor: AppTheme.danger,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              minimumSize: const Size(0, 36),
            ),
            child: Text(l.t('token.remove')),
          ),
        ],
      ),
    );
  }

  void _showChainInfo(WalletProvider wallet) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (sheetCtx) {
        final sc = AppColors.of(sheetCtx);
        return Container(
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
          color: sc.card,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(TpixRadius.lg)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 40, height: 4,
                decoration: BoxDecoration(
                  color: sc.textMuted.withValues(alpha: 0.3),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: TpixGap.xl),
            Row(
              children: [
                Text(
                  'Multi-Chain',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: sc.text),
                ),
                const SizedBox(width: TpixGap.sm),
                Text(
                  '(tap to switch)',
                  style: TextStyle(fontSize: 12, color: sc.textMuted),
                ),
              ],
            ),
            const SizedBox(height: TpixGap.lg),
            ...ChainConfig.all.map((chain) {
              double bal;
              if (chain.chainId == 4289) {
                bal = wallet.balance;
              } else {
                bal = wallet.getChainBalance(chain.chainId);
              }
              final isActive = chain.chainId == wallet.activeChainId;
              return GestureDetector(
                onTap: () {
                  Navigator.pop(sheetCtx); // pop first to prevent double-tap
                  wallet.switchChain(chain.chainId);
                },
                child: Container(
                  margin: const EdgeInsets.symmetric(vertical: 4),
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(TpixRadius.md),
                    color: isActive ? chain.color.withValues(alpha: 0.10) : Colors.transparent,
                    border: Border.all(
                      color: isActive ? chain.color.withValues(alpha: 0.30) : Colors.transparent,
                    ),
                  ),
                  child: Row(
                    children: [
                      ChainLogo(chain: chain, size: 32),
                      const SizedBox(width: TpixGap.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(chain.name, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: sc.text)),
                            Text('Chain ID: ${chain.chainId}', style: TextStyle(fontSize: 11, color: sc.textMuted)),
                          ],
                        ),
                      ),
                      Text(
                        '${bal.toStringAsFixed(4)} ${chain.symbol}',
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: chain.color),
                      ),
                      if (isActive) ...[
                        const SizedBox(width: TpixGap.sm),
                        Icon(Icons.check_circle, color: chain.color, size: 18),
                      ],
                    ],
                  ),
                ),
              );
            }),
            const SizedBox(height: TpixGap.lg),
          ],
        ),
      );
      },
    );
  }

  void _confirmRemoveToken(TokenInfo token, WalletProvider wallet, LocaleProvider l) {
    showDialog(
      context: context,
      builder: (ctx) {
        final dc = AppColors.of(ctx);
        return AlertDialog(
        backgroundColor: dc.card,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(TpixRadius.lg)),
        title: Text(l.t('token.removeConfirm'), style: const TextStyle(color: AppTheme.danger)),
        content: Text(
          '${token.name} (${token.symbol})\n${token.contractAddress}\n\n'
          '${l.t('token.removeBody').replaceAll('{symbol}', token.symbol)}',
          style: TextStyle(color: dc.textSec),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l.t('wallets.cancel'), style: TextStyle(color: dc.textMuted)),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
              wallet.removeToken(token.contractAddress, chainId: token.chainId);
            },
            child: Text(l.t('wallets.delete'), style: const TextStyle(color: AppTheme.danger, fontWeight: FontWeight.w700)),
          ),
        ],
      );
      },
    );
  }

  Widget _buildIdentityCard(LocaleProvider l) {
    return GestureDetector(
      onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const IdentityScreen())),
      child: Container(
        padding: const EdgeInsets.all(16),
        decoration: accentGlassCard(context, borderRadius: 16, accent: AppTheme.accent),
        child: Row(
          children: [
            Container(
              width: 44, height: 44,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: AppTheme.accent.withValues(alpha: 0.15),
                boxShadow: [
                  BoxShadow(
                    color: AppTheme.accent.withValues(alpha: 0.20),
                    blurRadius: 14,
                    spreadRadius: -2,
                  ),
                ],
              ),
              child: const Icon(Icons.shield_rounded, color: AppTheme.accent, size: 22),
            ),
            const SizedBox(width: TpixGap.lg),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(l.t('identity.title'), style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: AppTheme.accent)),
                  Text(l.t('identity.subtitle'), style: const TextStyle(fontSize: 11, color: AppTheme.textMuted)),
                ],
              ),
            ),
            const Icon(Icons.arrow_forward_ios, color: AppTheme.textMuted, size: 16),
          ],
        ),
      ),
    );
  }

  /// Recent transactions preview (last 3)
  Widget _buildRecentTx(WalletProvider wallet, LocaleProvider l) {
    if (wallet.txHistory.isEmpty) return const SizedBox.shrink();

    final recent = wallet.txHistory.take(3).toList();

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: adaptiveGlassCard(context, borderRadius: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(l.t('home.recentTx'), style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: AppColors.of(context).text)),
              const Spacer(),
              GestureDetector(
                onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const TxHistoryScreen())),
                child: Text(l.t('home.viewAll'), style: const TextStyle(fontSize: 12, color: AppTheme.primary)),
              ),
            ],
          ),
          const SizedBox(height: TpixGap.md),
          ...recent.map((tx) {
            final isSent = tx.direction == 'sent';
            // โทเค็นที่แอปไม่รู้จัก: สีกลาง ๆ ไม่ใช่เขียว "ได้รับ" — ชื่อเหรียญปลอมได้
            final unverified = isUnverifiedTokenTx(tx, userTokens: wallet.tokens);
            // เหรียญหลักมูลค่า 0 (approve ฯลฯ) = "เรียกสัญญา" ไม่ใช่ "-0.00 BNB"
            final call = isContractCallTx(tx);
            final color = unverified || call ? AppTheme.textSecondary : isSent ? AppTheme.danger : AppTheme.success;
            final icon = call
                ? Icons.link_rounded
                : isSent
                    ? Icons.arrow_upward_rounded
                    : Icons.arrow_downward_rounded;
            final sign = isSent ? '-' : '+';
            final amountText = Text(
              call
                  ? l.t('tx.contractCall')
                  : '$sign${tx.amount.toStringAsFixed(2)} ${activityTokenLabel(tx, unverified: unverified)}',
              textAlign: TextAlign.end,
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: color),
            );
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: [
                  // TPIX logo with direction badge
                  SizedBox(
                    width: 36,
                    height: 36,
                    child: Stack(
                      children: [
                        Container(
                          width: 32,
                          height: 32,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: color.withValues(alpha: 0.08),
                          ),
                          // TPIX = โลโก้เหรียญ, โทเค็น/เชนอื่น = ตัวอักษรแรกของสัญลักษณ์
                          child: tx.isTpix
                              ? const TpixCoinLogo(size: 32)
                              : TokenAvatar(symbol: tx.symbol, size: 32, color: color),
                        ),
                        Positioned(
                          right: 0,
                          bottom: 0,
                          child: Container(
                            width: 16,
                            height: 16,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: color,
                              border: Border.all(color: AppTheme.bgDark, width: 1.5),
                            ),
                            child: Icon(icon, color: Colors.white, size: 10),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: TpixGap.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isSent ? tx.shortTo : tx.shortFrom,
                          style: const TextStyle(fontSize: 13, color: AppTheme.textSecondary, fontFamily: 'monospace'),
                        ),
                        if (unverified)
                          Text(
                            l.t('tx.unverifiedTag'),
                            style: const TextStyle(fontSize: 10, color: AppTheme.textMuted, fontStyle: FontStyle.italic),
                          ),
                      ],
                    ),
                  ),
                  // จำนวน + ที่อยู่สัญญาของโทเค็นไม่รู้จักยาวกว่าปกติ → จำกัดความกว้าง ขึ้นบรรทัดใหม่แทนล้นขอบ
                  if (unverified) Flexible(child: amountText) else amountText,
                ],
              ),
            );
          }),
        ],
      ),
    );
  }

  Widget _buildInfoCards(LocaleProvider l) {
    return Column(
      children: [
        _buildInfoRow(Icons.speed, l.t('home.blockTime'), l.t('home.blockTimeVal'), AppTheme.success),
        const SizedBox(height: TpixGap.md),
        _buildInfoRow(Icons.local_gas_station, l.t('home.gasFee'), l.t('home.gasFeeVal'), AppTheme.warm),
        const SizedBox(height: TpixGap.md),
        _buildInfoRow(Icons.shield, l.t('home.consensus'), 'IBFT 2.0', AppTheme.accent),
        const SizedBox(height: TpixGap.md),
        // Settings shortcut
        GestureDetector(
          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SettingsScreen())),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            decoration: adaptiveGlassCard(context, borderRadius: 16),
            child: Row(
              children: [
                const Icon(Icons.settings_rounded, color: AppTheme.primary, size: 22),
                const SizedBox(width: TpixGap.md),
                Text(l.t('settings.title'), style: TextStyle(fontSize: 14, color: AppColors.of(context).textSec)),
                const Spacer(),
                Icon(Icons.arrow_forward_ios, color: AppColors.of(context).textMuted, size: 14),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildInfoRow(IconData icon, String title, String value, Color color) {
    final c = AppColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(TpixRadius.md),
        gradient: LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: c.isDark
              ? [color.withValues(alpha: 0.06), Colors.white.withValues(alpha: 0.04)]
              : [color.withValues(alpha: 0.04), Colors.white.withValues(alpha: 0.90)],
        ),
        border: Border.all(color: c.isDark ? color.withValues(alpha: 0.12) : c.glassBorder),
        boxShadow: c.cardShadow,
      ),
      child: Row(
        children: [
          Icon(icon, color: color, size: 22),
          const SizedBox(width: TpixGap.md),
          Text(title, style: TextStyle(fontSize: 14, color: AppColors.of(context).textSec)),
          const Spacer(),
          Text(value, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: color)),
        ],
      ),
    );
  }

  Widget _buildQuickLinks(LocaleProvider l) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: adaptiveGlassCard(context, borderRadius: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l.t('home.links'), style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: AppColors.of(context).text)),
          const SizedBox(height: TpixGap.md),
          _buildLink('🌐', 'TPIX TRADE', 'https://tpix.online'),
          _buildLink('🔍', 'Explorer', TpixChain.explorerUrl),
          _buildLink('📖', 'Whitepaper', 'https://tpix.online/whitepaper'),
          // มาสเตอร์โหนดสเตค/รับรางวัลได้ในแอปแล้ว — หน้านั้นมีปุ่มเปิดเว็บเองเมื่อระบบยังไม่เปิด
          _buildLink('🛡️', l.t('mn.title'), null, onTap: _openMasterNode),
        ],
      ),
    );
  }

  void _openMasterNode() {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const MasterNodeScreen()),
    );
  }

  /// [url] = เปิดเบราว์เซอร์ภายนอก / [onTap] = หน้าในแอป (ลูกศรต่างกันให้รู้ว่าจะออกจากแอปไหม)
  Widget _buildLink(String emoji, String label, String? url, {VoidCallback? onTap}) {
    final c = AppColors.of(context);
    return GestureDetector(
      onTap: onTap ??
          () => launchUrl(Uri.parse(url!), mode: LaunchMode.externalApplication),
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 3),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(TpixRadius.sm),
          color: c.isDark ? Colors.white.withValues(alpha: 0.03) : Colors.black.withValues(alpha: 0.02),
        ),
        child: Row(
          children: [
            Text(emoji, style: const TextStyle(fontSize: 18)),
            const SizedBox(width: TpixGap.md),
            Text(label, style: TextStyle(fontSize: 14, color: c.textSec)),
            const Spacer(),
            Icon(onTap != null ? Icons.arrow_forward_ios : Icons.open_in_new,
                size: onTap != null ? 14 : 16, color: c.textMuted),
          ],
        ),
      ),
    );
  }
}

class _OrbPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = AppTheme.primary.withValues(alpha: 0.08)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    canvas.drawCircle(Offset(size.width / 2, size.height / 2), size.width / 2, paint);

    final dotPaint = Paint()..color = AppTheme.primary.withValues(alpha: 0.5);
    canvas.drawCircle(Offset(size.width / 2, 0), 3, dotPaint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
