/// TPIX Wallet — การ์ดคำขอ WalletConnect: ข้อความเซ็นครบ (ไม่ตัด) + ต้องเลื่อนอ่านจนจบก่อนยืนยัน
/// + กันแตะพลาดตอนคำขอใหม่ขึ้น · กระเป๋าที่เซ็นต้องอยู่ใน session
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:reown_walletkit/reown_walletkit.dart';
import 'package:tpix_wallet/core/locale_provider.dart';
import 'package:tpix_wallet/core/themes/theme_bundle.dart';
import 'package:tpix_wallet/screens/dapp_connect_screen.dart';
import 'package:tpix_wallet/services/walletconnect_service.dart';
import 'package:tpix_wallet/services/wc_request_rules.dart';
import 'package:tpix_wallet/widgets/obsidian/obsidian.dart';

import 'support/test_theme.dart';

const _a = '0x1111111111111111111111111111111111111111';
const _b = '0x2222222222222222222222222222222222222222';

Widget _harness(ThemeId theme, WalletConnectService wc) => MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => LocaleProvider()),
        ChangeNotifierProvider.value(value: wc),
      ],
      child: MaterialApp(theme: testTheme(themeId: theme), home: const DAppConnectScreen()),
    );

SessionRequestEvent _sign(int id, String message) =>
    SessionRequestEvent(id, 'ab' * 32, 'personal_sign', 'eip155:4289', [message], TransportType.relay);

void main() {
  final l = LocaleProvider();

  group('WcRequestRules.sessionAllows', () {
    test('signer must be one of the session accounts (any case)', () {
      final accounts = ['eip155:4289:$_a', 'eip155:56:$_a'];
      expect(WcRequestRules.sessionAllows(sessionAccounts: accounts, signer: _a.toUpperCase().replaceAll('0X', '0x')).allowed,
          isTrue);
      final other = WcRequestRules.sessionAllows(sessionAccounts: accounts, signer: _b);
      expect(other.allowed, isFalse);
      expect(other.expected, _a);
    });

    test('no session / no signer = not allowed', () {
      expect(WcRequestRules.sessionAllows(sessionAccounts: null, signer: _a).allowed, isFalse);
      expect(WcRequestRules.sessionAllows(sessionAccounts: const [], signer: _a).expected, isNull);
      expect(WcRequestRules.sessionAllows(sessionAccounts: ['eip155:1:$_a'], signer: null).allowed, isFalse);
      expect(WcRequestRules.sessionAllows(sessionAccounts: ['solana:x:$_a', 'eip155:1:bad'], signer: _a).allowed, isFalse);
    });

    test('decideIntake: personal_sign without an address from a wallet outside the session = 4100', () {
      final intake = WcRequestRules.decideIntake(
        method: 'personal_sign',
        params: ['0x68656c6c6f'],
        supportedChainIds: {4289},
        activeAddress: _b,
        checkSession: true,
        sessionAccounts: ['eip155:4289:$_a'],
      );
      expect(intake, isA<WcAutoReject>());
      final reject = intake as WcAutoReject;
      expect(reject.code, WcRequestRules.walletChangedCode);
      expect(reject.walletExpected, _a);
    });

    test('decideIntake: request naming the active wallet that was never in the session = 4100', () {
      final intake = WcRequestRules.decideIntake(
        method: 'personal_sign',
        params: ['0x68656c6c6f', _b],
        supportedChainIds: {4289},
        activeAddress: _b,
        checkSession: true,
        sessionAccounts: ['eip155:4289:$_a'],
      );
      expect(intake, isA<WcAutoReject>());
    });

    test('decideIntake: session wallet = ask the user; session not found = reject', () {
      WcIntake run(List<String>? accounts) => WcRequestRules.decideIntake(
            method: 'personal_sign',
            params: ['0x68656c6c6f'],
            supportedChainIds: {4289},
            activeAddress: _a,
            checkSession: true,
            sessionAccounts: accounts,
          );
      expect(run(['eip155:4289:$_a']), isA<WcAskUser>());
      expect(run(null), isA<WcAutoReject>());
    });

    test('service uses the injected session lookup', () {
      final wc = WalletConnectService(sessionAccounts: (topic) => topic == 't1' ? ['eip155:56:$_a'] : null);
      addTearDown(wc.dispose);
      expect(wc.debugSessionBinding('t1', _a).allowed, isTrue);
      expect(wc.debugSessionBinding('t1', _b).allowed, isFalse);
      expect(wc.debugSessionBinding('missing', _a).allowed, isFalse);
    });
  });

  for (final theme in [ThemeId.liquid, ThemeId.obsidian]) {
    bool confirmEnabled(WidgetTester tester) {
      final label = find.text(l.t('wc.confirm'));
      if (theme == ThemeId.obsidian) {
        return tester.widget<ObsidianButton>(find.ancestor(of: label, matching: find.byType(ObsidianButton))).onPressed !=
            null;
      }
      return tester.widget<GestureDetector>(find.ancestor(of: label, matching: find.byType(GestureDetector)).first).onTap !=
          null;
    }

    testWidgets('long message: shown in full, Confirm locked until scrolled to the end (${theme.key})', (tester) async {
      tester.view.physicalSize = const Size(1080, 4000);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);
      final long = '${List.generate(80, (i) => 'line $i of the message').join('\n')}\nTHE-LAST-LINE';
      final wc = WalletConnectService()..debugAddRequest(_sign(1, long));
      addTearDown(wc.dispose);
      await tester.pumpWidget(_harness(theme, wc));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1)); // พ้นช่วงกันแตะพลาดของคำขอใหม่

      final text = tester.widget<Text>(find.byKey(const ValueKey('wc-msg-text')));
      expect(text.data, contains('THE-LAST-LINE'), reason: 'ข้อความต้องครบ ไม่ถูกตัด');
      expect(text.maxLines, isNull);
      expect(find.byKey(const ValueKey('wc-msg-hint')), findsOneWidget);
      expect(confirmEnabled(tester), isFalse, reason: 'ยังไม่ได้เลื่อนอ่านจนจบ');

      await tester.drag(find.byKey(const ValueKey('wc-msg-1')), const Offset(0, -5000));
      await tester.pump();
      await tester.pump();
      expect(confirmEnabled(tester), isTrue, reason: 'เลื่อนถึงท้ายแล้ว');
    });

    testWidgets('short message: no hint, Confirm enabled (${theme.key})', (tester) async {
      tester.view.physicalSize = const Size(1080, 4000);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);
      final wc = WalletConnectService()..debugAddRequest(_sign(2, 'Sign in to tpix.online'));
      addTearDown(wc.dispose);
      await tester.pumpWidget(_harness(theme, wc));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byKey(const ValueKey('wc-msg-hint')), findsNothing);
      expect(confirmEnabled(tester), isTrue);
    });

    testWidgets('new head request: Confirm disabled for the first 700 ms (${theme.key})', (tester) async {
      tester.view.physicalSize = const Size(1080, 4000);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);
      final wc = WalletConnectService()..debugAddRequest(_sign(3, 'hello'));
      addTearDown(wc.dispose);
      await tester.pumpWidget(_harness(theme, wc));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(confirmEnabled(tester), isFalse, reason: 'เพิ่งขึ้น — กันแตะพลาด');
      await tester.pump(const Duration(milliseconds: 500));
      expect(confirmEnabled(tester), isTrue);
    });
  }
}
