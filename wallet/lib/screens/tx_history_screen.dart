import 'dart:math' as math;

import 'package:flutter/material.dart';
import '../core/themes/tokens.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import '../core/locale_provider.dart';
import '../core/theme.dart';
import '../core/themes/theme_bundle.dart';
import '../core/themes/widgets/screen_background.dart';
import '../models/chain_config.dart';
import '../models/tx_record.dart';
import '../providers/wallet_provider.dart';
import '../services/bridge_rules.dart';
import '../services/db_service.dart';
import '../utils/activity_feed.dart';
import '../widgets/obsidian/obsidian.dart';
import '../widgets/obsidian/obsidian_filter_chip.dart';
import '../widgets/obsidian/obsidian_list_group.dart';
import '../widgets/obsidian/obsidian_progress_bar.dart';
import '../widgets/obsidian/obsidian_screen_dim.dart';
import '../widgets/obsidian/obsidian_sheet_frame.dart';
import '../widgets/tpix_coin_logo.dart';
import 'obsidian_tabs.dart';

// หน้ากิจกรรมธีม Obsidian (A-Activity.dc.html) — ธีมอื่นใช้เลย์เอาต์เดิมด้านล่าง
part 'tx_history_obsidian.dart';

class TxHistoryScreen extends StatefulWidget {
  const TxHistoryScreen({super.key});

  @override
  State<TxHistoryScreen> createState() => _TxHistoryScreenState();
}

class _TxHistoryScreenState extends State<TxHistoryScreen> {
  /// ข้อมูลประกอบการอนุมานชนิด/เชน/ชื่อ (โหลดเพิ่มเติมแบบไม่บล็อกจอ)
  ActivityContext _ctx = ActivityContext.build();

  /// กระเป๋าที่ [_ctx] เป็นของมัน — สลับกระเป๋า = โหลดใหม่ (ชื่อ/รายการบริดจ์ของใบอื่นห้ามค้าง)
  String? _ctxOwner;
  int _ctxSeq = 0;

  // ── ธีม Obsidian ──
  ActivityFilter _filter = ActivityFilter.all;
  int? _chainFilter;
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    // Load and scan on open
    final wallet = context.read<WalletProvider>();
    wallet.loadTxHistory();
    wallet.scanTransactions(blockCount: 50);
    _loadContext();
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _setFilter(ActivityFilter f) {
    if (mounted && f != _filter) setState(() => _filter = f);
  }

  void _setChainFilter(int? chainId) {
    if (mounted && chainId != _chainFilter) setState(() => _chainFilter = chainId);
  }

  /// ชื่อกระเป๋าตัวเอง + รายชื่อผู้ติดต่อ + รายการที่หน้าบริดจ์จดไว้
  /// อ่านไม่ได้ส่วนไหน = ข้ามส่วนนั้น (หน้ายังใช้ได้ แค่ไม่มีชื่อ/ไม่รู้ว่าเป็นบริดจ์)
  Future<void> _loadContext() async {
    final seq = ++_ctxSeq;
    final wallet = context.read<WalletProvider>();
    final owner = wallet.address;
    _ctxOwner = owner;
    final names = <String, String>{for (final w in wallet.wallets) w.address.toLowerCase(): w.name};
    var bridges = <String, ActivityBridgeHint>{};
    try {
      final prefs = await SharedPreferences.getInstance();
      bridges = bridgeHintsFrom([
        ...decodeTracked(prefs.getString(activityUsdtBridgeKey), usdtTrackKinds),
        ...decodeTracked(prefs.getString(activityWtpixBridgeKey), wtpixTrackKinds),
      ], owner);
    } catch (e) {
      debugPrint('activity bridges: ${e.runtimeType}');
    }
    try {
      for (final c in await DbService.getContacts()) {
        names.putIfAbsent(c.address.toLowerCase(), () => c.name);
      }
    } catch (e) {
      debugPrint('activity contacts: ${e.runtimeType}');
    }
    if (!mounted || seq != _ctxSeq) return;
    setState(() {
      _ctx = ActivityContext.build(tokens: wallet.tokens, bridges: bridges, names: names);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = context.watch<LocaleProvider>();
    final owner = context.select<WalletProvider, String?>((w) => w.address);
    if (owner != _ctxOwner) {
      _ctxOwner = owner;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _loadContext();
      });
    }
    if (TpixThemeExtension.of(context).themeId == ThemeId.obsidian) {
      return _buildObsidian(l);
    }
    return Scaffold(
      body: TpixScreenBackground(
        child: SafeArea(
          child: Column(
            children: [
              _buildHeader(l),
              Expanded(
                child: Consumer<WalletProvider>(
                  builder: (_, wallet, __) {
                    if (wallet.isScanning && wallet.txHistory.isEmpty) {
                      return Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const SizedBox(
                              width: 40, height: 40,
                              child: CircularProgressIndicator(color: AppTheme.primary, strokeWidth: 2),
                            ),
                            const SizedBox(height: TpixGap.lg),
                            Text(l.t('tx.scanning'), style: const TextStyle(color: AppTheme.textMuted)),
                          ],
                        ),
                      );
                    }

                    if (wallet.txHistory.isEmpty) {
                      return _buildEmpty(l);
                    }

                    return RefreshIndicator(
                      onRefresh: () => wallet.scanTransactions(blockCount: 50),
                      color: AppTheme.primary,
                      child: ListView.builder(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                        itemCount: wallet.txHistory.length + (wallet.isScanning ? 1 : 0),
                        itemBuilder: (_, index) {
                          if (index == wallet.txHistory.length) {
                            return const Padding(
                              padding: EdgeInsets.all(16),
                              child: Center(
                                child: SizedBox(
                                  width: 20, height: 20,
                                  child: CircularProgressIndicator(color: AppTheme.primary, strokeWidth: 2),
                                ),
                              ),
                            );
                          }
                          final tx = wallet.txHistory[index];
                          return _buildTxItem(tx, l,
                              unverified: isUnverifiedTokenTx(tx, userTokens: wallet.tokens));
                        },
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(LocaleProvider l) {
    // สีในหัวหน้าจอเดิมฮาร์ดโค้ดขาว → บนธีมสว่างกลายเป็นขาวบนขาว มองไม่เห็น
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
          // Expanded — หัวข้อไทยยาวกว่าอังกฤษ ไม่ครอบไว้ก็ดันปุ่มขวาตกขอบ
          Expanded(
            child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l.t('tx.title'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: c.text)),
              Text(l.t('tx.subtitle'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: c.textMuted)),
            ],
            ),
          ),
          const Spacer(),
          Consumer<WalletProvider>(
            builder: (_, wallet, __) => IconButton(
              onPressed: wallet.isScanning ? null : () => wallet.scanTransactions(blockCount: 100),
              icon: Icon(
                Icons.refresh,
                color: wallet.isScanning ? AppTheme.textMuted : AppTheme.primary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmpty(LocaleProvider l) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.receipt_long_outlined, size: 64, color: AppTheme.textMuted.withValues(alpha: 0.3)),
          const SizedBox(height: TpixGap.lg),
          Text(l.t('tx.empty'), style: const TextStyle(fontSize: 16, color: AppTheme.textMuted)),
          const SizedBox(height: TpixGap.sm),
          Text(l.t('tx.emptyHint'), style: const TextStyle(fontSize: 13, color: AppTheme.textMuted)),
          const SizedBox(height: TpixGap.xxl),
          Consumer<WalletProvider>(
            builder: (_, wallet, __) => OutlinedButton.icon(
              onPressed: wallet.isScanning ? null : () => wallet.scanTransactions(blockCount: 200),
              icon: const Icon(Icons.search, color: AppTheme.primary, size: 18),
              label: Text(l.t('tx.scan'), style: const TextStyle(color: AppTheme.primary)),
              style: OutlinedButton.styleFrom(
                side: BorderSide(color: AppTheme.primary.withValues(alpha: 0.3)),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(TpixRadius.sm)),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTxItem(TxRecord tx, LocaleProvider l, {bool unverified = false}) {
    final isSent = tx.direction == 'sent';
    // เหรียญหลักมูลค่า 0 (approve ฯลฯ) = "เรียกสัญญา" ไม่ใช่ "-0.0000 BNB"
    final call = isContractCallTx(tx);
    // โทเค็นที่แอปไม่รู้จัก: สีกลาง ๆ ไม่ใช้เขียว "ได้รับ" — ชื่อเหรียญปลอมได้ อย่าให้ดูเหมือนเงินเข้าจริง
    final color = unverified || call ? AppTheme.textSecondary : isSent ? AppTheme.danger : AppTheme.success;
    final icon = call
        ? Icons.link_rounded
        : isSent
            ? Icons.arrow_upward_rounded
            : Icons.arrow_downward_rounded;
    final sign = isSent ? '-' : '+';

    final dateStr = _formatDate(tx);

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(14),
      decoration: adaptiveGlassCard(context, borderRadius: 16),
      child: InkWell(
        borderRadius: BorderRadius.circular(TpixRadius.md),
        onTap: () => _showTxDetail(tx, l, unverified: unverified),
        child: Row(
          children: [
            // TPIX logo with direction badge
            SizedBox(
              width: 46,
              height: 46,
              child: Stack(
                children: [
                  Container(
                    width: 42,
                    height: 42,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: color.withValues(alpha: 0.08),
                    ),
                    // TPIX = โลโก้เหรียญ, โทเค็น/เชนอื่น = ตัวอักษรแรกของสัญลักษณ์
                    child: tx.isTpix
                        ? const TpixCoinLogo(size: 42)
                        : TokenAvatar(symbol: tx.symbol, size: 42, color: color),
                  ),
                  Positioned(
                    right: 0,
                    bottom: 0,
                    child: Container(
                      width: 18,
                      height: 18,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: color,
                        border: Border.all(color: AppTheme.bgDark, width: 1.5),
                      ),
                      child: Icon(icon, color: Colors.white, size: 11),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: TpixGap.md),
            // Address + date
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    isSent ? tx.shortTo : tx.shortFrom,
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Colors.white, fontFamily: 'monospace'),
                  ),
                  const SizedBox(height: 3),
                  Row(
                    children: [
                      if (tx.status == 'pending') ...[
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(4),
                            color: AppTheme.warm.withValues(alpha: 0.15),
                          ),
                          child: Text('Pending', style: TextStyle(fontSize: 9, color: AppTheme.warm, fontWeight: FontWeight.w600)),
                        ),
                        const SizedBox(width: TpixGap.sm),
                      ],
                      Text(dateStr, style: const TextStyle(fontSize: 11, color: AppTheme.textMuted)),
                    ],
                  ),
                ],
              ),
            ),
            // Amount
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  call ? l.t('tx.contractCall') : '$sign${tx.amount.toStringAsFixed(4)}',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: color),
                ),
                Text(activityTokenLabel(tx, unverified: unverified),
                    style: const TextStyle(fontSize: 10, color: AppTheme.textMuted)),
                if (unverified)
                  Text(l.t('tx.unverifiedTag'),
                      style: const TextStyle(fontSize: 10, color: AppTheme.textMuted, fontStyle: FontStyle.italic)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  String _formatDate(TxRecord tx) {
    DateTime dt;
    if (tx.timestamp != null) {
      dt = DateTime.fromMillisecondsSinceEpoch(tx.timestamp! * 1000);
    } else {
      dt = DateTime.tryParse(tx.createdAt) ?? DateTime.now();
    }
    final now = DateTime.now();
    final diff = now.difference(dt);
    if (diff.inMinutes < 1) return 'Just now';
    if (diff.inHours < 1) return '${diff.inMinutes}m ago';
    if (diff.inDays < 1) return '${diff.inHours}h ago';
    if (diff.inDays < 7) return '${diff.inDays}d ago';
    return '${dt.day}/${dt.month}/${dt.year}';
  }

  void _showTxDetail(TxRecord tx, LocaleProvider l, {bool unverified = false}) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (_) => Container(
        padding: const EdgeInsets.all(24),
        decoration: const BoxDecoration(
          color: AppTheme.bgCard,
          borderRadius: BorderRadius.vertical(top: Radius.circular(TpixRadius.lg)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 40, height: 4,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(2),
                  color: AppTheme.textMuted.withValues(alpha: 0.3),
                ),
              ),
            ),
            const SizedBox(height: TpixGap.xl),
            Row(
              children: [
                tx.isTpix
                    ? const TpixCoinLogo(size: 28)
                    : TokenAvatar(symbol: tx.symbol, size: 28, color: unverified ? AppTheme.textMuted : AppTheme.accent),
                const SizedBox(width: TpixGap.md),
                Text(l.t('tx.detail'), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: Colors.white)),
              ],
            ),
            if (unverified) ...[
              const SizedBox(height: TpixGap.md),
              Text(l.t('tx.unverifiedNote'),
                  style: const TextStyle(fontSize: 12, color: AppTheme.warm, height: 1.4)),
            ],
            const SizedBox(height: TpixGap.xl),
            _detailRow(l.t('tx.hash'), tx.shortHash, onTap: () {
              Clipboard.setData(ClipboardData(text: tx.txHash));
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(l.t('home.copied')), backgroundColor: AppTheme.success, duration: const Duration(seconds: 1)),
              );
            }),
            _detailRow(l.t('tx.from'), tx.shortFrom),
            _detailRow(l.t('tx.to'), tx.shortTo),
            _detailRow(l.t('tx.amount'),
                '${tx.amount.toStringAsFixed(6)} ${activityTokenLabel(tx, unverified: unverified)}'),
            if (tx.tokenAddress != null)
              _detailRow(l.t('token.contractAddress'),
                  '${tx.tokenAddress!.substring(0, 8)}...${tx.tokenAddress!.substring(tx.tokenAddress!.length - 6)}'),
            _detailRow(l.t('tx.status'), tx.status.toUpperCase()),
            if (tx.blockNumber != null)
              _detailRow(l.t('tx.block'), '#${tx.blockNumber}'),
            const SizedBox(height: TpixGap.lg),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: tx.txHash));
                  Navigator.pop(context);
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text(l.t('tx.hashCopied')), backgroundColor: AppTheme.success, duration: const Duration(seconds: 1)),
                  );
                },
                icon: const Icon(Icons.copy, size: 16, color: AppTheme.primary),
                label: Text(l.t('tx.copyHash'), style: const TextStyle(color: AppTheme.primary)),
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  side: BorderSide(color: AppTheme.primary.withValues(alpha: 0.3)),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(TpixRadius.sm)),
                ),
              ),
            ),
            const SizedBox(height: TpixGap.sm),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: () {
                  // explorer ของเชนที่ธุรกรรมอยู่ (เดิมเปิด explorer ของ TPIX เสมอ — ธุรกรรม BSC หาไม่เจอ)
                  final url = Uri.parse(activityExplorerUrl(describeActivity(tx, _ctx)));
                  launchUrl(url, mode: LaunchMode.externalApplication);
                  Navigator.pop(context);
                },
                icon: const Icon(Icons.open_in_new, size: 16, color: Colors.white),
                label: Text(l.t('tx.viewExplorer'), style: const TextStyle(color: Colors.white)),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppTheme.primary,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(TpixRadius.sm)),
                ),
              ),
            ),
            const SizedBox(height: TpixGap.sm),
          ],
        ),
      ),
    );
  }

  Widget _detailRow(String label, String value, {VoidCallback? onTap}) {
    final child = Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Text(label, style: const TextStyle(fontSize: 13, color: AppTheme.textMuted)),
          const SizedBox(width: TpixGap.md),
          // Expanded — ชื่อโทเค็นที่ไม่รู้จัก + ที่อยู่สัญญายาวกว่าค่าเดิม ไม่ครอบไว้จะล้นขอบจอ
          Expanded(
            child: Text(value,
                textAlign: TextAlign.end,
                style: const TextStyle(fontSize: 13, color: Colors.white, fontFamily: 'monospace')),
          ),
          if (onTap != null) ...[
            const SizedBox(width: TpixGap.xs),
            const Icon(Icons.copy, size: 12, color: AppTheme.textMuted),
          ],
        ],
      ),
    );
    return onTap != null ? GestureDetector(onTap: onTap, child: child) : child;
  }
}
