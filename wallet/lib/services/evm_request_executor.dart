import 'dart:typed_data';

import 'package:tpix_wallet/models/chain_config.dart';
import 'package:tpix_wallet/providers/wallet_provider.dart';
import 'package:tpix_wallet/services/eip712.dart';
import 'package:tpix_wallet/services/rpc_client.dart' show RpcException;
import 'package:tpix_wallet/services/tx_decoder.dart' show TxDecoder;
import 'package:tpix_wallet/services/wallet_service.dart' show InsufficientGasException, WalletChangedException;
import 'package:tpix_wallet/services/wc_request_rules.dart';

/// คำขอผิดรูป / เมธอดไม่รองรับ — ส่งรหัสนี้กลับให้เว็บตรง ๆ
class EvmRequestError implements Exception {
  final int code;
  final String message;
  const EvmRequestError(this.code, this.message);

  @override
  String toString() => 'EvmRequestError($code)';
}

/// ทำคำขอที่ผู้ใช้กดยืนยันแล้ว (ลายเซ็น / ส่งธุรกรรม) — ใช้ร่วมกันระหว่าง WalletConnect กับเบราว์เซอร์ในแอป
/// ★ ทางเดียวที่เว็บขอให้กระเป๋าเซ็นได้: อ่าน params ด้วยตัวเดียวกับการ์ด ([WcSignParams] / [WcTxParams] /
///   [WcTypedDataParams]) จึงเซ็นเฉพาะสิ่งที่ผู้ใช้เห็นบนการ์ด
class EvmRequestExecutor {
  EvmRequestExecutor._();

  /// เชนที่แอปเซ็น/ส่งให้ได้
  static final Set<int> supportedChainIds = ChainConfig.all.map((c) => c.chainId).toSet();

  /// [chainId] แบบ CAIP-2 ("eip155:4289") → ลายเซ็น / tx hash
  static Future<String> execute({
    required String method,
    required dynamic params,
    required String chainId,
    required WalletProvider wallet,
  }) async {
    switch (method) {
      case 'personal_sign':
      case 'eth_sign':
        final parsed = WcSignParams.parse(method, params);
        if (parsed == null) throw const EvmRequestError(-32602, 'Invalid params');
        // ไบต์ดิบตามที่เว็บส่ง — ระบุที่อยู่มา = ให้ WalletService เช็กซ้ำตอนเซ็นจริง
        return wallet.signPersonalMessageBytes(parsed.message, expectedAddress: parsed.address);
      case 'eth_sendTransaction':
        return _sendTransaction(params, chainId, wallet);
      case 'eth_signTypedData':
      case 'eth_signTypedData_v4':
        return _signTypedData(params, chainId, wallet);
      default:
        throw const EvmRequestError(4200, 'Unsupported method');
    }
  }

  /// eth_sendTransaction: params = [{ from, to, value, data | input, gas }]
  /// ราคาแก๊สใช้ของโหนดเสมอ — ไม่ใช้ gasPrice ที่เว็บส่งมา (เว็บตั้งราคาสูงลิ่วเผาเงินผู้ใช้ได้
  /// และค่าธรรมเนียมบนการ์ดคิดจากราคาของโหนด) · gas ของเว็บใช้เฉพาะที่อยู่ในช่วงที่รับได้ ([WcTxParams])
  static Future<String> _sendTransaction(dynamic params, String chainId, WalletProvider wallet) async {
    // อ่านด้วยตัวเดียวกับการ์ด — ส่งเฉพาะไบต์ที่ผู้ใช้เห็น
    final tx = WcTxParams.parse(params);
    if (tx == null) throw const EvmRequestError(-32602, 'Invalid params');

    // eip155:4289 → 4289 — เชนที่แอปไม่รู้จัก ห้ามตกไปใช้ TPIX แทน
    final chainIdNum = int.tryParse(chainId.split(':').last);
    if (chainIdNum == null || !supportedChainIds.contains(chainIdNum)) {
      throw const EvmRequestError(4901, 'Chain not supported');
    }
    final chain = ChainConfig.byId(chainIdNum);
    // ประวัติ: โอนโทเค็นที่รู้จัก = "ส่ง 25 USDT ให้ผู้รับ" ไม่ใช่ "ส่ง 0 BNB ให้สัญญา"
    final history = TxDecoder.decode(
      chainId: chainIdNum,
      to: tx.to,
      value: tx.value,
      data: tx.data,
      signer: wallet.address,
      userTokens: wallet.tokens,
    ).historyRow;

    return wallet.sendEvmTransaction(
      rpcUrl: chain.rpcUrl,
      chainId: chainIdNum,
      toAddress: tx.to,
      value: tx.value,
      data: tx.data.isEmpty ? null : tx.data,
      maxGas: tx.gas,
      // เชนไม่มีค่าแก๊ส = 0 · เชนอื่น null = ราคาของโหนดตอนส่ง
      gasPrice: chain.isGasless ? BigInt.zero : null,
      // เว็บระบุ from มา = ต้องเป็นใบนี้ตอนเซ็นจริง (สลับกระเป๋าระหว่างส่ง → WalletChangedException)
      expectedFrom: tx.from,
      historyAs: history,
    );
  }

  /// eth_signTypedData(_v4): params = [address, typedData] (บางเว็บสลับ) → ลายเซ็น EIP-712 จริง
  /// typed data ผิดรูป / chainId ใน domain ไม่ตรงกับเชนของคำขอ = -32602 ไม่เซ็น
  static Future<String> _signTypedData(dynamic params, String chainId, WalletProvider wallet) async {
    final parsed = WcTypedDataParams.parse(params);
    // ต้องระบุกระเป๋าผู้เซ็น (มาตรฐาน [address, typedData]) — ไม่ระบุ = ไม่รู้ว่าเว็บตั้งใจให้ใบไหนเซ็น
    if (parsed.address == null) throw const EvmRequestError(-32602, 'Invalid params: signer address required');
    final digest = typedDataDigestFor(parsed.json, chainId);
    return wallet.signTypedDataDigest(digest, expectedAddress: parsed.address!);
  }

  /// digest ของ EIP-712 สำหรับคำขอบนเชน [chainId] ("eip155:56")
  static Uint8List typedDataDigestFor(String json, String chainId) {
    final typed = Eip712TypedData.parse(json);
    final domainChain = typed.domainChainId;
    if (domainChain != null) {
      final requestChain = int.tryParse(chainId.split(':').last);
      if (requestChain == null || domainChain != BigInt.from(requestChain)) {
        throw const Eip712Exception('domain.chainId does not match the chain of this request');
      }
    }
    return typed.digest;
  }

  /// error ที่ส่งกลับให้เว็บ — ไม่ส่ง toString() ดิบ (อาจมี URL ของ RPC / path ภายใน)
  static ({int code, String message}) errorFor(Object e) {
    if (e is EvmRequestError) return (code: e.code, message: e.message);
    // ข้อความของเราเอง (ไม่มีข้อมูลลับ) — บอกเว็บว่า typed data ผิดตรงไหน
    if (e is Eip712Exception) return (code: -32602, message: 'Invalid typed data: ${e.message}');
    if (e is WalletChangedException) {
      return (code: WcRequestRules.walletChangedCode, message: WcRequestRules.walletChangedMessage);
    }
    if (e is InsufficientGasException) return (code: -32000, message: 'Insufficient balance for network fee');
    if (e is RpcException) return (code: -32000, message: nodeMessage(e));
    return (code: -32603, message: 'Internal error');
  }

  /// ข้อความจากโหนด — ตัด URL ของ RPC ออก และสั้นพอโชว์ได้
  static String nodeMessage(RpcException e) {
    final clean = e.message.replaceAll(RegExp(r'https?://\S+'), '[server]');
    return clean.length > 120 ? '${clean.substring(0, 120)}…' : clean;
  }
}
