package com.xmanstudio.tpix_wallet

import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // เว็บบนมือถือเปิดกระเป๋าด้วย tpixwallet://wc → ผู้ใช้ตอบเสร็จแล้วพากลับเบราว์เซอร์
        // moveTaskToBack = ถอย task ของกระเป๋าไปข้างหลัง (ไม่ปิดแอป) task ของเบราว์เซอร์ที่อยู่ใต้กลับขึ้นมาเอง
        // ฝั่ง Dart: lib/services/app_return.dart
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "tpix_wallet/app_return")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "moveToBack" -> result.success(moveTaskToBack(true))
                    else -> result.notImplemented()
                }
            }

        // หน้าที่แสดง/รับ 12 คำหรือกุญแจ (หน้าสำรอง / หน้านำเข้า) เปิด FLAG_SECURE ไว้:
        // ระบบไม่ยอมให้แคปจอ/อัดจอ (ได้ภาพดำ) และภาพย่อใน recents เป็นจอว่าง
        // ฝั่ง Dart: lib/utils/secure_screen.dart (นับจำนวนหน้าลับ ปิดเมื่อหน้าสุดท้ายออก)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "tpix_wallet/secure_screen")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setSecure" -> {
                        val enabled = call.argument<Boolean>("enabled") == true
                        runOnUiThread {
                            if (enabled) {
                                window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                            } else {
                                window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                            }
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }
}
