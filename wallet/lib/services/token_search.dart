import '../models/chain_config.dart';

/// ค้นหาเหรียญในตัวเลือก swap — พิมพ์ชื่อบางส่วน/สัญลักษณ์/ที่อยู่ก็เจอ และเรียงตัวที่ใกล้ที่สุดขึ้นก่อน
///
/// ไม่สนตัวพิมพ์เล็ก-ใหญ่ ช่องว่าง ขีด จุด ("wrapped tpix" = "Wrapped-TPIX" = "wrappedtpix")
class TokenSearch {
  TokenSearch._();

  static final _addressRe = RegExp(r'^0x[0-9a-fA-F]{40}$');
  static final _hexRe = RegExp(r'^(0x)?[0-9a-fA-F]+$');
  static final _separators = RegExp(r'[\s\-_.()/]+');

  /// ที่อยู่สัญญาเต็ม 42 ตัว
  static bool isAddress(String query) => _addressRe.hasMatch(query.trim());

  static String normalize(String s) => s.toLowerCase().replaceAll(_separators, '');

  /// คะแนนความใกล้ (น้อย = ใกล้กว่า) · null = ไม่ตรงเลย
  static int? score(TokenDef t, String query) {
    final raw = query.trim().toLowerCase();
    final q = normalize(raw);
    if (q.isEmpty) return 0;
    final sym = normalize(t.symbol);
    final name = normalize(t.name);
    if (sym == q) return 0;
    if (name == q) return 1;
    if (sym.startsWith(q)) return 2;
    if (name.startsWith(q)) return 3;
    // ต้นคำในชื่อ: "tpix" เจอ "Wrapped TPIX", "usd" เจอ "Tether USD"
    final words = t.name.toLowerCase().split(_separators).where((w) => w.isNotEmpty);
    if (words.any((w) => w.startsWith(q))) return 4;
    if (sym.contains(q)) return 5;
    if (name.contains(q)) return 6;
    // ที่อยู่: เฉพาะเมื่อพิมพ์เป็นเลขฐานสิบหกยาวพอ — ตัวอักษรเดียวไม่ควรไปเจอที่อยู่ทุกตัว
    if (_hexRe.hasMatch(raw)) {
      final addr = t.address.toLowerCase();
      if (raw.startsWith('0x') && raw.length >= 4 && addr.startsWith(raw)) return 7;
      final bare = raw.startsWith('0x') ? raw.substring(2) : raw;
      if (bare.length >= 6 && addr.contains(bare)) return 8;
    }
    return null;
  }

  /// กรอง + เรียง: ใกล้ที่สุดก่อน → ตัวที่ยืนยันแล้วก่อน → ตัวที่มียอดก่อน → ลำดับเดิม
  /// [held] = ที่อยู่ (ตัวเล็ก) ของเหรียญที่มียอดมากกว่า 0 · null = ยังไม่รู้ยอด (ไม่เรียงตามยอด)
  /// [isUnverified] = เหรียญที่ยังไม่ยืนยัน — ชื่อซ้ำกับตัวจริง (USDT ปลอมที่มียอด) ต้องไม่ขึ้นเหนือตัวจริง
  static List<TokenDef> rank(List<TokenDef> tokens, String query,
      {Set<String>? held, bool Function(TokenDef)? isUnverified}) {
    final scored = <({TokenDef t, int s, int i})>[];
    for (var i = 0; i < tokens.length; i++) {
      final s = score(tokens[i], query);
      if (s != null) scored.add((t: tokens[i], s: s, i: i));
    }
    int heldRank(TokenDef t) => held != null && held.contains(t.address.toLowerCase()) ? 0 : 1;
    scored.sort((a, b) {
      final bySc = a.s.compareTo(b.s);
      if (bySc != 0) return bySc;
      if (isUnverified != null) {
        final byVerified = (isUnverified(a.t) ? 1 : 0).compareTo(isUnverified(b.t) ? 1 : 0);
        if (byVerified != 0) return byVerified;
      }
      final byHeld = heldRank(a.t).compareTo(heldRank(b.t));
      if (byHeld != 0) return byHeld;
      return a.i.compareTo(b.i);
    });
    return [for (final e in scored) e.t];
  }

  /// รวมรายการโดยไม่ซ้ำที่อยู่ — ตัวใน [primary] ชนะ (ชื่อ/โลโก้จากรายการที่ยืนยันแล้ว)
  static List<TokenDef> merge(List<TokenDef> primary, Iterable<TokenDef> extra) {
    final seen = {for (final t in primary) t.address.toLowerCase()};
    return [
      ...primary,
      for (final t in extra)
        if (seen.add(t.address.toLowerCase())) t,
    ];
  }
}
