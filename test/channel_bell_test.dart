import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meshex/app/providers.dart';
import 'package:meshex/data/database.dart';
import 'package:meshex/features/chat/chat_page.dart';
import 'package:meshex/l10n/l10n.dart';

void main() {
  testWidgets('bell and menu share state alongside the unread badge', (
    tester,
  ) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          unreadCountProvider(
            'mediumfast',
          ).overrideWith((_) => Stream.value(7)),
        ],
        child: const MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: Locale('ru'),
          home: Scaffold(
            body: ChatChannelTile(
              ChatChannel(key: 'mediumfast', title: 'MediumFast'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('7'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.notifications_off_outlined));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.notifications_outlined), findsOneWidget);
    await tester.longPress(find.text('MediumFast'));
    await tester.pumpAndSettle();
    expect(find.text('Скрыть канал'), findsOneWidget);
    await tester.tap(find.text('Отключить уведомления о сообщениях канала'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.notifications_off_outlined), findsOneWidget);
    expect(await db.channelAlertEnabled('mediumfast'), isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });
}
