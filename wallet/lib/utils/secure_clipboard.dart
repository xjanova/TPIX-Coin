/// TPIX Wallet — คัดลอกข้อมูลลับ (12 คำ) แล้วล้างคลิปบอร์ดเองเมื่อครบเวลา
///
/// คลิปบอร์ดของระบบแอปอื่น/คีย์บอร์ดอ่านได้ — วลีกู้กระเป๋าค้างในนั้นไม่มีกำหนด = เสี่ยงถูกขโมยเงิน
/// ตัวจับเวลาอยู่นอกหน้าจอ: กดไปต่อ/ปิดหน้าแล้วก็ยังล้างตามเวลา
///
/// Developed by Xman Studio
library;

import 'dart:async';

import 'package:flutter/services.dart';

class SecureClipboard {
  SecureClipboard._();

  static const clearAfter = Duration(seconds: 60);

  static Timer? _timer;

  /// คัดลอก [secret] แล้วล้างคลิปบอร์ดหลัง [after]
  /// ล้างเมื่อคลิปบอร์ดยังเป็นข้อความเดิม หรืออ่านไม่ได้ (Android 10+ อ่านคลิปบอร์ดตอนแอปอยู่
  /// เบื้องหลังไม่ได้ — ตอนนั้นล้างไว้ก่อน ปลอดภัยกว่าปล่อยวลีค้าง)
  /// ผู้ใช้คัดลอกอย่างอื่นทับแล้ว (อ่านได้และไม่ตรง) = ไม่แตะของผู้ใช้
  static Future<void> copy(String secret, {Duration after = clearAfter}) async {
    await Clipboard.setData(ClipboardData(text: secret));
    _timer?.cancel();
    _timer = Timer(after, () => _clearIfStill(secret));
  }

  static Future<void> _clearIfStill(String secret) async {
    _timer = null;
    try {
      final current = await Clipboard.getData(Clipboard.kTextPlain);
      final text = current?.text;
      if (text == null || text == secret) {
        await Clipboard.setData(const ClipboardData(text: ''));
      }
    } catch (_) {
      // ล้างไม่ได้ก็ไม่ทำให้แอปล้ม
    }
  }
}
