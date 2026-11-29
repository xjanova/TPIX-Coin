/// TPIX Wallet — กันแคปจอ/อัดจอ/ภาพย่อในตัวสลับแอป ระหว่างหน้าที่แสดงหรือรับ 12 คำ/กุญแจส่วนตัว
///
/// Android: FLAG_SECURE — ระบบไม่ยอมให้แคปจอ/อัดจอ (ได้ภาพดำ) และภาพย่อใน recents เป็นจอว่าง
/// iOS: ระบบไม่มีทางกันแคปจอ ทำได้ 3 อย่าง
///   - แอปไม่ active (ตัวสลับแอป / ศูนย์ควบคุม) → ฉากทึบบังทั้งจอ ภาพใน app switcher ไม่มีคำ
///   - จอถูกอัด/มิเรอร์ (UIScreen.isCaptured) → ฉากทึบบังจนกว่าจะเลิกอัด พร้อมข้อความบอกเหตุผล
///   - แคปจอไปแล้ว → native เรียก `screenshotTaken` → หน้าลับที่อยู่บนสุดขึ้นคำเตือน
///
/// นับจำนวนหน้า: หน้าลับซ้อนกันสองหน้า → ยังกันอยู่จนหน้าสุดท้ายปิด
/// ทุกการเรียก native อยู่ใน try/catch — เทสต์วิดเจ็ตและแพลตฟอร์มอื่นไม่มีฝั่ง native
/// (MissingPluginException) หน้าลับต้องเปิดได้ตามปกติเสมอ
///
/// ฝั่ง native: android/app/src/main/kotlin/com/xmanstudio/tpix_wallet/MainActivity.kt
///             ios/Runner/AppDelegate.swift
///
/// Developed by Xman Studio
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../core/locale_provider.dart';
import '../core/theme.dart';

class SecureScreen {
  SecureScreen._();

  static const MethodChannel _channel = MethodChannel('tpix_wallet/secure_screen');

  /// จำนวนหน้าลับที่เปิดอยู่
  static int _holders = 0;
  static bool _listening = false;

  /// ตัวเตือนเมื่อแคปจอของแต่ละหน้า — ตัวท้ายสุด = หน้าที่เปิดล่าสุด (อยู่บนสุด)
  static final List<VoidCallback> _screenshotWarnings = [];

  static bool get isEnabled => _holders > 0;

  /// ข้อความบนฉากบังของ iOS ตอนจอถูกอัด/มิเรอร์ (ภาษาที่ผู้ใช้เลือกในแอป) — null = มีแค่รูปกุญแจ
  /// ไม่มีข้อความ ผู้ใช้ที่มิเรอร์จอขึ้นทีวีอยู่จะเห็นแค่จอดำ แล้วนึกว่าแอปค้าง
  static String? _captureMessage;

  static void enable({String? captureMessage}) {
    _listen();
    if (captureMessage != null && captureMessage.isNotEmpty) _captureMessage = captureMessage;
    _holders++;
    if (_holders == 1) unawaited(_setSecure(true));
  }

  static void disable() {
    if (_holders == 0) return;
    _holders--;
    if (_holders == 0) unawaited(_setSecure(false));
  }

  static Future<void> _setSecure(bool enabled) async {
    final message = _captureMessage;
    try {
      // Android อ่านแค่ enabled (FLAG_SECURE ทำให้ภาพที่อัดเป็นจอดำอยู่แล้ว) · iOS ใช้ captureMessage บนฉากบัง
      await _channel.invokeMethod<void>('setSecure', <String, Object>{
        'enabled': enabled,
        if (enabled && message != null) 'captureMessage': message,
      });
    } catch (_) {
      // MissingPluginException (เทสต์ / แพลตฟอร์มที่ไม่มีฝั่ง native) หรือ PlatformException
      // — ห้ามโยนต่อ หน้าลับต้องเปิด/ปิดได้ตามปกติ
    }
  }

  static void _listen() {
    if (_listening) return;
    try {
      _channel.setMethodCallHandler(_onNativeCall);
      _listening = true;
    } catch (_) {
      // ยังไม่มี binding — ไม่มีคำเตือนแคปจอ ส่วนอื่นทำงานต่อ
    }
  }

  static Future<void> _onNativeCall(MethodCall call) async {
    if (call.method == 'screenshotTaken' && _screenshotWarnings.isNotEmpty) {
      _screenshotWarnings.last();
    }
  }
}

/// ใส่ใน State ของหน้าที่แสดงหรือรับ 12 คำ/กุญแจ — เปิดตัวกันตอน initState ปิดตอน dispose
/// และขึ้นคำเตือนเมื่อ iOS แจ้งว่าผู้ใช้แคปจอ (Android แคปไม่ได้อยู่แล้ว)
mixin SecureScreenMixin<T extends StatefulWidget> on State<T> {
  @override
  void initState() {
    super.initState();
    SecureScreen.enable(captureMessage: _captureCoverText());
    SecureScreen._screenshotWarnings.add(_warnScreenshot);
  }

  /// ข้อความบนฉากบัง iOS ตามภาษาในแอป · ไม่มี LocaleProvider (เทสต์บางตัว) = null → ฉากบังมีแค่รูปกุญแจ
  String? _captureCoverText() {
    try {
      return context.read<LocaleProvider>().t('backup.captureCover');
    } catch (_) {
      return null;
    }
  }

  @override
  void dispose() {
    SecureScreen._screenshotWarnings.remove(_warnScreenshot);
    SecureScreen.disable();
    super.dispose();
  }

  void _warnScreenshot() {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    final l = context.read<LocaleProvider>();
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(l.t('backup.screenshotWarning')),
        backgroundColor: AppTheme.danger,
        duration: const Duration(seconds: 8),
      ));
  }
}
