import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:local_auth/local_auth.dart';

/// Biometric authentication service for TPIX Wallet
/// Manages biometric settings and provides auth methods
class BiometricService {
  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );
  static const _keyEnabled = 'tpix_biometric_enabled';

  final LocalAuthentication _localAuth = LocalAuthentication();

  /// มีสแกนนิ้ว/ใบหน้าที่ลงทะเบียนไว้จริงไหม
  /// ★ เดิม canCheckBiometrics || isDeviceSupported → เครื่องที่มีแค่รหัสล็อกจอก็นับว่า "รองรับ"
  ///   ตอนนี้ต้องมีไบโอเมตริกที่ลงทะเบียนแล้วอย่างน้อยหนึ่งแบบ (ไม่งั้นไม่เสนอสวิตช์ / ไม่ใช้ปลดล็อก)
  Future<bool> isDeviceSupported() async {
    try {
      if (!await _localAuth.canCheckBiometrics) return false;
      final enrolled = await _localAuth.getAvailableBiometrics();
      return enrolled.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// Check if user has enabled biometric in settings
  Future<bool> isEnabled() async {
    final val = await _storage.read(key: _keyEnabled);
    return val == 'true';
  }

  /// Enable/disable biometric
  Future<void> setEnabled(bool enabled) async {
    await _storage.write(key: _keyEnabled, value: enabled.toString());
  }

  /// Get available biometric types (fingerprint, face, iris)
  Future<List<BiometricType>> getAvailableTypes() async {
    try {
      return await _localAuth.getAvailableBiometrics();
    } catch (_) {
      return [];
    }
  }

  /// Authenticate with biometric
  /// Returns true if authenticated, false if cancelled/failed
  Future<bool> authenticate(String reason) async {
    try {
      final supported = await isDeviceSupported();
      if (!supported) return false;

      return await _localAuth.authenticate(
        localizedReason: reason,
        options: const AuthenticationOptions(
          // ★ เดิม false: รหัส/แพทเทิร์นล็อกจอของโทรศัพท์ใช้แทนนิ้วได้ — ใครรู้รหัสเครื่อง
          //   ก็ปลดล็อกกระเป๋า + ผ่านด่านยืนยันธุรกรรมได้โดยไม่รู้ PIN ของกระเป๋า
          biometricOnly: true,
          stickyAuth: true,
        ),
      );
    } catch (_) {
      return false;
    }
  }
}
