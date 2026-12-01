import 'dart:math' as math;

import 'package:flutter/material.dart';
import '../core/themes/tokens.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import '../core/locale_provider.dart';
import '../core/theme.dart';
import '../core/themes/widgets/screen_background.dart';
import '../core/theme_provider.dart';
import '../core/themes/theme_bundle.dart';
import '../providers/wallet_provider.dart';
import '../services/biometric_service.dart';
import '../services/fiat_service.dart';
import '../services/wallet_service.dart';
import 'backup_screen.dart';
import 'pin_screen.dart';
import 'onboarding_screen.dart';
import 'dapp_connect_screen.dart';
import 'dapp_browser_screen.dart';
import '../services/dapp_browser/default_browser.dart';
import '../widgets/obsidian/browser_glyph.dart';
import 'sign_history_screen.dart';
import '../widgets/bug_report_sheet.dart';
import '../services/walletconnect_service.dart';
import '../services/update_service.dart';
import '../providers/update_provider.dart';
import '../services/identity_service.dart';
import '../widgets/obsidian/obsidian.dart';
import '../widgets/obsidian/obsidian_list_group.dart';
import '../widgets/obsidian/obsidian_screen_dim.dart';
import '../widgets/obsidian/obsidian_sheet_frame.dart';
import '../widgets/obsidian/obsidian_toggle.dart';
import '../widgets/tpix_coin_logo.dart';
import '../widgets/tx_auth.dart' show authorizeTransaction;
import 'identity_screen.dart';
import 'obsidian_tabs.dart';
import 'receive_screen.dart';

// หน้าตั้งค่าธีม Obsidian (A-Settings.dc.html) — ธีมอื่นใช้เลย์เอาต์เดิมด้านล่าง
part 'settings_obsidian.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  String _appVersion = '';
  bool _isBioToggling = false;

  // ── ธีม Obsidian (โหลดครั้งเดียว ไม่ใช่ FutureBuilder ทุกเฟรม — กันสวิตช์กะพริบ) ──
  String _versionName = '';

  /// ระดับการปกป้องตัวตน 0..3 — null = ยังอ่านไม่เสร็จ/อ่านไม่ได้ (ไม่โชว์ค่าเดา)
  int? _identityLevel;

  /// เครื่องรองรับสแกนนิ้ว — null = ยังไม่รู้ (ซ่อนแถวไว้ก่อน)
  bool? _bioSupported;
  bool _bioEnabled = false;
  bool _obsLoaded = false;
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _loadVersion();
    // แถว "ตั้งเป็นเบราว์เซอร์หลัก" — ป้าย "ใช้อยู่" ตามสถานะจริงของเครื่อง
    if (DefaultBrowser.supported) DefaultBrowser.refresh();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // อ่านสถานะสำหรับหน้า Obsidian เมื่อเป็นธีมนี้จริง (สลับธีมมาระหว่างเปิดหน้าก็โหลดให้)
    if (!_obsLoaded && TpixThemeExtension.of(context).themeId == ThemeId.obsidian) {
      _obsLoaded = true;
      _loadIdentityLevel();
      _loadBiometric();
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _loadVersion() async {
    final info = await PackageInfo.fromPlatform();
    if (mounted) {
      setState(() {
        _appVersion = '${info.version} (${info.buildNumber})';
        _versionName = info.version;
      });
    }
  }

  Future<void> _loadIdentityLevel() async {
    try {
      final status = await IdentityService().getStatus();
      if (!mounted) return;
      setState(() => _identityLevel = (status['level'] as int?) ?? 0);
    } catch (e) {
      // อ่านไม่ได้ → ไม่โชว์ระดับเลย (ดีกว่าบอกผิดว่ายังไม่ได้ป้องกัน)
      debugPrint('settings identity: ${e.runtimeType}');
    }
  }

  Future<void> _loadBiometric() async {
    final bio = BiometricService();
    try {
      final supported = await bio.isDeviceSupported();
      final enabled = supported && await bio.isEnabled();
      if (!mounted) return;
      setState(() {
        _bioSupported = supported;
        _bioEnabled = enabled;
      });
    } catch (e) {
      debugPrint('settings biometric: ${e.runtimeType}');
      if (mounted) setState(() => _bioSupported = false);
    }
  }

  /// เปิด/ปิดสแกนนิ้ว (ทุกธีมใช้ตัวนี้) — เปิดต้องใส่ PIN ถูก + สแกนผ่านก่อน
  /// กดซ้ำระหว่างทำงานไม่ทำซ้ำ · ยกเลิก/PIN ผิด = ค่าเดิม
  Future<void> _toggleBiometric(LocaleProvider l, bool enabled) async {
    if (_isBioToggling) return; // double-tap guard
    setState(() => _isBioToggling = true);
    final bioService = BiometricService();

    try {
      final newVal = !enabled;
      final wallet = context.read<WalletProvider>();
      if (newVal) {
        // Ask for PIN to save biometric token
        final pin = await _askPinDialog(l);
        if (pin == null || !mounted) return;

        final pinValid = await WalletService.verifyPin(pin);
        if (!pinValid) {
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(l.t('pin.wrong')), backgroundColor: AppTheme.danger, duration: const Duration(seconds: 2)),
          );
          return;
        }

        final authed = await bioService.authenticate(l.t('home.biometricSetup'));
        if (!authed || !mounted) return;

        await bioService.setEnabled(true);
        await wallet.saveBiometricToken(pin);
      } else {
        await bioService.setEnabled(false);
        await wallet.clearBiometricToken();
      }
    } finally {
      if (mounted) setState(() => _isBioToggling = false);
      // อ่านค่าจริงหลังทำงาน (สำเร็จ/ยกเลิก) — สวิตช์ต้องตรงกับที่บันทึกไว้
      if (mounted && _obsLoaded) await _loadBiometric();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.watch<LocaleProvider>();
    if (TpixThemeExtension.of(context).themeId == ThemeId.obsidian) {
      return _buildObsidian(l);
    }
    return Scaffold(
      body: TpixScreenBackground(
        settings: true,
        child: SafeArea(
          child: Column(
            children: [
              _buildHeader(l),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // --- General ---
                      _sectionTitle(l.t('settings.general')),
                      const SizedBox(height: TpixGap.sm),
                      _buildLanguageTile(l),
                      const SizedBox(height: TpixGap.sm),
                      _buildThemeTile(l),
                      const SizedBox(height: TpixGap.sm),
                      _buildBiometricTile(l),

                      const SizedBox(height: TpixGap.xxl),

                      // --- Security ---
                      _sectionTitle(l.t('settings.security')),
                      const SizedBox(height: TpixGap.sm),
                      _buildTile(
                        icon: Icons.vpn_key_rounded,
                        color: AppTheme.accent,
                        title: l.t('settings.backup'),
                        subtitle: l.t('settings.backupDesc'),
                        onTap: () => _viewBackup(l),
                      ),
                      const SizedBox(height: TpixGap.sm),
                      _buildTile(
                        icon: Icons.lock_rounded,
                        color: AppTheme.warm,
                        title: l.t('settings.lock'),
                        subtitle: l.t('settings.lockDesc'),
                        onTap: () {
                          context.read<WalletProvider>().lock();
                          Navigator.pushAndRemoveUntil(
                            context,
                            MaterialPageRoute(builder: (_) => const PinScreen()),
                            (_) => false,
                          );
                        },
                      ),
                      const SizedBox(height: TpixGap.sm),
                      // Sign history — audit log ของ cross-app sign requests
                      _buildTile(
                        icon: Icons.draw_rounded,
                        color: AppTheme.primary,
                        title: l.isThai
                            ? 'ประวัติการเซ็น'
                            : 'Sign History',
                        subtitle: l.isThai
                            ? 'ดูประวัติการเซ็นให้แอพอื่น (TPIX Trade ฯลฯ)'
                            : 'Audit cross-app signatures (TPIX Trade, etc.)',
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => const SignHistoryScreen(),
                          ),
                        ),
                      ),
                      const SizedBox(height: TpixGap.sm),
                      // รายงานปัญหา — ส่งสภาพแอป + เหตุการณ์ล่าสุดเข้าระบบรายงานบั๊กกลางทันที
                      _buildTile(
                        icon: Icons.bug_report_outlined,
                        color: AppTheme.accent,
                        title: l.isThai ? 'รายงานปัญหา' : 'Report a problem',
                        subtitle: l.isThai
                            ? 'ส่งให้ทีมงานพร้อมสภาพแอปตอนนี้ (ไม่มีข้อมูลลับ)'
                            : 'Send to the team with the current app state (no secrets)',
                        onTap: () => showBugReportSheet(context, isThai: l.isThai),
                      ),

                      const SizedBox(height: TpixGap.xxl),

                      // --- Network ---
                      _sectionTitle(l.t('settings.network')),
                      const SizedBox(height: TpixGap.sm),
                      _buildInfoTile(Icons.link_rounded, 'RPC', TpixChain.rpcUrl, AppTheme.primary),
                      const SizedBox(height: TpixGap.sm),
                      _buildInfoTile(Icons.tag, 'Chain ID', TpixChain.chainId.toString(), AppTheme.accent),
                      const SizedBox(height: TpixGap.sm),
                      _buildInfoTile(Icons.token_rounded, l.t('settings.symbol'), TpixChain.symbol, AppTheme.warm),
                      const SizedBox(height: TpixGap.sm),
                      _buildInfoTile(Icons.speed, l.t('home.consensus'), 'IBFT 2.0', AppTheme.success),

                      const SizedBox(height: TpixGap.xxl),

                      // --- WalletConnect ---
                      _sectionTitle(l.t('wc.sectionTitle')),
                      const SizedBox(height: TpixGap.sm),
                      _buildWalletConnectTile(l),

                      const SizedBox(height: TpixGap.xxl),

                      // --- App ---
                      _sectionTitle(l.t('settings.general')),
                      const SizedBox(height: TpixGap.sm),
                      _buildTile(
                        icon: Icons.system_update_rounded,
                        color: AppTheme.primary,
                        title: l.t('update.check_button'),
                        subtitle: l.t('update.check_desc'),
                        onTap: () => _manualCheckUpdate(l),
                      ),

                      const SizedBox(height: TpixGap.xxl),

                      // --- Danger Zone ---
                      _sectionTitle(l.t('settings.dangerZone')),
                      const SizedBox(height: TpixGap.sm),
                      _buildTile(
                        icon: Icons.delete_forever_rounded,
                        color: AppTheme.danger,
                        title: l.t('settings.deleteAll'),
                        subtitle: l.t('settings.deleteAllDesc'),
                        onTap: () => _confirmDeleteAll(l),
                      ),

                      const SizedBox(height: TpixGap.xxl),

                      // --- About ---
                      Center(
                        child: Column(
                          children: [
                            // ถอดรหัสที่ 144px (48 logical x 3 dpr)
                            Image.asset('assets/images/logowallet.png', width: 48, height: 48, cacheWidth: 144, cacheHeight: 144),
                            const SizedBox(height: TpixGap.sm),
                            Text('TPIX Wallet', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: AppColors.of(context).text)),
                            if (_appVersion.isNotEmpty)
                              Text('v$_appVersion', style: const TextStyle(fontSize: 12, color: AppTheme.textMuted)),
                            const SizedBox(height: TpixGap.xs),
                            GestureDetector(
                              onTap: () => launchUrl(Uri.parse('https://tpix.online'), mode: LaunchMode.externalApplication),
                              child: const Text('tpix.online', style: TextStyle(fontSize: 12, color: AppTheme.primary)),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: TpixGap.xxxl),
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

  Widget _buildHeader(LocaleProvider l) {
    final c = AppColors.of(context);
    return Padding(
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
              Text(l.t('settings.title'), style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: c.text)),
              Text(l.t('settings.subtitle'), style: TextStyle(fontSize: 12, color: c.textMuted)),
            ],
          ),
        ],
      ),
    );
  }

  Widget _sectionTitle(String title) {
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: Text(title, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppColors.of(context).textMuted, letterSpacing: 1)),
    );
  }

  Widget _buildLanguageTile(LocaleProvider l) {
    final c = AppColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: adaptiveGlassCard(context, borderRadius: 16),
      child: Row(
        children: [
          const Icon(Icons.language_rounded, color: AppTheme.primary, size: 22),
          const SizedBox(width: TpixGap.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(l.t('settings.language'), style: TextStyle(fontSize: 14, color: c.text)),
                Text(l.isThai ? 'Thai' : 'English', style: TextStyle(fontSize: 11, color: c.textMuted)),
              ],
            ),
          ),
          GestureDetector(
            onTap: () => l.toggle(),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(TpixRadius.sm),
                color: AppTheme.primary.withValues(alpha: 0.12),
                border: Border.all(color: AppTheme.primary.withValues(alpha: 0.3)),
              ),
              child: Text(l.isThai ? 'TH' : 'EN', style: const TextStyle(fontSize: 13, color: AppTheme.primary, fontWeight: FontWeight.w700)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildThemeTile(LocaleProvider l) {
    final c = AppColors.of(context);
    final themeProv = context.watch<ThemeProvider>();
    final bundle = themeProv.current;
    final isDark = l.isDark;

    return GestureDetector(
      onTap: () => _showThemePicker(l),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: adaptiveGlassCard(context, borderRadius: 16),
        child: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(TpixRadius.sm),
                gradient: bundle.buildDark().extension<TpixThemeExtension>()!.brandGradient,
              ),
              child: Icon(bundle.icon, color: Colors.white, size: 18),
            ),
            const SizedBox(width: TpixGap.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(l.t('settings.theme'), style: TextStyle(fontSize: 14, color: c.text)),
                  Text(
                    '${l.isThai ? bundle.nameTh : bundle.nameEn} · ${isDark ? l.t('settings.themeDark') : l.t('settings.themeLight')}',
                    style: TextStyle(fontSize: 11, color: c.textMuted),
                  ),
                ],
              ),
            ),
            Icon(Icons.chevron_right_rounded, color: c.textMuted, size: 20),
          ],
        ),
      ),
    );
  }

  void _showThemePicker(LocaleProvider l) {
    final themeProv = context.read<ThemeProvider>();
    final obsidian = TpixThemeExtension.of(context).themeId == ThemeId.obsidian;
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (sheetCtx) => obsidian
          ? _ObsThemePickerSheet(locale: l, themeProv: themeProv)
          : _ThemePickerSheet(locale: l, themeProv: themeProv),
    );
  }

  Widget _buildBiometricTile(LocaleProvider l) {
    final bioService = BiometricService();
    return FutureBuilder<bool>(
      future: bioService.isDeviceSupported(),
      builder: (context, snapshot) {
        if (snapshot.data != true) return const SizedBox.shrink();
        return FutureBuilder<bool>(
          future: bioService.isEnabled(),
          builder: (context, enabledSnap) {
            final enabled = enabledSnap.data ?? false;
            return GestureDetector(
              onTap: () => _toggleBiometric(l, enabled),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                decoration: adaptiveGlassCard(context, borderRadius: 16),
                child: Row(
                  children: [
                    Icon(Icons.fingerprint, color: enabled ? AppTheme.primary : AppColors.of(context).textMuted, size: 22),
                    const SizedBox(width: TpixGap.md),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(l.t('settings.biometric'), style: TextStyle(fontSize: 14, color: AppColors.of(context).text)),
                          Text(l.t('settings.biometricDesc'), style: TextStyle(fontSize: 11, color: AppColors.of(context).textMuted)),
                        ],
                      ),
                    ),
                    Container(
                      width: 44,
                      height: 24,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(TpixRadius.sm),
                        color: enabled ? AppTheme.primary.withValues(alpha: 0.3) : Colors.white.withValues(alpha: 0.1),
                      ),
                      child: AnimatedAlign(
                        duration: const Duration(milliseconds: 200),
                        alignment: enabled ? Alignment.centerRight : Alignment.centerLeft,
                        child: Container(
                          width: 20,
                          height: 20,
                          margin: const EdgeInsets.symmetric(horizontal: 2),
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: enabled ? AppTheme.primary : AppTheme.textMuted,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildTile({
    required IconData icon,
    required Color color,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    final c = AppColors.of(context);
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: adaptiveGlassCard(context, borderRadius: 16),
        child: Row(
          children: [
            Icon(icon, color: color, size: 22),
            const SizedBox(width: TpixGap.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: TextStyle(fontSize: 14, color: c.text)),
                  Text(subtitle, style: TextStyle(fontSize: 11, color: c.textMuted)),
                ],
              ),
            ),
            Icon(Icons.arrow_forward_ios, color: c.textMuted, size: 14),
          ],
        ),
      ),
    );
  }

  Widget _buildInfoTile(IconData icon, String title, String value, Color color) {
    final c = AppColors.of(context);
    return GestureDetector(
      onTap: () {
        Clipboard.setData(ClipboardData(text: value));
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.read<LocaleProvider>().t('home.copied')}'), backgroundColor: AppTheme.success, duration: const Duration(seconds: 1)),
        );
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: adaptiveGlassCard(context, borderRadius: 16),
        child: Row(
          children: [
            Icon(icon, color: color, size: 22),
            const SizedBox(width: TpixGap.md),
            Text(title, style: TextStyle(fontSize: 14, color: c.textSec)),
            const Spacer(),
            Flexible(
              child: Text(value, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: color), overflow: TextOverflow.ellipsis),
            ),
            const SizedBox(width: TpixGap.xs),
            Icon(Icons.copy, size: 12, color: c.textMuted),
          ],
        ),
      ),
    );
  }

  Widget _buildWalletConnectTile(LocaleProvider l) {
    final wc = context.watch<WalletConnectService>();
    final sessionCount = wc.sessions.length;

    return _buildTile(
      icon: Icons.qr_code_scanner_rounded,
      color: AppTheme.accent,
      title: l.t('wc.title'),
      subtitle: sessionCount > 0
          ? '$sessionCount ${l.t('wc.activeCount')}'
          : l.t('wc.noSessions'),
      onTap: () => Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => const DAppConnectScreen()),
      ),
    );
  }

  /// Manual update check — force (bypass 6h cache)
  Future<void> _manualCheckUpdate(LocaleProvider l) async {
    final updateProvider = context.read<UpdateProvider>();

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(l.t('update.checking')),
        duration: const Duration(seconds: 1),
      ),
    );

    final result = await updateProvider.manualCheck();
    if (!mounted) return;

    if (result != null && result.available) {
      UpdateService.showUpdateDialog(context, result, updateProvider.service);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l.t('update.latest')),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  /// View backup seed phrase — requires PIN verification first
  Future<void> _viewBackup(LocaleProvider l) async {
    final mnemonic = context.read<WalletProvider>().mnemonic;
    if (mnemonic == null || mnemonic.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l.t('settings.noMnemonic')), backgroundColor: AppTheme.warm, duration: const Duration(seconds: 2)),
      );
      return;
    }

    // Require PIN verification before showing seed phrase
    final pin = await _askPinDialog(l);
    if (pin == null || !mounted) return;

    final pinValid = await WalletService.verifyPin(pin);
    if (!pinValid) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l.t('pin.wrong')), backgroundColor: AppTheme.danger, duration: const Duration(seconds: 2)),
      );
      return;
    }

    if (!mounted) return;
    Navigator.push(context, MaterialPageRoute(builder: (_) => BackupScreen(mnemonic: mnemonic, viewOnly: true)));
  }

  Future<void> _confirmDeleteAll(LocaleProvider l) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppTheme.bgCard,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(TpixRadius.lg)),
        title: Text(l.t('settings.deleteConfirm'), style: const TextStyle(color: AppTheme.danger)),
        content: Text(l.t('settings.deleteConfirmMsg'), style: const TextStyle(color: AppTheme.textSecondary)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(l.t('wallets.cancel'), style: const TextStyle(color: AppTheme.textMuted)),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(l.t('wallets.delete'), style: const TextStyle(color: AppTheme.danger, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;
    // ★ เดิมกดยืนยันกล่องเดียวก็ลบทุกกระเป๋า (แต่แค่ดูวลีกู้คืนยังต้องใส่ PIN) → ยืนยันตัวตนก่อนลบ
    //   ยกเลิก/ไม่ผ่าน = ไม่ลบอะไร
    final authed = await authorizeTransaction(context, reason: l.t('settings.deleteAuthReason'));
    if (!authed || !mounted) return;
    await context.read<WalletProvider>().deleteWallet();
    if (!mounted) return;
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (_) => const OnboardingScreen()),
      (_) => false,
    );
  }

  /// PIN dialog for biometric enable (same as home_screen version)
  Future<String?> _askPinDialog(LocaleProvider l) async {
    String pin = '';
    return showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            return AlertDialog(
              backgroundColor: AppTheme.bgCard,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(TpixRadius.lg)),
              title: Text(l.t('settings.enterPin'), style: const TextStyle(color: Colors.white, fontSize: 18)),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(l.t('settings.enterPinHint'), style: const TextStyle(color: AppTheme.textMuted, fontSize: 13)),
                  const SizedBox(height: TpixGap.lg),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: List.generate(6, (i) {
                      final filled = i < pin.length;
                      return Container(
                        margin: const EdgeInsets.symmetric(horizontal: 6),
                        width: filled ? 16 : 12,
                        height: filled ? 16 : 12,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: filled ? AppTheme.primary : Colors.white.withValues(alpha: 0.1),
                          border: !filled ? Border.all(color: Colors.white.withValues(alpha: 0.15)) : null,
                        ),
                      );
                    }),
                  ),
                  const SizedBox(height: TpixGap.xl),
                  ...[['1','2','3'], ['4','5','6'], ['7','8','9'], ['','0','DEL']].map((row) {
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                        children: row.map((key) {
                          if (key.isEmpty) return const SizedBox(width: 56, height: 56);
                          if (key == 'DEL') {
                            return SizedBox(
                              width: 56, height: 56,
                              child: IconButton(
                                onPressed: () {
                                  if (pin.isNotEmpty) setDialogState(() => pin = pin.substring(0, pin.length - 1));
                                },
                                icon: const Icon(Icons.backspace_outlined, color: AppTheme.textSecondary, size: 20),
                              ),
                            );
                          }
                          return SizedBox(
                            width: 56, height: 56,
                            child: Material(
                              color: Colors.transparent,
                              child: InkWell(
                                borderRadius: BorderRadius.circular(TpixRadius.hero(context)),
                                onTap: () {
                                  if (pin.length >= 6) return;
                                  setDialogState(() => pin += key);
                                  if (pin.length == 6) Navigator.of(ctx).pop(pin);
                                },
                                child: Container(
                                  decoration: BoxDecoration(shape: BoxShape.circle, color: Colors.white.withValues(alpha: 0.04)),
                                  alignment: Alignment.center,
                                  child: Text(key, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w600, color: Colors.white)),
                                ),
                              ),
                            ),
                          );
                        }).toList(),
                      ),
                    );
                  }),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(null),
                  child: Text(l.t('wallets.cancel'), style: const TextStyle(color: AppTheme.textMuted)),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

// ──────────────────────────────────────────────────────────────────────────
// Theme Picker Bottom Sheet — เลือกธีม + (ถ้ารองรับ) light/dark
// ──────────────────────────────────────────────────────────────────────────

class _ThemePickerSheet extends StatelessWidget {
  final LocaleProvider locale;
  final ThemeProvider themeProv;
  const _ThemePickerSheet({required this.locale, required this.themeProv});

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    return Container(
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(TpixRadius.lg)),
        border: Border(
          top: BorderSide(color: c.border, width: 1),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Drag handle
            Container(
              margin: const EdgeInsets.only(top: 12, bottom: 8),
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: c.textMuted.withValues(alpha: 0.4),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            // Title
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
              child: Row(
                children: [
                  Icon(Icons.palette_rounded, color: c.brandPrimary, size: 20),
                  const SizedBox(width: TpixGap.sm),
                  Text(
                    locale.isThai ? 'เลือกธีม' : 'Choose Theme',
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: c.text,
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
              child: Text(
                locale.isThai
                    ? 'แต่ละธีมเปลี่ยนทั้งสี ฟอนต์ และเอฟเฟกต์ทั่วทั้งแอพ'
                    : 'Each theme changes colors, fonts, and effects across the app',
                style: TextStyle(fontSize: 12, color: c.textMuted),
              ),
            ),

            // Theme cards (staggered entrance)
            ...ThemeProvider.registry.asMap().entries.map((entry) {
              final i = entry.key;
              final bundle = entry.value;
              final isSelected = bundle.id == themeProv.id;
              return TweenAnimationBuilder<double>(
                tween: Tween(begin: 0.0, end: 1.0),
                duration: Duration(milliseconds: 350 + i * 90),
                curve: Curves.easeOutCubic,
                builder: (_, t, child) => Transform.translate(
                  offset: Offset(0, (1 - t) * 30),
                  child: Opacity(opacity: t, child: child),
                ),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                  child: _ThemeCard(
                    bundle: bundle,
                    isSelected: isSelected,
                    isThai: locale.isThai,
                    onTap: () async {
                      await themeProv.setTheme(bundle.id);
                      if (context.mounted) Navigator.pop(context);
                    },
                  ),
                ),
              );
            }),

            const SizedBox(height: TpixGap.sm),

            // Light/Dark toggle (เฉพาะธีมที่รองรับ)
            if (themeProv.current.supportsLight)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: c.surface,
                    borderRadius: BorderRadius.circular(TpixRadius.sm),
                    border: Border.all(color: c.border),
                  ),
                  child: Row(
                    children: [
                      _ModeChip(
                        label: locale.t('settings.themeLight'),
                        icon: Icons.light_mode_rounded,
                        active: !locale.isDark,
                        onTap: () {
                          if (locale.isDark) locale.toggleTheme();
                        },
                      ),
                      _ModeChip(
                        label: locale.t('settings.themeDark'),
                        icon: Icons.dark_mode_rounded,
                        active: locale.isDark,
                        onTap: () {
                          if (!locale.isDark) locale.toggleTheme();
                        },
                      ),
                    ],
                  ),
                ),
              )
            else
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
                child: Row(
                  children: [
                    Icon(Icons.info_outline, size: 14, color: c.textMuted),
                    const SizedBox(width: TpixGap.sm),
                    Expanded(
                      child: Text(
                        locale.isThai
                            ? 'ธีมนี้รองรับโหมดมืดเท่านั้น (ตามอุดมการณ์ CRT)'
                            : 'This theme is dark-only (CRT spirit)',
                        style: TextStyle(fontSize: 11, color: c.textMuted),
                      ),
                    ),
                  ],
                ),
              ),

            const SizedBox(height: TpixGap.md),
          ],
        ),
      ),
    );
  }
}

class _ThemeCard extends StatefulWidget {
  final ThemeBundle bundle;
  final bool isSelected;
  final bool isThai;
  final VoidCallback onTap;

  const _ThemeCard({
    required this.bundle,
    required this.isSelected,
    required this.isThai,
    required this.onTap,
  });

  @override
  State<_ThemeCard> createState() => _ThemeCardState();
}

class _ThemeCardState extends State<_ThemeCard>
    with SingleTickerProviderStateMixin {
  late final AnimationController _glowCtrl;

  @override
  void initState() {
    super.initState();
    // Glow pulse 2 วินาที — เฉพาะ selected card
    _glowCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1800),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _glowCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ext = widget.bundle.buildDark().extension<TpixThemeExtension>()!;
    final c = AppColors.of(context);

    return GestureDetector(
      onTap: widget.onTap,
      child: AnimatedBuilder(
        animation: _glowCtrl,
        builder: (_, __) {
          final glowAlpha = widget.isSelected
              ? 0.20 + 0.20 * Curves.easeInOut.transform(_glowCtrl.value)
              : 0.0;
          return AnimatedContainer(
            duration: const Duration(milliseconds: 250),
            curve: Curves.easeOutCubic,
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(TpixRadius.md),
              gradient: widget.isSelected
                  ? LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        ext.brandPrimary.withValues(alpha: 0.18),
                        ext.brandSecondary.withValues(alpha: 0.10),
                      ],
                    )
                  : null,
              color: widget.isSelected ? null : c.surface,
              border: Border.all(
                color: widget.isSelected ? ext.brandPrimary : c.border,
                width: widget.isSelected ? 2 : 1,
              ),
              boxShadow: widget.isSelected
                  ? [
                      BoxShadow(
                        color: ext.brandPrimary.withValues(alpha: glowAlpha),
                        blurRadius: 24,
                        spreadRadius: -1,
                      ),
                    ]
                  : null,
            ),
            child: Row(
              children: [
                // Mini swatch with shimmer when selected
                Container(
                  width: 56,
                  height: 56,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(TpixRadius.sm),
                    gradient: ext.brandGradient,
                    boxShadow: widget.isSelected
                        ? [
                            BoxShadow(
                              color: ext.brandPrimary.withValues(alpha: 0.6),
                              blurRadius: 12,
                              spreadRadius: -2,
                            ),
                          ]
                        : null,
                  ),
                  child: Icon(widget.bundle.icon, color: Colors.white, size: 26),
                ),
                const SizedBox(width: TpixGap.lg),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        widget.isThai ? widget.bundle.nameTh : widget.bundle.nameEn,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: c.text,
                        ),
                      ),
                      const SizedBox(height: TpixGap.hair),
                      Text(
                        widget.isThai
                            ? widget.bundle.taglineTh
                            : widget.bundle.taglineEn,
                        style: TextStyle(fontSize: 12, color: c.textSec),
                      ),
                    ],
                  ),
                ),
                // Animated check (bouncy entry when selected)
                AnimatedSwitcher(
                  duration: const Duration(milliseconds: 300),
                  transitionBuilder: (child, anim) => ScaleTransition(
                    scale: CurvedAnimation(parent: anim, curve: Curves.elasticOut),
                    child: child,
                  ),
                  child: widget.isSelected
                      ? Container(
                          key: const ValueKey('selected'),
                          width: 28,
                          height: 28,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: ext.brandPrimary,
                          ),
                          child: const Icon(Icons.check_rounded,
                              color: Colors.white, size: 18),
                        )
                      : Icon(
                          Icons.radio_button_unchecked,
                          key: const ValueKey('unselected'),
                          color: c.textMuted,
                          size: 24,
                        ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _ModeChip extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool active;
  final VoidCallback onTap;

  const _ModeChip({
    required this.label,
    required this.icon,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    return Expanded(
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          padding: const EdgeInsets.symmetric(vertical: 10),
          decoration: BoxDecoration(
            color: active ? c.brandPrimary.withValues(alpha: 0.18) : Colors.transparent,
            borderRadius: BorderRadius.circular(TpixRadius.sm),
            border: active
                ? Border.all(color: c.brandPrimary.withValues(alpha: 0.5))
                : null,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 16, color: active ? c.brandPrimary : c.textMuted),
              const SizedBox(width: TpixGap.sm),
              Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                  color: active ? c.text : c.textMuted,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

