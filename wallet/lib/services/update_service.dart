import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../core/themes/tokens.dart';
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/locale_provider.dart';

/// TPIX Wallet — ตัวอัปเดตอัตโนมัติ
///
/// ถามและโหลด APK ผ่านเซิร์ฟเวอร์ TPIX ไม่ใช่จาก GitHub โดยตรง
///
/// repo เชนกำลังจะเป็นไพรเวท ถ้าให้แอปยิง GitHub เองต้องฝัง token ลงไฟล์ APK
/// ที่แจก ซึ่งใครก็แกะออกมาได้ เซิร์ฟเวอร์จึงเป็นคนถือ token ไปดึงแทนแล้วส่งต่อ
///
/// ผลพลอยได้: การเทียบเวอร์ชันและการเลือก release ย้ายไปอยู่ฝั่งเซิร์ฟเวอร์
/// ที่เดียว แก้ทีเดียวมีผลทุกเครื่องทันที ไม่ต้องรอผู้ใช้อัปเดตแอปก่อน
///
/// ถ้าติดตั้งในแอปไม่สำเร็จจะถอยไปเปิดหน้าดาวน์โหลดบนเบราว์เซอร์
/// Developed by Xman Studio
class UpdateService {
  static const String _apiUrl =
      'https://tpix.online/api/v1/app/wallet-update-check';
  static const String _downloadPageUrl = 'https://tpix.online/download';

  final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 10),
    receiveTimeout: const Duration(seconds: 10),
    headers: {'Accept': 'application/json'},
  ));

  /// Current app version
  Future<String> getCurrentVersion() async {
    final info = await PackageInfo.fromPlatform();
    return info.version;
  }

  /// Fetch latest release from GitHub
  /// เช็กว่ามีอัปเดตไหม — เซิร์ฟเวอร์เป็นคนเทียบเวอร์ชันให้
  Future<UpdateResult> checkForUpdate() async {
    final currentVersion = await getCurrentVersion();

    try {
      final response = await _dio.get(
        _apiUrl,
        queryParameters: {'version': currentVersion},
      );

      if (response.statusCode != 200) {
        return UpdateResult(available: false, currentVersion: currentVersion);
      }

      final body = response.data as Map<String, dynamic>;

      if (body['success'] != true || body['data'] is! Map) {
        return UpdateResult(available: false, currentVersion: currentVersion);
      }

      final data = body['data'] as Map<String, dynamic>;

      return UpdateResult(
        available: data['available'] == true,
        currentVersion: currentVersion,
        latestVersion: data['latest_version'] as String?,
        releaseNotes: data['release_notes'] as String?,
        releaseDate: data['published_at'] as String?,
        apkDownloadUrl: data['download_url'] as String?,
        apkSize: data['file_size'] as int?,
      );
    } catch (e) {
      debugPrint('Update check failed: ${e.runtimeType}');
      return UpdateResult(available: false, currentVersion: currentVersion);
    }
  }

  /// ชื่อไฟล์ APK ในโฟลเดอร์ cache — เลขเวอร์ชันมาจากเซิร์ฟเวอร์ จึงรับแค่ตัวอักษร ตัวเลข และ . _ + -
  /// ห้ามมี / \ หรือ .. ไม่งั้นค่าอย่าง "1/../../files/x" พาไฟล์ออกนอก cache
  /// (ทั้งตอนลบไฟล์เก่าและตอนเขียนไฟล์ใหม่) · รูปแปลก = ใช้ชื่อ "latest" แทน
  static String apkFileName(String version) {
    final safe = _safeVersion.hasMatch(version) && !version.contains('..');
    return 'TPIX-Wallet-v${safe ? version : 'latest'}.apk';
  }

  static final RegExp _safeVersion = RegExp(r'^[0-9A-Za-z][0-9A-Za-z._+-]{0,39}$');

  /// Download APK from GitHub and install it
  /// Returns true if download+install was initiated, false if fallback needed
  /// [expectedSize] from GitHub API asset metadata for integrity verification
  Future<bool> downloadAndInstall(
    String downloadUrl,
    String version, {
    int? expectedSize,
    void Function(int received, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    var screenHeld = false;
    try {
      final dir = await getTemporaryDirectory();
      final filePath = '${dir.path}/${apkFileName(version)}';
      final file = File(filePath);

      // Clean up old APKs
      if (file.existsSync()) file.deleteSync();

      // จอดับระหว่างโหลด = แอปลงพื้นหลัง แล้วการโหลดค้างจนพัง — ให้จอติดไว้จนโหลดเสร็จ
      await _keepScreenOn(true);
      screenHeld = true;

      // เน็ตสะดุดกลางทาง: โหลดต่อจากไบต์ที่ได้แล้ว (Range) แทนการเริ่มใหม่ทั้งไฟล์
      // ทุกรอบยิงลิงก์ของ tpix.online ใหม่ → ได้ลิงก์ GitHub ที่เซ็นใหม่ (ลิงก์เดิมหมดอายุใน 30 นาที)
      // ต่อได้เฉพาะเมื่อรู้ขนาดไฟล์จากเซิร์ฟเวอร์ ไม่งั้นแยกไม่ออกว่าไฟล์ครบหรือยัง
      final canResume = expectedSize != null && expectedSize > 0;
      for (var attempt = 1;; attempt++) {
        var have = file.existsSync() ? file.lengthSync() : 0;
        if (have > 0 && (!canResume || have > expectedSize)) {
          file.deleteSync();
          have = 0;
        }
        if (canResume && have == expectedSize) break;
        // ครบรอบแล้วไฟล์ยังไม่ครบ — หยุด ให้ด่านตรวจขนาดข้างล่างตัดสิน
        if (attempt > _downloadAttempts) break;

        final resuming = have > 0;
        try {
          await Dio().download(
            downloadUrl,
            filePath,
            onReceiveProgress: onProgress == null
                ? null
                : (r, t) => onProgress(have + r,
                    canResume ? expectedSize : (t > 0 ? have + t : t)),
            cancelToken: cancelToken,
            deleteOnError: false,
            fileAccessMode:
                resuming ? FileAccessMode.append : FileAccessMode.write,
            options: Options(
              // ไม่มีข้อมูลเข้ามา 60 วินาที = ค้าง → ตัดแล้วต่อจากไบต์เดิม
              receiveTimeout: const Duration(seconds: 60),
              headers: {
                'Accept': 'application/octet-stream',
                if (resuming) 'Range': 'bytes=$have-',
              },
              // ตอนต่อไฟล์ต้องได้ 206 เท่านั้น — 200 คือส่งทั้งไฟล์มาใหม่ ต่อท้ายแล้วไฟล์จะพัง
              validateStatus: (s) =>
                  resuming ? s == 206 : s != null && s >= 200 && s < 300,
            ),
          );
          if (!canResume) break;
        } on DioException catch (e) {
          if (e.type == DioExceptionType.cancel) rethrow;
          if (attempt >= _downloadAttempts) rethrow;
          // เซิร์ฟเวอร์ไม่ยอมส่งต่อจากกลางไฟล์ → เริ่มใหม่ทั้งไฟล์ในรอบหน้า
          if (resuming &&
              e.type == DioExceptionType.badResponse &&
              file.existsSync()) {
            file.deleteSync();
          }
          debugPrint('APK download attempt $attempt failed: ${e.type.name}');
          // พักก่อนลองใหม่ แต่ตื่นทันทีที่ผู้ใช้กดยกเลิก — ไม่งั้นรอบที่ยกเลิกแล้วยังหลับอยู่
          // แล้วตื่นมาปิด "จอติดค้าง" ทับการโหลดรอบใหม่ที่ผู้ใช้กดเริ่มไประหว่างนั้น
          final pause = Future<void>.delayed(Duration(seconds: 2 * attempt));
          await (cancelToken == null
              ? pause
              : Future.any<void>([pause, cancelToken.whenCancel.then((_) {})]));
          final cancelled = cancelToken?.cancelError;
          if (cancelled != null) throw cancelled;
        }
      }

      // Verify file exists and has content
      if (!file.existsSync() || file.lengthSync() < 1024) {
        return false;
      }

      // Verify file size matches GitHub API metadata to detect truncation/tampering
      if (expectedSize != null && file.lengthSync() != expectedSize) {
        debugPrint('APK size mismatch: expected $expectedSize, got ${file.lengthSync()}');
        file.deleteSync();
        return false;
      }

      // โหลดเสร็จ ปล่อยจอได้ — ส่วนหน้าติดตั้ง Android ไม่ยอมให้แอปที่อยู่พื้นหลังเปิดขึ้นมา
      // (ผู้ใช้กดปิดจอเองระหว่างโหลด) จึงรอให้กลับเข้าแอปก่อน ไม่งั้นหน้าติดตั้งไม่ขึ้นแล้วเงียบหายไป
      await _keepScreenOn(false);
      screenHeld = false;
      await untilForeground();

      // Trigger Android package installer
      final result = await OpenFilex.open(filePath);
      return result.type == ResultType.done;
    } catch (e) {
      if (e is DioException && e.type == DioExceptionType.cancel) {
        rethrow; // Let caller handle cancellation
      }
      debugPrint('Download/install failed: ${e.runtimeType}');
      return false;
    } finally {
      if (screenHeld) await _keepScreenOn(false);
    }
  }

  /// จำนวนรอบที่ลองโหลดต่อเมื่อเน็ตสะดุด (รวมรอบแรก)
  static const int _downloadAttempts = 5;

  static const MethodChannel _screenChannel =
      MethodChannel('tpix_wallet/keep_screen');

  Future<void> _keepScreenOn(bool on) async {
    if (!Platform.isAndroid) return;
    try {
      await _screenChannel.invokeMethod<void>('setOn', {'on': on});
    } catch (e) {
      // โหลดต่อได้ แค่จออาจดับเอง
      debugPrint('keepScreenOn failed: ${e.runtimeType}');
    }
  }

  /// รอจนแอปกลับมาอยู่หน้าจอ (คืนทันทีถ้าอยู่หน้าจออยู่แล้ว)
  @visibleForTesting
  static Future<void> untilForeground() async {
    final state = WidgetsBinding.instance.lifecycleState;
    if (state == null || state == AppLifecycleState.resumed) return;
    final back = Completer<void>();
    final listener = AppLifecycleListener(onResume: () {
      if (!back.isCompleted) back.complete();
    });
    try {
      await back.future;
    } finally {
      listener.dispose();
    }
  }

  /// Fallback: open tpix.online in browser
  Future<void> openDownloadPage() async {
    final uri = Uri.parse(_downloadPageUrl);
    try {
      final launched =
          await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!launched) throw Exception('launchUrl returned false');
    } catch (_) {
      // ไม่มีทางสำรองไปหน้า GitHub แล้ว — repo เป็นไพรเวท ผู้ใช้เปิดไม่ได้อยู่ดี
      final fallback = Uri.parse(_downloadPageUrl);
      final ok =
          await launchUrl(fallback, mode: LaunchMode.externalApplication);
      if (!ok) {
        throw Exception('Could not open $_downloadPageUrl');
      }
    }
  }

  /// Show update dialog with direct download
  static Future<void> showUpdateDialog(
    BuildContext context,
    UpdateResult result,
    UpdateService service,
  ) async {
    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => _UpdateDialog(
        result: result,
        service: service,
      ),
    );
  }
}

/// Stateful update dialog with download progress
class _UpdateDialog extends StatefulWidget {
  final UpdateResult result;
  final UpdateService service;

  const _UpdateDialog({required this.result, required this.service});

  @override
  State<_UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<_UpdateDialog> {
  bool _downloading = false;
  bool _failed = false;
  double _progress = 0;
  String _statusText = '';
  CancelToken? _cancelToken;

  @override
  void dispose() {
    _cancelToken?.cancel();
    super.dispose();
  }

  Future<void> _startDownload() async {
    final apkUrl = widget.result.apkDownloadUrl;

    // No direct APK URL found — fallback to browser
    if (apkUrl == null) {
      await _fallbackToBrowser();
      return;
    }

    setState(() {
      _downloading = true;
      _failed = false;
      _progress = 0;
      _statusText = context.read<LocaleProvider>().t('update.downloading');
    });

    _cancelToken = CancelToken();

    try {
      final success = await widget.service.downloadAndInstall(
        apkUrl,
        widget.result.latestVersion ?? 'latest',
        expectedSize: widget.result.apkSize,
        onProgress: (received, total) {
          if (!mounted) return;
          if (total > 0) {
            setState(() {
              _progress = received / total;
              final mb = (received / 1024 / 1024).toStringAsFixed(1);
              final totalMb = (total / 1024 / 1024).toStringAsFixed(1);
              _statusText = '$mb / $totalMb MB';
            });
          }
        },
        cancelToken: _cancelToken,
      );

      if (!mounted) return;

      if (success) {
        Navigator.pop(context);
      } else {
        _showFailed();
      }
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        if (mounted) {
          setState(() {
            _downloading = false;
            _statusText = '';
          });
        }
        return;
      }
      _showFailed();
    } catch (_) {
      _showFailed();
    }
  }

  /// โหลดพลาด: ค้างหน้าต่างไว้ให้เลือกลองใหม่หรือไปหน้าเว็บ
  /// เดิมเด้งไปเบราว์เซอร์แล้วปิดหน้าต่างเอง ผู้ใช้เห็นแค่ว่าการอัปเดต "หายไป"
  void _showFailed() {
    if (!mounted) return;
    setState(() {
      _downloading = false;
      _failed = true;
      _statusText = '';
    });
  }

  Future<void> _fallbackToBrowser() async {
    setState(() {
      _downloading = false;
      _statusText = '';
    });

    try {
      await widget.service.openDownloadPage();
      if (mounted) Navigator.pop(context);
    } catch (_) {
      if (mounted) {
        final l = context.read<LocaleProvider>();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(l.t('common.browser_error')),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.watch<LocaleProvider>();
    return AlertDialog(
      backgroundColor: const Color(0xFF1A1F2E),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(TpixRadius.lg),
        side: const BorderSide(color: Color(0xFF00BCD4), width: 0.5),
      ),
      title: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: const Color(0xFF00BCD4).withOpacity(0.1),
              borderRadius: BorderRadius.circular(TpixRadius.sm),
            ),
            child: const Icon(Icons.system_update,
                color: Color(0xFF00BCD4), size: 24),
          ),
          const SizedBox(width: TpixGap.md),
          Expanded(
            child: Text(l.t('update.available'),
                style: const TextStyle(color: Colors.white, fontSize: 18)),
          ),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Version info
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.white.withOpacity(0.05),
              borderRadius: BorderRadius.circular(TpixRadius.sm),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Current: v${widget.result.currentVersion}',
                        style: const TextStyle(
                            color: Colors.grey, fontSize: 12)),
                    Text('New: v${widget.result.latestVersion}',
                        style: const TextStyle(
                            color: Color(0xFF00BCD4),
                            fontSize: 14,
                            fontWeight: FontWeight.bold)),
                  ],
                ),
                const Icon(Icons.arrow_forward,
                    color: Color(0xFF00BCD4), size: 20),
              ],
            ),
          ),

          if (widget.result.releaseNotes != null &&
              widget.result.releaseNotes!.isNotEmpty) ...[
            const SizedBox(height: TpixGap.md),
            Text(l.t('update.whats_new'),
                style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 12,
                    fontWeight: FontWeight.bold)),
            const SizedBox(height: TpixGap.xs),
            Container(
              constraints: const BoxConstraints(maxHeight: 100),
              child: SingleChildScrollView(
                child: Text(widget.result.releaseNotes!,
                    style:
                        const TextStyle(color: Colors.grey, fontSize: 11)),
              ),
            ),
          ],

          // Download progress
          if (_downloading) ...[
            const SizedBox(height: TpixGap.lg),
            ClipRRect(
              borderRadius: BorderRadius.circular(TpixRadius.xs),
              child: LinearProgressIndicator(
                value: _progress > 0 ? _progress : null,
                backgroundColor: Colors.white.withOpacity(0.1),
                valueColor: const AlwaysStoppedAnimation<Color>(
                    Color(0xFF00BCD4)),
                minHeight: 6,
              ),
            ),
            const SizedBox(height: TpixGap.sm),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(_statusText,
                    style:
                        const TextStyle(color: Colors.white70, fontSize: 11)),
                if (_progress > 0)
                  Text('${(_progress * 100).toStringAsFixed(0)}%',
                      style: const TextStyle(
                          color: Color(0xFF00BCD4), fontSize: 11)),
              ],
            ),
            const SizedBox(height: TpixGap.xs),
            Text(l.t('update.keep_open'),
                style: const TextStyle(color: Colors.white54, fontSize: 11)),
          ],

          if (_failed && !_downloading) ...[
            const SizedBox(height: TpixGap.lg),
            Text(l.t('update.failed'),
                style: const TextStyle(color: Colors.redAccent, fontSize: 12)),
          ],

          if (!_downloading && !_failed) ...[
            const SizedBox(height: TpixGap.lg),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFF00BCD4).withOpacity(0.08),
                borderRadius: BorderRadius.circular(TpixRadius.sm),
                border: Border.all(
                    color: const Color(0xFF00BCD4).withOpacity(0.2)),
              ),
              child: Row(
                children: [
                  Icon(
                    widget.result.apkDownloadUrl != null
                        ? Icons.download
                        : Icons.open_in_browser,
                    color: const Color(0xFF00BCD4),
                    size: 16,
                  ),
                  const SizedBox(width: TpixGap.sm),
                  Expanded(
                    child: Text(
                      widget.result.apkDownloadUrl != null
                          ? l.t('update.auto_install')
                          : l.t('update.from_browser'),
                      style: const TextStyle(
                          color: Colors.white70, fontSize: 11),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
      actions: [
        if (_downloading)
          TextButton(
            onPressed: () {
              _cancelToken?.cancel();
              setState(() {
                _downloading = false;
                _statusText = '';
              });
            },
            child:
                Text(l.t('common.cancel'), style: const TextStyle(color: Colors.grey)),
          )
        else ...[
          TextButton(
            onPressed: _failed ? _fallbackToBrowser : () => Navigator.pop(context),
            child: Text(l.t(_failed ? 'update.open_web' : 'common.later'),
                style: const TextStyle(color: Colors.grey)),
          ),
          ElevatedButton.icon(
            icon: Icon(_failed ? Icons.refresh : Icons.download,
                color: Colors.white, size: 18),
            label: Text(l.t(_failed ? 'update.retry' : 'common.download'),
                style: const TextStyle(color: Colors.white)),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF00BCD4),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(TpixRadius.sm)),
            ),
            onPressed: _startDownload,
          ),
        ],
      ],
    );
  }
}

/// Release info from GitHub
class UpdateResult {
  final bool available;
  final String currentVersion;
  final String? latestVersion;
  final String? releaseNotes;
  final String? releaseDate;
  final String? apkDownloadUrl;
  final int? apkSize; // expected file size for integrity verification

  UpdateResult({
    required this.available,
    required this.currentVersion,
    this.latestVersion,
    this.releaseNotes,
    this.releaseDate,
    this.apkDownloadUrl,
    this.apkSize,
  });
}
