import 'package:flutter/material.dart';
import '../core/themes/tokens.dart';
import 'package:provider/provider.dart';
import '../core/locale_provider.dart';
import '../core/theme.dart';
import '../core/themes/theme_bundle.dart';
import '../models/wallet_info.dart';
import '../providers/wallet_provider.dart';
import '../services/synth_service.dart';
import 'backup_screen.dart';
import '../widgets/obsidian/obsidian.dart';
import '../widgets/obsidian/obsidian_list_group.dart';
import '../widgets/obsidian/obsidian_sheet_frame.dart';
import '../widgets/tx_auth.dart' show authorizeTransaction;

/// Bottom sheet for managing multiple wallets
class WalletListSheet extends StatelessWidget {
  const WalletListSheet({super.key});

  static Future<void> show(BuildContext context) {
    return showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => const WalletListSheet(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.watch<LocaleProvider>();
    if (TpixThemeExtension.of(context).themeId == ThemeId.obsidian) {
      return Consumer<WalletProvider>(builder: (context, wallet, _) => _buildObsidian(context, wallet, l));
    }
    final c = AppColors.of(context);
    final bottomPad = MediaQuery.of(context).viewPadding.bottom;
    return Consumer<WalletProvider>(
      builder: (context, wallet, _) => Container(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.7,
        ),
        padding: EdgeInsets.only(bottom: bottomPad > 0 ? bottomPad : 16),
        decoration: BoxDecoration(
          color: c.card,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(TpixRadius.lg)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Handle bar
            Padding(
              padding: const EdgeInsets.only(top: 12, bottom: 8),
              child: Container(
                width: 40, height: 4,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(2),
                  color: c.textMuted.withValues(alpha: 0.3),
                ),
              ),
            ),
            // Header
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
              child: Row(
                children: [
                  Text(l.t('wallets.title'), style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: c.text)),
                  const SizedBox(width: TpixGap.sm),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(TpixRadius.xs),
                      color: AppTheme.primary.withValues(alpha: 0.1),
                    ),
                    child: Text('${wallet.walletCount}/128', style: const TextStyle(fontSize: 11, color: AppTheme.primary, fontWeight: FontWeight.w600)),
                  ),
                  const Spacer(),
                  // Add sub-wallet button (derives from same HD seed)
                  GestureDetector(
                    onTap: wallet.walletCount >= 128 ? null : () => _addWallet(context, l),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(TpixRadius.sm),
                        color: AppTheme.primary.withValues(alpha: 0.12),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.add, color: AppTheme.primary, size: 16),
                          const SizedBox(width: TpixGap.xs),
                          Text(l.t('wallets.addSub'), style: const TextStyle(fontSize: 12, color: AppTheme.primary, fontWeight: FontWeight.w600)),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const Divider(color: AppTheme.borderDim, height: 1),
            // Wallet list
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                padding: const EdgeInsets.symmetric(vertical: 8),
                itemCount: wallet.wallets.length,
                itemBuilder: (_, index) => _buildWalletItem(
                  context, wallet.wallets[index], wallet, l,
                ),
              ),
            ),
            const SizedBox(height: TpixGap.sm),
          ],
        ),
      ),
    );
  }

  // ════════════════════════════════════════════════════════════
  //  ธีม Obsidian — ตัวจัดการ (สลับ/เปลี่ยนชื่อ/ลบพร้อมยืนยัน/เพิ่ม) ใช้ของเดิมทั้งหมด
  // ════════════════════════════════════════════════════════════

  Widget _buildObsidian(BuildContext context, WalletProvider wallet, LocaleProvider l) {
    final st = ObsidianStyle.of(context);
    final full = wallet.walletCount >= 128;
    return ObsidianModalSheet(
      title: l.t('wallets.title'),
      maxHeightFactor: 0.75,
      titleTrailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('${wallet.walletCount}/128', style: st.number(fontSize: 12.5, color: ObsidianColors.textMuted)),
          const SizedBox(width: 10),
          ObsidianPanel(
            surface: ObsidianSurface.raised.copyWith(radius: 17),
            height: 34,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            onTap: full ? null : () => _addWallet(context, l),
            semanticLabel: l.t('wallets.addSub'),
            child: Opacity(
              opacity: full ? 0.45 : 1,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.add_rounded, size: 16, color: ObsidianColors.cyan),
                  const SizedBox(width: 4),
                  Text(l.t('wallets.addSub'), style: st.ui(fontSize: 12.5, fontWeight: FontWeight.w600, color: ObsidianColors.text)),
                ],
              ),
            ),
          ),
        ],
      ),
      children: [
        ObsidianListGroup(
          dividerIndent: 70,
          children: [for (final w in wallet.wallets) _obsWalletRow(context, w, wallet, l)],
        ),
      ],
    );
  }

  Widget _obsWalletRow(BuildContext context, WalletInfo info, WalletProvider wallet, LocaleProvider l) {
    final st = ObsidianStyle.of(context);
    final isActive = info.slot == wallet.activeSlot;
    final shortAddr = info.address.length < 12
        ? info.address
        : '${info.address.substring(0, 6)}…${info.address.substring(info.address.length - 4)}';
    final avatar = Container(
      width: 44,
      height: 44,
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: isActive
            ? const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [ObsidianColors.cyan, ObsidianColors.violet, ObsidianColors.orange],
                stops: [0, 0.55, 1],
              )
            : null,
        color: isActive ? null : const Color(0x14FFFFFF),
      ),
      child: Container(
        decoration: const BoxDecoration(shape: BoxShape.circle, color: ObsidianColors.surface),
        alignment: Alignment.center,
        child: Text(
          '${info.slot}',
          style: st.number(fontSize: 15, fontWeight: FontWeight.w600, color: isActive ? Colors.white : ObsidianColors.textSec),
        ),
      ),
    );
    return ObsidianListRow(
      leading: avatar,
      title: info.name,
      titleColor: isActive ? ObsidianColors.text : ObsidianColors.textSoft,
      subtitle: shortAddr,
      chevron: false,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (isActive) ObsidianBadge(l.t('wallets.active')),
          if (!info.isHD) ...[
            const SizedBox(width: 6),
            const ObsidianBadge('Imported', color: ObsidianColors.warning),
          ],
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert_rounded, color: ObsidianColors.textMuted, size: 20),
            color: ObsidianColors.surface,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
            onSelected: (action) => _handleAction(context, action, info, wallet, l),
            itemBuilder: (_) => [
              PopupMenuItem(
                value: 'rename',
                child: Text(l.t('wallets.rename'), style: st.ui(fontSize: 14, color: ObsidianColors.text)),
              ),
              if (!isActive)
                PopupMenuItem(
                  value: 'switch',
                  child: Text(l.t('wallets.switch'), style: st.ui(fontSize: 14, color: ObsidianColors.text)),
                ),
              // ลบต้องยืนยันก่อน (กล่องเดิม) · เหลือใบเดียวลบไม่ได้
              if (wallet.walletCount > 1)
                PopupMenuItem(
                  value: 'delete',
                  child: Text(l.t('wallets.delete'), style: st.ui(fontSize: 14, color: ObsidianColors.dangerSoft)),
                ),
            ],
          ),
        ],
      ),
      onTap: isActive
          ? null
          : () async {
              SynthService.playTap();
              await wallet.switchWallet(info.slot);
              if (context.mounted) Navigator.pop(context);
            },
    );
  }

  Widget _buildWalletItem(BuildContext context, WalletInfo info, WalletProvider wallet, LocaleProvider l) {
    final c = AppColors.of(context);
    final isActive = info.slot == wallet.activeSlot;
    final shortAddr = '${info.address.substring(0, 6)}...${info.address.substring(info.address.length - 4)}';

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(TpixRadius.md),
        color: isActive ? AppTheme.primary.withValues(alpha: 0.08) : Colors.transparent,
        border: Border.all(
          color: isActive ? AppTheme.primary.withValues(alpha: 0.25) : AppTheme.borderDim,
        ),
      ),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        leading: Container(
          width: 42,
          height: 42,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: isActive
                ? const LinearGradient(colors: [AppTheme.primary, AppTheme.accent])
                : null,
            color: isActive ? null : AppTheme.bgSurface,
          ),
          alignment: Alignment.center,
          child: Text(
            '${info.slot}',
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: isActive ? Colors.white : c.textMuted,
            ),
          ),
        ),
        title: Row(
          children: [
            Flexible(
              child: Text(
                info.name,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: isActive ? Colors.white : c.textSec,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (isActive) ...[
              const SizedBox(width: TpixGap.sm),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(4),
                  color: AppTheme.success.withValues(alpha: 0.15),
                ),
                child: Text(l.t('wallets.active'), style: const TextStyle(fontSize: 9, color: AppTheme.success, fontWeight: FontWeight.w700)),
              ),
            ],
            if (!info.isHD) ...[
              const SizedBox(width: TpixGap.sm),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(4),
                  color: AppTheme.warm.withValues(alpha: 0.15),
                ),
                child: const Text('Imported', style: TextStyle(fontSize: 9, color: AppTheme.warm, fontWeight: FontWeight.w600)),
              ),
            ],
          ],
        ),
        subtitle: Text(
          shortAddr,
          style: const TextStyle(fontSize: 12, color: AppTheme.textMuted, fontFamily: 'monospace'),
        ),
        trailing: PopupMenuButton<String>(
          icon: Icon(Icons.more_vert, color: AppColors.of(context).textMuted, size: 20),
          color: AppColors.of(context).surface,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(TpixRadius.sm)),
          onSelected: (action) => _handleAction(context, action, info, wallet, l),
          itemBuilder: (_) => [
            PopupMenuItem(
              value: 'rename',
              child: Row(
                children: [
                  const Icon(Icons.edit, size: 18, color: AppTheme.primary),
                  const SizedBox(width: TpixGap.sm),
                  Text(l.t('wallets.rename'), style: TextStyle(color: AppColors.of(context).text)),
                ],
              ),
            ),
            if (!isActive)
              PopupMenuItem(
                value: 'switch',
                child: Row(
                  children: [
                    const Icon(Icons.swap_horiz, size: 18, color: AppTheme.accent),
                    const SizedBox(width: TpixGap.sm),
                    Text(l.t('wallets.switch'), style: TextStyle(color: AppColors.of(context).text)),
                  ],
                ),
              ),
            if (wallet.walletCount > 1)
              PopupMenuItem(
                value: 'delete',
                child: Row(
                  children: [
                    const Icon(Icons.delete_outline, size: 18, color: AppTheme.danger),
                    const SizedBox(width: TpixGap.sm),
                    Text(l.t('wallets.delete'), style: const TextStyle(color: AppTheme.danger)),
                  ],
                ),
              ),
          ],
        ),
        onTap: isActive ? null : () async {
          SynthService.playTap();
          await wallet.switchWallet(info.slot);
          if (context.mounted) Navigator.pop(context);
        },
      ),
    );
  }

  void _handleAction(BuildContext context, String action, WalletInfo info, WalletProvider wallet, LocaleProvider l) {
    switch (action) {
      case 'switch':
        wallet.switchWallet(info.slot);
        Navigator.pop(context);
        break;
      case 'rename':
        _showRenameDialog(context, info, wallet, l);
        break;
      case 'delete':
        _showDeleteDialog(context, info, wallet, l);
        break;
    }
  }

  void _showRenameDialog(BuildContext context, WalletInfo info, WalletProvider wallet, LocaleProvider l) {
    final controller = TextEditingController(text: info.name);
    showDialog(
      context: context,
      builder: (ctx) {
        final dc = AppColors.of(ctx);
        return AlertDialog(
        backgroundColor: dc.card,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(TpixRadius.lg)),
        title: Text(l.t('wallets.rename'), style: TextStyle(color: dc.text)),
        content: TextField(
          controller: controller,
          autofocus: true,
          style: TextStyle(color: dc.text),
          decoration: InputDecoration(
            hintText: l.t('wallets.newName'),
            hintStyle: TextStyle(color: dc.textMuted),
            filled: true,
            fillColor: dc.surface,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(TpixRadius.sm),
              borderSide: BorderSide(color: dc.border),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l.t('wallets.cancel'), style: TextStyle(color: dc.textMuted)),
          ),
          TextButton(
            onPressed: () {
              final name = controller.text.trim();
              if (name.isNotEmpty) {
                wallet.renameWallet(info.slot, name);
              }
              Navigator.pop(ctx);
            },
            child: Text(l.t('wallets.save'), style: const TextStyle(color: AppTheme.primary)),
          ),
        ],
      );
      },
    );
  }

  void _showDeleteDialog(BuildContext context, WalletInfo info, WalletProvider wallet, LocaleProvider l) {
    showDialog(
      context: context,
      builder: (ctx) {
        final dc = AppColors.of(ctx);
        return AlertDialog(
        backgroundColor: dc.card,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(TpixRadius.lg)),
        title: Text(l.t('wallets.deleteConfirm'), style: const TextStyle(color: AppTheme.danger)),
        content: Text(
          '${l.t('wallets.deleteMsg')}\n\n${info.name}\n${info.address.substring(0, 10)}...',
          style: TextStyle(color: dc.textSec),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l.t('wallets.cancel'), style: TextStyle(color: dc.textMuted)),
          ),
          TextButton(
            onPressed: () async {
              Navigator.pop(ctx);
              // ลบกระเป๋า = กู้คืนไม่ได้ถ้าไม่มีวลีสำรอง → ยืนยันตัวตนก่อน (ยกเลิก/ไม่ผ่าน = ไม่ลบ)
              final authed = await authorizeTransaction(context, reason: l.t('wallets.deleteAuthReason'));
              if (!authed || !context.mounted) return;
              await wallet.deleteWalletBySlot(info.slot);
              if (context.mounted && wallet.walletCount == 0) {
                Navigator.pop(context); // Close sheet
              }
            },
            child: Text(l.t('wallets.delete'), style: const TextStyle(color: AppTheme.danger)),
          ),
        ],
      );
      },
    );
  }

  void _addWallet(BuildContext context, LocaleProvider l) async {
    final wallet = context.read<WalletProvider>();
    if (wallet.isLoading) return; // double-tap guard via provider state

    // Ask for wallet name
    final nameController = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final dc = AppColors.of(ctx);
        return AlertDialog(
        backgroundColor: dc.card,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(TpixRadius.lg)),
        title: Text(l.t('wallets.nameTitle'), style: TextStyle(color: dc.text, fontSize: 18)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(l.t('wallets.nameHint'), style: TextStyle(color: dc.textMuted, fontSize: 13)),
            const SizedBox(height: TpixGap.lg),
            TextField(
              controller: nameController,
              autofocus: true,
              maxLength: 24,
              style: TextStyle(color: dc.text),
              decoration: InputDecoration(
                hintText: l.t('wallets.namePlaceholder'),
                hintStyle: TextStyle(color: dc.textMuted),
                filled: true,
                fillColor: dc.surface,
                counterStyle: TextStyle(color: dc.textMuted),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(TpixRadius.sm),
                  borderSide: BorderSide(color: dc.border),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(TpixRadius.sm),
                  borderSide: const BorderSide(color: AppTheme.primary),
                ),
              ),
              onSubmitted: (_) => Navigator.pop(ctx, nameController.text.trim()),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, null),
            child: Text(l.t('wallets.cancel'), style: TextStyle(color: dc.textMuted)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, nameController.text.trim()),
            child: Text(l.t('wallets.save'), style: const TextStyle(color: AppTheme.primary, fontWeight: FontWeight.w700)),
          ),
        ],
      );
      },
    );
    nameController.dispose();
    if (name == null || !context.mounted) return;

    // จับ navigator/messenger หลักไว้ก่อน await — แผ่นรายการกระเป๋านี้ปิดระหว่างสร้างได้
    // ★ เรื่อง 12 คำชุดใหม่ต้องแจ้งให้ได้แม้แผ่นไม่อยู่แล้ว (ใช้ context ของแผ่น = ปิดแผ่นแล้วไม่มีใครแจ้ง)
    final nav = Navigator.of(context, rootNavigator: true);
    final messenger = ScaffoldMessenger.of(context);

    final Map<String, String> result;
    try {
      SynthService.playTap();
      result = await wallet.addWallet(name: name.isEmpty ? null : name);
    } catch (e) {
      if (messenger.mounted) {
        final msg = e.toString().replaceFirst('Exception: ', '');
        messenger.showSnackBar(
          SnackBar(
            content: Text(msg.contains('Maximum') ? l.t('wallets.maxReached') : l.t('import.errorGeneral')),
            backgroundColor: AppTheme.danger,
          ),
        );
      }
      return;
    }
    if (messenger.mounted) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(l.t('wallets.created')),
          backgroundColor: AppTheme.success,
          duration: const Duration(seconds: 2),
        ),
      );
    }

    // เครื่องนี้ไม่เคยมี 12 คำ (เช่นเริ่มจากนำเข้ากุญแจส่วนตัว) → แอปเพิ่งสร้างชุดใหม่ให้กระเป๋าใบนี้
    // ต้องบอกและพาไปจดก่อนใช้ ไม่งั้นผู้ใช้ไม่รู้ว่ามี seed ใหม่ ทำมือถือหาย = กู้ไม่ได้
    final mnemonic = result['mnemonic'];
    if (result['freshSeed'] != 'true' || mnemonic == null || !nav.mounted) return;
    await showDialog<void>(
      context: nav.context,
      barrierDismissible: false,
      builder: (ctx) {
        final dc = AppColors.of(ctx);
        return AlertDialog(
          backgroundColor: dc.card,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(TpixRadius.lg)),
          title: Text(l.t('wallets.newSeedTitle'), style: TextStyle(color: dc.text, fontSize: 18)),
          content: Text(l.t('wallets.newSeedBody'), style: TextStyle(color: dc.textMuted, fontSize: 14, height: 1.5)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(l.t('wallets.newSeedShow'),
                  style: const TextStyle(color: AppTheme.primary, fontWeight: FontWeight.w700)),
            ),
          ],
        );
      },
    );
    if (!nav.mounted) return;
    // ดู 12 คำ = ใส่ PIN ก่อนเสมอ กติกาเดียวกับ ตั้งค่า → สำรอง Seed Phrase (PIN อย่างเดียว ไม่รับสแกนนิ้ว)
    // ไม่งั้นคนที่ถือเครื่องตอนแอปปลดล็อกอยู่ กด "เพิ่มกระเป๋า" แล้วเห็น 12 คำชุดใหม่ได้เลย
    // (กระเป๋า HD ทุกใบที่สร้างต่อจากนี้ใช้คำชุดนี้) · ไม่ผ่าน/ยกเลิก = ไม่โชว์ บอกว่าเปิดดูทีหลังได้ที่หน้าตั้งค่า
    final authed = await authorizeTransaction(
      nav.context,
      reason: l.t('wallets.newSeedAuthReason'),
      allowBiometric: false,
    );
    if (!nav.mounted) return;
    if (!authed) {
      if (messenger.mounted) {
        messenger.showSnackBar(
          SnackBar(
            content: Text(l.t('wallets.newSeedLater')),
            backgroundColor: AppTheme.warm,
            duration: const Duration(seconds: 6),
          ),
        );
      }
      return;
    }
    await nav.push(
      MaterialPageRoute(builder: (_) => BackupScreen(mnemonic: mnemonic, viewOnly: true)),
    );
  }
}
