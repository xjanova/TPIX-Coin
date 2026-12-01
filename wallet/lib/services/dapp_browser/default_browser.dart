import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;

/// ตั้งกระเป๋าเป็นเบราว์เซอร์หลักของเครื่อง (Android) — ฝั่งเนทีฟ: MainActivity.kt "tpix_wallet/default_browser"
/// iOS: เป็นเบราว์เซอร์หลักได้เฉพาะแอปที่ Apple อนุมัติสิทธิ์ (entitlement) — ปุ่มนี้ไม่โชว์บน iOS
class DefaultBrowser {
  DefaultBrowser._();

  static const _channel = MethodChannel('tpix_wallet/default_browser');

  static bool get supported => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// สถานะล่าสุด (null = ยังไม่รู้) — หน้าตั้งค่า/เบราว์เซอร์ฟังตัวนี้ อ่านใหม่ทุกครั้งที่แอปกลับมาหน้าจอ
  /// (กล่องยืนยันของระบบเปิดทับแอป → กลับมา = ผู้ใช้อาจเพิ่งตั้ง)
  static final ValueNotifier<bool?> state = ValueNotifier<bool?>(null);
  static AppLifecycleListener? _lifecycle;

  /// อ่านสถานะใหม่ และเริ่มฟังการกลับมาหน้าจอ (ครั้งแรกที่เรียก)
  static Future<bool> refresh() async {
    _lifecycle ??= AppLifecycleListener(onResume: () => refresh());
    final value = await isDefault();
    state.value = value;
    return value;
  }

  static Future<bool> isDefault() async {
    if (!supported) return false;
    try {
      return await _channel.invokeMethod<bool>('isDefault') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// เปิดกล่องยืนยันของระบบ (หรือหน้าแอปเริ่มต้น) — false = เปิดไม่ได้
  static Future<bool> request() async {
    if (!supported) return false;
    try {
      return await _channel.invokeMethod<bool>('request') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// เปิดลิงก์ด้วยเบราว์เซอร์อื่นในเครื่อง (ตัดแอปนี้ออก — ไม่วนกลับมาที่ตัวเอง)
  static Future<bool> openInOtherBrowser(Uri url) async {
    if (!supported) return false;
    try {
      return await _channel.invokeMethod<bool>('openOther', {'url': url.toString()}) ?? false;
    } catch (_) {
      return false;
    }
  }
}
