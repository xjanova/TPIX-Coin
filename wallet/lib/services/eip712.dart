/// EIP-712 typed structured data hashing (eth_signTypedData_v4)
///
/// แปลง typed data (types / primaryType / domain / message) เป็น digest 32 ไบต์
/// = keccak256(0x19 0x01 ‖ domainSeparator ‖ hashStruct(message)) แล้วค่อยเซ็นแบบไม่ใส่ prefix ของ EIP-191
///
/// ★ ข้อมูลผิดรูป = โยน [Eip712Exception] เสมอ — ห้ามเดาแล้วเซ็นของที่ไม่ตรงกับที่ผู้ใช้เห็น
///   (ฟิลด์ที่ไม่มีใน types, ตัวเลขเกินช่วง, ที่อยู่ผิดรูป, ความยาว array ไม่ตรง ฯลฯ)
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:web3dart/crypto.dart' show keccak256;

/// typed data ที่อ่านไม่ได้ / ไม่ตรงกับ types — ข้อความเป็นภาษาอังกฤษสั้น ๆ ส่งกลับให้เว็บได้ (ไม่มีข้อมูลลับ)
class Eip712Exception implements Exception {
  final String message;
  const Eip712Exception(this.message);
  @override
  String toString() => 'Eip712Exception: $message';
}

class Eip712Field {
  final String name;
  final String type;
  const Eip712Field(this.name, this.type);
}

/// typed data ที่ตรวจโครงสร้างแล้ว
class Eip712TypedData {
  final Map<String, List<Eip712Field>> types;
  final String primaryType;
  final Map<String, dynamic> domain;

  /// null เมื่อ primaryType == EIP712Domain
  final Map<String, dynamic>? message;

  const Eip712TypedData._(this.types, this.primaryType, this.domain, this.message);

  /// ความลึกสูงสุดของ struct/array ซ้อน — กัน stack overflow จาก JSON ที่ซ้อนลึกผิดปกติ
  static const maxDepth = 32;

  static const domainType = 'EIP712Domain';

  /// ลำดับฟิลด์ของ EIP712Domain เมื่อเว็บไม่ได้ส่ง types.EIP712Domain มา (แบบเดียวกับ ethers)
  static const _domainFieldOrder = [
    Eip712Field('name', 'string'),
    Eip712Field('version', 'string'),
    Eip712Field('chainId', 'uint256'),
    Eip712Field('verifyingContract', 'address'),
    Eip712Field('salt', 'bytes32'),
  ];

  static final _identifier = RegExp(r'^[A-Za-z_$][A-Za-z0-9_$]*$');
  static final _arraySuffix = RegExp(r'\[(\d*)\]$');
  static final _intType = RegExp(r'^(u?)int(\d*)$');
  static final _bytesNType = RegExp(r'^bytes(\d+)$');
  static final _hex = RegExp(r'^0x([0-9a-fA-F]*)$');
  static final _decimal = RegExp(r'^-?\d+$');
  static final _address = RegExp(r'^0x[0-9a-fA-F]{40}$');

  /// JSON string หรือ Map ที่ถอดแล้ว
  static Eip712TypedData parse(dynamic input) {
    dynamic decoded = input;
    if (input is String) {
      try {
        decoded = jsonDecode(input);
      } catch (_) {
        throw const Eip712Exception('typed data is not valid JSON');
      }
    }
    if (decoded is! Map) {
      throw const Eip712Exception('typed data must be an object with types, primaryType, domain and message');
    }
    final root = Map<String, dynamic>.from(decoded);

    final rawTypes = root['types'];
    if (rawTypes is! Map) throw const Eip712Exception('types must be an object');
    final types = <String, List<Eip712Field>>{};
    rawTypes.forEach((key, value) {
      if (key is! String || !_identifier.hasMatch(key)) {
        throw Eip712Exception('invalid type name: $key');
      }
      if (value is! List) throw Eip712Exception('type $key must be a list of fields');
      final names = <String>{};
      final fields = <Eip712Field>[];
      for (final f in value) {
        if (f is! Map || f['name'] is! String || f['type'] is! String) {
          throw Eip712Exception('type $key has a field without name/type');
        }
        final name = f['name'] as String;
        final type = (f['type'] as String).trim();
        if (!_identifier.hasMatch(name)) throw Eip712Exception('invalid field name $key.$name');
        if (!names.add(name)) throw Eip712Exception('duplicate field $key.$name');
        fields.add(Eip712Field(name, type));
      }
      types[key] = fields;
    });

    final rawDomain = root['domain'];
    if (rawDomain is! Map) throw const Eip712Exception('domain must be an object');
    final domain = Map<String, dynamic>.from(rawDomain);
    if (!types.containsKey(domainType)) {
      // ไม่ได้ส่ง types.EIP712Domain — อนุมานจากฟิลด์ที่มีใน domain ตามลำดับมาตรฐาน
      final unknown = domain.keys.where((k) => !_domainFieldOrder.any((f) => f.name == k));
      if (unknown.isNotEmpty) throw Eip712Exception('unknown domain field: ${unknown.first}');
      types[domainType] = [
        for (final f in _domainFieldOrder)
          if (domain.containsKey(f.name)) f,
      ];
    }

    // ทุก type ที่อ้างถึงต้องเป็นชนิดพื้นฐานหรือ struct ที่ประกาศไว้
    types.forEach((name, fields) {
      for (final f in fields) {
        _checkType(f.type, types, '$name.${f.name}');
      }
    });

    final primaryType = root['primaryType'];
    if (primaryType is! String || !types.containsKey(primaryType)) {
      throw const Eip712Exception('primaryType must name a type in types');
    }

    Map<String, dynamic>? message;
    final rawMessage = root['message'];
    if (primaryType != domainType) {
      if (rawMessage is! Map) throw const Eip712Exception('message must be an object');
      message = Map<String, dynamic>.from(rawMessage);
    } else if (rawMessage != null && !(rawMessage is Map && rawMessage.isEmpty)) {
      // primaryType = EIP712Domain เซ็นแค่ domain — message ที่แนบมาจะโชว์บนการ์ดแต่ไม่ถูกเซ็น = หลอกผู้ใช้ได้
      throw const Eip712Exception('message must be empty when primaryType is EIP712Domain');
    }
    return Eip712TypedData._(types, primaryType, domain, message);
  }

  static void _checkType(String type, Map<String, List<Eip712Field>> types, String where) {
    final m = _arraySuffix.firstMatch(type);
    if (m != null) {
      final len = m.group(1)!;
      if (len.isNotEmpty && (int.tryParse(len) ?? 0) <= 0) {
        throw Eip712Exception('invalid array length in $where');
      }
      _checkType(type.substring(0, m.start), types, where);
      return;
    }
    if (types.containsKey(type) || _isAtomic(type)) return;
    throw Eip712Exception('unknown type "$type" in $where');
  }

  static bool _isAtomic(String type) {
    if (type == 'address' || type == 'bool' || type == 'string' || type == 'bytes') return true;
    final i = _intType.firstMatch(type);
    if (i != null) {
      // tryParse: เลขยาวผิดปกติ (uint99999999999999999999) = ไม่ใช่ชนิดที่รู้จัก ไม่ใช่ FormatException
      final bits = i.group(2)!.isEmpty ? 256 : (int.tryParse(i.group(2)!) ?? -1);
      return bits >= 8 && bits <= 256 && bits % 8 == 0;
    }
    final b = _bytesNType.firstMatch(type);
    if (b != null) {
      final n = int.tryParse(b.group(1)!) ?? -1;
      return n >= 1 && n <= 32;
    }
    return false;
  }

  /// chainId ใน domain (null = ไม่ได้ระบุ)
  BigInt? get domainChainId {
    final v = domain['chainId'];
    if (v == null) return null;
    return _parseInteger(v, 'domain.chainId');
  }

  // ----------------------------------------------------------------
  //  Hashing
  // ----------------------------------------------------------------

  /// `Mail(Person from,Person to,string contents)Person(string name,address wallet)`
  String encodeType(String primary) {
    final deps = <String>{};
    _findDependencies(primary, deps);
    deps.remove(primary);
    final sorted = deps.toList()..sort();
    final buf = StringBuffer();
    for (final t in [primary, ...sorted]) {
      buf.write('$t(');
      buf.write(types[t]!.map((f) => '${f.type} ${f.name}').join(','));
      buf.write(')');
    }
    return buf.toString();
  }

  void _findDependencies(String type, Set<String> found) {
    final base = _baseType(type);
    if (found.contains(base) || !types.containsKey(base)) return;
    found.add(base);
    for (final f in types[base]!) {
      _findDependencies(f.type, found);
    }
  }

  static String _baseType(String type) {
    var t = type;
    while (true) {
      final m = _arraySuffix.firstMatch(t);
      if (m == null) return t;
      t = t.substring(0, m.start);
    }
  }

  Uint8List typeHash(String type) => keccak256(Uint8List.fromList(utf8.encode(encodeType(type))));

  Uint8List hashStruct(String type, Map<String, dynamic> data, {String path = ''}) =>
      keccak256(_encodeData(type, data, path.isEmpty ? type : path, 0));

  Uint8List get domainSeparator => hashStruct(domainType, domain, path: 'domain');

  /// hashStruct(message) — null เมื่อ primaryType == EIP712Domain
  Uint8List? get messageHash => message == null ? null : hashStruct(primaryType, message!, path: 'message');

  /// digest ที่ต้องเซ็น
  Uint8List get digest {
    final parts = BytesBuilder()
      ..add(const [0x19, 0x01])
      ..add(domainSeparator);
    final mh = messageHash;
    if (mh != null) parts.add(mh);
    return keccak256(parts.toBytes());
  }

  Uint8List _encodeData(String type, Map<String, dynamic> data, String path, int depth) {
    if (depth > maxDepth) throw const Eip712Exception('typed data is nested too deeply');
    final fields = types[type]!;
    for (final key in data.keys) {
      if (!fields.any((f) => f.name == key)) {
        throw Eip712Exception('$path.$key is not declared in type $type');
      }
    }
    final out = BytesBuilder()..add(typeHash(type));
    for (final f in fields) {
      if (!data.containsKey(f.name) || data[f.name] == null) {
        throw Eip712Exception('missing value for $path.${f.name}');
      }
      out.add(_encodeField(f.type, data[f.name], '$path.${f.name}', depth));
    }
    return out.toBytes();
  }

  Uint8List _encodeField(String type, dynamic value, String path, int depth) {
    final arr = _arraySuffix.firstMatch(type);
    if (arr != null) {
      if (value is! List) throw Eip712Exception('$path must be an array');
      final len = arr.group(1)!;
      if (len.isNotEmpty && value.length != int.parse(len)) {
        throw Eip712Exception('$path must have exactly $len items');
      }
      if (depth + 1 > maxDepth) throw const Eip712Exception('typed data is nested too deeply');
      final inner = type.substring(0, arr.start);
      final buf = BytesBuilder();
      for (var i = 0; i < value.length; i++) {
        if (value[i] == null) throw Eip712Exception('missing value for $path[$i]');
        buf.add(_encodeField(inner, value[i], '$path[$i]', depth + 1));
      }
      return keccak256(buf.toBytes());
    }

    if (types.containsKey(type)) {
      if (value is! Map) throw Eip712Exception('$path must be an object of type $type');
      return keccak256(_encodeData(type, Map<String, dynamic>.from(value), path, depth + 1));
    }

    return _encodeAtomic(type, value, path);
  }

  static Uint8List _encodeAtomic(String type, dynamic value, String path) {
    switch (type) {
      case 'string':
        if (value is! String) throw Eip712Exception('$path must be a string');
        return keccak256(Uint8List.fromList(utf8.encode(value)));
      case 'bytes':
        return keccak256(_hexBytes(value, path));
      case 'bool':
        if (value is! bool) throw Eip712Exception('$path must be true or false');
        return _word(value ? BigInt.one : BigInt.zero);
      case 'address':
        if (value is! String || !_address.hasMatch(value)) {
          throw Eip712Exception('$path must be a 0x address (20 bytes)');
        }
        return _word(BigInt.parse(value.substring(2), radix: 16));
    }

    final i = _intType.firstMatch(type);
    if (i != null) {
      final signed = i.group(1)!.isEmpty;
      final bits = i.group(2)!.isEmpty ? 256 : int.parse(i.group(2)!);
      final n = _parseInteger(value, path);
      final BigInt min;
      final BigInt max;
      if (signed) {
        min = -(BigInt.one << (bits - 1));
        max = (BigInt.one << (bits - 1)) - BigInt.one;
      } else {
        min = BigInt.zero;
        max = (BigInt.one << bits) - BigInt.one;
      }
      if (n < min || n > max) throw Eip712Exception('$path is out of range for $type');
      // two's complement ใน 256 บิต
      return _word(n.isNegative ? (BigInt.one << 256) + n : n);
    }

    final b = _bytesNType.firstMatch(type);
    if (b != null) {
      final size = int.parse(b.group(1)!);
      final bytes = _hexBytes(value, path);
      if (bytes.length != size) throw Eip712Exception('$path must be exactly $size bytes');
      final out = Uint8List(32)..setRange(0, size, bytes);
      return out;
    }

    throw Eip712Exception('unsupported type $type at $path');
  }

  static Uint8List _hexBytes(dynamic value, String path) {
    final m = value is String ? _hex.firstMatch(value) : null;
    if (m == null || m.group(1)!.length.isOdd) {
      throw Eip712Exception('$path must be 0x-prefixed hex bytes');
    }
    final hex = m.group(1)!;
    final out = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  /// จำนวนเต็มจาก JSON number / สตริงทศนิยม / สตริง 0x hex
  /// ★ JSON number ที่เกิน 2^53 อาจถูกปัดไปแล้วตอนถอด JSON — ปฏิเสธ ให้เว็บส่งเป็นสตริงแทน
  static BigInt _parseInteger(dynamic value, String path) {
    if (value is int) {
      if (value.abs() > _maxSafeJsonInt) {
        throw Eip712Exception('$path is too large for a JSON number — send it as a string');
      }
      return BigInt.from(value);
    }
    if (value is double) {
      if (!value.isFinite || value != value.truncateToDouble()) {
        throw Eip712Exception('$path must be an integer');
      }
      if (value.abs() > _maxSafeJsonInt) {
        throw Eip712Exception('$path is too large for a JSON number — send it as a string');
      }
      return BigInt.from(value);
    }
    if (value is String) {
      final s = value.trim();
      if (_decimal.hasMatch(s)) return BigInt.parse(s);
      final h = _hex.firstMatch(s);
      if (h != null && h.group(1)!.isNotEmpty) return BigInt.parse(h.group(1)!, radix: 16);
    }
    throw Eip712Exception('$path must be an integer (number, decimal string or 0x hex)');
  }

  static const _maxSafeJsonInt = 9007199254740991; // 2^53 - 1

  static Uint8List _word(BigInt n) {
    final out = Uint8List(32);
    var v = n;
    for (var i = 31; i >= 0 && v > BigInt.zero; i--) {
      out[i] = (v & _byteMask).toInt();
      v = v >> 8;
    }
    return out;
  }

  static final _byteMask = BigInt.from(0xff);
}
