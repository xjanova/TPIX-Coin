/// ป้ายเล็กๆ บอกความน่าเชื่อถือของโทเค็น (ยืนยันแล้ว / ยืนยันซอร์สโค้ด / ชื่อเลียนแบบ)
library;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/locale_provider.dart';
import '../core/theme.dart';
import '../core/themes/tokens.dart';
import '../services/token_trust.dart';

/// ไอคอนท้ายสัญลักษณ์โทเค็น — ไม่ยืนยัน = ไม่แสดงอะไร (ไม่รกหน้าจอ)
class TokenTrustIcon extends StatelessWidget {
  final TokenTrust trust;
  final double size;

  const TokenTrustIcon({super.key, required this.trust, this.size = 14});

  @override
  Widget build(BuildContext context) {
    final l = context.watch<LocaleProvider>();
    switch (trust) {
      case TokenTrust.verified:
        return Tooltip(
          message: l.t('token.verifiedHint'),
          child: Icon(Icons.verified, size: size, color: AppTheme.primary,
              semanticLabel: l.t('token.verified')),
        );
      case TokenTrust.sourceVerified:
        return Tooltip(
          message: l.t('token.sourceVerifiedHint'),
          child: Icon(Icons.task_alt_rounded, size: size, color: AppTheme.success,
              semanticLabel: l.t('token.sourceVerified')),
        );
      case TokenTrust.lookalike:
        return Tooltip(
          message: l.t('token.lookalikeShort'),
          child: Icon(Icons.gpp_maybe_rounded, size: size, color: AppTheme.danger,
              semanticLabel: l.t('token.lookalikeTitle')),
        );
      case TokenTrust.unverified:
        return const SizedBox.shrink();
    }
  }
}

/// ป้ายของเหรียญ TPIX ตัวจริงของเรา (ตัดสินจากที่อยู่ — [ChainConfig.isTpixFamily])
///   - บน TPIX Chain (TPIX / WTPIX) = มงกุฎทอง
///   - บนเชนอื่น (wTPIX บน BSC) = เครื่องหมายถูกสีเขียว "ยืนยันแล้ว"
class TpixFamilyBadge extends StatelessWidget {
  final int chainId;
  final double size;

  const TpixFamilyBadge({super.key, required this.chainId, this.size = 15});

  static const _gold = Color(0xFFFFC83D);
  static const _green = Color(0xFF22C55E);

  @override
  Widget build(BuildContext context) {
    final l = context.watch<LocaleProvider>();
    if (chainId == 4289) {
      final label = l.t('token.tpixCrown');
      return Tooltip(
        message: label,
        child: Semantics(
          label: label,
          child: CustomPaint(size: Size(size * 1.15, size), painter: const _CrownPainter(_gold)),
        ),
      );
    }
    return Tooltip(
      message: l.t('token.tpixVerifiedHint'),
      child: Icon(Icons.verified_rounded, size: size, color: _green, semanticLabel: l.t('token.verified')),
    );
  }
}

/// มงกุฎ 3 แฉก (วาดเวกเตอร์ — ไม่ต้องมีไฟล์ภาพ คมทุกขนาด)
class _CrownPainter extends CustomPainter {
  final Color color;
  const _CrownPainter(this.color);

  @override
  void paint(Canvas canvas, Size s) {
    final w = s.width, h = s.height;
    final body = Path()
      ..moveTo(w * 0.08, h * 0.30)
      ..lineTo(w * 0.30, h * 0.55)
      ..lineTo(w * 0.50, h * 0.18)
      ..lineTo(w * 0.70, h * 0.55)
      ..lineTo(w * 0.92, h * 0.30)
      ..lineTo(w * 0.82, h * 0.78)
      ..lineTo(w * 0.18, h * 0.78)
      ..close();
    final rect = Offset.zero & s;
    final fill = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color.lerp(color, Colors.white, 0.35)!, color, Color.lerp(color, Colors.black, 0.25)!],
      ).createShader(rect);
    canvas.drawPath(body, fill);
    // ฐานมงกุฎ
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTRB(w * 0.18, h * 0.82, w * 0.82, h * 0.96), Radius.circular(h * 0.05)),
      fill,
    );
    // ลูกแก้วปลายแฉก
    final gem = Paint()..color = Color.lerp(color, Colors.white, 0.5)!;
    for (final p in [Offset(w * 0.08, h * 0.26), Offset(w * 0.50, h * 0.13), Offset(w * 0.92, h * 0.26)]) {
      canvas.drawCircle(p, h * 0.09, gem);
    }
  }

  @override
  bool shouldRepaint(_CrownPainter old) => old.color != color;
}

/// ป้าย "ยืนยันซอร์สโค้ด" แบบมีข้อความ (หน้าเพิ่มโทเค็น) — คนละป้ายกับ "ยืนยันแล้ว"
/// เพราะยืนยันซอร์สโค้ดบน explorer ไม่ได้แปลว่า TPIX ตรวจสอบเหรียญนี้
class SourceVerifiedChip extends StatelessWidget {
  final Color color;

  const SourceVerifiedChip({super.key, this.color = AppTheme.success});

  @override
  Widget build(BuildContext context) {
    final l = context.watch<LocaleProvider>();
    return Tooltip(
      message: l.t('token.sourceVerifiedHint'),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(TpixRadius.xs),
          color: color.withValues(alpha: 0.12),
          border: Border.all(color: color.withValues(alpha: 0.35)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.task_alt_rounded, size: 13, color: color),
            const SizedBox(width: TpixGap.xs),
            Flexible(
              child: Text(
                l.t('token.sourceVerified'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: color),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// ป้าย "ยืนยันแล้ว" แบบมีข้อความ (หน้าเพิ่มโทเค็น)
class VerifiedTokenChip extends StatelessWidget {
  const VerifiedTokenChip({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.watch<LocaleProvider>();
    return Tooltip(
      message: l.t('token.verifiedHint'),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(TpixRadius.xs),
          color: AppTheme.primary.withValues(alpha: 0.12),
          border: Border.all(color: AppTheme.primary.withValues(alpha: 0.35)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.verified, size: 13, color: AppTheme.primary),
            const SizedBox(width: TpixGap.xs),
            Text(
              l.t('token.verified'),
              style: const TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: AppTheme.primary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
