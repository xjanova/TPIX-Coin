import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:tpix_wallet/models/chain_config.dart';
import 'package:tpix_wallet/providers/wallet_provider.dart';
import 'package:tpix_wallet/services/dapp_browser/browser_permissions.dart';
import 'package:tpix_wallet/services/evm_request_executor.dart';
import 'package:tpix_wallet/services/rpc_client.dart';
import 'package:tpix_wallet/services/walletconnect_service.dart';
import 'package:tpix_wallet/services/wc_request_rules.dart';

/// สมองของ window.ethereum ในเบราว์เซอร์ของแอป — หนึ่งตัวต่อหนึ่งหน้าเบราว์เซอร์
///
/// คำขอแบ่งสามทาง:
/// - อ่านอย่างเดียว (chainId · ยอด · eth_call …) → ตอบเอง / ส่งต่อ RPC ของเชนนั้น ไม่ถามผู้ใช้ (เร็ว)
/// - ขอเห็นกระเป๋า (eth_requestAccounts) → แผ่นถามผู้ใช้ครั้งแรก แล้วจำไว้ต่อ origin + ต่อกระเป๋า
/// - เซ็น / ส่งธุรกรรม → คิวเดียวกับ WalletConnect = การ์ดเดียวกัน (อ่าน calldata · คำเตือน · PIN)
///
/// [origin] ทุกตัวมาจาก WebView (เฟรมหลัก) ไม่ใช่จากหน้าเว็บ — เว็บอ้างเป็นเว็บอื่นไม่ได้
class DappBridge {
  DappBridge({
    required this.wallet,
    required this.wc,
    required this.permissions,
    required this.askConnect,
    required this.showRequest,
    Future<dynamic> Function(int chainId, String method, List<dynamic> params)? rpc,
  }) : _rpc = rpc ?? _defaultRpc;

  final WalletProvider wallet;
  final WalletConnectService wc;
  final BrowserPermissions permissions;

  /// แผ่น "เว็บนี้ขอเชื่อมกระเป๋า" — true = ผู้ใช้อนุญาต
  final Future<bool> Function(String origin) askConnect;

  /// เปิดการ์ดคำขอ (คำขอเข้าคิวแล้ว)
  final VoidCallback showRequest;

  final Future<dynamic> Function(int chainId, String method, List<dynamic> params) _rpc;

  /// ส่ง event ไปหน้าเว็บที่เปิดอยู่ (ตั้งโดยหน้าเบราว์เซอร์)
  void Function(String event, Object? data)? onEvent;

  /// เชนที่หน้าเว็บเห็น — เริ่มที่ TPIX Chain เสมอ (เบราว์เซอร์นี้ทำมาเพื่อเว็บของ TPIX)
  int _chainId = ChainConfig.tpix.chainId;
  int get chainId => _chainId;
  String get chainIdHex => '0x${_chainId.toRadixString(16)}';

  /// id ติดลบ — ไม่ชนกับ id ของ WalletConnect (เป็นบวกเสมอ)
  static int _nextLocalId = -1;

  final Map<String, Future<List<String>>> _connecting = {};
  final Map<String, DateTime> _rejectedAt = {};
  final Map<String, List<String>> _lastAccounts = {};

  /// กดปฏิเสธแล้ว เว็บถามซ้ำทันที = ปฏิเสธเอง (กันเว็บเด้งแผ่นถามวนไม่จบ)
  static const _rejectCooldown = Duration(seconds: 3);

  static const _signMethods = {
    'personal_sign',
    'eth_sign',
    'eth_signTypedData',
    'eth_signTypedData_v4',
    'eth_sendTransaction',
  };

  /// ส่งต่อให้ RPC ของเชนได้เลย — อ่านอย่างเดียว ไม่มีอะไรออกจากกระเป๋า
  static const _readOnly = {
    'eth_blockNumber',
    'eth_call',
    'eth_estimateGas',
    'eth_feeHistory',
    'eth_gasPrice',
    'eth_getBalance',
    'eth_getBlockByHash',
    'eth_getBlockByNumber',
    'eth_getBlockTransactionCountByHash',
    'eth_getBlockTransactionCountByNumber',
    'eth_getCode',
    'eth_getLogs',
    'eth_getStorageAt',
    'eth_getTransactionByHash',
    'eth_getTransactionCount',
    'eth_getTransactionReceipt',
    'eth_maxPriorityFeePerGas',
    'eth_syncing',
    'net_listening',
    'web3_clientVersion',
  };

  static Future<dynamic> _defaultRpc(int chainId, String method, List<dynamic> params) =>
      RpcClient.forChain(ChainConfig.byId(chainId)).call(method, params);

  /// กระเป๋าที่เว็บนี้เห็นได้ตอนนี้ — ยังไม่อนุญาต / ล็อกอยู่ / ใบที่เปิดไม่ใช่ใบที่อนุญาต = []
  List<String> accountsFor(String origin) {
    final address = wallet.address;
    if (address == null || !wallet.isUnlocked || !permissions.allows(origin, address)) return const [];
    return [address];
  }

  /// สถานะแรกที่หน้าเว็บได้ตอนโหลด (ตอบ handshake)
  Map<String, Object?> stateFor(String origin) {
    final accounts = accountsFor(origin);
    _lastAccounts[origin] = accounts;
    return {'chainId': chainIdHex, 'accounts': accounts};
  }

  /// กระเป๋าเปลี่ยน (สลับใบ / ล็อก / ถอนสิทธิ์) → บอกหน้าเว็บถ้าสิ่งที่เว็บเห็นเปลี่ยน
  void syncAccounts(String origin) {
    final now = accountsFor(origin);
    final before = _lastAccounts[origin];
    if (before != null && listEquals(before, now)) return;
    _lastAccounts[origin] = now;
    onEvent?.call('accountsChanged', now);
  }

  /// ผู้ใช้สลับเชนจากแถบของเบราว์เซอร์
  void setChain(int chainId) {
    if (chainId == _chainId || !EvmRequestExecutor.supportedChainIds.contains(chainId)) return;
    _chainId = chainId;
    onEvent?.call('chainChanged', chainIdHex);
  }

  /// ถอนสิทธิ์เว็บนี้ (จากเมนูของเบราว์เซอร์)
  Future<void> disconnect(String origin) async {
    await permissions.revoke(origin);
    syncAccounts(origin);
  }

  /// คำขอหนึ่งตัวจากหน้าเว็บ → result (throws [EvmRequestError])
  Future<Object?> handle(String origin, String method, Object? params) async {
    switch (method) {
      case 'eth_chainId':
        return chainIdHex;
      case 'net_version':
        return '$_chainId';
      case 'eth_accounts':
        return accountsFor(origin);
      case 'eth_requestAccounts':
        return _requestAccounts(origin);
      case 'wallet_requestPermissions':
        final caps = params is List && params.isNotEmpty && params.first is Map ? params.first as Map : const {};
        if (caps.isEmpty || caps.keys.any((k) => k != 'eth_accounts')) {
          throw const EvmRequestError(4200, 'Unsupported permission');
        }
        await _requestAccounts(origin);
        return _permissionsOf(origin);
      case 'wallet_getPermissions':
        return _permissionsOf(origin);
      case 'wallet_revokePermissions':
        await disconnect(origin);
        return null;
      case 'wallet_switchEthereumChain':
      case 'wallet_addEthereumChain':
        return _switchChain(method, params);
    }
    if (_signMethods.contains(method)) return _sign(origin, method, params);
    if (_readOnly.contains(method)) return _forward(method, params);
    throw const EvmRequestError(4200, 'Unsupported method');
  }

  List<Map<String, Object?>> _permissionsOf(String origin) {
    final accounts = accountsFor(origin);
    if (accounts.isEmpty) return const [];
    return [
      {
        'parentCapability': 'eth_accounts',
        'invoker': origin,
        'caveats': [
          {'type': 'restrictReturnedAccounts', 'value': accounts},
        ],
      },
    ];
  }

  Future<List<String>> _requestAccounts(String origin) {
    final now = accountsFor(origin);
    if (now.isNotEmpty) return Future.value(now);
    if (wallet.address == null || !wallet.isUnlocked) {
      return Future.error(const EvmRequestError(4100, 'Wallet is locked'));
    }
    final rejected = _rejectedAt[origin];
    if (rejected != null && DateTime.now().difference(rejected) < _rejectCooldown) {
      return Future.error(const EvmRequestError(4001, 'User rejected the request'));
    }
    // เว็บถามซ้ำระหว่างแผ่นยังเปิดอยู่ = รอคำตอบเดียวกัน (ไม่ซ้อนแผ่น)
    return _connecting[origin] ??= _connect(origin).whenComplete(() => _connecting.remove(origin));
  }

  Future<List<String>> _connect(String origin) async {
    final address = wallet.address;
    final ok = await askConnect(origin);
    // ระหว่างแผ่นเปิด ผู้ใช้สลับกระเป๋าได้ — อนุญาตเฉพาะใบที่แผ่นโชว์
    if (!ok || address == null || wallet.address != address) {
      _rejectedAt[origin] = DateTime.now();
      throw const EvmRequestError(4001, 'User rejected the request');
    }
    await permissions.grant(origin, address);
    final accounts = accountsFor(origin);
    _lastAccounts[origin] = accounts;
    onEvent?.call('accountsChanged', accounts);
    return accounts;
  }

  Object? _switchChain(String method, Object? params) {
    final answer = WcRequestRules.chainAutoAnswer(method, params, EvmRequestExecutor.supportedChainIds);
    switch (answer) {
      case WcAutoReject(:final code, :final message):
        throw EvmRequestError(code, message);
      case WcAutoOk(:final chainChanged):
        // เพิ่มเชนที่มีอยู่แล้ว = สลับไปด้วย (แบบเดียวกับ MetaMask หลังเพิ่มเชน)
        final target = chainChanged ?? WcRequestRules.parseChainId((params as List).first['chainId']);
        if (target != null) setChain(target);
        return null;
      default:
        throw const EvmRequestError(-32602, 'Invalid params');
    }
  }

  Future<Object?> _sign(String origin, String method, Object? params) async {
    // ยังไม่ได้กดเชื่อม = ไม่มีสิทธิ์ขอลายเซ็น (EIP-1193 4100)
    if (accountsFor(origin).isEmpty) {
      throw const EvmRequestError(4100, 'Unauthorized: connect TPIX Wallet to this site first');
    }
    final result = wc.submitLocalRequest(
      origin: origin,
      id: _nextLocalId--,
      method: method,
      params: params,
      chainId: _chainId,
    );
    showRequest();
    return result;
  }

  Future<Object?> _forward(String method, Object? params) async {
    final list = params ?? const <dynamic>[];
    if (list is! List) throw const EvmRequestError(-32602, 'Invalid params');
    try {
      return await _rpc(_chainId, method, list);
    } on RpcException catch (e) {
      throw EvmRequestError(e.code ?? -32000, EvmRequestExecutor.nodeMessage(e));
    } on RpcUnavailableException {
      throw const EvmRequestError(-32603, 'Network unavailable');
    }
  }
}
