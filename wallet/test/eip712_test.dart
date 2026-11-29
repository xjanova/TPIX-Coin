// EIP-712 (eth_signTypedData_v4) — ตัวอย่าง Mail จาก EIP + เวกเตอร์อ้างอิงจาก ethers v6 TypedDataEncoder
// (arrays / nested structs / int ติดลบ / bytes) และ typed data ผิดรูปต้องถูกปฏิเสธ ไม่ใช่เซ็นของอื่น

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tpix_wallet/services/eip712.dart';
import 'package:tpix_wallet/services/wallet_service.dart';
import 'package:tpix_wallet/services/walletconnect_service.dart';
import 'package:tpix_wallet/services/wc_request_rules.dart';
import 'package:web3dart/crypto.dart';
import 'package:web3dart/web3dart.dart' show EthPrivateKey;

String _hex(Uint8List b) => bytesToHex(b, include0x: true);

const _domainTypes = [
  {'name': 'name', 'type': 'string'},
  {'name': 'version', 'type': 'string'},
  {'name': 'chainId', 'type': 'uint256'},
  {'name': 'verifyingContract', 'type': 'address'},
];

const _domain = {
  'name': 'Ether Mail',
  'version': '1',
  'chainId': 1,
  'verifyingContract': '0xCcCCccccCCCCcCCCCCCcCcCccCcCCCcCcccccccC',
};

Map<String, dynamic> _mail() => {
      'types': {
        'EIP712Domain': _domainTypes,
        'Person': [
          {'name': 'name', 'type': 'string'},
          {'name': 'wallet', 'type': 'address'},
        ],
        'Mail': [
          {'name': 'from', 'type': 'Person'},
          {'name': 'to', 'type': 'Person'},
          {'name': 'contents', 'type': 'string'},
        ],
      },
      'primaryType': 'Mail',
      'domain': Map<String, dynamic>.from(_domain),
      'message': {
        'from': {'name': 'Cow', 'wallet': '0xCD2a3d9F938E13CD947Ec05AbC7FE734Df8DD826'},
        'to': {'name': 'Bob', 'wallet': '0xbBbBBBBbbBBBbbbBbbBbbbbBBbBbbbbBbBbbBBbB'},
        'contents': 'Hello, Bob!',
      },
    };

Map<String, dynamic> _typed(Map<String, dynamic> types, String primary, Map<String, dynamic> message) => {
      'types': {'EIP712Domain': _domainTypes, ...types},
      'primaryType': primary,
      'domain': Map<String, dynamic>.from(_domain),
      'message': message,
    };

Matcher _rejects(String fragment) =>
    throwsA(isA<Eip712Exception>().having((e) => e.message, 'message', contains(fragment)));

void main() {
  group('EIP-712 Mail example (from the EIP)', () {
    final typed = Eip712TypedData.parse(_mail());

    test('encodeType + typeHash', () {
      expect(typed.encodeType('Mail'), 'Mail(Person from,Person to,string contents)Person(string name,address wallet)');
      expect(_hex(typed.typeHash('Mail')), '0xa0cedeb2dc280ba39b857546d74f5549c3a1d7bdc2dd96bf881f76108e23dac2');
    });

    test('domain separator · hashStruct(message) · digest', () {
      expect(_hex(typed.domainSeparator), '0xf2cee375fa42b42143804025fc449deafd50cc031ca257e0b194a650a912090f');
      expect(_hex(typed.messageHash!), '0xc52c0ee5d84264471806290a3f2c4cecfc5490626bf912d01f240d7a274b371e');
      expect(_hex(typed.digest), '0xbe609aee343fb3c4b28e1df9e632fca64fcfaede20f02e86244efddf30957bd2');
    });

    test('JSON string input = same digest as the decoded map', () {
      expect(_hex(Eip712TypedData.parse(jsonEncode(_mail())).digest), _hex(typed.digest));
    });

    test('signature from keccak256("cow") matches the EIP and recovers to the signer', () {
      final key = EthPrivateKey(keccak256(Uint8List.fromList(utf8.encode('cow'))));
      expect(key.address.hexEip55, '0xCD2a3d9F938E13CD947Ec05AbC7FE734Df8DD826');
      final sig = WalletService.signDigestWith(key, typed.digest);
      expect(
        sig,
        '0x4355c47d63924e8a72e509b65029052eb6c299d53a04e167c5775fd466751c9d'
        '07299936d304c153f6443dfa05f40ff007d72911b6f72307f996231605b91562'
        '1c', // v = 28
      );
      final bytes = hexToBytes(sig);
      final recovered = ecRecover(
        typed.digest,
        MsgSignature(bytesToUnsignedInt(bytes.sublist(0, 32)), bytesToUnsignedInt(bytes.sublist(32, 64)), bytes[64]),
      );
      expect(_hex(publicKeyToAddress(recovered)), '0xcd2a3d9f938e13cd947ec05abc7fe734df8dd826');
    });

    test('numbers: JSON number, decimal string and 0x hex give the same digest', () {
      for (final chainId in [1, '1', '0x1', '0x01']) {
        final m = _mail();
        (m['domain'] as Map)['chainId'] = chainId;
        expect(_hex(Eip712TypedData.parse(m).digest), _hex(typed.digest), reason: '$chainId');
      }
    });
  });

  group('reference vectors (ethers v6 TypedDataEncoder)', () {
    test('arrays: struct[], address[], bytes32[2], string[]', () {
      final t = Eip712TypedData.parse(_typed({
        'Person': [
          {'name': 'name', 'type': 'string'},
          {'name': 'wallets', 'type': 'address[]'},
        ],
        'Mail': [
          {'name': 'from', 'type': 'Person'},
          {'name': 'to', 'type': 'Person[]'},
          {'name': 'contents', 'type': 'string'},
          {'name': 'attachments', 'type': 'bytes32[2]'},
          {'name': 'tags', 'type': 'string[]'},
        ],
      }, 'Mail', {
        'from': {
          'name': 'Cow',
          'wallets': ['0xCD2a3d9F938E13CD947Ec05AbC7FE734Df8DD826', '0xDeaDbeefdEAdbeefdEadbEEFdeadbeEFdEaDbeeF'],
        },
        'to': [
          {'name': 'Bob', 'wallets': ['0xbBbBBBBbbBBBbbbBbbBbbbbBBbBbbbbBbBbbBBbB']},
          {'name': 'Alice', 'wallets': <String>[]},
        ],
        'contents': 'Hello, Bob!',
        'attachments': ['0x${'11' * 32}', '0x${'22' * 32}'],
        'tags': ['a', 'b'],
      }));
      expect(t.encodeType('Mail'),
          'Mail(Person from,Person[] to,string contents,bytes32[2] attachments,string[] tags)Person(string name,address[] wallets)');
      expect(_hex(t.messageHash!), '0x497be4ff31bfa4a47523287b981272a4b437950e242957c0ac1a02603aba2e5b');
      expect(_hex(t.digest), '0x6626ffa29080503d736c294c0229ee4337108f34b19636de0e165e591bcb191a');
    });

    test('atomic types: negative ints (two\'s complement), bytes, bool, bytes4, uint256 max', () {
      final t = Eip712TypedData.parse(_typed({
        'Trade': [
          {'name': 'amount', 'type': 'int256'},
          {'name': 'delta', 'type': 'int8'},
          {'name': 'small', 'type': 'uint8'},
          {'name': 'data', 'type': 'bytes'},
          {'name': 'flag', 'type': 'bool'},
          {'name': 'id', 'type': 'bytes4'},
          {'name': 'big', 'type': 'uint256'},
          {'name': 'neg', 'type': 'int64'},
        ],
      }, 'Trade', {
        'amount': '-1',
        'delta': -128,
        'small': 255,
        'data': '0xdeadbeef',
        'flag': true,
        'id': '0x12345678',
        'big': '0x${'f' * 64}',
        'neg': '-9007199254740993',
      }));
      expect(_hex(t.messageHash!), '0xfe2a8dff2e1a3a142eb43cf2fbaf03175d60e92a8e4733c9283bc0d18dc7fe8e');
      expect(_hex(t.digest), '0x55e80cabb4b88574863fc869651824484e997f6afce52721dec8c022481de41a');
    });

    test('nested dynamic arrays uint16[][]', () {
      final t = Eip712TypedData.parse(_typed({
        'Matrix': [
          {'name': 'cells', 'type': 'uint16[][]'},
          {'name': 'label', 'type': 'string'},
        ],
      }, 'Matrix', {
        'cells': [
          [1, 2],
          [3],
          <int>[],
        ],
        'label': 'm',
      }));
      expect(_hex(t.messageHash!), '0x8a62a8093575caf39878f5fd6bd4737db151f1d8a100a9f51a5832a0747af1f1');
      expect(_hex(t.digest), '0x5e09011c9676e295f94e0b521dd93f060a7d1a673476cbd599ee730c88ca79d1');
    });

    test('types.EIP712Domain missing → inferred from domain keys; primaryType EIP712Domain = no message hash', () {
      final t = Eip712TypedData.parse({
        'types': <String, dynamic>{},
        'primaryType': 'EIP712Domain',
        'domain': {'name': 'X', 'chainId': 4289},
      });
      expect(_hex(t.domainSeparator), '0xea2e63e1af479d81d11272e260edcba70e0e185a057501a595328f0fad317fde');
      expect(t.messageHash, isNull);
      expect(_hex(t.digest), _hex(keccak256(Uint8List.fromList([0x19, 0x01, ...t.domainSeparator]))));
    });
  });

  group('malformed input is rejected (never signs something else)', () {
    Map<String, dynamic> withMessage(void Function(Map<String, dynamic> m) edit) {
      final m = _mail();
      edit(m['message'] as Map<String, dynamic>);
      return m;
    }

    test('not JSON / not an object / missing parts', () {
      expect(() => Eip712TypedData.parse('{not json'), _rejects('not valid JSON'));
      expect(() => Eip712TypedData.parse('[1,2]'), _rejects('must be an object'));
      expect(() => Eip712TypedData.parse(_mail()..remove('types')), _rejects('types'));
      expect(() => Eip712TypedData.parse(_mail()..remove('domain')), _rejects('domain'));
      expect(() => Eip712TypedData.parse(_mail()..remove('message')), _rejects('message'));
      expect(() => Eip712TypedData.parse(_mail()..['primaryType'] = 'Nope'), _rejects('primaryType'));
    });

    test('primaryType EIP712Domain with a message is refused (the card would show text that is not signed)', () {
      expect(
        () => Eip712TypedData.parse({
          'types': <String, dynamic>{},
          'primaryType': 'EIP712Domain',
          'domain': {'name': 'X', 'chainId': 4289},
          'message': {'action': 'Transfer 1000 TPIX'},
        }),
        _rejects('message must be empty'),
      );
    });

    test('absurdly long bit sizes are an Eip712Exception, not a FormatException', () {
      for (final t in ['uint99999999999999999999', 'bytes99999999999999999999']) {
        final m = _mail();
        ((m['types'] as Map)['Person'] as List).add({'name': 'x', 'type': t});
        expect(() => Eip712TypedData.parse(m), throwsA(isA<Eip712Exception>()));
      }
    });

    test('legacy eth_signTypedData v1 array format is refused', () {
      expect(
        () => Eip712TypedData.parse(jsonEncode([
          {'type': 'string', 'name': 'message', 'value': 'hi'},
        ])),
        _rejects('must be an object'),
      );
    });

    test('unknown type / undeclared field / missing field', () {
      final m = _mail();
      ((m['types'] as Map)['Mail'] as List).add({'name': 'x', 'type': 'Unknown'});
      expect(() => Eip712TypedData.parse(m), _rejects('unknown type'));
      expect(() => Eip712TypedData.parse(withMessage((msg) => msg['extra'] = 1)).digest, _rejects('not declared'));
      expect(() => Eip712TypedData.parse(withMessage((msg) => msg.remove('contents'))).digest, _rejects('missing value'));
      final d = _mail();
      (d['domain'] as Map)['salt'] = '0x${'00' * 32}';
      expect(() => Eip712TypedData.parse(d).digest, _rejects('not declared'));
    });

    test('bad atomic values', () {
      expect(
        () => Eip712TypedData.parse(withMessage((msg) => (msg['to'] as Map)['wallet'] = '0x1234')).digest,
        _rejects('address'),
      );
      final ints = _typed({
        'T': [
          {'name': 'u', 'type': 'uint8'},
        ],
      }, 'T', {'u': 256});
      expect(() => Eip712TypedData.parse(ints).digest, _rejects('out of range'));
      (ints['message'] as Map)['u'] = -1;
      expect(() => Eip712TypedData.parse(ints).digest, _rejects('out of range'));
      (ints['message'] as Map)['u'] = 1.5;
      expect(() => Eip712TypedData.parse(ints).digest, _rejects('integer'));
      (ints['message'] as Map)['u'] = 'abc';
      expect(() => Eip712TypedData.parse(ints).digest, _rejects('integer'));

      final big = _typed({
        'T': [
          {'name': 'u', 'type': 'uint256'},
        ],
      }, 'T', {'u': 1e20});
      expect(() => Eip712TypedData.parse(big).digest, _rejects('send it as a string'));

      final bytes = _typed({
        'T': [
          {'name': 'b', 'type': 'bytes4'},
          {'name': 'd', 'type': 'bytes'},
          {'name': 'f', 'type': 'bool'},
        ],
      }, 'T', {'b': '0x1234', 'd': '0x00', 'f': true});
      expect(() => Eip712TypedData.parse(bytes).digest, _rejects('exactly 4 bytes'));
      (bytes['message'] as Map)['b'] = '0x12345678';
      (bytes['message'] as Map)['d'] = 'hello';
      expect(() => Eip712TypedData.parse(bytes).digest, _rejects('hex bytes'));
      (bytes['message'] as Map)['d'] = '0x00';
      (bytes['message'] as Map)['f'] = 'true';
      expect(() => Eip712TypedData.parse(bytes).digest, _rejects('true or false'));
    });

    test('fixed array length must match', () {
      final t = _typed({
        'T': [
          {'name': 'a', 'type': 'uint8[2]'},
        ],
      }, 'T', {
        'a': [1, 2, 3],
      });
      expect(() => Eip712TypedData.parse(t).digest, _rejects('exactly 2 items'));
    });

    test('deeply nested data is refused instead of overflowing the stack', () {
      dynamic node = {'next': <dynamic>[]};
      for (var i = 0; i < 40; i++) {
        node = {
          'next': [node],
        };
      }
      final t = _typed({
        'Node': [
          {'name': 'next', 'type': 'Node[]'},
        ],
      }, 'Node', node as Map<String, dynamic>);
      expect(() => Eip712TypedData.parse(t).digest, _rejects('nested too deeply'));
    });
  });

  group('WalletConnect typed-data params', () {
    const addr = '0xCD2a3d9F938E13CD947Ec05AbC7FE734Df8DD826';

    test('[address, typedData] and swapped [typedData, address] read the same JSON + address', () {
      final json = jsonEncode(_mail());
      final std = WcTypedDataParams.parse([addr, json]);
      final swapped = WcTypedDataParams.parse([_mail(), addr]);
      expect(std.address, addr);
      expect(swapped.address, addr);
      expect(std.json, json);
      expect(swapped.json, json);
    });

    test('card body = the JSON that is hashed (swapped order too)', () {
      final view = WcRequestView.build(method: 'eth_signTypedData_v4', params: [_mail(), addr], chainId: 'eip155:1');
      expect(view.body, jsonEncode(_mail()));
    });

    test('domain.chainId must equal the request chain', () {
      final json = jsonEncode(_mail());
      expect(_hex(WalletConnectService.typedDataDigestFor(json, 'eip155:1')),
          '0xbe609aee343fb3c4b28e1df9e632fca64fcfaede20f02e86244efddf30957bd2');
      expect(() => WalletConnectService.typedDataDigestFor(json, 'eip155:56'), _rejects('chainId'));
      // ไม่มี chainId ใน domain = ไม่ผูกเชน เซ็นได้
      final noChain = _mail();
      (noChain['domain'] as Map).remove('chainId');
      (noChain['types'] as Map)['EIP712Domain'] = [
        for (final f in _domainTypes)
          if (f['name'] != 'chainId') f,
      ];
      expect(WalletConnectService.typedDataDigestFor(jsonEncode(noChain), 'eip155:56').length, 32);
    });
  });
}
