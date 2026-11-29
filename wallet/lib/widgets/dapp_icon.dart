import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import '../services/token_logo_cache.dart';

/// ไอคอนของ dApp ที่เชื่อม WalletConnect — URL มาจาก metadata ที่เว็บตั้งเอง
///
/// https เท่านั้น · ผ่าน [DappIconCache] (ไฟล์เกิน 512 KB ไม่โหลด) · ถอดตามขนาดที่วาดจริง
/// โหลดไม่ได้ / ยังโหลดอยู่ / ไม่มี URL → [placeholder]
class DappIcon extends StatelessWidget {
  final String? url;
  final double size;
  final double radius;
  final Widget placeholder;

  const DappIcon({
    super.key,
    required this.url,
    required this.size,
    required this.radius,
    required this.placeholder,
  });

  /// ที่มาของรูป — เทสต์เปลี่ยนได้ (ไม่แตะดิสก์/ปลั๊กอิน)
  @visibleForTesting
  static ImageProvider Function(String url) imageProviderFor = _cachedProvider;

  static ImageProvider _cachedProvider(String url) =>
      CachedNetworkImageProvider(url, cacheManager: DappIconCache.instance);

  /// รับเฉพาะ https ที่มี host (http / data: / file: / ค่าแปลก ๆ = ไม่โหลด)
  static bool isLoadable(String? url) {
    final uri = Uri.tryParse((url ?? '').trim());
    return uri != null && uri.scheme == 'https' && uri.host.isNotEmpty;
  }

  @override
  Widget build(BuildContext context) {
    final u = url?.trim();
    if (u == null || !isLoadable(u)) return placeholder;
    final px = (size * 3).round();
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: Image(
        image: ResizeImage(imageProviderFor(u), width: px, height: px, policy: ResizeImagePolicy.fit),
        width: size,
        height: size,
        fit: BoxFit.cover,
        frameBuilder: (_, child, frame, sync) => sync || frame != null ? child : placeholder,
        errorBuilder: (_, _, _) => placeholder,
      ),
    );
  }
}
