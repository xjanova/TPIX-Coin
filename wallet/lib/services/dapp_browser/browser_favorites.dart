import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// เว็บโปรดหนึ่งรายการ — เก็บแค่ origin + path (ไม่เก็บ query/fragment — อาจมีโทเค็น)
@immutable
class BrowserFavorite {
  final String url;
  final String title;
  const BrowserFavorite({required this.url, required this.title});

  Map<String, String> toJson() => {'url': url, 'title': title};

  static BrowserFavorite? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final url = raw['url'];
    final title = raw['title'];
    if (url is! String || BrowserFavorites.normalize(Uri.tryParse(url)) != url) return null;
    return BrowserFavorite(url: url, title: title is String ? title : '');
  }
}

/// เว็บโปรดของเบราว์เซอร์ในแอป — ใช้ร่วมทุกกระเป๋า (เป็นของเบราว์เซอร์ ไม่ใช่ของกระเป๋า)
class BrowserFavorites extends ChangeNotifier {
  BrowserFavorites._();
  static final BrowserFavorites instance = BrowserFavorites._();

  static const _key = 'dapp_browser_favorites_v1';
  static const maxItems = 50;
  static const _maxTitle = 80;

  List<BrowserFavorite> _items = const [];
  List<BrowserFavorite> get items => _items;
  bool _loaded = false;

  /// https เท่านั้น · ตัด query/fragment · null = บันทึกไม่ได้
  static String? normalize(Uri? uri) {
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) return null;
    final clean = uri.replace(query: '', fragment: '').toString().replaceAll(RegExp(r'[?#]+$'), '');
    return clean;
  }

  bool contains(Uri? uri) {
    final key = normalize(uri);
    return key != null && _items.any((f) => f.url == key);
  }

  Future<void> load() async {
    if (_loaded) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw != null) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          _items = List.unmodifiable(decoded.map(BrowserFavorite.fromJson).whereType<BrowserFavorite>().take(maxItems));
        }
      }
    } catch (_) {
      // ข้อมูลเสีย = เริ่มว่าง ไม่ทำให้เบราว์เซอร์เปิดไม่ขึ้น
    }
    _loaded = true;
    notifyListeners();
  }

  /// เพิ่มไว้บนสุด — false = บันทึกไม่ได้ (ไม่ใช่ https) หรือเต็ม
  Future<bool> add(Uri uri, String title) async {
    await load();
    final key = normalize(uri);
    if (key == null) return false;
    final others = _items.where((f) => f.url != key).toList();
    if (others.length >= maxItems) return false;
    var name = title.trim();
    if (name.length > _maxTitle) name = name.substring(0, _maxTitle);
    await _save([BrowserFavorite(url: key, title: name), ...others]);
    return true;
  }

  Future<void> remove(String url) async {
    await load();
    await _save(_items.where((f) => f.url != url).toList());
  }

  /// คืนรายการที่ลบไป ณ ตำแหน่งเดิม (ปุ่ม "เลิกทำ")
  Future<void> restore(BrowserFavorite fav, int index) async {
    await load();
    if (_items.any((f) => f.url == fav.url)) return;
    final next = [..._items]..insert(index.clamp(0, _items.length), fav);
    await _save(next.take(maxItems).toList());
  }

  Future<void> _save(List<BrowserFavorite> next) async {
    _items = List.unmodifiable(next);
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_key, jsonEncode(next.map((f) => f.toJson()).toList()));
    } catch (_) {}
  }

  @visibleForTesting
  void resetForTest() {
    _items = const [];
    _loaded = false;
  }
}
