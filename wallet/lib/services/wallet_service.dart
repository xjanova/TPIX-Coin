import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:bip39/bip39.dart' as bip39;
import 'package:flutter/foundation.dart';
import 'package:bip32/bip32.dart' as bip32;
import 'package:crypto/crypto.dart' show Hmac, sha256;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:hex/hex.dart';
import 'package:web3dart/crypto.dart' show bytesToHex, keccak256, keccakAscii, sign;
import 'package:web3dart/web3dart.dart';
import '../models/chain_config.dart';
import '../models/wallet_info.dart';
import '../models/tx_record.dart';
import '../utils/units.dart';
import 'db_service.dart';
import 'explorer_service.dart';
import 'rpc_client.dart';

/// TPIX Chain Configuration
class TpixChain {
  static const int chainId = 4289;
  /// RPC หลัก (แสดงในหน้าตั้งค่า) — การเรียกจริงผ่าน RpcClient.tpix ซึ่งสลับไปตัวสำรองเอง
  static const String rpcUrl = 'https://rpc.tpix.online';
  static const String explorerUrl = 'https://explorer.tpix.online';
  static const String symbol = 'TPIX';
  static const String name = 'TPIX Chain';
  static const int decimals = 18;
}

/// Multi-wallet service for TPIX Chain (up to 128 wallets)
class WalletService {
  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  static const int maxWallets = 128;
  static const String _hdPath = "m/44'/4289'/0'/0/";

  // Storage keys
  static const _keyPin = 'tpix_pin_hash';
  static const _keyWallets = 'tpix_wallets';      // JSON array of WalletInfo
  static const _keyActiveSlot = 'tpix_active_slot';
  static const _keyMnemonic = 'tpix_mnemonic';    // HD seed (shared)
  static const _keyTxHistory = 'tpix_tx_history';  // JSON map { slot: [TxRecord] }
  static const _keyPinSalt = 'tpix_pin_salt';
  static const _keyPinAttempts = 'tpix_pin_attempts';
  static const _keyPinLockUntil = 'tpix_pin_lock_until';
  static const _keyBiometricToken = 'tpix_biometric_token';
  static const _keyHdNext = 'tpix_hd_next'; // HD index ถัดไป (เดินหน้าอย่างเดียว)
  static const int _pbkdf2Iterations = 100000;
  static const int _maxPinAttempts = 5;
  static const int _pinLockoutMinutes = 5;

  // Legacy single-wallet keys (for migration)
  static const _legacyKeyAddress = 'tpix_address';
  static const _legacyKeyPrivateKey = 'tpix_private_key';
  // Note: legacy mnemonic key is same as _keyMnemonic — no migration needed

  EthPrivateKey? _credentials;
  String? _address;
  String? _mnemonic;

  /// seed ใน [_mnemonic] แอปสุ่มขึ้นเองในรอบนี้ (ไม่ใช่ที่ผู้ใช้นำเข้า) — ใช้ตอน [discardUnsavedWallets]
  bool _seedGeneratedHere = false;

  /// nonce ที่เพิ่งใช้ไปต่อ (เชน:ที่อยู่) — กันส่งรัวๆ แล้ว nonce ชนกัน
  /// โดยเฉพาะเมื่อสลับ RPC: โหนดสำรองอาจยังไม่เห็นธุรกรรมที่เพิ่งส่งเข้าโหนดหลัก
  /// มีอายุสั้น — ถ้าธุรกรรมหลุดจาก mempool จะได้กลับไปเชื่อ nonce บนเชน ไม่ค้างช่องว่าง
  final Map<String, ({int next, DateTime at})> _nonceCache = {};
  static const _nonceCacheTtl = Duration(minutes: 2);

  List<WalletInfo> _wallets = [];
  int _activeSlot = -1;

  String? get address => _address;
  String? get mnemonic => _mnemonic;
  bool get isUnlocked => _credentials != null;
  int get activeSlot => _activeSlot;
  List<WalletInfo> get wallets => List.unmodifiable(_wallets);
  int get walletCount => _wallets.length;

  WalletInfo? get activeWallet {
    try {
      return _wallets.firstWhere((w) => w.slot == _activeSlot);
    } catch (_) {
      return _wallets.isNotEmpty ? _wallets.first : null;
    }
  }

  String get shortAddress {
    if (_address == null) return '';
    return '${_address!.substring(0, 6)}...${_address!.substring(_address!.length - 4)}';
  }

  /// RPC ของ TPIX Chain (หลัก + สำรอง)
  RpcClient get _rpc => RpcClient.tpix;

  // ================================================================
  // Multi-Wallet Management
  // ================================================================

  /// Get next available slot (1-128)
  int _nextSlot() {
    final usedSlots = _wallets.map((w) => w.slot).toSet();
    for (int i = 1; i <= maxWallets; i++) {
      if (!usedSlots.contains(i)) return i;
    }
    throw Exception('Maximum $maxWallets wallets reached');
  }

  /// Create a new HD wallet from the shared seed
  ///
  /// คืน 'freshSeed': 'true' เมื่อเครื่องนี้ยังไม่มี seed แล้วเพิ่งสร้าง 12 คำชุดใหม่ตรงนี้
  /// (เช่นผู้ใช้เริ่มจากนำเข้ากุญแจส่วนตัว แล้วกด "เพิ่มกระเป๋า") — ผู้เรียกต้องพาไปจด 12 คำ
  /// ไม่งั้นผู้ใช้ไม่รู้เลยว่ามี seed ใหม่ ทำมือถือหาย = กู้กระเป๋าใบนี้ไม่ได้
  Future<Map<String, String>> createWallet({String? name}) async {
    if (_wallets.length >= maxWallets) {
      throw Exception('Maximum $maxWallets wallets reached');
    }

    // Generate or load mnemonic
    String mnemonic;
    var freshSeed = false;
    if (_mnemonic != null) {
      mnemonic = _mnemonic!;
    } else {
      final stored = await _storage.read(key: _keyMnemonic);
      if (stored != null) {
        mnemonic = stored;
        _mnemonic = stored;
      } else {
        mnemonic = bip39.generateMnemonic(strength: 128); // 12 words
        _mnemonic = mnemonic;
        _seedGeneratedHere = true;
        freshSeed = true;
      }
    }

    final slot = _nextSlot();
    final walletName = name ?? 'Wallet $slot';

    // HD index: เดิมใช้ "จำนวนกระเป๋า HD" → ลบใบแรกแล้วสร้างใหม่ ได้ index ซ้ำกับใบที่ยังอยู่
    // (สองช่อง key เดียวกัน) — ตอนนี้ใช้ตัวนับที่เดินหน้าอย่างเดียว + ข้าม address ที่มีอยู่แล้ว
    // seed ใหม่เริ่มที่ 0 เสมอ ไม่งั้นกู้จาก 12 คำแล้วได้ address คนละใบ (import ใช้ index 0)
    final storedNext = freshSeed ? null : int.tryParse(await _storage.read(key: _keyHdNext) ?? '');
    var hdIndex = freshSeed ? 0 : (storedNext ?? _wallets.where((w) => w.isHD).length);
    final root = bip32.BIP32.fromSeed(bip39.mnemonicToSeed(mnemonic));
    final existing = _wallets.map((w) => w.address.toLowerCase()).toSet();

    late String privateKeyHex;
    late EthPrivateKey credentials;
    late String address;
    for (var tries = 0;; tries++) {
      if (tries > maxWallets) throw Exception('Could not derive a new wallet address');
      final child = root.derivePath("$_hdPath$hdIndex");
      privateKeyHex = HEX.encode(child.privateKey!);
      credentials = EthPrivateKey.fromHex(privateKeyHex);
      address = credentials.address.hex;
      if (!existing.contains(address.toLowerCase())) break;
      hdIndex++;
    }

    // Add wallet info
    final walletInfo = WalletInfo(
      slot: slot,
      name: walletName,
      address: address,
      isHD: true,
    );
    _wallets.add(walletInfo);

    // Set as active
    _activeSlot = slot;
    _credentials = credentials;
    _address = address;

    // Store private key
    await _storage.write(key: 'tpix_pk_$slot', value: privateKeyHex);
    await _storage.write(key: _keyHdNext, value: '${hdIndex + 1}');

    return {
      'mnemonic': mnemonic,
      'address': address,
      'slot': slot.toString(),
      'freshSeed': freshSeed.toString(),
    };
  }

  /// Import wallet from mnemonic (recovers first wallet)
  Future<String> importFromMnemonic(String mnemonic, {String? name}) async {
    if (!bip39.validateMnemonic(mnemonic.trim())) {
      throw Exception('Invalid mnemonic phrase');
    }

    final phrase = mnemonic.trim();
    final seed = bip39.mnemonicToSeed(phrase);
    final root = bip32.BIP32.fromSeed(seed);
    final child = root.derivePath("${_hdPath}0");

    final privateKeyHex = HEX.encode(child.privateKey!);
    final credentials = EthPrivateKey.fromHex(privateKeyHex);

    final slot = _nextSlot();
    final address = credentials.address.hex;

    // Check for duplicate address — ก่อนแตะ _mnemonic: นำเข้าซ้ำแล้วล้ม
    // ต้องไม่ทิ้ง seed ใหม่ไว้ในหน่วยความจำ (save ครั้งถัดไปจะเขียนทับ seed เดิม)
    if (_wallets.any((w) => w.address.toLowerCase() == address.toLowerCase())) {
      throw Exception('Wallet already exists');
    }
    _mnemonic = phrase;
    _seedGeneratedHere = false;

    final walletInfo = WalletInfo(
      slot: slot,
      name: name?.isNotEmpty == true ? name! : 'Wallet $slot',
      address: address,
      isHD: true,
    );
    _wallets.add(walletInfo);
    _activeSlot = slot;
    _credentials = credentials;
    _address = address;

    await _storage.write(key: 'tpix_pk_$slot', value: privateKeyHex);
    await _storage.write(key: _keyHdNext, value: '1'); // seed นี้ใช้ index 0 ไปแล้ว

    return address;
  }

  /// Import wallet from private key
  Future<String> importFromPrivateKey(String privateKey, {String? name}) async {
    final key = privateKey.startsWith('0x') ? privateKey.substring(2) : privateKey;
    final credentials = EthPrivateKey.fromHex(key);

    final slot = _nextSlot();
    final address = credentials.address.hex;

    // Check for duplicate address
    if (_wallets.any((w) => w.address.toLowerCase() == address.toLowerCase())) {
      throw Exception('Wallet already exists');
    }

    final walletInfo = WalletInfo(
      slot: slot,
      name: name?.isNotEmpty == true ? name! : 'Imported $slot',
      address: address,
      isHD: false,
    );
    _wallets.add(walletInfo);
    _activeSlot = slot;
    _credentials = credentials;
    _address = address;

    await _storage.write(key: 'tpix_pk_$slot', value: key);

    return address;
  }

  /// ย้อนออกจากขั้นตอนสร้าง/นำเข้ากระเป๋าครั้งแรก (ยังไม่ตั้ง PIN = ยังไม่มีรายการกระเป๋าในเครื่อง)
  /// → ทิ้งกระเป๋าที่ยังไม่บันทึก ไม่งั้นสร้าง → ย้อนกลับ → นำเข้า 12 คำชุดอื่น
  ///   กระเป๋าจากชุดแรก (ที่ผู้ใช้ไม่ได้สำรองคำไว้) ถูกบันทึกติดไปด้วย
  /// [keepGeneratedSeed] (กดสร้างอีกครั้ง) = seed ที่แอปสุ่มให้ยังเก็บไว้ในหน่วยความจำ
  /// → ได้ 12 คำชุดเดิมที่ผู้ใช้อาจจดไปแล้ว · ไปทางนำเข้า = ทิ้ง seed ด้วย (ไม่งั้น PIN แรกบันทึก
  /// seed ที่ไม่มีใครสำรองไว้เป็น seed หลักของเครื่อง)
  /// คืน true เมื่อมีกระเป๋าถูกทิ้ง · มีกระเป๋าบันทึกในเครื่องแล้ว = ไม่แตะอะไรเลย
  Future<bool> discardUnsavedWallets({bool keepGeneratedSeed = false}) async {
    if (await hasWallet()) return false;
    final slots = _wallets.map((w) => w.slot).toList();
    // ล้างในหน่วยความจำก่อน — ลบ key ช่องไหนล้ม กระเป๋านั้นต้องไม่ค้างในรายการ
    // (ไม่งั้นตั้ง PIN แล้วรายการที่บันทึกมีกระเป๋าที่ key อาจหายไปแล้ว)
    _wallets = [];
    _activeSlot = -1;
    _credentials = null;
    _address = null;
    if (!keepGeneratedSeed || !_seedGeneratedHere) {
      _mnemonic = null;
      _seedGeneratedHere = false;
    }
    if (slots.isEmpty) return false;
    for (final slot in slots) {
      try {
        await _storage.delete(key: 'tpix_pk_$slot');
      } catch (e) {
        debugPrint('discardUnsavedWallets: key delete failed ${e.runtimeType}');
      }
    }
    // HD index เริ่มที่ 0 ใหม่ — ไม่งั้นสร้างอีกครั้งได้ index 1 ซึ่งกู้จาก 12 คำแล้วไม่เจอ
    try {
      await _storage.delete(key: _keyHdNext);
    } catch (e) {
      debugPrint('discardUnsavedWallets: hd index reset failed ${e.runtimeType}');
    }
    return true;
  }

  /// Switch to a different wallet
  Future<void> switchWallet(int slot) async {
    final wallet = _wallets.firstWhere(
      (w) => w.slot == slot,
      orElse: () => throw Exception('Wallet not found'),
    );

    final pk = await _storage.read(key: 'tpix_pk_$slot');
    if (pk == null) throw Exception('Private key not found');

    _credentials = EthPrivateKey.fromHex(pk);
    _address = wallet.address;
    _activeSlot = slot;

    await _storage.write(key: _keyActiveSlot, value: slot.toString());
  }

  /// Rename wallet
  Future<void> renameWallet(int slot, String newName) async {
    final index = _wallets.indexWhere((w) => w.slot == slot);
    if (index == -1) throw Exception('Wallet not found');

    _wallets[index] = WalletInfo(
      slot: _wallets[index].slot,
      name: newName,
      address: _wallets[index].address,
      isHD: _wallets[index].isHD,
      createdAt: _wallets[index].createdAt,
    );
    await _saveWalletList();
  }

  /// Delete a wallet
  Future<void> deleteWalletBySlot(int slot) async {
    final index = _wallets.indexWhere((w) => w.slot == slot);
    if (index == -1) throw Exception('Wallet not found');

    _wallets.removeAt(index);
    // บันทึกรายการก่อน — ถ้าขั้นถัดไปล้ม กระเป๋าที่ลบต้องไม่กลับมาตอนเปิดแอพใหม่
    await _saveWalletList();
    // ย้ายช่องที่ใช้งานไปใบอื่นที่ยังมี key "ก่อน" ลบ key — แอปถูกปิดกลางทาง ต้องไม่เหลือ active slot
    // ที่ชี้ key ที่ลบไปแล้ว (เดิม: PIN ถูกแต่ปลดล็อกไม่ได้ตลอดไป ขึ้นว่า PIN ผิด)
    // ย้ายไม่สำเร็จก็ต้องลบ key ของใบนี้ต่อ — ผู้ใช้สั่งลบแล้ว (ตอนปลดล็อกครั้งหน้าจะหาใบที่มี key เอง)
    if (_activeSlot == slot) {
      _activeSlot = -1;
      _credentials = null;
      _address = null;
      try {
        await _loadActiveCredentials();
      } catch (e) {
        debugPrint('deleteWallet: switch to another wallet failed ${e.runtimeType}');
      }
    }
    await _storage.delete(key: 'tpix_pk_$slot');
    // ช่องนี้จะถูกแจกให้กระเป๋าใหม่ซ้ำ → ล้างข้อมูลที่ผูกกับเลขช่องให้หมด
    // ล้มก็ต้องไปต่อ — ไม่งั้นช่องที่ใช้งานยังชี้กระเป๋าที่ key ถูกลบไปแล้ว
    try {
      await DbService.deleteTxForSlot(slot);
      await DbService.clearSignHistory(slot);
    } catch (e) {
      debugPrint('deleteWallet: slot data cleanup failed ${e.runtimeType}');
    }

    if (_wallets.isEmpty) {
      _activeSlot = -1;
      _credentials = null;
      _address = null;
    }
  }

  // ================================================================
  // Secure Storage
  // ================================================================

  /// Save all wallets + PIN to encrypted storage
  Future<void> saveWallet(String pin) async {
    if (_credentials == null || _address == null) {
      throw Exception('No wallet to save');
    }

    final salt = _generateSalt();
    final pinHash = _hashPin(pin, salt);
    await _storage.write(key: _keyPin, value: pinHash);
    await _storage.write(key: _keyPinSalt, value: salt);

    if (_mnemonic != null) {
      await _storage.write(key: _keyMnemonic, value: _mnemonic);
    }

    await _saveWalletList();
    await _storage.write(key: _keyActiveSlot, value: _activeSlot.toString());
  }

  /// Persist wallet list + active slot (no PIN change)
  Future<void> persistWallets() async {
    await _saveWalletList();
    await _storage.write(key: _keyActiveSlot, value: _activeSlot.toString());
    if (_mnemonic != null) {
      await _storage.write(key: _keyMnemonic, value: _mnemonic);
    }
  }

  /// Save wallet list to storage
  Future<void> _saveWalletList() async {
    final json = jsonEncode(_wallets.map((w) => w.toJson()).toList());
    await _storage.write(key: _keyWallets, value: json);
  }

  /// Save biometric unlock token (call after successful PIN unlock + biometric enable)
  /// Stores a HMAC-derived token from PIN hash, never the raw PIN.
  Future<void> saveBiometricToken(String pin) async {
    // Derive token from the stored PIN hash (not the raw PIN)
    final pinSalt = await _storage.read(key: _keyPinSalt);
    final pinHash = await _storage.read(key: _keyPin);
    if (pinSalt == null || pinHash == null) return;

    final bioSalt = _generateSalt();
    final token = _hashPin(pinHash, bioSalt);
    // Store biometric salt + token, never the raw PIN
    await _storage.write(key: _keyBiometricToken, value: '$bioSalt:$token');
  }

  /// Remove biometric unlock token
  Future<void> clearBiometricToken() async {
    await _storage.delete(key: _keyBiometricToken);
  }

  /// Unlock wallet using biometric token (skips PIN entry)
  /// Compares stored biometric token against PIN hash — never exposes raw PIN.
  Future<bool> unlockWithBiometric() async {
    // ล็อกจาก PIN ผิดหลายครั้ง → ห้ามเลี่ยงด้วยสแกนนิ้ว (บางเครื่องให้ใช้รหัสเครื่องแทนได้)
    // และห้ามให้ทางนี้ล้างตัวนับครั้งที่ผิดทิ้ง
    if (await isPinLocked()) return false;
    final stored = await _storage.read(key: _keyBiometricToken);
    if (stored == null || !stored.contains(':')) return false;
    final parts = stored.split(':');
    if (parts.length != 2) return false;
    final salt = parts[0];
    final storedToken = parts[1];

    // Load PIN hash + salt from secure storage and verify match
    final pinHash = await _storage.read(key: _keyPin);
    final pinSalt = await _storage.read(key: _keyPinSalt);
    if (pinHash == null || pinSalt == null) return false;

    // We need to verify the biometric token was generated from the correct PIN
    // by checking that the stored PIN hash matches what we have on record.
    // Then proceed with the normal unlock flow using the PIN hash directly.
    // Re-derive token from stored PIN: iterate all possible PINs is not feasible,
    // so we store a verification hash derived from the PIN hash itself.
    final verifyToken = _hashPin(pinHash, salt);
    if (!_constantTimeEquals(verifyToken, storedToken)) return false;

    // Biometric token verified — proceed to load wallet data without PIN
    return await _loadWalletData();
  }

  /// Check if PIN is currently locked out
  Future<bool> isPinLocked() async {
    final lockUntilStr = await _storage.read(key: _keyPinLockUntil);
    if (lockUntilStr == null) return false;
    final lockUntil = int.tryParse(lockUntilStr) ?? 0;
    return DateTime.now().millisecondsSinceEpoch < lockUntil;
  }

  /// Get remaining lockout seconds
  Future<int> getPinLockRemaining() async {
    final lockUntilStr = await _storage.read(key: _keyPinLockUntil);
    if (lockUntilStr == null) return 0;
    final lockUntil = int.tryParse(lockUntilStr) ?? 0;
    final remaining = lockUntil - DateTime.now().millisecondsSinceEpoch;
    return remaining > 0 ? (remaining / 1000).ceil() : 0;
  }

  /// Lightweight PIN verification — only checks hash, no wallet loading.
  /// Safe to call from any context without creating a full WalletService instance.
  /// Increments failed attempts and applies lockout like unlockWallet.
  static Future<bool> verifyPin(String pin) async {
    // Check rate limiting
    final lockUntilStr = await _storage.read(key: _keyPinLockUntil);
    if (lockUntilStr != null) {
      final lockUntil = int.tryParse(lockUntilStr) ?? 0;
      if (DateTime.now().millisecondsSinceEpoch < lockUntil) return false;
    }

    final storedPinHash = await _storage.read(key: _keyPin);
    if (storedPinHash == null) return false;

    bool pinCorrect;
    final salt = await _storage.read(key: _keyPinSalt);
    if (salt != null) {
      final computed = _hashPinStatic(pin, salt);
      pinCorrect = _constantTimeEqualsStatic(computed, storedPinHash);
    } else {
      final bytes = utf8.encode(pin + 'tpix_salt_v1');
      var hash = 0;
      for (var byte in bytes) {
        hash = ((hash << 5) - hash + byte) & 0xFFFFFFFF;
      }
      pinCorrect = _constantTimeEqualsStatic(hash.toRadixString(16), storedPinHash);
    }

    if (!pinCorrect) {
      // Increment failed attempts — brute-force protection
      final attemptsStr = await _storage.read(key: _keyPinAttempts) ?? '0';
      final attempts = (int.tryParse(attemptsStr) ?? 0) + 1;
      await _storage.write(key: _keyPinAttempts, value: attempts.toString());
      if (attempts >= _maxPinAttempts) {
        final lockUntil = DateTime.now().millisecondsSinceEpoch +
            (_pinLockoutMinutes * 60 * 1000);
        await _storage.write(key: _keyPinLockUntil, value: lockUntil.toString());
        await _storage.write(key: _keyPinAttempts, value: '0');
      }
      return false;
    }

    // Reset attempts on success
    await _storage.delete(key: _keyPinAttempts);
    await _storage.delete(key: _keyPinLockUntil);
    return true;
  }

  /// Static PBKDF2 hash for verifyPin
  static String _hashPinStatic(String pin, String saltHex) {
    final salt = Uint8List.fromList(HEX.decode(saltHex));
    var key = Uint8List.fromList(utf8.encode(pin));
    for (int i = 0; i < _pbkdf2Iterations; i++) {
      final hmac = Hmac(sha256, key);
      key = Uint8List.fromList(hmac.convert(salt).bytes);
    }
    return HEX.encode(key);
  }

  /// Static constant-time comparison
  static bool _constantTimeEqualsStatic(String a, String b) {
    if (a.length != b.length) return false;
    var result = 0;
    for (int i = 0; i < a.length; i++) {
      result |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return result == 0;
  }

  /// Load wallet from storage (requires PIN)
  Future<bool> unlockWallet(String pin) async {
    // Check rate limiting
    if (await isPinLocked()) return false;

    final storedPinHash = await _storage.read(key: _keyPin);
    if (storedPinHash == null) return false;

    bool pinCorrect;
    final salt = await _storage.read(key: _keyPinSalt);
    if (salt != null) {
      // PBKDF2 format — constant-time comparison
      final computed = _hashPin(pin, salt);
      pinCorrect = _constantTimeEquals(computed, storedPinHash);
    } else {
      // Legacy format — verify then migrate
      final computed = _hashPinLegacy(pin);
      pinCorrect = _constantTimeEquals(computed, storedPinHash);
      if (pinCorrect) {
        // Migrate to PBKDF2
        final newSalt = _generateSalt();
        final newHash = _hashPin(pin, newSalt);
        await _storage.write(key: _keyPin, value: newHash);
        await _storage.write(key: _keyPinSalt, value: newSalt);
      }
    }

    if (!pinCorrect) {
      // Increment failed attempts
      final attemptsStr = await _storage.read(key: _keyPinAttempts) ?? '0';
      final attempts = (int.tryParse(attemptsStr) ?? 0) + 1;
      await _storage.write(key: _keyPinAttempts, value: attempts.toString());
      if (attempts >= _maxPinAttempts) {
        final lockUntil = DateTime.now().millisecondsSinceEpoch +
            (_pinLockoutMinutes * 60 * 1000);
        await _storage.write(key: _keyPinLockUntil, value: lockUntil.toString());
        await _storage.write(key: _keyPinAttempts, value: '0');
      }
      return false;
    }

    // Reset attempts on success
    await _storage.delete(key: _keyPinAttempts);
    await _storage.delete(key: _keyPinLockUntil);

    // Load wallet list
    final walletsJson = await _storage.read(key: _keyWallets);
    if (walletsJson != null) {
      final list = jsonDecode(walletsJson) as List;
      _wallets = list.map((j) => WalletInfo.fromJson(j as Map<String, dynamic>)).toList();
    } else {
      // Migrate from legacy single-wallet storage
      await _migrateLegacy();
    }

    // Load mnemonic
    _mnemonic = await _storage.read(key: _keyMnemonic);

    // Load active slot
    final activeSlotStr = await _storage.read(key: _keyActiveSlot);
    if (activeSlotStr != null) {
      _activeSlot = int.tryParse(activeSlotStr) ?? -1;
    }
    if (_activeSlot == -1 && _wallets.isNotEmpty) {
      _activeSlot = _wallets.first.slot;
    }

    await _loadActiveCredentials();

    return _credentials != null;
  }

  /// โหลด key ของช่องที่ใช้งาน — ช่องนั้นไม่อยู่ในรายการหรือ key หาย (เช่นแอปถูกปิดกลางการลบ
  /// ในรุ่นก่อน) → ใช้ใบแรกที่ยังมี key แล้วจำช่องใหม่ไว้ ไม่งั้น PIN ถูกแต่เข้าแอปไม่ได้ตลอดไป
  Future<void> _loadActiveCredentials() async {
    final slots = [
      if (_wallets.any((w) => w.slot == _activeSlot)) _activeSlot,
      for (final w in _wallets)
        if (w.slot != _activeSlot) w.slot,
    ];
    for (final slot in slots) {
      final pk = await _storage.read(key: 'tpix_pk_$slot');
      if (pk == null) continue;
      _credentials = EthPrivateKey.fromHex(pk);
      if (slot != _activeSlot) {
        debugPrint('unlock: active slot had no key, fell back to another wallet');
        _activeSlot = slot;
        try {
          await _storage.write(key: _keyActiveSlot, value: slot.toString());
        } catch (e) {
          // จำช่องใหม่ไม่ได้ก็ยังเข้าแอปได้ — ครั้งหน้าก็หาใบที่มี key แบบเดียวกันอีก
          debugPrint('unlock: could not store the new active slot ${e.runtimeType}');
        }
      }
      _address = activeWallet?.address;
      return;
    }
  }

  /// Load wallet data from storage (used by biometric unlock after token verification)
  Future<bool> _loadWalletData() async {
    // Load wallet list
    final walletsJson = await _storage.read(key: _keyWallets);
    if (walletsJson != null) {
      final list = jsonDecode(walletsJson) as List;
      _wallets = list.map((j) => WalletInfo.fromJson(j as Map<String, dynamic>)).toList();
    } else {
      await _migrateLegacy();
    }

    // Load mnemonic
    _mnemonic = await _storage.read(key: _keyMnemonic);

    // Load active slot
    final activeSlotStr = await _storage.read(key: _keyActiveSlot);
    if (activeSlotStr != null) {
      _activeSlot = int.tryParse(activeSlotStr) ?? -1;
    }
    if (_activeSlot == -1 && _wallets.isNotEmpty) {
      _activeSlot = _wallets.first.slot;
    }

    await _loadActiveCredentials();

    // Reset failed attempts on successful biometric unlock
    await _storage.delete(key: _keyPinAttempts);
    await _storage.delete(key: _keyPinLockUntil);

    return _credentials != null;
  }

  /// Migrate from legacy single-wallet to multi-wallet storage
  Future<void> _migrateLegacy() async {
    final legacyAddress = await _storage.read(key: _legacyKeyAddress);
    final legacyPK = await _storage.read(key: _legacyKeyPrivateKey);

    if (legacyAddress != null && legacyPK != null) {
      const slot = 1;
      final walletInfo = WalletInfo(
        slot: slot,
        name: 'Wallet 1',
        address: legacyAddress,
        isHD: true,
      );
      _wallets = [walletInfo];
      _activeSlot = slot;

      // Move PK to new key format
      await _storage.write(key: 'tpix_pk_$slot', value: legacyPK);
      await _saveWalletList();
      await _storage.write(key: _keyActiveSlot, value: slot.toString());

      // Clean up legacy keys
      await _storage.delete(key: _legacyKeyAddress);
      await _storage.delete(key: _legacyKeyPrivateKey);
    }
  }

  /// Check if wallet exists in storage
  Future<bool> hasWallet() async {
    final walletsJson = await _storage.read(key: _keyWallets);
    if (walletsJson != null) {
      final list = jsonDecode(walletsJson) as List;
      return list.isNotEmpty;
    }
    // Legacy check
    final address = await _storage.read(key: _legacyKeyAddress);
    return address != null;
  }

  /// Delete ALL wallets
  Future<void> deleteWallet() async {
    // แถวใน SQLite ผูกกับเลขช่อง — ไม่ล้าง = กระเป๋าใหม่ช่อง 1 ได้ประวัติ/โทเค็น/การเซ็นของใบเก่า
    try {
      await DbService.wipeWalletData();
    } catch (e) {
      debugPrint('deleteWallet: db wipe failed ${e.runtimeType}');
    }
    await _storage.deleteAll();
    await DbService.close();
    _credentials = null;
    _address = null;
    _mnemonic = null;
    _wallets = [];
    _activeSlot = -1;
  }

  // ================================================================
  // Transaction History (SQLite)
  // ================================================================

  /// Save a transaction record to SQLite
  Future<void> saveTxRecord(TxRecord tx, {int? slot}) async {
    await DbService.insertTx(tx, slot ?? _activeSlot);
  }

  /// Get transaction history for active wallet from SQLite
  Future<List<TxRecord>> getActiveTxHistory() async {
    // Migrate legacy JSON data on first access
    await _migrateTxToSqlite();
    return DbService.getTxForSlot(_activeSlot);
  }

  /// Migrate legacy JSON tx history from SecureStorage to SQLite (one-time)
  bool _txMigrated = false;
  Future<void> _migrateTxToSqlite() async {
    if (_txMigrated) return;
    _txMigrated = true;

    final json = await _storage.read(key: _keyTxHistory);
    if (json == null) return;

    try {
      final map = jsonDecode(json) as Map<String, dynamic>;
      for (final entry in map.entries) {
        final slot = int.tryParse(entry.key);
        if (slot == null) continue;
        final list = (entry.value as List)
            .map((j) => TxRecord.fromJson(j as Map<String, dynamic>))
            .toList();
        await DbService.insertTxBatch(list, slot);
      }
      // Remove legacy key after successful migration
      await _storage.delete(key: _keyTxHistory);
    } catch (e) {
      // Migration failed — keep legacy data, will retry next time
      debugPrint('TX migration failed: $e');
      _txMigrated = false;
    }
  }

  /// ดึงประวัติล่าสุดของกระเป๋าที่ใช้อยู่
  ///
  /// ใช้ explorer (Blockscout v2) ก่อน — เห็นย้อนหลังได้ไกลกว่าและเห็นการรับโทเค็น ERC-20
  /// (การรับ USDT ไม่ได้อยู่ใน from/to ของธุรกรรม สแกนบล็อกแบบเดิมมองไม่เห็นเลย)
  /// explorer ใช้ไม่ได้ → ถอยไปสแกนบล็อกล่าสุดทาง RPC แบบเดิม
  Future<List<TxRecord>> syncHistory({int blockCount = 50}) async {
    final address = _address;
    if (address == null) return [];
    final slot = _activeSlot;
    final fromExplorer = await ExplorerService.fetchHistory(address);
    if (fromExplorer != null) {
      // ผู้ใช้สลับกระเป๋าระหว่างรอ → ห้ามเอาประวัติของอีกใบไปลงช่องนี้
      if (_address != address || _activeSlot != slot) return [];
      await DbService.upsertTxBatch(fromExplorer, slot);
      return fromExplorer;
    }
    return scanRecentTransactions(blockCount: blockCount);
  }

  /// Scan recent blocks for incoming/outgoing transactions via RPC
  Future<List<TxRecord>> scanRecentTransactions({int blockCount = 50}) async {
    final address = _address;
    if (address == null) return [];
    final slot = _activeSlot;

    final found = <TxRecord>[];
    final addr = address.toLowerCase();

    try {
      final latestBlock = await _rpc.getBlockNumber();
      final startBlock = max(0, latestBlock - blockCount);
      int consecutiveEmpty = 0; // early termination after 10 empty blocks

      for (int i = latestBlock; i >= startBlock; i--) {
        try {
          final block = await _rpc.call(
            'eth_getBlockByNumber',
            ['0x${i.toRadixString(16)}', true],
          );
          if (block is! Map) {
            consecutiveEmpty++;
            if (consecutiveEmpty >= 10) break; // early termination
            continue;
          }

          final txs = block['transactions'] as List? ?? [];
          if (txs.isEmpty) {
            consecutiveEmpty++;
            if (consecutiveEmpty >= 10) break;
            continue;
          }
          consecutiveEmpty = 0; // reset on non-empty block

          final blockTimestamp = block['timestamp'] != null
              ? RpcClient.parseQuantity(block['timestamp']).toInt()
              : DateTime.now().millisecondsSinceEpoch ~/ 1000;

          for (final txData in txs) {
            if (txData is! Map) continue;
            final from = (txData['from'] as String? ?? '').toLowerCase();
            final to = (txData['to'] as String? ?? '').toLowerCase();

            if (from == addr || to == addr) {
              final txHash = txData['hash'] as String;
              // Skip if already in SQLite
              if (await DbService.txExists(txHash, walletSlot: slot)) continue;

              final valueWei = RpcClient.parseQuantity(txData['value'] ?? '0x0');
              final direction = from == addr ? 'sent' : 'received';

              found.add(TxRecord(
                txHash: txHash,
                fromAddress: txData['from'] as String? ?? '',
                toAddress: txData['to'] as String? ?? '',
                value: valueWei.toString(),
                direction: direction,
                status: 'confirmed',
                blockNumber: i,
                timestamp: blockTimestamp,
              ));
            }
          }
        } catch (_) {
          consecutiveEmpty++;
          if (consecutiveEmpty >= 10) break; // stop on repeated failures
        }
      }

      // ผู้ใช้สลับกระเป๋าระหว่างสแกน → ผลนี้เป็นของอีกใบ ทิ้ง
      if (found.isNotEmpty && _address == address && _activeSlot == slot) {
        await DbService.insertTxBatch(found, slot);
      }
    } catch (e) {
      debugPrint('Block scan error: ${e.runtimeType}');
    }

    return found;
  }

  // ================================================================
  // Blockchain Operations
  // ================================================================

  /// ยอด TPIX (wei) ของกระเป๋าที่ใช้อยู่
  ///
  /// ★ ดึงไม่ได้ = throw (ห้ามคืน 0) — ของเดิมคืน 0 แล้วทับยอดล่าสุดที่รู้
  ///   ผู้ใช้เห็นเงินหายเหลือ 0 ทุกครั้งที่เน็ตสะดุด ตอนนี้ provider เก็บยอดเดิม + ติดป้าย "ไม่อัปเดต"
  Future<BigInt> getBalanceWei() async {
    final address = _address;
    if (address == null) throw StateError('No active wallet');
    return _rpc.getBalance(address);
  }

  /// ส่ง TPIX (native) — [amountWei] เป็นหน่วย wei แบบ BigInt (ไม่ผ่าน double)
  ///
  /// [expectedFrom] = ที่อยู่ที่ผู้ใช้เห็นตอนกดยืนยัน — ถ้ากระเป๋าถูกสลับระหว่างนั้น ยกเลิก
  Future<String> sendTPIX({
    required String toAddress,
    required BigInt amountWei,
    String? expectedFrom,
  }) async {
    if (amountWei <= BigInt.zero) throw ArgumentError('amount must be > 0');
    final slot = _activeSlot;
    final sent = await _signAndSend(
      rpc: _rpc,
      chainId: TpixChain.chainId,
      to: toAddress,
      value: amountWei,
      gasPrice: BigInt.zero, // TPIX Chain ไม่มีค่าแก๊ส
      expectedFrom: expectedFrom,
    );

    await _recordSent(
      TxRecord(
        txHash: sent.hash,
        fromAddress: sent.from,
        toAddress: toAddress,
        value: amountWei.toString(),
        direction: 'sent',
        status: 'pending',
      ),
      slot,
    );
    return sent.hash;
  }

  /// บันทึกประวัติหลังส่งขึ้นเชนแล้ว — ห้ามโยน error ต่อ
  ///
  /// ถึงตรงนี้ธุรกรรมออกไปแล้ว ถ้าบันทึกลง DB พัง (ล็อก/ดิสก์เต็ม) แล้วโยนต่อ
  /// หน้าส่งจะขึ้นว่า "ส่งไม่สำเร็จ" ผู้ใช้กดซ้ำ = โอนสองรอบ
  /// ประวัติที่ขาดไปจะกลับมาเองตอน sync กับ explorer
  static Future<void> _recordSent(TxRecord tx, int slot) async {
    try {
      await DbService.insertTx(tx, slot);
    } catch (e) {
      debugPrint('insertTx after broadcast failed: ${e.runtimeType}');
    }
  }

  /// ส่งโทเค็น ERC-20: เรียก transfer(to, amount) ของสัญญาโทเค็น
  ///
  /// - [amount] เป็นหน่วยย่อยของโทเค็น (USDT 6 ทศนิยม → 1 USDT = 1,000,000)
  /// - legacy tx + EIP-155 chainId, gasPrice จาก eth_gasPrice (TPIX = 0),
  ///   gas = ประเมินจริง + เผื่อ 20%
  Future<String> sendToken({
    required String tokenAddress,
    required String tokenSymbol,
    required int tokenDecimals,
    required String toAddress,
    required BigInt amount,
    int chainId = TpixChain.chainId,
    String? expectedFrom,
  }) async {
    if (amount <= BigInt.zero) throw ArgumentError('amount must be > 0');
    final slot = _activeSlot;
    final chain = ChainConfig.byId(chainId);
    final sent = await _signAndSend(
      rpc: RpcClient.forChain(chain),
      chainId: chain.chainId,
      to: tokenAddress,
      data: Units.encodeErc20Transfer(toAddress, amount),
      expectedFrom: expectedFrom,
    );

    // บันทึกเป็น "ส่งโทเค็นให้ผู้รับ" ไม่ใช่ "ส่ง 0 TPIX ให้สัญญา"
    await _recordSent(
      TxRecord(
        txHash: sent.hash,
        fromAddress: sent.from,
        toAddress: toAddress,
        value: amount.toString(),
        direction: 'sent',
        status: 'pending',
        tokenAddress: tokenAddress,
        tokenSymbol: tokenSymbol,
        tokenDecimals: tokenDecimals,
      ),
      slot,
    );
    return sent.hash;
  }

  /// nonce ถัดไป: มากสุดระหว่าง "pending บนเชน" กับ "ตัวที่เราเพิ่งใช้ + 1" (ถ้ายังไม่หมดอายุ)
  Future<int> _nextNonce(RpcClient rpc, int chainId, String address) async {
    final onChain = await rpc.getPendingNonce(address);
    final cached = _nonceCache['$chainId:${address.toLowerCase()}'];
    if (cached != null &&
        DateTime.now().difference(cached.at) < _nonceCacheTtl &&
        cached.next > onChain) {
      return cached.next;
    }
    return onChain;
  }

  void _rememberNonceUsed(int chainId, String address, int nonce) {
    _nonceCache['$chainId:${address.toLowerCase()}'] =
        (next: nonce + 1, at: DateTime.now());
  }

  /// เซ็น + broadcast ธุรกรรมแบบ legacy (เชน TPIX ไม่รองรับ EIP-1559)
  ///
  /// ทางเดียวที่ทุกการส่งใช้ร่วมกัน (TPIX, โทเค็น, สวอป, บริดจ์, WalletConnect, sign-tx)
  /// ผ่าน RpcClient → ถ้า RPC หลักติดต่อไม่ได้ สลับไปตัวสำรองเอง
  /// แต่ถ้าโหนดตอบ error (เช่น insufficient funds) ส่งต่อให้ผู้ใช้เห็นทันที ไม่ยิงซ้ำ
  Future<({String hash, String from})> _signAndSend({
    required RpcClient rpc,
    required int chainId,
    required String to,
    BigInt? value,
    Uint8List? data,
    int? maxGas,
    BigInt? gasPrice,
    String? expectedFrom,
  }) async {
    // จับกุญแจ + ที่อยู่ไว้ตั้งแต่ต้น — ระหว่าง await ข้างล่างผู้ใช้อาจสลับกระเป๋า
    // ธุรกรรมต้องเซ็นด้วยกระเป๋าใบที่ผู้ใช้กดยืนยันเท่านั้น
    final credentials = _credentials;
    final from = _address;
    if (credentials == null || from == null) {
      throw Exception('Wallet not unlocked');
    }
    if (expectedFrom != null && expectedFrom.toLowerCase() != from.toLowerCase()) {
      throw const WalletChangedException();
    }

    final txValue = value ?? BigInt.zero;
    final price = gasPrice ?? await rpc.getGasPrice();
    final gas = maxGas ??
        Units.addGasMargin(
            await _estimateGas(rpc, from: from, to: to, value: txValue, data: data));

    // เชนที่มีค่าแก๊ส: เช็กก่อนว่ามี native พอจ่ายค่าแก๊ส (+ มูลค่าที่ส่ง)
    // ไม่งั้นผู้ใช้ได้ error ดิบจากโหนดแทนข้อความที่เข้าใจได้
    if (price > BigInt.zero) {
      final native = await rpc.getBalance(from);
      if (native < txValue + price * BigInt.from(gas)) {
        throw const InsufficientGasException();
      }
    }

    final nonce = await _nextNonce(rpc, chainId, from);
    final tx = Transaction(
      from: EthereumAddress.fromHex(from),
      to: EthereumAddress.fromHex(to),
      value: EtherAmount.inWei(txValue),
      data: data ?? Uint8List(0),
      gasPrice: EtherAmount.inWei(price),
      maxGas: gas,
      nonce: nonce,
    );
    final signed = signTransactionRaw(tx, credentials, chainId: chainId);
    // hash ของธุรกรรม legacy = keccak256(raw ที่เซ็นแล้ว) — รู้ได้ก่อนส่ง
    final localHash = bytesToHex(keccak256(signed), include0x: true);

    String hash;
    try {
      final result = await rpc.call('eth_sendRawTransaction', [
        bytesToHex(signed, include0x: true, padToEvenLength: true),
      ]);
      hash = result is String && result.isNotEmpty ? result : localHash;
    } on RpcException catch (e) {
      // RPC หลักรับไปแล้วแต่ตอบไม่ทัน → ยิงซ้ำไปโหนดสำรองได้ "already known"
      // หรือขุดไปแล้วได้ "nonce too low" — ถ้าเชนมีธุรกรรมนี้จริง = ส่งสำเร็จ
      if (_maybeAlreadySent(e.message) && await _txExists(rpc, localHash)) {
        hash = localHash;
      } else {
        rethrow;
      }
    }
    _rememberNonceUsed(chainId, from, nonce);
    return (hash: hash, from: from);
  }

  static bool _maybeAlreadySent(String message) {
    final m = message.toLowerCase();
    return m.contains('already known') ||
        m.contains('known transaction') ||
        m.contains('nonce too low') ||
        m.contains('already imported');
  }

  Future<bool> _txExists(RpcClient rpc, String hash) async {
    try {
      return await rpc.call('eth_getTransactionByHash', [hash]) != null;
    } catch (_) {
      return false;
    }
  }

  Future<int> _estimateGas(
    RpcClient rpc, {
    required String from,
    required String to,
    required BigInt value,
    Uint8List? data,
  }) async {
    final params = <String, String>{
      'from': from,
      'to': to,
      if (value > BigInt.zero) 'value': '0x${value.toRadixString(16)}',
      if (data != null && data.isNotEmpty) 'data': bytesToHex(data, include0x: true),
    };
    return RpcClient.parseQuantity(await rpc.call('eth_estimateGas', [params])).toInt();
  }

  // ================================================================
  // Cross-Chain EVM Transactions
  // ================================================================

  /// Sign and send a transaction on ANY EVM chain
  /// Used by swap (DEX routers on BSC/Polygon/ETH), bridge, WalletConnect, peer sign-tx
  /// The same HD-derived private key works on all EVM chains
  /// [rpcUrl] ของเชนที่รู้จัก → ได้ RPC สำรองของเชนนั้นด้วย (RpcClient.forUrl)
  /// [historyAs] = แถวที่ควรโชว์ในประวัติแทนค่าเริ่มต้น (เช่น โอน USDT เข้าสะพาน = "ส่ง 25 USDT"
  /// ไม่ใช่ "ส่ง 0 BNB ให้สัญญา") — ไม่ส่ง = บันทึกแบบเดิม
  Future<String> sendEvmTransaction({
    required String rpcUrl,
    required int chainId,
    required String toAddress,
    BigInt? value,
    Uint8List? data,
    int? maxGas,
    BigInt? gasPrice,
    String? expectedFrom,
    TxHistoryOverride? historyAs,
  }) async {
    final slot = _activeSlot;
    final sent = await _signAndSend(
      rpc: RpcClient.forUrl(rpcUrl, chainId: chainId),
      chainId: chainId,
      to: toAddress,
      value: value,
      data: data,
      maxGas: maxGas,
      gasPrice: gasPrice,
      expectedFrom: expectedFrom,
    );

    // Store cross-chain transaction locally so it appears in history
    // เชนอื่นเก็บสัญลักษณ์/ทศนิยมของเชนนั้น ไม่งั้นประวัติโชว์ BNB เป็น "TPIX"
    final chain = chainId == TpixChain.chainId ? null : ChainConfig.byId(chainId);
    await _recordSent(
      historyAs != null
          ? TxRecord(
              txHash: sent.hash,
              fromAddress: sent.from,
              toAddress: historyAs.to,
              value: historyAs.value.toString(),
              direction: 'sent',
              status: 'pending',
              tokenAddress: historyAs.tokenAddress,
              tokenSymbol: historyAs.symbol,
              tokenDecimals: historyAs.decimals,
            )
          : TxRecord(
              txHash: sent.hash,
              fromAddress: sent.from,
              toAddress: toAddress,
              value: (value ?? BigInt.zero).toString(),
              direction: 'sent',
              status: 'pending',
              tokenSymbol: chain?.symbol,
              tokenDecimals: chain?.decimals,
            ),
      slot,
    );
    return sent.hash;
  }

  /// ค่าธรรมเนียมเครือข่ายสูงสุดของธุรกรรมที่เว็บ/แอปอื่นขอ — โชว์ก่อนผู้ใช้กดยืนยัน
  /// คิดแบบเดียวกับตอนส่งจริง ([_signAndSend]): ราคาแก๊สของโหนด × (gas ที่ขอมา หรือที่ประเมิน + 20%)
  /// ประเมินแก๊สทุกครั้งแม้มี [maxGas] — โหนดบอกได้ก่อนว่าสัญญาจะ revert (โยน RpcException ให้ผู้เรียกเตือน)
  /// [affordable] = มีเหรียญหลักพอจ่าย มูลค่าที่ส่ง + ค่าแก๊สสูงสุด (เช็กเดียวกับ [_signAndSend])
  Future<({BigInt gasPrice, int gas, bool affordable})> quoteEvmFee({
    required String rpcUrl,
    required int chainId,
    required String from,
    required String toAddress,
    BigInt? value,
    Uint8List? data,
    int? maxGas,
  }) async {
    final rpc = RpcClient.forUrl(rpcUrl, chainId: chainId);
    final txValue = value ?? BigInt.zero;
    final price = await rpc.getGasPrice();
    final estimate = await _estimateGas(rpc, from: from, to: toAddress, value: txValue, data: data);
    final gas = maxGas ?? Units.addGasMargin(estimate);
    final affordable = price == BigInt.zero || await rpc.getBalance(from) >= txValue + price * BigInt.from(gas);
    return (gasPrice: price, gas: gas, affordable: affordable);
  }

  /// Wait for a transaction to be confirmed on any EVM chain
  /// Returns 'confirmed' or 'failed', or null if still pending / unreachable
  Future<String?> checkEvmTxStatus(String rpcUrl, String txHash) =>
      _receiptStatus(RpcClient.forUrl(rpcUrl), txHash);

  static Future<String?> _receiptStatus(RpcClient rpc, String txHash) async {
    try {
      final result = await rpc.call('eth_getTransactionReceipt', [txHash]);
      if (result is! Map) return null; // still pending
      final statusHex = result['status'] as String?;
      if (statusHex == null) return null; // status unknown, treat as pending
      return statusHex == '0x1' ? 'confirmed' : 'failed';
    } catch (_) {
      return null;
    }
  }

  // ================================================================
  // Message Signing (EIP-191)
  // ================================================================

  /// Sign a personal message (EIP-191) for wallet verification.
  /// Returns 0x-prefixed hex signature (65 bytes = 130 hex chars).
  /// Used by WalletAuthService for challenge-sign-verify flow.
  String signPersonalMessage(String message) =>
      signPersonalMessageBytes(Uint8List.fromList(utf8.encode(message)));

  /// เซ็น "ไบต์ดิบ" แบบ EIP-191 — personal_sign ของ WalletConnect ส่งข้อความมาเป็น 0x-hex
  /// ต้องเซ็นไบต์ตามนั้นเป๊ะ (ถอดเป็น UTF-8 แล้วเข้ารหัสกลับ = ไบต์ที่ไม่ใช่ UTF-8 เพี้ยน ลายเซ็นใช้ไม่ได้)
  ///
  /// [expectedAddress] = กระเป๋าที่เว็บขอให้เซ็น — ไม่ตรงกับใบที่เปิดอยู่ → [WalletChangedException] ไม่เซ็น
  String signPersonalMessageBytes(Uint8List message, {String? expectedAddress}) {
    // จับกุญแจ + ที่อยู่ไว้ก่อน — กันสลับกระเป๋าระหว่างเช็กกับเซ็น
    final credentials = _credentials;
    final from = _address;
    if (credentials == null) throw Exception('Wallet not unlocked');
    if (expectedAddress != null && (from == null || expectedAddress.toLowerCase() != from.toLowerCase())) {
      throw const WalletChangedException();
    }
    return signPersonalBytesWith(credentials, message);
  }

  /// EIP-191 ด้วยกุญแจที่ให้มา → 0x + r(32) s(32) v(1) — v เป็น 27/28 เสมอ
  /// (เซิร์ฟเวอร์ของ TPIX TRADE / MetaMask ทำ ecrecover โดยรับแค่ 27/28)
  @visibleForTesting
  static String signPersonalBytesWith(EthPrivateKey credentials, Uint8List message) {
    final signature = credentials.signPersonalMessageToUint8List(message);
    if (signature.last < 27) {
      signature[signature.length - 1] += 27;
    }
    return '0x${HEX.encode(signature)}';
  }

  /// เซ็น digest 32 ไบต์ตรง ๆ (ไม่มี prefix ของ EIP-191) — ใช้กับ EIP-712 (eth_signTypedData_v4)
  /// ★ ห้ามเปิดให้เว็บส่ง digest มาเอง: digest ต้องคำนวณในแอปจาก typed data ที่ผู้ใช้เห็นเท่านั้น
  ///
  /// [expectedAddress] = กระเป๋าที่เว็บขอให้เซ็น — ไม่ตรงกับใบที่เปิดอยู่ → [WalletChangedException] ไม่เซ็น
  /// ★ บังคับระบุเสมอ — ผู้เรียกใหม่ข้ามการตรวจกระเป๋าไม่ได้
  String signTypedDataDigest(Uint8List digest, {required String expectedAddress}) {
    final credentials = _credentials;
    final from = _address;
    if (credentials == null) throw Exception('Wallet not unlocked');
    if (from == null || expectedAddress.toLowerCase() != from.toLowerCase()) {
      throw const WalletChangedException();
    }
    return signDigestWith(credentials, digest);
  }

  /// secp256k1 บน digest ที่ให้มา → 0x + r(32) s(32) v(1) · v = 27/28 (รูปแบบเดียวกับ personal_sign)
  @visibleForTesting
  static String signDigestWith(EthPrivateKey credentials, Uint8List digest) {
    if (digest.length != 32) throw ArgumentError('digest must be 32 bytes');
    final sig = sign(digest, credentials.privateKey);
    final out = Uint8List(65)
      ..setRange(0, 32, _uint256Bytes(sig.r))
      ..setRange(32, 64, _uint256Bytes(sig.s));
    out[64] = sig.v < 27 ? sig.v + 27 : sig.v;
    return '0x${HEX.encode(out)}';
  }

  static Uint8List _uint256Bytes(BigInt n) {
    final out = Uint8List(32);
    var v = n;
    for (var i = 31; i >= 0 && v > BigInt.zero; i--) {
      out[i] = (v & BigInt.from(0xff)).toInt();
      v = v >> 8;
    }
    return out;
  }

  // ================================================================
  // Transaction Status Polling
  // ================================================================

  /// Check if a TX is confirmed on-chain (ผ่าน RPC หลัก/สำรอง)
  /// [chainId] = เชนที่ส่งจริง — USDT บน BSC ถามหา receipt ที่ TPIX Chain จะไม่เจอตลอดไป
  Future<String?> checkTransactionStatus(String txHash, {int chainId = TpixChain.chainId}) =>
      _receiptStatus(
        chainId == TpixChain.chainId ? _rpc : RpcClient.forChain(ChainConfig.byId(chainId)),
        txHash,
      );

  /// Update a TX record status in SQLite
  Future<void> updateTxStatus(String txHash, String newStatus, {int? slot}) async {
    await DbService.updateTxStatus(txHash, newStatus);
  }

  /// ถามผลของธุรกรรมที่เราส่งและยังขึ้นว่ารอ — คืน true เมื่อมีแถวเปลี่ยน
  ///
  /// ประวัติไม่ได้เก็บว่าแถวไหนอยู่เชนไหน จึงถามทุกเชน: hash เดียวมีได้เชนเดียว (EIP-155)
  /// เชนที่ไม่มีใบเสร็จ/ติดต่อไม่ได้ = ไม่รู้ผล คงสถานะรอไว้ · ถามแค่ [limit] แถวใหม่สุดต่อรอบ
  Future<bool> resolvePendingTxs({int limit = 10}) async {
    final pending = (await getActiveTxHistory())
        .where((t) => t.status == 'pending' && t.direction == 'sent')
        .take(limit)
        .toList();
    final changed = await Future.wait(pending.map((t) async {
      final results = await Future.wait(
          ChainConfig.all.map((c) => checkTransactionStatus(t.txHash, chainId: c.chainId)));
      final status = results.nonNulls.firstOrNull;
      if (status == null) return false;
      await updateTxStatus(t.txHash, status);
      return true;
    }));
    return changed.contains(true);
  }

  // ================================================================
  // Helpers
  // ================================================================

  /// PBKDF2-HMAC-SHA256 PIN hashing
  String _hashPin(String pin, String saltHex) {
    final salt = Uint8List.fromList(HEX.decode(saltHex));
    var key = Uint8List.fromList(utf8.encode(pin));

    for (int i = 0; i < _pbkdf2Iterations; i++) {
      final hmac = Hmac(sha256, key);
      key = Uint8List.fromList(hmac.convert(salt).bytes);
    }
    return HEX.encode(key);
  }

  /// Generate random salt
  String _generateSalt() {
    final rng = Random.secure();
    final salt = Uint8List(16);
    for (int i = 0; i < 16; i++) {
      salt[i] = rng.nextInt(256);
    }
    return HEX.encode(salt);
  }

  /// Constant-time string comparison (prevents timing attacks)
  bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var result = 0;
    for (int i = 0; i < a.length; i++) {
      result |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return result == 0;
  }

  /// Legacy weak hash (for migration detection)
  String _hashPinLegacy(String pin) {
    final bytes = utf8.encode(pin + 'tpix_salt_v1');
    var hash = 0;
    for (var byte in bytes) {
      hash = ((hash << 5) - hash + byte) & 0xFFFFFFFF;
    }
    return hash.toRadixString(16);
  }

  /// ตรวจที่อยู่ EVM + checksum แบบ EIP-55 เมื่อเป็นตัวพิมพ์ผสม
  ///
  /// ★ EIP-55 ใช้ keccak256 ไม่ใช่ sha256 — ของเดิมใช้ sha256 ทำให้ที่อยู่ที่
  ///   checksum ถูกต้อง (ก๊อปมาจาก MetaMask / explorer) ถูกปฏิเสธว่า "ที่อยู่ไม่ถูกต้อง"
  ///   ทั้งที่ผิดคือตัวตรวจของเราเอง
  /// ตัวเล็กล้วน / ตัวใหญ่ล้วน = ไม่มี checksum ให้ตรวจ → ผ่าน (ตามสเปก EIP-55)
  static bool isValidAddress(String address) {
    if (!RegExp(r'^0x[0-9a-fA-F]{40}$').hasMatch(address)) return false;
    final hex = address.substring(2);
    if (hex == hex.toLowerCase() || hex == hex.toUpperCase()) return true;
    // ตัวพิมพ์ผสม → ต้องตรงกับ checksum: nibble ของ keccak256(hex ตัวเล็ก) >= 8 = ตัวใหญ่
    final hashHex = bytesToHex(keccakAscii(hex.toLowerCase()));
    for (int i = 0; i < 40; i++) {
      final ch = hex[i];
      // ตัวเลข 0-9 ไม่มีตัวพิมพ์ ข้ามได้
      if (ch.toUpperCase() == ch.toLowerCase()) continue;
      final upper = int.parse(hashHex[i], radix: 16) >= 8;
      if (upper ? ch != ch.toUpperCase() : ch != ch.toLowerCase()) return false;
    }
    return true;
  }

  /// Parse and sanitize ethereum: URI or plain address from QR code
  static String? parseAddressFromQR(String raw) {
    String address = raw.trim();
    if (address.toLowerCase().startsWith('ethereum:')) {
      address = address.substring('ethereum:'.length);
      // EIP-681 ยอมให้มี pay- นำหน้า — ไม่ตัดออก = QR ร้านแบบนี้อ่านที่อยู่ไม่ออก
      if (address.toLowerCase().startsWith('pay-')) address = address.substring(4);
      // ตัดส่วนท้าย: @chainId, /transfer (เรียกฟังก์ชัน), ?value=...
      final end = address.indexOf(RegExp(r'[@/?]'));
      if (end != -1) address = address.substring(0, end);
    }
    // Strict regex validation
    if (RegExp(r'^0x[0-9a-fA-F]{40}$').hasMatch(address)) {
      return address;
    }
    return null; // invalid
  }

  void lock() {
    _credentials = null;
  }

  void dispose() {
    _credentials = null;
  }
}

/// แถวประวัติที่ผู้เรียกอยากให้บันทึกแทนค่าเริ่มต้นของ sendEvmTransaction
///
/// ใช้เมื่อธุรกรรมคือ "เรียกสัญญา" แต่ความหมายต่อผู้ใช้คือการย้ายเงิน
/// (โอน USDT เข้าสะพาน / เผา wTPIX) — [value] หน่วยย่อยของ [symbol] · [decimals]
/// [symbol] null = เหรียญหลัก TPIX (ค่าเริ่มต้นของ TxRecord)
typedef TxHistoryOverride = ({
  String to,
  BigInt value,
  String? tokenAddress,
  String? symbol,
  int? decimals,
});

/// กระเป๋าที่ใช้อยู่ไม่ใช่ใบที่ผู้ใช้กดยืนยัน (สลับกระเป๋าระหว่างกำลังส่ง) → ยกเลิกการส่ง
class WalletChangedException implements Exception {
  const WalletChangedException();
  @override
  String toString() => 'Active wallet changed — transaction cancelled';
}

/// เชนที่มีค่าแก๊ส แต่ยอดเหรียญหลักไม่พอจ่ายค่าแก๊ส
class InsufficientGasException implements Exception {
  const InsufficientGasException();
  @override
  String toString() => 'Insufficient balance for network fee';
}
