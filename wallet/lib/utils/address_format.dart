/// TPIX Wallet — รูปแบบที่อยู่กระเป๋าที่ส่งออกไปให้คนอื่นใช้ (โชว์ / คัดลอก / QR)
///
/// 🔴 ที่มา (2026-12-01): web3dart `EthereumAddress.hex` คืนที่อยู่ตัวเล็กทั้งหมด
/// แอปเก็บและส่งออกที่อยู่แบบนั้นทุกจุด บอสเอาไปวางในหน้าถอน BEP20 ของ Bitkub
/// แล้วขึ้นว่า "ที่อยู่ไม่รองรับ" — ผู้ต้องสงสัยหลักคือการตรวจ checksum EIP-55 แบบเข้ม
/// (เช่น `checkAddressChecksum` ของ web3.js ไม่ผ่านกับตัวเล็กล้วน) ยังไม่ได้ยืนยันกับ Bitkub
/// ส่วน MetaMask / Trust Wallet ส่งออกแบบ checksum เสมอ เราจึงทำตามมาตรฐานเดียวกัน
///
/// ใช้เฉพาะขาออกเท่านั้น — ค่าใน `WalletProvider.address` และฐานข้อมูลยังเป็นตัวเล็ก
/// เพราะคีย์ข้อมูลหลายจุดผูกกับที่อยู่ตัวเล็ก (เปลี่ยนแล้วข้อมูลเดิมหาไม่เจอ)
///
/// Developed by Xman Studio
library;

import 'package:web3dart/web3dart.dart';

/// ที่อยู่แบบ EIP-55 (ตัวเล็กผสมตัวใหญ่ตาม checksum) — อ่านไม่ออกคืนค่าเดิม ไม่โยน error
String checksumAddress(String address) {
  try {
    return EthereumAddress.fromHex(address.trim()).hexEip55;
  } catch (_) {
    return address;
  }
}
