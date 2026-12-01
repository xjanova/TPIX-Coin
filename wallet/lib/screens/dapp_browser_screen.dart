// TPIX Wallet — เบราว์เซอร์ dApp ในแอป (ทำมาเพื่อเว็บของ TPIX: tpix.online และโดเมนย่อย)
//
// ทุกหน้ามี window.ethereum ของกระเป๋านี้ (EIP-1193 + EIP-6963) ตั้งแต่ก่อนสคริปต์ของเว็บรัน
// ความปลอดภัย:
//   - ตัวตนของเว็บ = origin ของเฟรมหลักที่ WebView บอก (WebMessageListener) ไม่ใช่สิ่งที่เว็บอ้าง
//   - iframe (โฆษณา / เว็บอื่นที่ฝังมา) คุยกับกระเป๋าไม่ได้เลย · หน้า http (ไม่เข้ารหัส) ไม่มีกระเป๋า
//   - เว็บเห็นที่อยู่ได้หลังผู้ใช้กด "เชื่อมต่อ" เท่านั้น (ต่อเว็บ + ต่อกระเป๋า) ถอนได้จากเมนู
//   - เซ็น/ส่งธุรกรรม = การ์ดเดียวกับ WalletConnect (อ่าน calldata · คำเตือน · ติ๊กตรวจแล้ว · PIN)
//   - ปิดการ์ดโดยไม่ตอบ / ออกจากเว็บ = ปฏิเสธคำขอที่ค้าง
//
// Developed by Xman Studio

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tpix_wallet/core/locale_provider.dart';
import 'package:tpix_wallet/models/chain_config.dart';
import 'package:tpix_wallet/providers/wallet_provider.dart';
import 'package:tpix_wallet/screens/dapp_connect_screen.dart';
import 'package:tpix_wallet/services/dapp_browser/browser_favorites.dart';
import 'package:tpix_wallet/services/dapp_browser/browser_permissions.dart';
import 'package:tpix_wallet/services/dapp_browser/browser_url.dart';
import 'package:tpix_wallet/services/dapp_browser/dapp_bridge.dart';
import 'package:tpix_wallet/services/dapp_browser/default_browser.dart';
import 'package:tpix_wallet/services/dapp_browser/provider_script.dart';
import 'package:tpix_wallet/services/evm_request_executor.dart';
import 'package:tpix_wallet/services/walletconnect_service.dart';
import 'package:tpix_wallet/widgets/obsidian/browser_glyph.dart';
import 'package:tpix_wallet/widgets/obsidian/obsidian.dart';
import 'package:tpix_wallet/widgets/obsidian/obsidian_list_group.dart';
import 'package:url_launcher/url_launcher.dart';

class DappBrowserScreen extends StatefulWidget {
  /// หน้าที่เปิดทันที (ลิงก์จากแอปอื่น / ทางลัด) — null = หน้าแรกของเบราว์เซอร์
  final Uri? initialUrl;

  const DappBrowserScreen({super.key, this.initialUrl});

  /// มีเบราว์เซอร์เปิดอยู่ไหม (ลิงก์ใหม่ = เปิดในหน้าเดิม ไม่ซ้อนหน้า)
  static bool get isOpen => _DappBrowserScreenState._live.isNotEmpty;

  /// เปิด [url] ในเบราว์เซอร์ที่เปิดอยู่ — false = ไม่มีหน้าเปิดอยู่
  static bool openInExisting(Uri url) {
    final live = _DappBrowserScreenState._live;
    if (live.isEmpty) return false;
    live.last._load(url);
    return true;
  }

  @override
  State<DappBrowserScreen> createState() => _DappBrowserScreenState();
}

class _DappBrowserScreenState extends State<DappBrowserScreen> with WidgetsBindingObserver {
  static final List<_DappBrowserScreenState> _live = [];

  static const _recentKey = 'dapp_browser_recent_v1';
  static const _maxRecent = 8;

  /// ข้อความจากหน้าเว็บใหญ่เกินนี้ = ทิ้ง (กันเว็บยัดข้อมูลมหาศาลเข้าแอป)
  static const _maxMessageBytes = 512 * 1024;

  late final WalletProvider _wallet;
  late final WalletConnectService _wc;
  late final DappBridge _bridge;

  InAppWebViewController? _web;
  Uri? _pendingLoad;

  /// เครื่องรองรับสะพานคุยกับกระเป๋าไหม (Android System WebView เก่ามากไม่มี WebMessageListener)
  bool _bridgeSupported = true;

  /// หน้าแรกของเบราว์เซอร์บังหน้าเว็บอยู่
  bool _showHome = true;

  Uri? _url;
  String _title = '';
  double _progress = 0;
  bool _canBack = false;
  bool _canForward = false;

  /// origin ที่ลงทะเบียนกับคิวคำขอ (เฟรมหลักของหน้าที่เปิดอยู่ · https เท่านั้น)
  String? _origin;

  /// ช่องทางส่งข้อความกลับหน้าเว็บของเฟรมหลักปัจจุบัน (ได้จาก handshake ของสคริปต์)
  PlatformJavaScriptReplyProxy? _proxy;
  String? _proxyOrigin;

  Route<void>? _cardRoute;

  final TextEditingController _address = TextEditingController();
  final FocusNode _addressFocus = FocusNode();
  bool _editing = false;

  List<String> _recent = const [];
  bool? _isDefault;

  @override
  void initState() {
    super.initState();
    _live.add(this);
    WidgetsBinding.instance.addObserver(this);
    _wallet = context.read<WalletProvider>();
    _wc = context.read<WalletConnectService>();
    _bridge = DappBridge(
      wallet: _wallet,
      wc: _wc,
      permissions: BrowserPermissions.instance,
      askConnect: _askConnect,
      showRequest: _showRequestCard,
    )..onEvent = _postEvent;
    _wallet.addListener(_onWalletChanged);
    _addressFocus.addListener(() {
      if (!_addressFocus.hasFocus && _editing && mounted) setState(() => _editing = false);
    });
    unawaited(BrowserPermissions.instance.load());
    BrowserFavorites.instance.addListener(_onFavoritesChanged);
    unawaited(BrowserFavorites.instance.load());
    unawaited(_loadRecent());
    unawaited(_checkDefault());
    final first = widget.initialUrl;
    if (first != null) {
      _showHome = false;
      _pendingLoad = first;
    }
  }

  @override
  void dispose() {
    _live.remove(this);
    WidgetsBinding.instance.removeObserver(this);
    _wallet.removeListener(_onWalletChanged);
    BrowserFavorites.instance.removeListener(_onFavoritesChanged);
    final origin = _origin;
    if (origin != null) _wc.unregisterLocalSession(origin);
    _address.dispose();
    _addressFocus.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // กลับมาจากกล่อง "ตั้งเป็นเบราว์เซอร์หลัก" ของระบบ → อ่านสถานะใหม่
    if (state == AppLifecycleState.resumed) unawaited(_checkDefault());
  }

  Future<void> _checkDefault() async {
    if (!DefaultBrowser.supported) return;
    final value = await DefaultBrowser.isDefault();
    if (mounted && value != _isDefault) setState(() => _isDefault = value);
  }

  // ════════════════════════════════════════════════════════════
  //  สะพานกับหน้าเว็บ
  // ════════════════════════════════════════════════════════════

  Future<void> _onWebViewCreated(InAppWebViewController controller) async {
    _web = controller;
    var supported = true;
    if (defaultTargetPlatform == TargetPlatform.android) {
      try {
        supported = await WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER);
      } catch (_) {
        supported = false;
      }
    }
    if (supported) {
      try {
        await controller.addWebMessageListener(WebMessageListener(
          jsObjectName: bridgeName,
          // ทุก origin ได้วัตถุสะพาน แต่แอปตอบเฉพาะเฟรมหลักที่เป็น https (ดู _onMessage)
          allowedOriginRules: {'*'},
          onPostMessage: _onMessage,
        ));
      } catch (e) {
        debugPrint('[Browser] bridge unavailable: ${e.runtimeType}');
        supported = false;
      }
    }
    if (!mounted) return;
    if (!supported) setState(() => _bridgeSupported = false);
    final pending = _pendingLoad;
    _pendingLoad = null;
    if (pending != null) _load(pending);
  }

  void _onMessage(WebMessage? message, WebUri? sourceOrigin, bool isMainFrame, PlatformJavaScriptReplyProxy proxy) {
    // iframe ไม่ได้คำตอบใด ๆ — โฆษณา/เว็บที่ฝังมาใช้กระเป๋าในนามของหน้าหลักไม่ได้
    if (!isMainFrame) return;
    final origin = BrowserUrl.originOf(sourceOrigin == null ? null : Uri.tryParse(sourceOrigin.toString()));
    if (origin == null || !origin.startsWith('https://')) return;
    final raw = message?.data;
    if (raw is! String || raw.length > _maxMessageBytes) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    switch (decoded['type']) {
      case 'hello':
        // session ผูกกับ URL ที่ WebView โหลดอยู่ (onLoadStart) — ข้อความจากหน้าเว็บเปลี่ยน session ไม่ได้
        if (origin != _origin) return;
        _proxy = proxy;
        _proxyOrigin = origin;
        _send(proxy, {'type': 'state', 'data': _bridge.stateFor(origin)});
      case 'request':
        final id = decoded['id'];
        final method = decoded['method'];
        if (id is! num || method is! String) return;
        unawaited(_answer(proxy, origin, id, method, decoded['params']));
    }
  }

  Future<void> _answer(PlatformJavaScriptReplyProxy proxy, String origin, num id, String method, Object? params) async {
    Map<String, Object?> reply;
    // ข้อความจากหน้าเก่าที่กำลังถูกแทนที่ (เปลี่ยนเว็บ) — ไม่ทำอะไรให้
    if (origin != _origin) {
      reply = _error(id, const EvmRequestError(4100, 'This page is no longer active'));
    } else {
      try {
        final result = await _bridge.handle(origin, method, params);
        reply = {'type': 'response', 'id': id, 'result': result};
      } on EvmRequestError catch (e) {
        reply = _error(id, e);
      } catch (e) {
        debugPrint('[Browser] $method failed: ${e.runtimeType}');
        reply = _error(id, const EvmRequestError(-32603, 'Internal error'));
      }
    }
    _send(proxy, reply);
  }

  static Map<String, Object?> _error(num id, EvmRequestError e) => {
        'type': 'response',
        'id': id,
        'error': {'code': e.code, 'message': e.message},
      };

  void _send(PlatformJavaScriptReplyProxy proxy, Map<String, Object?> msg) {
    try {
      unawaited(proxy.postMessage(WebMessage(data: jsonEncode(msg))).catchError((_) {}));
    } catch (_) {
      // หน้าเว็บนั้นปิดไปแล้ว — ไม่มีใครรอคำตอบ
    }
  }

  void _postEvent(String event, Object? data) {
    final proxy = _proxy;
    if (proxy == null || _proxyOrigin != _origin) return;
    _send(proxy, {'type': 'event', 'event': event, 'data': data});
  }

  /// หน้าหลักเปลี่ยน origin → คำขอที่ค้างของเว็บเดิมถูกปฏิเสธ · ลงทะเบียนเว็บใหม่
  void _ensureSession(String? origin) {
    final next = origin != null && origin.startsWith('https://') ? origin : null;
    if (next == _origin) return;
    final old = _origin;
    if (old != null) _wc.unregisterLocalSession(old);
    _origin = next;
    if (next != _proxyOrigin) _proxy = null;
    if (next != null) {
      _wc.registerLocalSession(WcLocalSession(
        origin: next,
        title: _title,
        accounts: () => _bridge.accountsFor(next),
      ));
    }
  }

  void _onWalletChanged() {
    final origin = _origin;
    if (origin != null) _bridge.syncAccounts(origin);
  }

  // ════════════════════════════════════════════════════════════
  //  การนำทาง
  // ════════════════════════════════════════════════════════════

  void _load(Uri url) {
    final web = _web;
    if (mounted) {
      setState(() {
        _showHome = false;
        _editing = false;
      });
    }
    _addressFocus.unfocus();
    if (web == null) {
      _pendingLoad = url;
      return;
    }
    unawaited(web.loadUrl(urlRequest: URLRequest(url: WebUri.uri(url))));
  }

  void _onUrlChanged(WebUri? url) {
    final uri = url == null ? null : Uri.tryParse(url.toString());
    if (uri == null || uri.scheme == 'about') return;
    _ensureSession(BrowserUrl.originOf(uri));
    if (!mounted) return;
    setState(() => _url = uri);
  }

  Future<void> _refreshNav() async {
    final web = _web;
    if (web == null) return;
    final back = await web.canGoBack();
    final forward = await web.canGoForward();
    if (mounted && (back != _canBack || forward != _canForward)) {
      setState(() {
        _canBack = back;
        _canForward = forward;
      });
    }
  }

  Future<NavigationActionPolicy> _shouldOverride(InAppWebViewController c, NavigationAction action) async {
    final raw = action.request.url;
    if (raw == null) return NavigationActionPolicy.ALLOW;
    final uri = Uri.tryParse(raw.toString());
    if (uri == null) return NavigationActionPolicy.CANCEL;
    switch (BrowserUrl.classify(uri, isMainFrame: action.isForMainFrame)) {
      case BrowserNavAllow():
        return NavigationActionPolicy.ALLOW;
      case BrowserNavBlock():
        return NavigationActionPolicy.CANCEL;
      case BrowserNavExternal(:final uri, :final fallback):
        // เปิดแอปอื่นได้เฉพาะตอนผู้ใช้แตะเอง — หน้าเว็บสั่งเปิดแอปเองเงียบ ๆ ไม่ได้
        if (action.hasGesture == false) {
          if (fallback != null) _load(fallback);
          return NavigationActionPolicy.CANCEL;
        }
        unawaited(_openExternal(uri, fallback));
        return NavigationActionPolicy.CANCEL;
    }
  }

  Future<void> _openExternal(Uri uri, Uri? fallback) async {
    if (uri.scheme == 'https' || uri.scheme == 'http') {
      _load(uri);
      return;
    }
    var opened = false;
    try {
      opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      opened = false;
    }
    if (!opened && fallback != null) _load(fallback);
  }

  Future<void> _onLoadStop(InAppWebViewController c, WebUri? url) async {
    unawaited(_refreshNav());
    final uri = url == null ? null : Uri.tryParse(url.toString());
    if (uri != null && uri.scheme == 'https') unawaited(_remember(uri));
  }

  // ════════════════════════════════════════════════════════════
  //  ประวัติล่าสุด (เก็บแค่ origin + path ไม่เก็บ query — อาจมีโทเค็น)
  // ════════════════════════════════════════════════════════════

  Future<void> _loadRecent() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = prefs.getStringList(_recentKey) ?? const [];
      if (mounted) setState(() => _recent = list);
    } catch (_) {}
  }

  Future<void> _remember(Uri uri) async {
    final clean = uri.replace(query: '', fragment: '').toString().replaceAll(RegExp(r'[?#]+$'), '');
    final next = [clean, ..._recent.where((r) => r != clean)].take(_maxRecent).toList();
    if (listEquals(next, _recent)) return;
    if (mounted) setState(() => _recent = next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_recentKey, next);
    } catch (_) {}
  }

  // ════════════════════════════════════════════════════════════
  //  เว็บโปรด
  // ════════════════════════════════════════════════════════════

  void _onFavoritesChanged() {
    if (mounted) setState(() {});
  }

  bool _favBusy = false;

  /// ดาวบนแถบบน: ยังไม่บันทึก = บันทึก · บันทึกแล้ว = เอาออก (มี "เลิกทำ")
  Future<void> _toggleFavorite(LocaleProvider l) async {
    final url = _url;
    if (_favBusy || _showHome || url == null) return;
    _favBusy = true;
    try {
      final favs = BrowserFavorites.instance;
      if (favs.contains(url)) {
        final key = BrowserFavorites.normalize(url)!;
        final index = favs.items.indexWhere((f) => f.url == key);
        if (index >= 0) await _removeFavorite(l, favs.items[index], index);
      } else {
        final ok = await favs.add(url, _title.isNotEmpty ? _title : url.host);
        if (!mounted) return;
        _toast(ok
            ? l.t('obs.browser.favAdded')
            : url.scheme != 'https'
                ? l.t('obs.browser.favHttpsOnly')
                : l.t('obs.browser.favFull'));
      }
    } finally {
      _favBusy = false;
    }
  }

  Future<void> _removeFavorite(LocaleProvider l, BrowserFavorite fav, int index) async {
    await BrowserFavorites.instance.remove(fav.url);
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(l.t('obs.browser.favRemoved')),
        duration: const Duration(seconds: 4),
        action: SnackBarAction(
          label: l.t('obs.browser.undo'),
          onPressed: () => unawaited(BrowserFavorites.instance.restore(fav, index)),
        ),
      ));
  }

  /// กลับหน้ากระเป๋า — ปิดเบราว์เซอร์และหน้าที่ซ้อนอยู่ทั้งหมดจนถึงหน้าหลัก
  void _backToWallet() {
    if (!mounted) return;
    Navigator.of(context).popUntil((route) => route.isFirst);
  }

  Future<void> _clearRecent() async {
    setState(() => _recent = const []);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_recentKey);
    } catch (_) {}
  }

  // ════════════════════════════════════════════════════════════
  //  แผ่นขอเชื่อมต่อ / การ์ดคำขอ
  // ════════════════════════════════════════════════════════════

  Future<bool> _askConnect(String origin) async {
    if (!mounted || origin != _origin) return false;
    final ok = await showObsidianSheet<bool>(
      context,
      builder: (ctx) => _ConnectSheet(origin: origin, wallet: _wallet),
    );
    // ระหว่างแผ่นเปิด หน้าเว็บเปลี่ยนไปแล้ว = ไม่อนุญาตเว็บใหม่โดยไม่รู้ตัว
    return ok == true && mounted && origin == _origin;
  }

  void _showRequestCard() {
    if (!mounted) return;
    if (_cardRoute?.isActive ?? false) return;
    // การ์ด WalletConnect ที่เปิดทับเบราว์เซอร์อยู่จะแสดงคำขอนี้ต่อจากคิวเอง
    // แต่ถ้าการ์ดนั้นค้างอยู่ "ใต้" เบราว์เซอร์ (เบราว์เซอร์อยู่บนสุด) ต้องเปิดการ์ดใหม่ ไม่งั้นคำขอค้างโดยไม่มีใครเห็น
    final onTop = ModalRoute.of(context)?.isCurrent ?? true;
    if (DAppConnectScreen.isOpen && !onTop) return;
    final route = MaterialPageRoute<void>(builder: (_) => const DAppConnectScreen(closeWhenAnswered: true));
    _cardRoute = route;
    final origin = _origin;
    unawaited(Navigator.of(context).push(route).then((_) {
      // ปิดการ์ดโดยไม่ตอบ = ปฏิเสธคำขอที่ค้างของเว็บนี้ (หน้าเว็บไม่ต้องรอตลอดกาล)
      if (origin != null) _wc.cancelLocalRequests(WalletConnectService.localTopicFor(origin));
    }));
  }

  // ════════════════════════════════════════════════════════════
  //  UI
  // ════════════════════════════════════════════════════════════

  Future<void> _onBack() async {
    if (_editing) {
      _addressFocus.unfocus();
      return;
    }
    final web = _web;
    if (!_showHome && web != null && await web.canGoBack()) {
      await web.goBack();
      return;
    }
    if (!_showHome) {
      setState(() => _showHome = true);
      return;
    }
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.watch<LocaleProvider>();
    final pad = MediaQuery.paddingOf(context);
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_onBack());
      },
      child: Scaffold(
        backgroundColor: ObsidianColors.ground,
        resizeToAvoidBottomInset: true,
        body: Column(
          children: [
            SizedBox(height: pad.top),
            _topBar(l),
            SizedBox(
              height: 2,
              child: _progress > 0 && _progress < 1 && !_showHome
                  ? LinearProgressIndicator(
                      value: _progress,
                      backgroundColor: Colors.transparent,
                      valueColor: const AlwaysStoppedAnimation(ObsidianColors.cyan),
                    )
                  : null,
            ),
            Expanded(
              child: Stack(
                children: [
                  Positioned.fill(child: _webView()),
                  if (_showHome) Positioned.fill(child: _home(l)),
                ],
              ),
            ),
            _bottomBar(l, pad.bottom),
          ],
        ),
      ),
    );
  }

  Widget _webView() {
    return InAppWebView(
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        domStorageEnabled: true,
        useShouldOverrideUrlLoading: true,
        useOnDownloadStart: true,
        applicationNameForUserAgent: 'TPIXWallet',
        // ปิดช่องทางอ่านไฟล์ในเครื่อง / หน้าต่างเด้ง / เนื้อหา http ปนใน https
        allowFileAccess: false,
        allowContentAccess: false,
        allowFileAccessFromFileURLs: false,
        allowUniversalAccessFromFileURLs: false,
        javaScriptCanOpenWindowsAutomatically: false,
        supportMultipleWindows: false,
        mixedContentMode: MixedContentMode.MIXED_CONTENT_NEVER_ALLOW,
        safeBrowsingEnabled: true,
        isFraudulentWebsiteWarningEnabled: true,
        geolocationEnabled: false,
        mediaPlaybackRequiresUserGesture: true,
        allowsBackForwardNavigationGestures: true,
        isInspectable: kDebugMode,
        transparentBackground: false,
      ),
      initialUserScripts: UnmodifiableListView([
        UserScript(
          source: providerScript(version: '1'),
          injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
          forMainFrameOnly: true,
        ),
      ]),
      onWebViewCreated: (c) => unawaited(_onWebViewCreated(c)),
      shouldOverrideUrlLoading: _shouldOverride,
      onLoadStart: (c, url) => _onUrlChanged(url),
      onUpdateVisitedHistory: (c, url, _) {
        _onUrlChanged(url);
        unawaited(_refreshNav());
      },
      onLoadStop: _onLoadStop,
      onTitleChanged: (c, title) {
        if (mounted) setState(() => _title = title ?? '');
      },
      onProgressChanged: (c, p) {
        if (mounted) setState(() => _progress = p / 100);
      },
      // กล้อง / ไมค์ / ตำแหน่ง — เว็บในกระเป๋าไม่ได้สิทธิ์เหล่านี้
      onPermissionRequest: (c, request) async =>
          PermissionResponse(resources: request.resources, action: PermissionResponseAction.DENY),
      onGeolocationPermissionsShowPrompt: (c, origin) async =>
          GeolocationPermissionShowPromptResponse(origin: origin, allow: false, retain: false),
      onDownloadStartRequest: (c, request) {
        final uri = Uri.tryParse(request.url.toString());
        if (uri != null && uri.scheme == 'https') unawaited(_openElsewhere(uri));
      },
    );
  }

  // ── แถบบน: ปิด · ช่องที่อยู่ · โหลดใหม่ ──

  Widget _topBar(LocaleProvider l) {
    final st = ObsidianStyle.of(context);
    final url = _url;
    final official = !_showHome && BrowserUrl.isOfficialUri(url);
    final insecure = !_showHome && url != null && url.scheme != 'https';
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      child: Row(
        children: [
          _walletButton(l),
          const SizedBox(width: 8),
          Expanded(
            child: GestureDetector(
              onTap: _startEditing,
              child: Container(
                height: 44,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  color: ObsidianColors.surface,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: _editing
                        ? ObsidianColors.cyan.withValues(alpha: 0.7)
                        : official
                            ? ObsidianColors.success.withValues(alpha: 0.45)
                            : const Color(0x1FFFFFFF),
                  ),
                ),
                child: _editing
                    ? TextField(
                        controller: _address,
                        focusNode: _addressFocus,
                        autofocus: true,
                        keyboardType: TextInputType.url,
                        textInputAction: TextInputAction.go,
                        autocorrect: false,
                        enableSuggestions: false,
                        style: st.ui(fontSize: 14.5, color: ObsidianColors.text),
                        cursorColor: ObsidianColors.cyan,
                        decoration: InputDecoration(
                          isDense: true,
                          border: InputBorder.none,
                          hintText: l.t('obs.browser.searchHint'),
                          hintStyle: st.ui(fontSize: 14.5, color: ObsidianColors.textMuted),
                        ),
                        onSubmitted: (text) {
                          final target = BrowserUrl.fromInput(text);
                          if (target != null) _load(target);
                        },
                      )
                    : Row(
                        children: [
                          Icon(
                            insecure
                                ? Icons.no_encryption_gmailerrorred_rounded
                                : official
                                    ? Icons.verified_rounded
                                    : (_showHome ? Icons.search_rounded : Icons.lock_rounded),
                            size: 18,
                            color: insecure
                                ? ObsidianColors.danger
                                : official
                                    ? ObsidianColors.successSoft
                                    : ObsidianColors.textMuted,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _showHome || url == null ? l.t('obs.browser.searchHint') : url.host,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: st.ui(
                                fontSize: 14.5,
                                color: _showHome || url == null ? ObsidianColors.textMuted : ObsidianColors.text,
                              ),
                            ),
                          ),
                          if (official) ...[
                            const SizedBox(width: 6),
                            ObsidianBadge(l.t('obs.browser.official')),
                          ],
                        ],
                      ),
              ),
            ),
          ),
          const SizedBox(width: 4),
          _iconButton(
            BrowserFavorites.instance.contains(url) && !_showHome ? Icons.star_rounded : Icons.star_outline_rounded,
            BrowserFavorites.instance.contains(url) && !_showHome
                ? l.t('obs.browser.favRemove')
                : l.t('obs.browser.favAdd'),
            _showHome || url == null ? null : () => unawaited(_toggleFavorite(l)),
            color: BrowserFavorites.instance.contains(url) && !_showHome ? ObsidianColors.warning : null,
          ),
          _iconButton(
            Icons.refresh_rounded,
            l.t('obs.browser.reload'),
            _showHome ? null : () => unawaited(_web?.reload()),
          ),
        ],
      ),
    );
  }

  void _startEditing() {
    _address.text = _showHome ? '' : (_url?.toString() ?? '');
    _address.selection = TextSelection(baseOffset: 0, extentOffset: _address.text.length);
    setState(() => _editing = true);
  }

  /// ปุ่ม "กลับกระเป๋า" มุมซ้ายบน — เห็นชัดกว่ากากบาท ใช้แทนการปิดเบราว์เซอร์
  Widget _walletButton(LocaleProvider l) {
    final st = ObsidianStyle.of(context);
    return ObsidianPressable(
      onTap: _backToWallet,
      semanticLabel: l.t('obs.browser.backToWallet'),
      child: Container(
        height: 44,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: ObsidianColors.violet.withValues(alpha: 0.16),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: ObsidianColors.violet.withValues(alpha: 0.45)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon3D(ObsidianIcons.wallet, size: 24),
            const SizedBox(width: 6),
            Text(
              l.t('nav.wallet'),
              style: st.ui(fontSize: 13, fontWeight: FontWeight.w600, color: ObsidianColors.text),
            ),
          ],
        ),
      ),
    );
  }

  Widget _iconButton(IconData icon, String label, VoidCallback? onTap, {Color? color}) {
    return Semantics(
      button: true,
      label: label,
      child: ObsidianPressable(
        onTap: onTap,
        semanticLabel: label,
        child: SizedBox.square(
          dimension: 44,
          child: Icon(
            icon,
            size: 24,
            color: onTap == null ? ObsidianColors.textMuted.withValues(alpha: 0.4) : (color ?? ObsidianColors.chrome),
          ),
        ),
      ),
    );
  }

  // ── แถบล่าง: ย้อน · ไปต่อ · หน้าแรก · เชน · เมนู ──

  Widget _bottomBar(LocaleProvider l, double bottomPad) {
    final st = ObsidianStyle.of(context);
    final chain = ChainConfig.byId(_bridge.chainId);
    return Container(
      padding: EdgeInsets.fromLTRB(8, 6, 8, math.max(8.0, bottomPad)),
      decoration: const BoxDecoration(
        color: ObsidianColors.card,
        border: Border(top: BorderSide(color: Color(0x14FFFFFF))),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceAround,
        children: [
          _iconButton(Icons.arrow_back_ios_new_rounded, l.t('obs.browser.back'),
              !_showHome && _canBack ? () => unawaited(_web?.goBack()) : null),
          _iconButton(Icons.arrow_forward_ios_rounded, l.t('obs.browser.forward'),
              !_showHome && _canForward ? () => unawaited(_web?.goForward()) : null),
          ObsidianPressable(
            onTap: () => setState(() => _showHome = true),
            semanticLabel: l.t('obs.browser.home'),
            child: const Padding(
              padding: EdgeInsets.all(4),
              child: BrowserGlyph(size: 36),
            ),
          ),
          ObsidianPressable(
            onTap: () => _pickChain(l),
            semanticLabel: l.t('obs.browser.chain'),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: chain.color.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: chain.color.withValues(alpha: 0.45)),
              ),
              child: Text(
                chain.shortName,
                style: st.ui(fontSize: 12.5, fontWeight: FontWeight.w600, color: ObsidianColors.text),
              ),
            ),
          ),
          _iconButton(Icons.more_horiz_rounded, l.t('obs.browser.menu'), () => _openMenu(l)),
        ],
      ),
    );
  }

  Future<void> _pickChain(LocaleProvider l) async {
    final picked = await showObsidianSheet<int>(
      context,
      title: l.t('obs.browser.chain'),
      builder: (ctx) => ObsidianListGroup(children: [
        for (final c in ChainConfig.all)
          ObsidianListRow(
            leading: Container(
              width: 12,
              height: 12,
              margin: const EdgeInsets.all(10),
              decoration: BoxDecoration(color: c.color, shape: BoxShape.circle),
            ),
            title: c.name,
            value: c.chainId == _bridge.chainId ? '✓' : null,
            chevron: false,
            onTap: () => Navigator.of(ctx).pop(c.chainId),
          ),
      ]),
    );
    if (picked == null || !mounted) return;
    _bridge.setChain(picked);
    setState(() {});
  }

  Future<void> _openMenu(LocaleProvider l) async {
    final origin = _origin;
    final connected = origin != null && _bridge.accountsFor(origin).isNotEmpty;
    final url = _showHome ? null : _url;
    final action = await showObsidianSheet<String>(
      context,
      title: l.t('obs.browser.menu'),
      builder: (ctx) => ObsidianListGroup(children: [
        if (DefaultBrowser.supported)
          ObsidianListRow(
            leading: const BrowserGlyph(size: 32),
            title: l.t('obs.browser.setDefault'),
            trailing: _isDefault == true ? ObsidianBadge(l.t('obs.browser.inUse')) : null,
            chevron: _isDefault != true,
            onTap: _isDefault == true ? null : () => Navigator.of(ctx).pop('default'),
          ),
        if (connected)
          ObsidianListRow(
            icon: ObsidianIcons.link,
            title: l.t('obs.browser.disconnect'),
            value: Uri.tryParse(origin)?.host,
            chevron: false,
            onTap: () => Navigator.of(ctx).pop('disconnect'),
          ),
        ObsidianListRow(
          icon: ObsidianIcons.shield,
          title: l.t('obs.browser.sites'),
          value: '${BrowserPermissions.instance.origins.length}',
          onTap: () => Navigator.of(ctx).pop('sites'),
        ),
        if (url != null)
          ObsidianListRow(
            icon: ObsidianIcons.copy,
            title: l.t('obs.browser.copyLink'),
            chevron: false,
            onTap: () => Navigator.of(ctx).pop('copy'),
          ),
        if (url != null)
          ObsidianListRow(
            icon: ObsidianIcons.share,
            title: l.t('obs.browser.openOther'),
            chevron: false,
            onTap: () => Navigator.of(ctx).pop('other'),
          ),
        if (_recent.isNotEmpty)
          ObsidianListRow(
            icon: ObsidianIcons.trash,
            title: l.t('obs.browser.clearRecent'),
            chevron: false,
            onTap: () => Navigator.of(ctx).pop('clear'),
          ),
      ]),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'default':
        await _requestDefault(l);
      case 'disconnect':
        if (origin != null) await _bridge.disconnect(origin);
        _toast(l.t('obs.browser.disconnected'));
      case 'sites':
        await _openSites(l);
      case 'copy':
        await Clipboard.setData(ClipboardData(text: url.toString()));
        _toast(l.t('home.copied'));
      case 'other':
        if (url != null) await _openElsewhere(url);
      case 'clear':
        await _clearRecent();
    }
  }

  Future<void> _requestDefault(LocaleProvider l) async {
    final ok = await DefaultBrowser.request();
    if (!ok && mounted) _toast(l.t('obs.browser.defaultFailed'));
  }

  Future<void> _openElsewhere(Uri url) async {
    final ok = await DefaultBrowser.openInOtherBrowser(url);
    if (!ok) {
      try {
        await launchUrl(url, mode: LaunchMode.externalApplication);
      } catch (_) {}
    }
  }

  Future<void> _openSites(LocaleProvider l) async {
    await showObsidianSheet<void>(
      context,
      title: l.t('obs.browser.sites'),
      builder: (ctx) => _SitesSheet(onRevoke: (origin) async {
        await BrowserPermissions.instance.revoke(origin);
        if (origin == _origin) _bridge.syncAccounts(origin);
      }),
    );
  }

  void _toast(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text), duration: const Duration(seconds: 2)));
  }

  // ── หน้าแรก: เบราว์เซอร์หลัก · dApp ของ TPIX · ล่าสุด ──

  Widget _home(LocaleProvider l) {
    final st = ObsidianStyle.of(context);
    return ColoredBox(
      color: ObsidianColors.ground,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
        children: [
          Row(
            children: [
              const BrowserGlyph(size: 56, tile: true),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l.t('obs.browser.title'),
                      style: st.ui(fontSize: 22, fontWeight: FontWeight.w600, color: ObsidianColors.text),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      l.t('obs.browser.subtitle'),
                      style: st.ui(fontSize: 12.5, color: ObsidianColors.textSec, height: 1.4),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (!_bridgeSupported) ...[
            const SizedBox(height: 14),
            ObsidianNotice(
              tone: ObsidianTone.warning,
              icon: Icons.system_update_rounded,
              lines: [l.t('obs.browser.noBridge')],
            ),
          ],
          if (DefaultBrowser.supported && _isDefault == false) ...[
            const SizedBox(height: 16),
            _defaultCard(l),
          ],
          const SizedBox(height: 20),
          Text(
            l.t('obs.browser.dapps'),
            style: st.ui(fontSize: 16, fontWeight: FontWeight.w600, color: ObsidianColors.text),
          ),
          const SizedBox(height: 12),
          GridView.count(
            crossAxisCount: 4,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 12,
            crossAxisSpacing: 8,
            childAspectRatio: 0.82,
            children: [
              for (final app in BrowserUrl.dapps)
                ObsidianPressable(
                  onTap: () => _load(Uri.parse(app.url)),
                  semanticLabel: l.t('obs.browser.app.${app.key}'),
                  pressedScale: 0.93,
                  child: Column(
                    children: [
                      Icon3D(app.iconAsset, size: 52, shadows: const [IconDropShadow.tile]),
                      const SizedBox(height: 6),
                      Text(
                        l.t('obs.browser.app.${app.key}'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: st.ui(fontSize: 12, color: ObsidianColors.textSoft),
                      ),
                    ],
                  ),
                ),
            ],
          ),
          const SizedBox(height: 20),
          Text(
            l.t('obs.browser.favorites'),
            style: st.ui(fontSize: 16, fontWeight: FontWeight.w600, color: ObsidianColors.text),
          ),
          const SizedBox(height: 10),
          if (BrowserFavorites.instance.items.isEmpty)
            Text(
              l.t('obs.browser.favEmpty'),
              style: st.ui(fontSize: 12.5, color: ObsidianColors.textMuted, height: 1.5),
            )
          else
            ObsidianListGroup(children: [
              for (final (i, f) in BrowserFavorites.instance.items.indexed)
                ObsidianListRow(
                  leading: Icon(
                    BrowserUrl.isOfficialUri(Uri.tryParse(f.url)) ? Icons.verified_rounded : Icons.star_rounded,
                    size: 22,
                    color: BrowserUrl.isOfficialUri(Uri.tryParse(f.url)) ? ObsidianColors.successSoft : ObsidianColors.warning,
                  ),
                  title: f.title.isNotEmpty ? f.title : (Uri.tryParse(f.url)?.host ?? f.url),
                  subtitle: Uri.tryParse(f.url)?.host,
                  trailing: IconButton(
                    tooltip: l.t('obs.browser.favRemove'),
                    icon: const Icon(Icons.close_rounded, size: 20, color: ObsidianColors.textMuted),
                    onPressed: () => unawaited(_removeFavorite(l, f, i)),
                  ),
                  chevron: false,
                  onTap: () {
                    final u = Uri.tryParse(f.url);
                    if (u != null) _load(u);
                  },
                ),
            ]),
          if (_recent.isNotEmpty) ...[
            const SizedBox(height: 20),
            Text(
              l.t('obs.browser.recent'),
              style: st.ui(fontSize: 16, fontWeight: FontWeight.w600, color: ObsidianColors.text),
            ),
            const SizedBox(height: 10),
            ObsidianListGroup(children: [
              for (final r in _recent)
                ObsidianListRow(
                  leading: Icon(
                    BrowserUrl.isOfficialUri(Uri.tryParse(r)) ? Icons.verified_rounded : Icons.public_rounded,
                    size: 22,
                    color: BrowserUrl.isOfficialUri(Uri.tryParse(r)) ? ObsidianColors.successSoft : ObsidianColors.chrome,
                  ),
                  title: Uri.tryParse(r)?.host ?? r,
                  value: Uri.tryParse(r)?.path,
                  onTap: () {
                    final u = Uri.tryParse(r);
                    if (u != null) _load(u);
                  },
                ),
            ]),
          ],
          const SizedBox(height: 18),
          Text(
            l.t('obs.browser.safetyNote'),
            style: st.ui(fontSize: 12, color: ObsidianColors.textMuted, height: 1.5),
          ),
        ],
      ),
    );
  }

  Widget _defaultCard(LocaleProvider l) {
    final st = ObsidianStyle.of(context);
    return ObsidianPanel(
      surface: ObsidianCards.tinted(ObsidianColors.violet, radius: 20),
      padding: const EdgeInsets.all(14),
      child: Row(
        children: [
          const BrowserGlyph(size: 44),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l.t('obs.browser.setDefault'),
                  style: st.ui(fontSize: 14.5, fontWeight: FontWeight.w600, color: ObsidianColors.text),
                ),
                const SizedBox(height: 2),
                Text(
                  l.t('obs.browser.setDefaultSub'),
                  style: st.ui(fontSize: 12, color: ObsidianColors.textSec, height: 1.4),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 92,
            child: ObsidianButton(
              label: l.t('obs.browser.setDefaultBtn'),
              height: 40,
              onPressed: () => unawaited(_requestDefault(l)),
            ),
          ),
        ],
      ),
    );
  }
}

/// แผ่น "เว็บนี้ขอเชื่อมกระเป๋า" — เว็บทางการของ TPIX ได้ป้ายเขียว · เว็บอื่นมีคำเตือนส้ม
class _ConnectSheet extends StatelessWidget {
  final String origin;
  final WalletProvider wallet;
  const _ConnectSheet({required this.origin, required this.wallet});

  @override
  Widget build(BuildContext context) {
    final l = context.watch<LocaleProvider>();
    final st = ObsidianStyle.of(context);
    final uri = Uri.tryParse(origin);
    final host = uri?.host ?? origin;
    final official = BrowserUrl.isOfficialUri(uri);
    final address = wallet.displayAddress ?? '';
    final short = address.length > 12 ? '${address.substring(0, 6)}…${address.substring(address.length - 4)}' : address;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Center(child: BrowserGlyph(size: 64, tile: true)),
        const SizedBox(height: 12),
        Text(
          l.t('obs.browser.connectTitle'),
          textAlign: TextAlign.center,
          style: st.ui(fontSize: 18, fontWeight: FontWeight.w600, color: ObsidianColors.text),
        ),
        const SizedBox(height: 6),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              official ? Icons.verified_rounded : Icons.public_rounded,
              size: 18,
              color: official ? ObsidianColors.successSoft : ObsidianColors.chrome,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                host,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: st.mono(fontSize: 14, color: ObsidianColors.text),
              ),
            ),
            if (official) ...[
              const SizedBox(width: 8),
              ObsidianBadge(l.t('obs.browser.official')),
            ],
          ],
        ),
        const SizedBox(height: 14),
        ObsidianNotice(
          tone: official ? ObsidianTone.info : ObsidianTone.warning,
          icon: official ? Icons.shield_outlined : Icons.warning_amber_rounded,
          lines: [
            if (!official) l.t('obs.browser.notOfficial'),
            l.t('obs.browser.connectBody'),
          ],
          emphasizeFirst: !official,
        ),
        const SizedBox(height: 12),
        ObsidianKv(wallet.activeWallet?.name ?? 'TPIX Wallet', short),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: ObsidianButton.secondary(
                label: l.t('wc.reject'),
                onPressed: () => Navigator.of(context).pop(false),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: ObsidianButton(
                label: l.t('obs.browser.connect'),
                onPressed: () => Navigator.of(context).pop(true),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// เว็บที่อนุญาตไว้ — แตะ "ถอน" = เว็บนั้นไม่เห็นกระเป๋าอีก (ต้องกดเชื่อมใหม่)
class _SitesSheet extends StatefulWidget {
  final Future<void> Function(String origin) onRevoke;
  const _SitesSheet({required this.onRevoke});

  @override
  State<_SitesSheet> createState() => _SitesSheetState();
}

class _SitesSheetState extends State<_SitesSheet> {
  @override
  Widget build(BuildContext context) {
    final l = context.watch<LocaleProvider>();
    final st = ObsidianStyle.of(context);
    final origins = BrowserPermissions.instance.origins;
    if (origins.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 24),
        child: Text(
          l.t('obs.browser.noSites'),
          textAlign: TextAlign.center,
          style: st.ui(fontSize: 13.5, color: ObsidianColors.textMuted),
        ),
      );
    }
    return ObsidianListGroup(children: [
      for (final o in origins)
        ObsidianListRow(
          leading: Icon(
            BrowserUrl.isOfficialUri(Uri.tryParse(o)) ? Icons.verified_rounded : Icons.public_rounded,
            size: 22,
            color: BrowserUrl.isOfficialUri(Uri.tryParse(o)) ? ObsidianColors.successSoft : ObsidianColors.chrome,
          ),
          title: Uri.tryParse(o)?.host ?? o,
          trailing: TextButton(
            onPressed: () async {
              await widget.onRevoke(o);
              if (mounted) setState(() {});
            },
            child: Text(l.t('obs.browser.revoke'), style: st.ui(fontSize: 13, color: ObsidianColors.dangerSoft)),
          ),
          chevron: false,
        ),
    ]);
  }
}
