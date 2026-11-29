import 'package:flutter/material.dart';
import '../core/themes/tokens.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../core/locale_provider.dart';
import '../core/theme.dart';
import '../core/themes/theme_bundle.dart';
import '../core/themes/widgets/screen_background.dart';
import '../widgets/obsidian/obsidian.dart';
import '../widgets/obsidian/obsidian_brand_orb.dart';
import '../providers/wallet_provider.dart';
import 'backup_screen.dart';
import 'import_screen.dart';

class OnboardingScreen extends StatefulWidget {
  const OnboardingScreen({super.key});

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;

  /// กันกด "สร้างกระเป๋า" ซ้ำระหว่างกำลังสร้าง (ไม่งั้นได้กระเป๋า/วลีสองชุด)
  bool _creating = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    )..forward();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _createWallet() async {
    if (_creating) return;
    _creating = true;
    try {
      await _createWalletOnce();
    } finally {
      _creating = false;
    }
  }

  Future<void> _createWalletOnce() async {
    final l = context.read<LocaleProvider>();
    // Ask for wallet name first
    final name = await _askWalletName(l);
    if (name == null || !mounted) return;

    final provider = context.read<WalletProvider>();
    try {
      // ย้อนกลับมาจากหน้าสำรอง/ตั้ง PIN แล้วกดสร้างอีกครั้ง → ทิ้งกระเป๋าที่ยังไม่บันทึกก่อน
      // (ได้ 12 คำชุดเดิม ไม่ใช่กระเป๋าใบที่สองจาก seed เดียวกัน)
      await provider.discardUnsavedWallets(keepGeneratedSeed: true);
      if (!mounted) return;
      final result = await provider.createWallet(name: name.isEmpty ? null : name);
      if (!mounted) return;
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => BackupScreen(mnemonic: result['mnemonic']!),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l.t('import.errorGeneral')),
          backgroundColor: AppTheme.danger,
        ),
      );
    }
  }

  Future<String?> _askWalletName(LocaleProvider l) async {
    final c = AppColors.of(context);
    final controller = TextEditingController(text: '');
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: c.card,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(TpixRadius.lg)),
        title: Text(l.t('wallets.nameTitle'), style: TextStyle(color: c.text, fontSize: 18)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(l.t('wallets.nameHint'), style: TextStyle(color: c.textMuted, fontSize: 13)),
            const SizedBox(height: TpixGap.lg),
            TextField(
              controller: controller,
              autofocus: true,
              maxLength: 24,
              style: TextStyle(color: c.text),
              decoration: InputDecoration(
                hintText: l.t('wallets.namePlaceholder'),
                hintStyle: TextStyle(color: c.textMuted),
                filled: true,
                fillColor: c.surface,
                counterStyle: TextStyle(color: c.textMuted),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(TpixRadius.sm),
                  borderSide: BorderSide(color: c.border),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(TpixRadius.sm),
                  borderSide: const BorderSide(color: AppTheme.primary),
                ),
              ),
              onSubmitted: (_) => Navigator.pop(ctx, controller.text.trim()),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, null),
            child: Text(l.t('wallets.cancel'), style: TextStyle(color: c.textMuted)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: Text(l.t('wallets.save'), style: const TextStyle(color: AppTheme.primary, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
    controller.dispose();
    return result;
  }

  Future<void> _importWallet() async {
    // สร้างไว้แล้วย้อนกลับมานำเข้าแทน → กระเป๋า/12 คำที่ยังไม่บันทึกต้องไม่ติดไปกับกระเป๋าที่นำเข้า
    await context.read<WalletProvider>().discardUnsavedWallets();
    if (!mounted) return;
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const ImportScreen()),
    );
  }

  /// ธีม Obsidian: จานโลโก้ + ปุ่มสร้าง (ขาวนูน) / นำเข้า (กระจก) — ตัวจัดการเดิม
  Widget _buildObsidian() {
    final st = ObsidianStyle.of(context);
    final l = context.watch<LocaleProvider>();
    Widget choice({
      required ObsidianSurface surface,
      required String icon,
      required String label,
      required String sub,
      required Color fg,
      required Color subColor,
      required VoidCallback onTap,
    }) =>
        ObsidianPanel(
          surface: surface,
          onTap: onTap,
          semanticLabel: label,
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
          child: Row(
            children: [
              Icon3D(icon, size: 40),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label, style: st.ui(fontSize: 17, fontWeight: FontWeight.w600, color: fg)),
                    Text(sub, style: st.ui(fontSize: 12, color: subColor)),
                  ],
                ),
              ),
              Icon(Icons.chevron_right_rounded, color: subColor, size: 22),
            ],
          ),
        );

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            children: [
              const Spacer(flex: 2),
              FadeTransition(
                opacity: CurvedAnimation(parent: _controller, curve: const Interval(0, 0.5)),
                child: const ObsidianBrandOrb(size: 128),
              ),
              const SizedBox(height: 36),
              FadeTransition(
                opacity: CurvedAnimation(parent: _controller, curve: const Interval(0.3, 0.7)),
                child: Column(
                  children: [
                    ShaderMask(
                      shaderCallback: (b) => ObsidianColors.accentGradient.createShader(b),
                      child: Text(
                        'TPIX Wallet',
                        style: st.number(fontSize: 34, fontWeight: FontWeight.w700, color: Colors.white),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      l.t('onboarding.subtitle'),
                      textAlign: TextAlign.center,
                      style: st.ui(fontSize: 15, color: ObsidianColors.textSec, height: 1.6),
                    ),
                  ],
                ),
              ),
              const Spacer(flex: 2),
              FadeTransition(
                opacity: CurvedAnimation(parent: _controller, curve: const Interval(0.5, 1.0)),
                child: Column(
                  children: [
                    choice(
                      surface: ObsidianSurface.primaryButton.copyWith(radius: 22),
                      icon: ObsidianIcons.wallet,
                      label: l.t('onboarding.createWallet'),
                      sub: l.t('onboarding.createWalletSub'),
                      fg: const Color(0xFF0A0B0F),
                      subColor: const Color(0xFF4B5060),
                      onTap: _createWallet,
                    ),
                    const SizedBox(height: 14),
                    choice(
                      surface: ObsidianSurface.raised.copyWith(radius: 22),
                      icon: ObsidianIcons.backup,
                      label: l.t('onboarding.importWallet'),
                      sub: l.t('onboarding.importWalletSub'),
                      fg: ObsidianColors.text,
                      subColor: ObsidianColors.textMuted,
                      onTap: _importWallet,
                    ),
                  ],
                ),
              ),
              const Spacer(),
              Text('by Xman Studio', style: st.ui(fontSize: 11, color: ObsidianColors.textMuted)),
              const SizedBox(height: 20),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (TpixThemeExtension.of(context).themeId == ThemeId.obsidian) return _buildObsidian();
    final c = AppColors.of(context);
    return Scaffold(
      body: TpixScreenBackground(
        showTexture: false,
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Column(
              children: [
                const Spacer(flex: 2),

                // Logo with pulse
                SlideTransition(
                  position: Tween<Offset>(
                    begin: const Offset(0, 0.3),
                    end: Offset.zero,
                  ).animate(CurvedAnimation(
                    parent: _controller,
                    curve: const Interval(0, 0.6, curve: Curves.easeOutCubic),
                  )),
                  child: FadeTransition(
                    opacity: CurvedAnimation(
                      parent: _controller,
                      curve: const Interval(0, 0.5),
                    ),
                    child: Container(
                      width: 120,
                      height: 120,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(
                            color: AppTheme.primary.withValues(alpha: 0.25),
                            blurRadius: 50,
                            spreadRadius: 15,
                          ),
                        ],
                      ),
                      child: Image.asset('assets/images/logowallet.png'),
                    ),
                  ),
                ),

                const SizedBox(height: TpixGap.huge),

                // Title
                FadeTransition(
                  opacity: CurvedAnimation(
                    parent: _controller,
                    curve: const Interval(0.3, 0.7),
                  ),
                  child: Builder(
                    builder: (context) {
                      final l = context.watch<LocaleProvider>();
                      return Column(
                        children: [
                          ShaderMask(
                            shaderCallback: (bounds) => AppTheme.brandGradient.createShader(bounds),
                            child: const Text(
                              'TPIX Wallet',
                              style: TextStyle(fontSize: 36, fontWeight: FontWeight.w800, color: Colors.white),
                            ),
                          ),
                          const SizedBox(height: TpixGap.md),
                          Text(
                            l.t('onboarding.subtitle'),
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 15, color: c.textSec, height: 1.5),
                          ),
                        ],
                      );
                    },
                  ),
                ),

                const Spacer(flex: 2),

                // Buttons
                FadeTransition(
                  opacity: CurvedAnimation(
                    parent: _controller,
                    curve: const Interval(0.5, 1.0),
                  ),
                  child: SlideTransition(
                    position: Tween<Offset>(
                      begin: const Offset(0, 0.2),
                      end: Offset.zero,
                    ).animate(CurvedAnimation(
                      parent: _controller,
                      curve: const Interval(0.5, 1.0, curve: Curves.easeOut),
                    )),
                    child: Builder(
                      builder: (context) {
                        final l = context.watch<LocaleProvider>();
                        return Column(
                          children: [
                            // Create Wallet Button
                            _buildGradientButton(
                              label: l.t('onboarding.createWallet'),
                              subtitle: l.t('onboarding.createWalletSub'),
                              icon: Icons.add_circle_outline,
                              gradient: AppTheme.brandGradient,
                              onTap: _createWallet,
                            ),

                            const SizedBox(height: TpixGap.lg),

                            // Import Wallet Button
                            _buildOutlineButton(
                              label: l.t('onboarding.importWallet'),
                              subtitle: l.t('onboarding.importWalletSub'),
                              icon: Icons.download_outlined,
                              onTap: _importWallet,
                              c: c,
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ),

                const Spacer(),

                Text(
                  'by Xman Studio',
                  style: TextStyle(fontSize: 11, color: c.textMuted),
                ),
                const SizedBox(height: TpixGap.xl),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildGradientButton({
    required String label,
    required String subtitle,
    required IconData icon,
    required Gradient gradient,
    required VoidCallback onTap,
  }) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(TpixRadius.lg),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 24),
          decoration: BoxDecoration(
            gradient: gradient,
            borderRadius: BorderRadius.circular(TpixRadius.lg),
            boxShadow: [
              BoxShadow(
                color: AppTheme.primary.withValues(alpha: 0.3),
                blurRadius: 20,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: Row(
            children: [
              Icon(icon, color: Colors.white, size: 28),
              const SizedBox(width: TpixGap.lg),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: Colors.white)),
                  Text(subtitle, style: TextStyle(fontSize: 12, color: Colors.white.withValues(alpha: 0.7))),
                ],
              ),
              const Spacer(),
              const Icon(Icons.arrow_forward_ios, color: Colors.white54, size: 18),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildOutlineButton({
    required String label,
    required String subtitle,
    required IconData icon,
    required VoidCallback onTap,
    required AppColors c,
  }) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(TpixRadius.lg),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 24),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(TpixRadius.lg),
            border: Border.all(color: c.glassBorder, width: 1.5),
            color: c.glassColor,
          ),
          child: Row(
            children: [
              Icon(icon, color: c.textSec, size: 28),
              const SizedBox(width: TpixGap.lg),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label, style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: c.text)),
                  Text(subtitle, style: TextStyle(fontSize: 12, color: c.textMuted)),
                ],
              ),
              const Spacer(),
              Icon(Icons.arrow_forward_ios, color: c.textMuted, size: 18),
            ],
          ),
        ),
      ),
    );
  }
}
