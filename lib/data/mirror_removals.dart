import 'dart:convert';

import 'package:drift/drift.dart';

import '../mirror/mirror_models.dart';
import 'database.dart';

const _imagesKey = 'moderatedImageKeys';
String _messagesKey(Uri mirror) => 'moderatedMessages:${mirror.origin}';

extension MirrorRemovals on AppDatabase {
  Stream<Set<String>> watchRemovedImages() => _removalsSetting(
    _imagesKey,
  ).watchSingleOrNull().map((row) => _strings(row?.value));

  Future<Set<String>> removedMirrorMessages(Uri mirror) =>
      _readRemovals(_messagesKey(mirror));

  Future<void> applyMirrorRemovals(
    Uri mirror,
    List<MirrorRemoval> removals,
  ) async {
    if (removals.isEmpty) return;
    await transaction(() async {
      final messageKey = _messagesKey(mirror);
      final messages = await _readRemovals(messageKey);
      final images = await _readRemovals(_imagesKey);
      var messagesChanged = false;
      var imagesChanged = false;
      for (final removal in removals) {
        switch (removal) {
          case MirrorMessageRemoval(:final id, :final from, :final packetId):
            if (!messages.add(mirrorRemovalKey(id, from, packetId))) continue;
            messagesChanged = true;
            Expression<bool> matches(Messages row) =>
                row.mirrorId.equals(id) &
                row.fromNum.equals(from) &
                row.packetId.equals(packetId ?? -id);
            await (delete(this.messages)..where(
                  (m) => matches(m) & m.heardOnRadio.not() & m.isOutgoing.not(),
                ))
                .go();
            await (update(this.messages)..where(matches)).write(
              const MessagesCompanion(
                heardOnMirror: Value(false),
                mirrorId: Value(null),
                relayCount: Value(0),
              ),
            );
          case MirrorImageRemoval():
            imagesChanged = images.add(removal.key) || imagesChanged;
        }
      }
      if (messagesChanged) await _writeRemovals(messageKey, messages);
      if (imagesChanged) await _writeRemovals(_imagesKey, images);
    });
  }

  SimpleSelectStatement<AppSettings, AppSetting> _removalsSetting(String key) =>
      select(appSettings)..where((row) => row.key.equals(key));

  Future<Set<String>> _readRemovals(String key) async =>
      _strings((await _removalsSetting(key).getSingleOrNull())?.value);

  Future<void> _writeRemovals(String key, Set<String> entries) =>
      into(appSettings).insertOnConflictUpdate(
        AppSettingsCompanion.insert(
          key: key,
          value: jsonEncode(entries.toList()),
        ),
      );
}

String mirrorRemovalKey(int id, int from, int? packet) => '$id:$from:$packet';

Set<String> _strings(String? raw) => raw == null
    ? <String>{}
    : (jsonDecode(raw) as List).whereType<String>().toSet();
