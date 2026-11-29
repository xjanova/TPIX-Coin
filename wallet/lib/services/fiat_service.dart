import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// สกุลเงิน fiat ที่ผู้ใช้เลือกแสดงมูลค่าได้
@immutable
class FiatCurrency {
  final String code;
  final String symbol;
  final String nameTh;
  final String nameEn;

  /// ทศนิยมที่แสดง (เยน/วอน ไม่มีทศนิยม)
  final int decimals;

  const FiatCurrency(this.code, this.symbol, this.nameTh, this.nameEn, {this.decimals = 2});

  String name(bool thai) => thai ? nameTh : nameEn;
}

/// มูลค่าเป็นเงิน fiat — อัตรา USD→สกุลที่เลือก + ราคาเหรียญหลักของเชนอื่น (USD)
///
/// ★ ห้ามเดาราคา/อัตรา — ดึงไม่ได้และไม่เคยมีค่าจริง = null (UI ไม่แสดงมูลค่า)
///   ดึงไม่ได้แต่เคยได้ = ใช้ค่าล่าสุดที่บันทึกไว้
/// แหล่งข้อมูล:
///   - อัตราแลกเปลี่ยน: open.er-api.com (ฟรี ไม่ต้องใช้คีย์ อัปเดตวันละครั้ง) — ไม่ส่งข้อมูลผู้ใช้
///   - ราคา BNB / ETH / POL: tpix.online/api/v1/market/tickers (ตลาดของ TPIX เอง)
///   - USDT / USDC ตัวทางการ นับ 1 USD (stablecoin) · TPIX / wTPIX ใช้ราคา TPIX จาก PriceService
class FiatService {
  static const fxUrl = 'https://open.er-api.com/v6/latest/USD';
  static const tickersUrl = 'https://tpix.online/api/v1/market/tickers';

  static const _prefsCurrency = 'fiat_currency';
  static const _prefsFx = 'fiat_fx_usd_v1';
  static const _prefsPrices = 'fiat_native_prices_v1';
  static const _timeout = Duration(seconds: 8);
  static const _fxTtl = Duration(hours: 6);
  static const _pricesTtl = Duration(minutes: 2);
  static const _retryAfter = Duration(minutes: 1);

  /// ค่าเริ่มต้น = เงินบาท
  static const defaultCode = 'THB';

  static const supported = <FiatCurrency>[
    FiatCurrency('THB', '฿', 'บาท', 'Thai Baht'),
    FiatCurrency('USD', '\$', 'ดอลลาร์สหรัฐ', 'US Dollar'),
    FiatCurrency('EUR', '€', 'ยูโร', 'Euro'),
    FiatCurrency('GBP', '£', 'ปอนด์', 'British Pound'),
    FiatCurrency('JPY', '¥', 'เยน', 'Japanese Yen', decimals: 0),
    FiatCurrency('CNY', 'CN¥', 'หยวน', 'Chinese Yuan'),
    FiatCurrency('KRW', '₩', 'วอน', 'Korean Won', decimals: 0),
    FiatCurrency('SGD', 'S\$', 'ดอลลาร์สิงคโปร์', 'Singapore Dollar'),
    FiatCurrency('MYR', 'RM', 'ริงกิต', 'Malaysian Ringgit'),
    FiatCurrency('LAK', '₭', 'กีบ', 'Lao Kip', decimals: 0),
    // เพื่อนบ้าน + ตลาดใหญ่ในเอเชีย-แปซิฟิก (ตั้งให้อัตโนมัติจากประเทศตอนเปิดแอปครั้งแรก)
    FiatCurrency('MMK', 'K', 'จ๊าต', 'Myanmar Kyat', decimals: 0),
    FiatCurrency('KHR', '៛', 'เรียล', 'Cambodian Riel', decimals: 0),
    FiatCurrency('VND', '₫', 'ดอง', 'Vietnamese Dong', decimals: 0),
    FiatCurrency('IDR', 'Rp', 'รูเปียห์', 'Indonesian Rupiah', decimals: 0),
    FiatCurrency('PHP', '₱', 'เปโซ', 'Philippine Peso'),
    FiatCurrency('HKD', 'HK\$', 'ดอลลาร์ฮ่องกง', 'Hong Kong Dollar'),
    FiatCurrency('TWD', 'NT\$', 'ดอลลาร์ไต้หวัน', 'New Taiwan Dollar'),
    FiatCurrency('INR', '₹', 'รูปี', 'Indian Rupee'),
    FiatCurrency('AUD', 'A\$', 'ดอลลาร์ออสเตรเลีย', 'Australian Dollar'),
  ];

  static FiatCurrency byCode(String code) =>
      supported.firstWhere((c) => c.code == code, orElse: () => supported.first);

  /// เทสต์เปลี่ยนเป็น MockClient ได้
  @visibleForTesting
  static http.Client Function() clientFactory = http.Client.new;

  static String _code = defaultCode;

  /// ผู้ใช้ (หรือการตั้งอัตโนมัติครั้งแรก) เคยบันทึกสกุลเงินไว้แล้ว — ห้ามตั้งทับ
  static bool _hasSavedChoice = false;
  static bool get hasSavedChoice => _hasSavedChoice;

  static Map<String, double> _fx = {};
  static DateTime? _fxAt;
  static Map<String, double> _prices = {};
  static DateTime? _pricesAt;
  static DateTime? _fxTriedAt;
  static DateTime? _pricesTriedAt;

  static FiatCurrency get currency => byCode(_code);

  /// 1 USD = ? หน่วยของสกุลที่เลือก — null = ยังไม่เคยได้อัตราจริง
  static double? get usdRate => _code == 'USD' ? 1 : _fx[_code];

  /// ราคา USD ของเหรียญหลักเชนอื่น ('BNB' / 'ETH' / 'POL') — null = ไม่รู้
  static double? nativeUsd(String symbol) => _prices[symbol.toUpperCase()];

  /// โหลดสกุลที่เลือก + ค่าล่าสุดที่บันทึกไว้ (เรียกตอนเปิดแอป)
  static Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_prefsCurrency);
      if (saved != null && supported.any((c) => c.code == saved)) {
        _code = saved;
        _hasSavedChoice = true;
      }
      _fx = _decodeMap(prefs.getString(_prefsFx)) ?? _fx;
      _prices = _decodeMap(prefs.getString(_prefsPrices)) ?? _prices;
    } catch (_) {
      // อ่านไม่ได้ = ใช้ค่าเริ่มต้น (บาท) และรอดึงใหม่
    }
  }

  static Future<void> setCurrency(String code) async {
    if (!supported.any((c) => c.code == code)) return;
    _code = code;
    _hasSavedChoice = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefsCurrency, code);
    } catch (_) {}
  }

  /// ดึงอัตรา + ราคาใหม่ตามอายุแคช — คืน true ถ้ามีอะไรเปลี่ยน · ไม่ throw
  static Future<bool> refresh({bool force = false}) async {
    final now = DateTime.now();
    // ดึงไม่สำเร็จ → เว้นอย่างน้อย 1 นาทีก่อนลองใหม่ (แอปรีเฟรชยอดทุก 15 วิ ห้ามยิงรัว)
    bool cooling(DateTime? tried) => !force && tried != null && now.difference(tried) < _retryAfter;
    final needFx = (force || _fxAt == null || now.difference(_fxAt!) > _fxTtl) && !cooling(_fxTriedAt);
    final needPrices =
        (force || _pricesAt == null || now.difference(_pricesAt!) > _pricesTtl) && !cooling(_pricesTriedAt);
    if (needFx) _fxTriedAt = now;
    if (needPrices) _pricesTriedAt = now;
    final (fxChanged, pricesChanged) = await (
      needFx ? _refreshFx(now) : Future.value(false),
      needPrices ? _refreshPrices(now) : Future.value(false),
    ).wait;
    return fxChanged || pricesChanged;
  }

  static Future<bool> _refreshFx(DateTime now) async {
    final body = await _get(fxUrl);
    final fx = body == null ? null : parseFx(body);
    if (fx == null) return false;
    _fx = fx;
    _fxAt = now;
    await _save(_prefsFx, fx);
    return true;
  }

  static Future<bool> _refreshPrices(DateTime now) async {
    final body = await _get(tickersUrl);
    final prices = body == null ? null : parseTickers(body);
    if (prices == null || prices.isEmpty) return false;
    _prices = prices;
    _pricesAt = now;
    await _save(_prefsPrices, prices);
    return true;
  }

  static Future<String?> _get(String url) async {
    final client = clientFactory();
    try {
      final res = await client.get(Uri.parse(url), headers: const {
        'Accept': 'application/json',
        'User-Agent': 'TPIX-Wallet (Flutter)',
      }).timeout(_timeout);
      return res.statusCode == 200 ? res.body : null;
    } catch (e) {
      debugPrint('FiatService: ${e.runtimeType}');
      return null;
    } finally {
      client.close();
    }
  }

  /// แปลง body ของ open.er-api.com (pure — เทสต์ได้)
  /// เก็บเฉพาะสกุลที่รองรับ ค่าต้องเป็นบวกและจำกัด · ผิดรูป = null
  @visibleForTesting
  static Map<String, double>? parseFx(String body) {
    final dynamic decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      return null;
    }
    if (decoded is! Map || decoded['result'] != 'success' || decoded['base_code'] != 'USD') return null;
    final rates = decoded['rates'];
    if (rates is! Map) return null;
    final out = <String, double>{};
    for (final c in supported) {
      final v = rates[c.code];
      if (v is num && v > 0 && v.isFinite) out[c.code] = v.toDouble();
    }
    return out.isEmpty ? null : out;
  }

  /// ราคาเหรียญหลักของเชนที่แอปรองรับ จาก tickers (pure — เทสต์ได้)
  @visibleForTesting
  static Map<String, double>? parseTickers(String body) {
    final dynamic decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      return null;
    }
    if (decoded is! Map || decoded['success'] != true) return null;
    final data = decoded['data'];
    if (data is! List) return null;
    const wanted = {'BNB', 'ETH', 'POL'};
    final out = <String, double>{};
    for (final row in data) {
      if (row is! Map || row['quoteAsset'] != 'USDT') continue;
      final base = row['baseAsset'];
      if (base is! String || !wanted.contains(base)) continue;
      final raw = row['price'];
      final p = raw is num ? raw.toDouble() : (raw is String ? double.tryParse(raw) : null);
      if (p != null && p > 0 && p.isFinite) out[base] = p;
    }
    return out;
  }

  /// แปลง USD → สกุลที่เลือก — null เมื่อยังไม่มีอัตรา
  static double? fromUsd(double? usd) {
    final r = usdRate;
    if (usd == null || r == null) return null;
    return usd * r;
  }

  /// "฿1,234.56" — ตัวเลขไม่ขึ้นกับภาษาเครื่อง
  static String format(double value, {FiatCurrency? currency}) {
    final c = currency ?? FiatService.currency;
    return NumberFormat.currency(locale: 'en_US', symbol: c.symbol, decimalDigits: c.decimals)
        .format(value);
  }

  static Map<String, double>? _decodeMap(String? raw) {
    if (raw == null) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      return {
        for (final e in decoded.entries)
          if (e.key is String && e.value is num && (e.value as num) > 0) e.key as String: (e.value as num).toDouble(),
      };
    } catch (_) {
      return null;
    }
  }

  static Future<void> _save(String key, Map<String, double> value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, jsonEncode(value));
    } catch (_) {}
  }

  /// ล้างสถานะ (เทสต์)
  @visibleForTesting
  static void reset() {
    _code = defaultCode;
    _hasSavedChoice = false;
    _fx = {};
    _fxAt = null;
    _prices = {};
    _pricesAt = null;
    _fxTriedAt = null;
    _pricesTriedAt = null;
  }
}
