import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/chain_config.dart';
import '../models/token_list.dart';
import 'token_list_service.dart';

/// เหรียญที่ยอมรับกันทั่วไปบนเชนอื่นที่ไม่ใช่ TPIX Chain (Ethereum, BSC, Polygon)
/// จากรายการมาตรฐานของ Uniswap (https://tokens.uniswap.org — คัดเลือกโดย Uniswap Labs)
///
/// - ใช้ในหน้าเพิ่มโทเค็น: ค้นหาด้วยชื่อ + ตัดสินว่า "ยอมรับแล้ว" + จับชื่อเลียนแบบ
/// - TPIX Chain ไม่ใช้รายการนี้ — ยังใช้รายการที่แอดมินอนุมัติ (TokenListService) เท่านั้น
/// - ทุกตัวผ่านตัวตรวจชุดเดียวกับ tokenlist.json ([TokenListService.parseEntryFor])
/// - แคชลงเครื่อง [ttl] — ออฟไลน์ก็ใช้ชุดเดิมได้ · ดึงไม่ได้ = คงชุดเดิม · ไม่มีเมธอดไหน throw
class PublicTokenListService {
  static const url = 'https://tokens.uniswap.org';

  /// รายการเปลี่ยนไม่บ่อย (ไฟล์ ~0.9 MB) — วันละครั้งพอ
  static const ttl = Duration(hours: 24);
  static const retryAfterFailure = Duration(minutes: 5);
  static const maxBodyBytes = 3 * 1024 * 1024;

  /// ต่อเชน — กันรายการใหญ่ผิดปกติ (วันนี้ Ethereum มากสุด ~490 ตัว)
  static const maxTokensPerChain = 1500;
  static const _prefsKey = 'tokenlist_public_v1';

  /// เชนที่ใช้รายการนี้ = ทุกเชนในแอปยกเว้น TPIX Chain
  static Set<int> get chainIds => {
        for (final c in ChainConfig.all)
          if (c.chainId != TokenListService.chainId) c.chainId,
      };

  @visibleForTesting
  static http.Client Function() clientFactory = http.Client.new;

  @visibleForTesting
  static DateTime Function() clock = DateTime.now;

  @visibleForTesting
  static Duration timeout = const Duration(seconds: 12);

  static Map<int, TokenList>? _byChain;
  static DateTime? _fetchedAt;
  static DateTime? _lastFailureAt;
  static bool _cacheLoaded = false;
  static Future<void>? _inflight;

  /// รายการของเชนนี้ที่มีในหน่วยความจำ (null = ยังไม่มี) — อ่านได้ทันที ไม่รอเน็ต
  static TokenList? forChain(int chainId) => _byChain?[chainId];

  /// ดึงรอบล่าสุดไม่สำเร็จ แต่ยังมีชุดเดิมให้ใช้
  static bool get isStale => _byChain != null && _lastFailureAt != null;

  /// แคชในเครื่องก่อน → เก่ากว่า [ttl] ค่อยดึงใหม่ · เรียกพร้อมกัน = ยิงเน็ตครั้งเดียว · ไม่ throw
  static Future<void> load({bool forceRefresh = false}) {
    final running = _inflight;
    if (running != null) return running;
    final future = _load(forceRefresh);
    _inflight = future;
    return future.whenComplete(() => _inflight = null);
  }

  static Future<void> _load(bool forceRefresh) async {
    try {
      if (!_cacheLoaded) {
        _cacheLoaded = true;
        await _loadFromCache();
      }
      final now = clock();
      if (!forceRefresh) {
        if (_isWithin(_fetchedAt, now, ttl)) return;
        if (_isWithin(_lastFailureAt, now, retryAfterFailure)) return;
      }
      final fetched = await _fetch();
      if (fetched != null) {
        _byChain = fetched;
        _fetchedAt = now;
        _lastFailureAt = null;
        await _saveToCache(fetched, now);
      } else {
        _lastFailureAt = now;
      }
    } catch (e) {
      debugPrint('PublicTokenListService.load: ${e.runtimeType}');
    }
  }

  static bool _isWithin(DateTime? at, DateTime now, Duration window) {
    if (at == null) return false;
    final age = now.difference(at);
    return !age.isNegative && age < window;
  }

  static Future<Map<int, TokenList>?> _fetch() async {
    final client = clientFactory();
    try {
      final bytes = await _readCapped(client).timeout(timeout);
      if (bytes == null) return null;
      return parse(utf8.decode(bytes));
    } catch (e) {
      debugPrint('PublicTokenListService.fetch: ${e.runtimeType}');
      return null;
    } finally {
      client.close();
    }
  }

  static Future<List<int>?> _readCapped(http.Client client) async {
    final req = http.Request('GET', Uri.parse(url))
      ..headers.addAll(const {
        'Accept': 'application/json',
        'User-Agent': 'TPIX-Wallet (Flutter)',
      });
    final res = await client.send(req);
    if (res.statusCode != 200) return null;
    final declared = res.contentLength;
    if (declared != null && declared > maxBodyBytes) return null;
    final bytes = <int>[];
    await for (final chunk in res.stream) {
      bytes.addAll(chunk);
      if (bytes.length > maxBodyBytes) return null;
    }
    return bytes;
  }

  /// แปลง body → รายการแยกตามเชน (เฉพาะ [chainIds]) · โครงสร้างผิด = null, ตัวที่ผิดรูป = ข้าม
  @visibleForTesting
  static Map<int, TokenList>? parse(String body) {
    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      return null;
    }
    return fromJson(decoded);
  }

  static Map<int, TokenList>? fromJson(Object? decoded) {
    if (decoded is! Map) return null;
    final rawTokens = decoded['tokens'];
    if (rawTokens is! List) return null;
    final chains = chainIds;
    final perChain = <int, List<TokenListEntry>>{for (final id in chains) id: []};
    final seen = <String>{};
    for (final raw in rawTokens) {
      final entry = TokenListService.parseEntryFor(raw, chains);
      if (entry == null) continue;
      final bucket = perChain[entry.chainId]!;
      if (bucket.length >= maxTokensPerChain) continue;
      if (!seen.add('${entry.chainId}:${entry.key}')) continue; // ที่อยู่ซ้ำในเชนเดียว → ตัวแรกชนะ
      bucket.add(entry);
    }
    final name = TokenListService.cleanText(decoded['name'], 100) ?? 'Public Token List';
    return {
      for (final e in perChain.entries) e.key: TokenList(name: name, tokens: e.value),
    };
  }

  // ── แคชในเครื่อง (เก็บเฉพาะเชนที่ใช้ — เล็กกว่าไฟล์ต้นทางมาก) ──

  static Future<void> _loadFromCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw == null) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final at = decoded['fetchedAt'];
      // ข้อมูลในเครื่องแก้ได้ → ผ่านตัวตรวจชุดเดียวกับข้อมูลจากเน็ต
      final lists = fromJson(decoded['list']);
      if (lists == null || at is! int) return;
      _byChain ??= lists;
      _fetchedAt ??= DateTime.fromMillisecondsSinceEpoch(at);
    } catch (e) {
      debugPrint('PublicTokenListService.cache: ${e.runtimeType}');
    }
  }

  static Future<void> _saveToCache(Map<int, TokenList> lists, DateTime at) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _prefsKey,
        jsonEncode({
          'fetchedAt': at.millisecondsSinceEpoch,
          'list': {
            'name': lists.values.firstOrNull?.name ?? 'Public Token List',
            'tokens': [
              for (final l in lists.values)
                for (final t in l.tokens) t.toJson(),
            ],
          },
        }),
      );
    } catch (e) {
      debugPrint('PublicTokenListService.saveCache: ${e.runtimeType}');
    }
  }

  @visibleForTesting
  static void resetForTest() {
    _byChain = null;
    _fetchedAt = null;
    _lastFailureAt = null;
    _cacheLoaded = false;
    _inflight = null;
    clientFactory = http.Client.new;
    clock = DateTime.now;
    timeout = const Duration(seconds: 12);
  }

  /// ใส่รายการตรงๆ (เทสต์วิดเจ็ต — ไม่แตะเน็ต/ดิสก์)
  @visibleForTesting
  static void setForTest(Map<int, TokenList>? lists) {
    _byChain = lists;
    _fetchedAt = lists == null ? null : clock();
    _cacheLoaded = true;
  }
}
