/// URL ของเบราว์เซอร์ในแอป — แปลงสิ่งที่ผู้ใช้พิมพ์ · บอกว่าเว็บไหนเป็นของ TPIX · ตัดสินลิงก์ที่ไม่ใช่เว็บ
library;

/// ทางลัดเว็บ dApp ของ TPIX บนหน้าแรกของเบราว์เซอร์
class TpixDapp {
  final String key; // คีย์ข้อความ (obs.browser.app.<key>)
  final String url;
  final String iconAsset; // ไอคอน 3D ชุด Obsidian
  const TpixDapp(this.key, this.url, this.iconAsset);
}

/// สิ่งที่เบราว์เซอร์ทำกับลิงก์ที่หน้าเว็บกด
sealed class BrowserNav {
  const BrowserNav();
}

/// โหลดในเบราว์เซอร์ต่อ
final class BrowserNavAllow extends BrowserNav {
  const BrowserNavAllow();
}

/// ส่งให้แอปอื่น / ตัวแอปเอง (tpixwallet: · wc: · ethereum: · mailto: · tel: …)
final class BrowserNavExternal extends BrowserNav {
  final Uri uri;

  /// เปิดแอปนั้นไม่ได้ → โหลดหน้านี้แทน (https เท่านั้น จาก intent:// S.browser_fallback_url)
  final Uri? fallback;
  const BrowserNavExternal(this.uri, {this.fallback});
}

/// ไม่ทำอะไร (javascript: · file: · content: · data: ที่เฟรมหลัก …)
final class BrowserNavBlock extends BrowserNav {
  const BrowserNavBlock();
}

class BrowserUrl {
  BrowserUrl._();

  static const homeUrl = 'https://tpix.online';

  /// เว็บทางการของ TPIX — ได้ป้าย "เว็บทางการ" และไม่มีคำเตือนตอนขอเชื่อมกระเป๋า
  static const _officialDomains = ['tpix.online'];

  static bool isOfficialHost(String host) {
    final h = host.toLowerCase();
    return _officialDomains.any((d) => h == d || h.endsWith('.$d'));
  }

  /// เว็บ https ของ TPIX (ไม่นับ http — ถูกดักกลางทางได้)
  static bool isOfficialUri(Uri? uri) => uri != null && uri.scheme == 'https' && isOfficialHost(uri.host);

  static const _ic = 'assets/obsidian/icons';

  static const dapps = <TpixDapp>[
    TpixDapp('trade', 'https://tpix.online/trade', '$_ic/ic_chart.webp'),
    TpixDapp('swap', 'https://tpix.online/swap', '$_ic/ic_swap.webp'),
    TpixDapp('tokenSale', 'https://tpix.online/token-sale', '$_ic/ic_coins.webp'),
    TpixDapp('launchpad', 'https://tpix.online/launchpad', '$_ic/ic_send.webp'),
    TpixDapp('bridge', 'https://tpix.online/bridge', '$_ic/ic_bridge.webp'),
    TpixDapp('masternode', 'https://tpix.online/masternode', '$_ic/ic_node.webp'),
    TpixDapp('aiTrade', 'https://tpix.online/ai-trade', '$_ic/ic_activity.webp'),
    TpixDapp('explorer', 'https://explorer.tpix.online', '$_ic/ic_network.webp'),
  ];

  /// สิ่งที่พิมพ์ในช่องที่อยู่ → URL ที่จะเปิด (ว่าง = null)
  /// มี scheme http(s) = ใช้ตามนั้น (http → https: แอปปิด cleartext) · หน้าตาเป็นโดเมน = https:// · อื่น ๆ = ค้นหา
  static Uri? fromInput(String input) {
    final text = input.trim();
    if (text.isEmpty) return null;
    final lower = text.toLowerCase();
    if (lower.startsWith('https://') || lower.startsWith('http://')) {
      final uri = Uri.tryParse(text);
      if (uri == null || uri.host.isEmpty) return _search(text);
      return uri.scheme == 'http' ? uri.replace(scheme: 'https') : uri;
    }
    final looksLikeHost = !text.contains(' ') &&
        RegExp(r'^[a-z0-9-]+(\.[a-z0-9-]+)+(:\d+)?(/.*)?$', caseSensitive: false).hasMatch(text);
    if (looksLikeHost) {
      final uri = Uri.tryParse('https://$text');
      if (uri != null && uri.host.isNotEmpty) return uri;
    }
    return _search(text);
  }

  static Uri _search(String q) => Uri.https('duckduckgo.com', '/', {'q': q});

  /// origin ของหน้า ("https://tpix.online") — ไม่ใช่ http(s) = null (ไม่ให้เชื่อมกระเป๋า)
  static String? originOf(Uri? uri) {
    if (uri == null || uri.host.isEmpty) return null;
    if (uri.scheme != 'https' && uri.scheme != 'http') return null;
    final port = uri.hasPort && uri.port != (uri.scheme == 'https' ? 443 : 80) ? ':${uri.port}' : '';
    return '${uri.scheme}://${uri.host.toLowerCase()}$port';
  }

  /// ลิงก์จาก/ไปเว็บภายนอก (http/https จากแอปอื่น หรือ tpixwallet://browser?url=…) → URL ที่เปิดได้
  /// รับเฉพาะ https (http อัปเป็น https) — ไม่รับ javascript:/file:/data: ที่ฝังมากับลิงก์
  static Uri? fromExternal(Uri link) {
    final scheme = link.scheme.toLowerCase();
    if (scheme == 'https' || scheme == 'http') {
      if (link.host.isEmpty) return null;
      return scheme == 'http' ? link.replace(scheme: 'https') : link;
    }
    if (scheme == 'tpixwallet' && (link.host == 'browser' || link.host == 'dapp')) {
      final raw = link.queryParameters['url'];
      if (raw != null) {
        final inner = Uri.tryParse(raw);
        return inner == null ? null : fromExternal(inner);
      }
      // tpixwallet://dapp/tpix.online/swap (แบบลิงก์ dapp ของกระเป๋าอื่น)
      final path = link.path.startsWith('/') ? link.path.substring(1) : link.path;
      if (path.isEmpty) return null;
      final inner = Uri.tryParse('https://$path${link.hasQuery ? '?${link.query}' : ''}');
      return inner == null || inner.host.isEmpty ? null : inner;
    }
    return null;
  }

  /// หน้าเว็บกดลิงก์ [uri] — โหลดต่อ / ส่งให้แอปอื่น / ไม่ทำอะไร
  static BrowserNav classify(Uri uri, {required bool isMainFrame}) {
    switch (uri.scheme.toLowerCase()) {
      case 'https':
      case 'http':
      case 'about':
      case 'blob':
        return const BrowserNavAllow();
      case 'data':
        // data: ที่เฟรมหลัก = หน้าปลอมที่ไม่มีโดเมนให้ตรวจ (ฟิชชิง) · ใน iframe ใช้ได้
        return isMainFrame ? const BrowserNavBlock() : const BrowserNavAllow();
      case 'javascript':
      case 'file':
      case 'content':
      case 'chrome':
      case 'about-blank':
        return const BrowserNavBlock();
      case 'intent':
        return _fromIntent(uri);
      default:
        // ลิงก์ที่หน้าเว็บกดเองใน iframe ห้ามเปิดแอปอื่น (โฆษณาเปิดแอปเองได้)
        if (!isMainFrame) return const BrowserNavBlock();
        return BrowserNavExternal(uri);
    }
  }

  /// intent://HOST/PATH#Intent;scheme=X;package=Y;S.browser_fallback_url=Z;end → X://HOST/PATH (+ ทางสำรอง https)
  static BrowserNav _fromIntent(Uri uri) {
    final raw = uri.toString();
    final hashAt = raw.indexOf('#Intent;');
    if (hashAt < 0) return const BrowserNavBlock();
    final body = raw.substring('intent:'.length, hashAt); // "//host/path?query"
    final params = <String, String>{};
    for (final part in raw.substring(hashAt + '#Intent;'.length).split(';')) {
      final eq = part.indexOf('=');
      if (eq > 0) params[part.substring(0, eq)] = part.substring(eq + 1);
    }
    Uri? fallback;
    final fb = params['S.browser_fallback_url'];
    if (fb != null) {
      final parsed = Uri.tryParse(Uri.decodeComponent(fb));
      if (parsed != null && parsed.scheme == 'https' && parsed.host.isNotEmpty) fallback = parsed;
    }
    final scheme = params['scheme'];
    if (scheme == null || scheme.isEmpty) {
      return fallback == null ? const BrowserNavBlock() : BrowserNavExternal(fallback, fallback: fallback);
    }
    final lower = scheme.toLowerCase();
    if (lower == 'javascript' || lower == 'file' || lower == 'content' || lower == 'data') {
      return const BrowserNavBlock();
    }
    final target = Uri.tryParse('$scheme:$body');
    if (target == null) return const BrowserNavBlock();
    if (lower == 'https' || lower == 'http') return BrowserNavExternal(target, fallback: fallback ?? target);
    return BrowserNavExternal(target, fallback: fallback);
  }
}
