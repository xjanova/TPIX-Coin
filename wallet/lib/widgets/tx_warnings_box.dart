/// TPIX Wallet — กล่องคำเตือนของธุรกรรมที่เว็บ/แอปอื่นขอให้เซ็น (ธีมคลาสสิก)
///
/// ใช้ร่วม: การ์ดคำขอ WalletConnect และหน้ายืนยันลิงก์ tpixwallet://sign-tx
/// ข้อความมาจาก [TxDecoder.describe] (ธีม Obsidian ใช้ ObsidianNotice แทน)
///
/// Developed by Xman Studio
library;

import 'package:flutter/material.dart';

import '../core/theme.dart';
import '../core/themes/tokens.dart';

class TxWarningsBox extends StatelessWidget {
  final List<String> warnings;

  /// true = เสี่ยงสูง (แดง) · false = ควรระวัง (เหลือง)
  final bool danger;

  const TxWarningsBox({super.key, required this.warnings, required this.danger});

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final color = danger ? AppTheme.danger : AppTheme.warm;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(TpixRadius.xs),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final w in warnings)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.warning_amber_rounded, size: 16, color: color),
                  const SizedBox(width: TpixGap.xs),
                  Expanded(
                    child: Text(
                      w,
                      style: TextStyle(
                        // เหลืองบนพื้นสว่างอ่านยาก — ระดับระวังใช้สีตัวอักษรปกติ ไอคอน/กรอบเป็นสีเตือน
                        color: danger ? AppTheme.danger : c.text,
                        fontSize: 12.5,
                        height: 1.4,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
