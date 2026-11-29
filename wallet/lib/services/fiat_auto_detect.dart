import 'dart:async';

import 'package:country_coder/country_coder.dart';
import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fiat_service.dart';

/// ตั้งสกุลเงินเริ่มต้นจากประเทศที่อยู่ — ครั้งแรกที่เปิดแอปเท่านั้น
///
/// ลำดับ: GPS → หาประเทศในเครื่อง (country_coder — พิกัดไม่ออกจากเครื่อง ไม่บันทึก)
/// → ถ้าไม่ได้ ใช้ภูมิภาคของเครื่อง → ถ้ายังไม่ได้ คงค่าเริ่มต้น (บาท)
/// ประเทศที่รู้แต่แอปไม่มีสกุลของประเทศนั้น = ดอลลาร์สหรัฐ
///
/// ไม่ทำเลย (และไม่ขอสิทธิ์ตำแหน่ง) เมื่อ:
/// - ผู้ใช้เคยเลือกสกุลเงินแล้ว ([FiatService.hasSavedChoice])
/// - เคยทำแล้ว (สำเร็จหรือไม่ก็ตาม — ครั้งเดียวจริง ๆ)
/// - ติดตั้งไว้ก่อนแล้วและมีกระเป๋าอยู่ (อัปเดตแอป ≠ เปิดครั้งแรก — ไม่เด้งขอสิทธิ์ใส่ผู้ใช้เดิม)
class FiatAutoDetect {
  static const _prefsDone = 'fiat_auto_detect_done_v1';

  /// ประเทศ (ISO 3166-1 alpha-2) → สกุลเงินที่แอปรองรับ
  static const _eurozone = {
    'AT', 'BE', 'HR', 'CY', 'EE', 'FI', 'FR', 'DE', 'GR', 'IE', 'IT', 'LV', 'LT', 'LU', 'MT', //
    'NL', 'PT', 'SK', 'SI', 'ES', 'AD', 'MC', 'SM', 'VA', 'ME', 'XK',
  };
  static const _byCountry = {
    'TH': 'THB', 'US': 'USD', 'GB': 'GBP', 'IM': 'GBP', 'JE': 'GBP', 'GG': 'GBP', //
    'JP': 'JPY', 'CN': 'CNY', 'KR': 'KRW', 'SG': 'SGD', 'MY': 'MYR', 'LA': 'LAK', //
    'MM': 'MMK', 'KH': 'KHR', 'VN': 'VND', 'ID': 'IDR', 'PH': 'PHP', 'HK': 'HKD', //
    'TW': 'TWD', 'IN': 'INR', 'AU': 'AUD',
  };

  /// สกุลเงินของประเทศ — null = ไม่รู้ประเทศ · ประเทศที่ไม่มีสกุลในแอป = USD
  static String? currencyForCountry(String? iso) {
    if (iso == null || iso.length != 2) return null;
    final c = iso.toUpperCase();
    if (_eurozone.contains(c)) return 'EUR';
    final code = _byCountry[c] ?? 'USD';
    return FiatService.supported.any((s) => s.code == code) ? code : 'USD';
  }

  // ── จุดต่อสำหรับเทสต์ (ไม่แตะ GPS / ดิสก์จริง) ──

  @visibleForTesting
  static Future<String?> Function() gpsCountry = _gpsCountry;

  @visibleForTesting
  static String? Function() deviceCountry = () => PlatformDispatcher.instance.locale.countryCode;

  static Future<void>? _running;

  /// เรียกตอนเปิดแอป (ไม่ต้องรอ) — คืนสกุลที่ตั้งให้ หรือ null เมื่อไม่ได้ตั้ง · ไม่ throw
  static Future<String?> runOnce({required bool hasExistingWallet}) async {
    if (_running != null) return null; // เปิดซ้อน = ทำรอบเดียว
    final done = Completer<void>();
    _running = done.future;
    try {
      if (FiatService.hasSavedChoice) return null;
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_prefsDone) ?? false) return null;
      if (hasExistingWallet) {
        await prefs.setBool(_prefsDone, true);
        return null;
      }

      var country = await gpsCountry().catchError((_) => null);
      country ??= deviceCountry();
      final code = currencyForCountry(country);

      // ระหว่างรอ GPS ผู้ใช้อาจเลือกสกุลเองแล้ว → ไม่ทับ
      if (FiatService.hasSavedChoice) return null;
      await prefs.setBool(_prefsDone, true);
      if (code == null) return null; // ไม่รู้ประเทศเลย → คงบาท (ยังเปลี่ยนเองได้ในตั้งค่า)
      // เช็คซ้ำติดกับตอนเขียน — ผู้ใช้อาจเลือกเองระหว่าง await ด้านบน
      if (FiatService.hasSavedChoice) return null;
      await FiatService.setCurrency(code);
      return code;
    } catch (e) {
      debugPrint('FiatAutoDetect: ${e.runtimeType}');
      return null;
    } finally {
      done.complete();
      _running = null;
    }
  }

  /// ประเทศจาก GPS — ขอสิทธิ์ครั้งเดียว · ปิด GPS / ไม่อนุญาต / หาไม่ได้ใน 15 วิ = null
  /// ความแม่นต่ำพอ (ระดับเมือง) — ต้องการแค่ประเทศ
  static Future<String?> _gpsCountry() async {
    if (!await Geolocator.isLocationServiceEnabled()) return null;
    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.denied || permission == LocationPermission.deniedForever) {
      return null;
    }
    final pos = await Geolocator.getLastKnownPosition() ??
        await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.low,
            timeLimit: Duration(seconds: 15),
          ),
        );
    final coder = CountryCoder.instance;
    // ข้อมูลพรมแดนใหญ่ — แปลงในเธรดเบื้องหลัง ไม่ให้หน้าจอค้าง
    if (!coder.ready) coder.load(await compute(CountryCoder.prepareData, null));
    return coder.iso1A2Code(lat: pos.latitude, lon: pos.longitude);
  }

  @visibleForTesting
  static void resetForTest() {
    _running = null;
    gpsCountry = _gpsCountry;
    deviceCountry = () => PlatformDispatcher.instance.locale.countryCode;
  }
}
