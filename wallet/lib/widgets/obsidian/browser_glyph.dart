import 'dart:math' as math;

import 'package:flutter/material.dart';

/// ไอคอนเบราว์เซอร์ dApp ของ TPIX — ลูกโลกแก้วเรืองแสงไล่สีแบรนด์ (cyan → violet → orange)
/// มีเส้นเมริเดียน/เส้นรุ้ง วงโคจรเอียงพร้อมดาวเทียม และประกายสี่แฉก
/// วาดด้วยโค้ด (ไม่ใช่รูป) — คมทุกขนาด ใช้คู่กับ Icon3D ของชุด Obsidian ได้ (ขนาด/เงาใกล้เคียง)
class BrowserGlyph extends StatelessWidget {
  final double size;

  /// ไทล์มีพื้นกระจกรองด้านหลัง (หน้าแรก / แถบเมนู) — false = ลูกโลกเปล่า
  final bool tile;

  const BrowserGlyph({super.key, this.size = 32, this.tile = false});

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: size,
      child: CustomPaint(painter: _BrowserGlyphPainter(tile: tile)),
    );
  }
}

class _BrowserGlyphPainter extends CustomPainter {
  final bool tile;
  _BrowserGlyphPainter({required this.tile});

  static const _cyan = Color(0xFF22D3EE);
  static const _violet = Color(0xFF8B5CF6);
  static const _orange = Color(0xFFFB923C);

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.shortestSide;
    final c = Offset(size.width / 2, size.height / 2);

    if (tile) {
      final rect = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(s * 0.28));
      canvas.drawRRect(
        rect.shift(Offset(0, s * 0.05)),
        Paint()
          ..color = const Color(0x80000000)
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, s * 0.08),
      );
      canvas.drawRRect(
        rect,
        Paint()
          ..shader = const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFF262B38), Color(0xFF12141B)],
          ).createShader(Offset.zero & size),
      );
      canvas.drawRRect(
        rect.deflate(0.5),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(1, s * 0.02)
          ..color = const Color(0x2EFFFFFF),
      );
    }

    final r = s * (tile ? 0.30 : 0.38);

    // แสงเรืองรอบลูกโลก
    canvas.drawCircle(
      c,
      r * 1.18,
      Paint()
        ..shader = RadialGradient(
          colors: [_violet.withValues(alpha: 0.55), _violet.withValues(alpha: 0)],
        ).createShader(Rect.fromCircle(center: c, radius: r * 1.6))
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, r * 0.35),
    );

    // ตัวลูกโลก — ไล่สีแบรนด์ + เงาด้านล่างขวาให้ดูกลม
    final globe = Rect.fromCircle(center: c, radius: r);
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [_cyan, _violet, _orange],
          stops: [0, 0.55, 1],
        ).createShader(globe),
    );
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(-0.35, -0.4),
          radius: 1.05,
          colors: [const Color(0x00000000), const Color(0x8C0B0F1A)],
          stops: const [0.45, 1],
        ).createShader(globe),
    );

    // เส้นรุ้ง/เมริเดียน (ตัดในวงลูกโลก)
    canvas.save();
    canvas.clipPath(Path()..addOval(globe));
    final grid = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(0.8, s * 0.022)
      ..color = const Color(0xB3FFFFFF);
    canvas.drawLine(Offset(c.dx - r, c.dy), Offset(c.dx + r, c.dy), grid);
    for (final f in [0.55, -0.55]) {
      final y = c.dy + r * f;
      final half = r * math.sqrt(1 - f * f);
      canvas.drawLine(Offset(c.dx - half, y), Offset(c.dx + half, y), grid..color = const Color(0x80FFFFFF));
    }
    grid.color = const Color(0xB3FFFFFF);
    canvas.drawLine(Offset(c.dx, c.dy - r), Offset(c.dx, c.dy + r), grid);
    for (final w in [0.48, 0.86]) {
      canvas.drawOval(Rect.fromCenter(center: c, width: r * 2 * w, height: r * 2), grid..color = const Color(0x8CFFFFFF));
    }
    canvas.restore();

    // ไฮไลต์กระจกมุมซ้ายบน
    canvas.drawOval(
      Rect.fromCenter(center: c.translate(-r * 0.38, -r * 0.45), width: r * 0.9, height: r * 0.5),
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0x99FFFFFF), Color(0x00FFFFFF)],
        ).createShader(Rect.fromCenter(center: c.translate(-r * 0.38, -r * 0.45), width: r * 0.9, height: r * 0.5)),
    );

    // ขอบลูกโลก
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(1, s * 0.025)
        ..color = const Color(0x59FFFFFF),
    );

    // วงโคจรเอียง + ดาวเทียมสีส้ม
    canvas.save();
    canvas.translate(c.dx, c.dy);
    canvas.rotate(-0.42);
    final orbit = Rect.fromCenter(center: Offset.zero, width: r * 2.7, height: r * 0.95);
    canvas.drawArc(
      orbit,
      0.15,
      math.pi - 0.3,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = math.max(1.2, s * 0.04)
        ..shader = const LinearGradient(colors: [_cyan, Color(0xFFFFFFFF), _orange]).createShader(orbit),
    );
    final sat = Offset(orbit.width / 2 * math.cos(0.5), orbit.height / 2 * math.sin(0.5));
    canvas.drawCircle(
      sat,
      s * 0.06,
      Paint()
        ..color = _orange
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, s * 0.03),
    );
    canvas.drawCircle(sat, s * 0.045, Paint()..color = const Color(0xFFFFE2C7));
    canvas.restore();

    // ประกายสี่แฉกมุมขวาบน
    _sparkle(canvas, c.translate(r * 1.02, -r * 1.0), s * 0.11);
  }

  void _sparkle(Canvas canvas, Offset p, double k) {
    final path = Path()
      ..moveTo(p.dx, p.dy - k)
      ..quadraticBezierTo(p.dx, p.dy, p.dx + k, p.dy)
      ..quadraticBezierTo(p.dx, p.dy, p.dx, p.dy + k)
      ..quadraticBezierTo(p.dx, p.dy, p.dx - k, p.dy)
      ..quadraticBezierTo(p.dx, p.dy, p.dx, p.dy - k)
      ..close();
    canvas.drawPath(
      path,
      Paint()
        ..color = _cyan
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, k * 0.35),
    );
    canvas.drawPath(path, Paint()..color = const Color(0xFFFFFFFF));
  }

  @override
  bool shouldRepaint(covariant _BrowserGlyphPainter old) => old.tile != tile;
}
