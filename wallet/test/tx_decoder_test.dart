// TxDecoder — calldata ที่ซ่อน approve / เหรียญเลียนแบบ / router ที่ไม่รู้จัก
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tpix_wallet/models/chain_config.dart';
import 'package:tpix_wallet/models/token_info.dart';
import 'package:tpix_wallet/services/tx_decoder.dart';
import 'package:web3dart/crypto.dart' show bytesToHex, hexToBytes;

const bscUsdt = '0x55d398326f99059fF775485246999027B3197955';
const wbnb = '0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c';
const attacker = '0x1111111111111111111111111111111111111111';
const signer = '0x2222222222222222222222222222222222222222';
const fakeUsdt = '0x3333333333333333333333333333333333333333';
const unknownRouter = '0x4444444444444444444444444444444444444444';

String word(BigInt v) => v.toRadixString(16).padLeft(64, '0');
String addrWord(String a, {String high = ''}) {
  final low = a.substring(2).toLowerCase().padLeft(40, '0');
  return (high.padLeft(24, '0') + low);
}

/// address[] ต่อท้ายหัว (offset ในหัวต้องชี้มาที่นี่)
String path(List<String> addrs, int headSlots) =>
    [word(BigInt.from(addrs.length)), ...addrs.map((a) => addrWord(a))].join();

final max256 =(BigInt.one << 256) - BigInt.one;

Uint8List call(String signature, List<String> words) {
  final sel = TxDecoder.selectorOf(signature).substring(2);
  return Uint8List.fromList(hexToBytes(sel + words.join()));
}

TxDecoded decode(int chainId, String to, Uint8List data,
        {BigInt? value, Iterable<TokenInfo> userTokens = const []}) =>
    TxDecoder.decode(
      chainId: chainId,
      to: to,
      value: value ?? BigInt.zero,
      data: data,
      signer: signer,
      userTokens: userTokens,
    );

TxDescription describe(TxDecoded d, int chainId) =>
    // ตัวแปลปลอม: คีย์ + placeholder ทุกตัว ให้เห็นค่าที่เติมจริง
    TxDecoder.describe(d, (k) => '$k {amount} {token} {to} {spender} {symbol} {address}',
        chain: ChainConfig.byId(chainId), signer: signer);

void main() {
  test('approve on BSC USDT with junk in the spender high bytes = unlimited approve + danger', () {
    final d = decode(
      56,
      bscUsdt,
      call('approve(address,uint256)', [addrWord(attacker, high: 'deadbeef'), word(max256)]),
    );
    expect(d.kind, TxActionKind.approve);
    expect(d.counterparty!.toLowerCase(), attacker);
    expect(d.unlimited, isTrue);
    expect(d.warnings, containsAll([TxWarning.nonCanonical, TxWarning.unlimitedApproval]));
    expect(d.risk, TxRisk.danger);
  });

  test('canonical approve has no nonCanonical warning', () {
    final d = decode(56, bscUsdt, call('approve(address,uint256)', [addrWord(attacker), word(BigInt.from(5))]));
    expect(d.kind, TxActionKind.approve);
    expect(d.warnings, [TxWarning.unknownSpender]);
  });

  test('setApprovalForAll with bool = 2 = approval + danger', () {
    final d = decode(56, attacker, call('setApprovalForAll(address,bool)', [addrWord(attacker), word(BigInt.two)]));
    expect(d.kind, TxActionKind.approvalForAll);
    expect(d.approved, isTrue);
    expect(d.warnings, containsAll([TxWarning.nonCanonical, TxWarning.approvalForAll]));
  });

  test('known selector with truncated args = contractCall, danger', () {
    final d = decode(56, bscUsdt, call('approve(address,uint256)', [addrWord(attacker)]));
    expect(d.kind, TxActionKind.contractCall);
    expect(d.warnings, contains(TxWarning.malformed));
    expect(d.risk, TxRisk.danger);
  });

  test('increaseApproval is read like increaseAllowance', () {
    final d = decode(56, bscUsdt, call('increaseApproval(address,uint256)', [addrWord(attacker), word(max256)]));
    expect(d.kind, TxActionKind.increaseAllowance);
    expect(d.unlimited, isTrue);
    expect(d.warnings, contains(TxWarning.unlimitedApproval));
  });

  test('Permit2 approve = approval of the token to the spender', () {
    final d = decode(
      56,
      TxDecoder.permit2Address,
      call('approve(address,address,uint160,uint48)', [
        addrWord(bscUsdt),
        addrWord(attacker),
        word((BigInt.one << 160) - BigInt.one),
        word(BigInt.from(1900000000)),
      ]),
    );
    expect(d.kind, TxActionKind.approve);
    expect(d.targetLabel, 'Permit2');
    expect(d.token!.address.toLowerCase(), bscUsdt.toLowerCase());
    expect(d.token!.symbol, 'USDT');
    expect(d.counterparty!.toLowerCase(), attacker);
    expect(d.unlimited, isTrue);
    expect(d.warnings, contains(TxWarning.unlimitedApproval));
    expect(d.warnings, isNot(contains(TxWarning.nonCanonical)));
  });

  test('Permit2 selector on another contract stays an unknown call', () {
    final d = decode(
      56,
      unknownRouter,
      call('approve(address,address,uint160,uint48)',
          [addrWord(bscUsdt), addrWord(attacker), word(BigInt.one), word(BigInt.one)]),
    );
    expect(d.kind, TxActionKind.contractCall);
    expect(d.warnings, contains(TxWarning.unknownFunction));
  });

  test('unknown selector on a known token = danger', () {
    final d = decode(56, bscUsdt, call('mysteryGrant(address)', [addrWord(attacker)]));
    expect(d.kind, TxActionKind.contractCall);
    expect(d.warnings, contains(TxWarning.unknownCallOnToken));
    expect(d.risk, TxRisk.danger);
    expect(describe(d, 56).warnings.first, allOf(startsWith('txr.warn.unknownCallOnToken'), contains(' USDT ')));
  });

  test('deposit() and withdraw(uint256) on WBNB stay amber', () {
    final dep = decode(56, wbnb, call('deposit()', []), value: BigInt.from(10).pow(18));
    expect(dep.warnings, contains(TxWarning.unknownFunction));
    expect(dep.risk, TxRisk.caution);
    final wd = decode(56, wbnb, call('withdraw(uint256)', [word(BigInt.one)]));
    expect(wd.warnings, [TxWarning.unknownFunction]);
    expect(wd.risk, TxRisk.caution);
  });

  test('user-added "USDT" at another address = look-alike danger, shown with short address', () {
    final fake = TokenInfo(contractAddress: fakeUsdt, name: 'Tether', symbol: 'USDT', walletSlot: 0, chainId: 56);
    final d = decode(56, fakeUsdt, call('transfer(address,uint256)', [addrWord(attacker), word(BigInt.one)]),
        userTokens: [fake]);
    expect(d.kind, TxActionKind.tokenTransfer);
    expect(d.token!.lookalike, isTrue);
    expect(d.warnings, contains(TxWarning.lookalikeToken));
    expect(d.risk, TxRisk.danger);
    expect(describe(d, 56).title, contains('USDT (0x3333…3333)'));
  });

  test('Cyrillic look-alike "USDТ" is caught too', () {
    final fake = TokenInfo(contractAddress: fakeUsdt, name: 'x', symbol: 'USDТ', walletSlot: 0, chainId: 56);
    final d = decode(56, fakeUsdt, call('approve(address,uint256)', [addrWord(attacker), word(BigInt.one)]),
        userTokens: [fake]);
    expect(d.warnings, contains(TxWarning.lookalikeToken));
  });

  test('user-added token with its own name is not a look-alike', () {
    final cake = TokenInfo(contractAddress: fakeUsdt, name: 'Cake', symbol: 'CAKE', walletSlot: 0, chainId: 56);
    final d = decode(56, fakeUsdt, call('transfer(address,uint256)', [addrWord(attacker), word(BigInt.one)]),
        userTokens: [cake]);
    expect(d.warnings, isEmpty);
    expect(describe(d, 56).title, contains('CAKE (0x3333…3333)'));
  });

  test('6-decimal USDT: 10^20 base units (1e14 tokens) counts as unlimited', () {
    // USDT บน TPIX Chain = 6 ทศนิยม
    final d = decode(4289, ChainConfig.tpixUsdtAddress,
        call('approve(address,uint256)', [addrWord(attacker), word(BigInt.from(10).pow(20))]));
    expect(d.unlimited, isTrue);
    expect(d.warnings, contains(TxWarning.unlimitedApproval));
    // 1 ล้าน USDT ยังเป็นจำนวนจำกัด
    final small = decode(4289, ChainConfig.tpixUsdtAddress,
        call('approve(address,uint256)', [addrWord(attacker), word(BigInt.from(10).pow(12))]));
    expect(small.unlimited, isFalse);
    expect(small.warnings, [TxWarning.unknownSpender]);
  });

  test('caller-supplied TPIX DEX router is a known router, its wtpix wraps like WBNB', () {
    const router = '0x5555555555555555555555555555555555555555';
    const wtpix = '0x6666666666666666666666666666666666666666';
    final data = call('swapExactETHForTokens(uint256,address[],address,uint256)', [
      word(BigInt.one),
      word(BigInt.from(4 * 32)),
      addrWord(signer),
      word(BigInt.from(9999999999)),
      path([wtpix, ChainConfig.tpixUsdtAddress], 4),
    ]);
    final unknown = decode(4289, router, data, value: BigInt.one);
    expect(unknown.warnings, contains(TxWarning.unknownRouterValue));
    final known = TxDecoder.decode(
      chainId: 4289,
      to: router,
      value: BigInt.one,
      data: data,
      signer: signer,
      knownContracts: const {router: 'TPIX DEX'},
      wrappedNatives: const {wtpix},
    );
    expect(known.targetLabel, 'TPIX DEX');
    expect(known.warnings, isEmpty);
  });

  test('native-in swap through an unknown router = danger', () {
    final d = decode(
      56,
      unknownRouter,
      call('swapExactETHForTokens(uint256,address[],address,uint256)', [
        word(BigInt.one),
        word(BigInt.from(4 * 32)),
        addrWord(signer),
        word(BigInt.from(9999999999)),
        path([wbnb, bscUsdt], 4),
      ]),
      value: BigInt.from(10).pow(18),
    );
    expect(d.kind, TxActionKind.swap);
    expect(d.warnings, contains(TxWarning.unknownRouterValue));
    expect(d.warnings, isNot(contains(TxWarning.unknownRouter)));
    expect(d.warnings, isNot(contains(TxWarning.unverifiedTokenOut)));
    expect(d.risk, TxRisk.danger);
  });

  test('token-in swap to an unknown token out via PancakeSwap = amber unverifiedTokenOut', () {
    final router = ChainConfig.bsc.dexRouterAddress!;
    final d = decode(
      56,
      router,
      call('swapExactTokensForTokens(uint256,uint256,address[],address,uint256)', [
        word(BigInt.one),
        word(BigInt.one),
        word(BigInt.from(5 * 32)),
        addrWord(signer),
        word(BigInt.from(9999999999)),
        path([bscUsdt, unknownRouter], 5),
      ]),
    );
    expect(d.warnings, [TxWarning.unverifiedTokenOut]);
    expect(d.risk, TxRisk.caution);
  });

  test('non-canonical address inside the swap path is flagged', () {
    final router = ChainConfig.bsc.dexRouterAddress!;
    final data = call('swapExactTokensForTokens(uint256,uint256,address[],address,uint256)', [
      word(BigInt.one),
      word(BigInt.one),
      word(BigInt.from(5 * 32)),
      addrWord(signer),
      word(BigInt.from(9999999999)),
      word(BigInt.two),
      addrWord(bscUsdt),
      addrWord(wbnb, high: 'ff'),
    ]);
    final d = decode(56, router, data);
    expect(d.kind, TxActionKind.swap);
    expect(d.warnings, contains(TxWarning.nonCanonical));
    expect(bytesToHex(data).isNotEmpty, isTrue);
  });
}
