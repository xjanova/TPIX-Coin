/// TPIX Wallet — คำขอจากแอปอื่นทีละอัน + ปุ่มยืนยันกดไม่ได้ 700 ms แรก
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tpix_wallet/services/peer_sign_service.dart';

void main() {
  tearDown(PeerRequestGate.debugReset);

  test('second request while one is open is not run; flag clears after', () async {
    final first = Completer<void>();
    var ranSecond = false;
    final running = PeerRequestGate.run(() => first.future);
    expect(PeerRequestGate.busy, isTrue);
    final second = await PeerRequestGate.run(() async => ranSecond = true);
    expect(second, isNull);
    expect(ranSecond, isFalse);
    first.complete();
    await running;
    expect(PeerRequestGate.busy, isFalse);
  });

  test('a throwing request never leaves the flag stuck', () async {
    await expectLater(PeerRequestGate.run<void>(() async => throw StateError('x')), throwsStateError);
    expect(PeerRequestGate.busy, isFalse);
  });

  test('tryHandle while busy: consumed, nothing shown (callback not trusted = silent)', () async {
    final hold = Completer<void>();
    final running = PeerRequestGate.run(() => hold.future);
    // ไม่ต้องมี context จริง: ระหว่าง busy ไม่แตะ context เลย
    final uri = Uri.parse('tpixwallet://sign-tx?tx=%7B%7D&nonce=abcdef12&callback=evil://x');
    final consumed = await PeerSignService().tryHandle(_FakeContext(), uri);
    expect(consumed, isTrue);
    expect(PeerRequestGate.busy, isTrue, reason: 'คำขอแรกยังเปิดอยู่');
    hold.complete();
    await running;
  });

  testWidgets('PeerArmDelay: disabled for 700 ms, then enabled; timer cancelled on dispose', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: PeerArmDelay(
        builder: (_, armed) => FilledButton(onPressed: armed ? () {} : null, child: const Text('ok')),
      ),
    ));
    FilledButton button() => tester.widget<FilledButton>(find.byType(FilledButton));
    expect(button().onPressed, isNull);
    await tester.pump(const Duration(milliseconds: 600));
    expect(button().onPressed, isNull);
    await tester.pump(const Duration(milliseconds: 150));
    expect(button().onPressed, isNotNull);

    await tester.pumpWidget(MaterialApp(
      home: PeerArmDelay(builder: (_, armed) => Text('$armed')),
    ));
    await tester.pumpWidget(const SizedBox()); // ทิ้งก่อนครบเวลา — ต้องไม่ค้าง timer
  });
}

class _FakeContext extends Fake implements BuildContext {}
