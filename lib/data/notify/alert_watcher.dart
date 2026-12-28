import 'dart:async';

import 'package:drift/drift.dart';

import '../../core/proto/mesh.dart';
import '../database.dart';
import '../message_content.dart';
import 'message_alerts.dart';

/// Готовое уведомление: [chat] — id чата для перехода по нажатию.
typedef MessageAlert = ({
  int id,
  AlertKind kind,
  String title,
  String body,
  String chat,
});

/// Следит за новыми строками в `messages` (новая строка — новое сообщение;
/// эфир и зеркало склеиваются в одну, поэтому одно сообщение — одно
/// уведомление) и решает, о чём уведомить.
class AlertWatcher {
  AlertWatcher(
    this.db, {
    required this.me,
    required this.settings,
    required this.isChatVisible,
    required this.onAlert,
    this.isFiltered,
    this.replyTitle,
    this.reactionBody,
    this.unsupportedLabel,
    this.stickerLabel,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final AppDatabase db;
  final String Function()? unsupportedLabel;
  final String Function()? stickerLabel;
  final String Function(String)? replyTitle;
  final String Function(String, String)? reactionBody;

  /// Номер своей ноды; null — режим зеркала без ноды.
  final int? Function() me;
  final AlertSettings Function() settings;

  /// Чат открыт и приложение на экране — уведомление не нужно.
  final bool Function(String chat) isChatVisible;
  final void Function(MessageAlert a) onAlert;

  /// Сообщение скрыто фильтром сообщений в этом чате — не уведомляем.
  final bool Function(String chat, String text)? isFiltered;
  final DateTime Function() _now;

  StreamSubscription? _sub;
  int _cursor = 0;
  bool _disposed = false;

  /// Начать с текущего конца таблицы: уже сохранённое не уведомляем.
  /// Снимок делаем до запроса разрешений, пока зеркало загружает историю.
  Future<void> start({Future<void> Function()? prepare}) async {
    final max = db.messages.id.max();
    final row = await (db.selectOnly(
      db.messages,
    )..addColumns([max])).getSingle();
    _cursor = row.read(max) ?? 0;
    if (_disposed) return;
    await prepare?.call();
    if (_disposed) return;
    _sub = db
        .customSelect(
          'SELECT MAX(id) AS m FROM messages',
          readsFrom: {db.messages},
        )
        .watchSingle()
        .listen((_) => _drain());
  }

  bool _draining = false;

  Future<void> _drain() async {
    if (_draining) return;
    _draining = true;
    try {
      while (true) {
        final rows =
            await (db.select(db.messages)
                  ..where((m) => m.id.isBiggerThanValue(_cursor))
                  ..orderBy([(m) => OrderingTerm.asc(m.id)])
                  ..limit(50))
                .get();
        if (rows.isEmpty) break;
        for (final m in rows) {
          if (_disposed) return;
          _cursor = m.id;
          final a = await check(m);
          if (_disposed) return;
          if (a != null) onAlert(a);
        }
      }
    } finally {
      _draining = false;
    }
  }

  /// Решение по одному сообщению (открыто для тестов).
  Future<MessageAlert?> check(Message m) async {
    if (m.notified == true) return null;
    final me = this.me();
    final history = m.fromHistory == true;
    if (history) {
      // Из истории нужны только пропущенные упоминания в каналах.
      if (me == null ||
          m.toNum != broadcastNum ||
          !settings().mention ||
          m.emoji != 0) {
        return null;
      }
    } else if (_now().difference(m.rxTime) > MessageAlerts.maxAge) {
      return null;
    }

    final nodes = await (db.select(
      db.nodes,
    )..where((n) => n.num.isIn([?me, m.fromNum]))).get();
    Node? node(int? n) => nodes.where((x) => x.num == n).firstOrNull;
    if (_disposed) return null;
    final sender = node(m.fromNum);

    final target = history || m.replyId == null
        ? null
        : await (db.select(db.messages)
                ..where((x) => x.packetId.equals(m.replyId!))
                ..limit(1))
              .getSingleOrNull();
    final mine = target != null && (target.isOutgoing || target.fromNum == me);

    final direct = m.toNum == me;
    final channel = direct ? null : await _channel(m);
    final muted =
        channel?.settings != null &&
        ChannelSettings.fromBuffer(channel!.settings!).moduleSettings.isMuted;

    final kind = MessageAlerts.classify(
      m,
      AlertContext(
        me: me,
        myShortName: node(me)?.shortName ?? '',
        myLongName: node(me)?.longName ?? '',
        myUserId: node(me)?.userId ?? '',
        targetIsMine: mine,
        senderIgnored: sender?.isIgnored ?? false,
        channelMuted: muted,
        channelEnabled:
            !history &&
            m.toNum == broadcastNum &&
            await db.channelAlertEnabled(m.channelKey),
        senderMuted:
            await db.getSetting(AppSettingKeys.nodeMuted(m.fromNum)) == 'true',
      ),
    );
    if (_disposed || kind == null || !settings().allows(kind)) return null;

    if (history) {
      if (kind != AlertKind.mention) return null;
      final mark = await db.getSetting(
        AppSettingKeys.channelRead(m.channelKey),
      );
      final read = mark == null ? null : DateTime.tryParse(mark);
      if (read != null && !m.rxTime.isAfter(read)) return null;
    }

    final chat = direct ? 'dm:${m.fromNum}' : m.channelKey;
    if (_disposed || isChatVisible(chat)) return null;
    if (isFiltered?.call(chat, m.body) ?? false) return null;

    final name = sender == null
        ? nodeIdString(m.fromNum)
        : sender.longName.isNotEmpty
        ? sender.longName
        : sender.shortName.isNotEmpty
        ? sender.shortName
        : nodeIdString(m.fromNum);
    final c = MessageAlerts.content(
      kind,
      m,
      replyTitle: replyTitle,
      reactionBody: reactionBody,
      unsupportedLabel:
          unsupportedLabel?.call() ?? 'Неподдерживаемое сообщение',
      stickerLabel: stickerLabel?.call() ?? 'Стикер',
      sender: name,
      channel: direct
          ? ''
          : (channel?.name.isNotEmpty == true ? channel!.name : m.channelKey),
      target: target == null
          ? ''
          : messageTextPreview(
              target,
              unsupportedLabel?.call() ?? 'Неподдерживаемое сообщение',
              stickerLabel: stickerLabel?.call() ?? 'Стикер',
            ),
    );
    return (id: m.id, kind: kind, title: c.title, body: c.body, chat: chat);
  }

  /// Канал своей ноды: по индексу (эфир) или по имени (зеркало).
  Future<MeshChannel?> _channel(Message m) async {
    final all = await db.select(db.channels).get();
    if (m.channel != null) {
      final byIndex = all.where((c) => c.index == m.channel).firstOrNull;
      if (byIndex != null) return byIndex;
    }
    return all
        .where((c) => c.name.isNotEmpty && c.name.toLowerCase() == m.channelKey)
        .firstOrNull;
  }

  void dispose() {
    _disposed = true;
    _sub?.cancel();
  }
}
