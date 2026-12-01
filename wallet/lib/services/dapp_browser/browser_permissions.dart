import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// เว็บไหนเห็นกระเป๋าใบไหนได้ (ผู้ใช้กด "เชื่อมต่อ" ให้เว็บนั้นแล้ว)
/// ★ แยกตามกระเป๋า: อนุญาตใบหลักไว้ สลับไปใบอื่น = เว็บเห็นว่า "ยังไม่เชื่อม" (ไม่เผยใบอื่นของผู้ใช้)
/// ไม่มีข้อมูลลับ — เก็บแค่ origin + ที่อยู่สาธารณะ (ตัวพิมพ์เล็ก)
class BrowserPermissions {
  BrowserPermissions._();

  static final BrowserPermissions instance = BrowserPermissions._();

  static const _prefsKey = 'dapp_browser_permissions_v1';

  /// origin → ที่อยู่ (ตัวพิมพ์เล็ก)
  final Map<String, Set<String>> _byOrigin = {};
  Future<void>? _loading;

  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw == null) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      decoded.forEach((origin, list) {
        if (origin is String && list is List) {
          _byOrigin[origin] = {for (final a in list) if (a is String) a.toLowerCase()};
        }
      });
    } catch (_) {
      // ข้อมูลเสีย = ถือว่ายังไม่เคยอนุญาตเว็บไหน (ผู้ใช้กดเชื่อมใหม่ได้)
      _byOrigin.clear();
    }
  }

  bool allows(String origin, String? address) =>
      address != null && (_byOrigin[origin]?.contains(address.toLowerCase()) ?? false);

  /// เว็บที่อนุญาตไว้อย่างน้อยหนึ่งใบ (เรียงตามชื่อ)
  List<String> get origins => (_byOrigin.keys.where((o) => _byOrigin[o]!.isNotEmpty).toList()..sort());

  Future<void> grant(String origin, String address) async {
    (_byOrigin[origin] ??= <String>{}).add(address.toLowerCase());
    await _save();
  }

  /// ถอนสิทธิ์ของเว็บ — [address] null = ทุกใบ
  Future<void> revoke(String origin, {String? address}) async {
    if (address == null) {
      _byOrigin.remove(origin);
    } else {
      _byOrigin[origin]?.remove(address.toLowerCase());
      if (_byOrigin[origin]?.isEmpty ?? false) _byOrigin.remove(origin);
    }
    await _save();
  }

  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefsKey, jsonEncode({for (final e in _byOrigin.entries) e.key: e.value.toList()}));
    } catch (_) {
      // บันทึกไม่ได้ = สิทธิ์อยู่แค่รอบนี้ (เปิดแอปใหม่ต้องกดเชื่อมอีกครั้ง) — ไม่ทำให้ใครเห็นกระเป๋าเพิ่ม
    }
  }
}
