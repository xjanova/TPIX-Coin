package com.xmanstudio.tpix_wallet

import android.app.role.RoleManager
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {
    private val requestBrowserRole = 4289

    /** แอปนี้เป็นเบราว์เซอร์หลักของเครื่องอยู่ไหม */
    private fun isDefaultBrowser(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val roles = getSystemService(RoleManager::class.java)
            if (roles != null && roles.isRoleAvailable(RoleManager.ROLE_BROWSER)) {
                return roles.isRoleHeld(RoleManager.ROLE_BROWSER)
            }
        }
        val probe = Intent(Intent.ACTION_VIEW, Uri.parse("https://tpix.online"))
        val resolved = packageManager.resolveActivity(probe, PackageManager.MATCH_DEFAULT_ONLY)
        return resolved?.activityInfo?.packageName == packageName
    }

    /** ขอเป็นเบราว์เซอร์หลัก: Android 10+ = กล่องยืนยันของระบบ · เก่ากว่า/OEM ไม่มีกล่อง = หน้าแอปเริ่มต้นของระบบ */
    private fun requestDefaultBrowser(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val roles = getSystemService(RoleManager::class.java)
            if (roles != null && roles.isRoleAvailable(RoleManager.ROLE_BROWSER) &&
                !roles.isRoleHeld(RoleManager.ROLE_BROWSER)
            ) {
                try {
                    @Suppress("DEPRECATION")
                    startActivityForResult(roles.createRequestRoleIntent(RoleManager.ROLE_BROWSER), requestBrowserRole)
                    return true
                } catch (_: Exception) {
                    // ตกไปเปิดหน้าตั้งค่าแทน
                }
            }
        }
        return try {
            startActivity(Intent(Settings.ACTION_MANAGE_DEFAULT_APPS_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            true
        } catch (_: Exception) {
            false
        }
    }

    /** เปิดลิงก์ด้วยเบราว์เซอร์อื่น — ตัดแอปนี้ออกจากรายการ (เป็นเบราว์เซอร์หลักอยู่ = ไม่วนกลับมาที่ตัวเอง) */
    private fun openInOtherBrowser(url: String): Boolean {
        val uri = Uri.parse(url)
        if (uri.scheme != "https" && uri.scheme != "http") return false
        val view = Intent(Intent.ACTION_VIEW, uri).addCategory(Intent.CATEGORY_BROWSABLE)
        val chooser = Intent.createChooser(view, null)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            chooser.putExtra(
                Intent.EXTRA_EXCLUDE_COMPONENTS,
                arrayOf(ComponentName(this, MainActivity::class.java)),
            )
        }
        return try {
            startActivity(chooser)
            true
        } catch (_: Exception) {
            false
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // เบราว์เซอร์ dApp ในแอป — ตั้งเป็นเบราว์เซอร์หลัก / เปิดด้วยเบราว์เซอร์อื่น
        // ฝั่ง Dart: lib/services/dapp_browser/default_browser.dart
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "tpix_wallet/default_browser")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isDefault" -> result.success(isDefaultBrowser())
                    "request" -> result.success(requestDefaultBrowser())
                    "openOther" -> result.success(openInOtherBrowser(call.argument<String>("url") ?: ""))
                    else -> result.notImplemented()
                }
            }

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

        // อัปเดตแอป: ให้จอติดค้างระหว่างโหลด APK — จอดับเอง = แอปลงพื้นหลัง แล้วการโหลดค้าง
        // ฝั่ง Dart: lib/services/update_service.dart
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "tpix_wallet/keep_screen")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setOn" -> {
                        val on = call.argument<Boolean>("on") == true
                        runOnUiThread {
                            if (on) {
                                window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            } else {
                                window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            }
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }
}
