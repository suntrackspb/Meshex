import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meshex/app/link_badge.dart';
import 'package:meshex/app/providers.dart';
import 'package:meshex/core/radio/journal.dart';
import 'package:meshex/core/radio/radio_session.dart';
import 'package:meshex/data/database.dart';
import 'package:meshex/features/settings/mirror_settings_page.dart';
import 'package:meshex/l10n/l10n.dart';
import 'package:meshex/mirror/mirror_capabilities.dart';
import 'package:meshex/mirror/mirror_config.dart';

void main() {
  testWidgets('ten taps in ten seconds reveal capabilities until leaving', (
    tester,
  ) async {
    final db = AppDatabase(NativeDatabase.memory());
    final journal = Journal();
    final tabActive = ValueNotifier(true);
    addTearDown(db.close);
    addTearDown(journal.dispose);
    addTearDown(tabActive.dispose);

    const responseJson = '{\n  "future_feature": true\n}';
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          radioProvider.overrideWith((_) => RadioSession(journal)),
          linkNodeProvider.overrideWith((_) => Stream.value(null)),
          mirrorConfigProvider.overrideWithValue(
            const AsyncData(MirrorConfig.off),
          ),
          mirrorRealtimeProvider.overrideWith((_) => null),
          hiddenChannelsProvider.overrideWith((_) => Stream.value({})),
          mirrorCapabilitiesLoadProvider.overrideWith(
            (_) async => (
              capabilities: MirrorCapabilities.none,
              refreshed: true,
              responseJson: responseJson,
            ),
          ),
        ],
        child: MaterialApp(
          home: ValueListenableBuilder<bool>(
            valueListenable: tabActive,
            builder: (_, active, child) =>
                TickerMode(enabled: active, child: child!),
            child: const MirrorSettingsPage(),
          ),
        ),
      ),
    );

    final strings = tester.element(find.byType(MirrorSettingsPage)).l10n;
    final disclosure = find.text(strings.connectingToACommunityServer_a8bcbd);
    final diagnostics = find.text('GET /api/v1/capabilities');

    Future<void> tapDisclosure(int count) async {
      for (var tap = 0; tap < count; tap++) {
        await tester.tap(disclosure);
      }
      await tester.pumpAndSettle();
    }

    await tapDisclosure(9);
    expect(diagnostics, findsNothing);
    await tester.pump(const Duration(seconds: 10));
    await tapDisclosure(1);
    expect(diagnostics, findsNothing);
    await tapDisclosure(9);
    expect(disclosure, findsNothing);
    expect(diagnostics, findsOneWidget);
    expect(
      tester.widget<SelectableText>(find.byType(SelectableText)).data,
      responseJson,
    );

    tabActive.value = false;
    await tester.pump();
    tabActive.value = true;
    await tester.pump();
    expect(diagnostics, findsNothing);
    expect(disclosure, findsOneWidget);
    await tapDisclosure(9);
    expect(diagnostics, findsNothing);
    await tapDisclosure(1);
    expect(diagnostics, findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
