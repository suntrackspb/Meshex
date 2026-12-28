import 'package:meshex/l10n/l10n.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart' show CupertinoIcons;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/appearance.dart';
import '../../data/mentions.dart';
import '../../ui/theme.dart';
import '../../app/toasts.dart';
import '../../app/images_providers.dart';
import '../../app/notify_providers.dart';
import '../../app/framed_node_avatar.dart';
import '../../app/providers.dart';
import '../../core/glyph_zip.dart';
import '../../core/proto/mesh.dart';
import '../../data/bubble_groups.dart';
import '../../data/chat_days.dart';
import '../../data/database.dart';
import '../../data/message_content.dart';
import '../../data/delivery.dart';
import '../../data/message_filter.dart';
import '../../data/message_meta.dart';
import '../../data/message_sender.dart';
import '../../data/message_split.dart';
import '../../data/text_clean.dart';
import '../../data/ping_guard.dart';
import '../../data/mirror_ingest.dart';
import '../../data/reaction_groups.dart';
import '../../data/recent_reactions.dart';
import '../../mirror/mirror_config.dart';
import '../../mirror/mirror_models.dart';
import '../../ui/android_input_focus.dart';
import '../../ui/kit/kit.dart';
import '../nodes/open_node.dart';
import '../../data/read_marker.dart';
import 'chat_page.dart';
import 'sticker_picker.dart';
import 'sticker_message.dart';
import '../../app/sticker_providers.dart';
import 'message_preview.dart';
import 'chat_search_delegate.dart';
import 'content_report_dialog.dart';
import 'emoji_sheet.dart';
import 'emoji_button.dart';
import 'link_text.dart';
import 'message_images.dart';
import 'reactions_sheet.dart';
import 'relay_map_sheet.dart';
import 'scroll_to_item.dart';
import 'swipe_to_reply.dart';
import '../../app/link_badge.dart';

/// Быстрые реакции (как в официальных клиентах — эмодзи-ответ на сообщение).

/// Сообщение-реакция: ответ с флагом `emoji`. Ответ из одних эмодзи без
/// флага — обычное сообщение.
bool isReaction(Message m) => m.replyId != null && m.emoji != 0;

/// Лента переписки (канал или личный диалог) с полем ввода.
class ChatFeed extends ConsumerStatefulWidget {
  const ChatFeed({super.key, required this.id, this.standalone = false});

  /// [ChatTarget.id].
  final String id;
  final bool standalone;

  @override
  ConsumerState<ChatFeed> createState() => _ChatFeedState();
}

class _ChatFeedState extends ConsumerState<ChatFeed> {
  Message? _replyTo;

  /// «Показать отфильтрованные» — на время открытого чата.
  bool _showFiltered = false;
  bool _loadingMore = false;

  /// Зеркало отдало всю историю (или её нет).
  bool _mirrorDone = false;

  late final _openChats = ref.read(openChatsProvider);

  /// Отметка «прочитано» на момент входа: граница «Новые сообщения»
  /// держится, пока чат открыт.
  DateTime? _entryMark;
  bool _entryReady = false;

  @override
  void initState() {
    super.initState();
    _openChats.open(widget.id);
    _enter();
  }

  /// Запомнить отметку и догрузить ленту до первого непрочитанного.
  Future<void> _enter() async {
    final id = widget.id;
    final mark = await ref.read(feedReadProvider(id).future);
    if (!mounted || id != widget.id) return;
    final unread = await ref
        .read(unreadCountProvider(id).future)
        .timeout(const Duration(seconds: 3), onTimeout: () => 0);
    if (!mounted || id != widget.id) return;
    final limit = ref.read(feedLimitProvider(id).notifier);
    final want = feedLimitForUnread(limit.state, unread);
    if (want != limit.state) limit.state = want;
    // Подписка прошлого посещения могла остаться с историей до новых
    // сообщений. Начальную позицию выбираем по свежей выборке из БД.
    ref.invalidate(feedMessagesProvider(id));
    setState(() {
      _entryMark = mark;
      _entryReady = true;
    });
  }

  /// На экране побывали сообщения до [seen] — двигаем отметку вперёд.
  void _seen(DateTime? seen) {
    final read = ref.read(feedReadProvider(widget.id));
    if (!read.hasValue) return;
    final next = advanceMark(read.value, seen);
    if (next == null || next == read.value) return;
    ref
        .read(databaseProvider)
        .setSetting(readSettingKey(widget.id), next.toIso8601String());
  }

  @override
  void dispose() {
    _openChats.close(widget.id);
    super.dispose();
  }

  @override
  void didUpdateWidget(ChatFeed old) {
    super.didUpdateWidget(old);
    if (old.id != widget.id) {
      _openChats
        ..close(old.id)
        ..open(widget.id);
      _replyTo = null;
      _mirrorDone = false;
      _entryMark = null;
      _entryReady = false;
      _enter();
    }
  }

  Future<void> _search(Map<int, Node> nodes) async {
    final actions = ref.read(chatSearchProvider);
    final id = widget.id;
    final m = await showSearch<Message?>(
      context: context,
      delegate: ChatSearchDelegate(
        searchLabel: context.builtIn('Поиск по сообщениям'),
        search: (q) => actions.search(id, q),
        nodes: nodes,
      ),
    );
    if (m != null) await actions.open(id, m);
  }

  /// Подгрузить старше: сначала из БД, когда там кончилось — страница зеркала.
  /// Выключить или снова включить фильтр сообщений в этом чате.
  Future<void> _toggleFilterHere(bool offNow) async {
    final db = ref.read(databaseProvider);
    final off = decodeStringList(
      await db.getSetting(AppSettingKeys.messageFilterOffChats),
    );
    await db.setSetting(
      AppSettingKeys.messageFilterOffChats,
      encodeStringList([
        for (final c in off)
          if (c != widget.id) c,
        if (!offNow) widget.id,
      ]),
    );
  }

  Future<void> _loadMore(int loaded) async {
    final strings = context.l10n;
    if (_loadingMore) return;
    final limit = feedLimitProvider(widget.id);
    final current = ref.read(limit);
    if (loaded >= current) {
      ref.read(limit.notifier).state = current + feedPageSize;
      return;
    }
    // Личных сообщений в зеркале нет.
    final api = ref.read(mirrorApiProvider);
    if (api == null || _mirrorDone || widget.id.startsWith('dm:')) return;
    setState(() => _loadingMore = true);
    try {
      final db = ref.read(databaseProvider);
      final before = await db.oldestMirrorId();
      final page = before == null
          ? const <MirrorMessage>[]
          : await api.chatHistory(beforeId: before);
      if (page.isEmpty) {
        _mirrorDone = true;
      } else {
        await MirrorIngest(db, mirror: api.baseUrl).messages(page);
        ref.read(limit.notifier).state = current + feedPageSize;
      }
    } catch (e) {
      if (mounted) {
        toasts.error(strings.historyNotLoaded_652fe3((e).toString()));
      }
    } finally {
      if (mounted) setState(() => _loadingMore = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final id = widget.id;
    final target = ChatTarget.parse(id);
    final messages = _entryReady
        ? ref.watch(feedMessagesProvider(id))
        : const AsyncLoading<List<Message>>();
    // Держим недавние реакции загруженными к открытию меню сообщения.
    ref.watch(recentReactionsProvider);
    final nodes = {
      for (final n in ref.watch(nodesProvider).value ?? <Node>[]) n.num: n,
    };
    final String title;
    final String? blocked; // почему писать нельзя
    switch (target) {
      case ChannelTarget(:final key):
        final channel = ref
            .watch(chatChannelsProvider)
            .value
            ?.where((c) => c.key == key)
            .firstOrNull;
        title = channel?.title ?? key;
        blocked = channel?.index == null
            ? context.l10n.thisChannelExistsOnlyInThe_30433a
            : null;
      case DirectTarget(:final num):
        title = _authorName(nodes, num);
        final keyLoad = nodes[num]?.onMirror == true
            ? ref.watch(mirrorNodeKeyProvider(num))
            : null;
        blocked = switch (directBlock(nodes[num])) {
          DirectBlock.noKey =>
            keyLoad?.isLoading == true
                ? context.l10n.retrievingPublicKeyFromMirror_c82d52
                : context.l10n.noNodePublicKeyWaitFor_f9fbc4,
          DirectBlock.unmessagable =>
            context.l10n.thisNodeDoesNotAcceptDirect_338e6e,
          null => null,
        };
    }
    final mirrorHistory =
        target is ChannelTarget && ref.watch(mirrorActiveProvider);
    final filter = ref.watch(messageFilterProvider).value;
    final filterOffHere =
        ref.watch(messageFilterOffChatsProvider).value?.contains(id) ?? false;
    // Игнорируемые ноды: сообщения из зеркала прячем (радио их и так
    // не пропускает), по настройке — показываем свёрнутыми.
    final ign = hideIgnored(
      messages.value ?? const [],
      {
        for (final n in nodes.values)
          if (n.isIgnored) n.num,
      },
      isReaction: isReaction,
      showHidden: ref.watch(showIgnoredMessagesProvider).value ?? false,
    );
    final feed = filterFeed(
      ign.shown,
      filter,
      disabledHere: filterOffHere,
      showFiltered: _showFiltered,
    );

    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: widget.standalone,
        leading: widget.standalone
            ? BackButton(onPressed: () => context.go('/chat'))
            : null,
        title: Row(
          children: [
            if (target is DirectTarget) ...[
              _PkiIcon(blocked == null),
              const SizedBox(width: Tokens.s8),
            ],
            Flexible(child: Text(title, overflow: TextOverflow.ellipsis)),
          ],
        ),
        actions: [
          IconButton(
            tooltip: context.l10n.search_6433b5,
            icon: const Icon(Icons.search),
            onPressed: () => _search(nodes),
          ),
          if (filter?.enabled == true)
            _FilterMenu(
              count: feed.filtered.length,
              shown: _showFiltered,
              offHere: filterOffHere,
              onToggleShown: () =>
                  setState(() => _showFiltered = !_showFiltered),
              onToggleHere: () => _toggleFilterHere(filterOffHere),
            ),
          const LinkBadge(),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: messages.when(
              skipLoadingOnRefresh: false,
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (e, _) =>
                  EmptyState(icon: Icons.error_outline, text: '$e'),
              data: (list) {
                return _MessageList(
                  key: ValueKey(id),
                  feedId: id,
                  unreadAfter: _entryMark,
                  unread: ref.watch(unreadCountProvider(id)).value ?? 0,
                  onSeen: _seen,
                  messages: feed.shown,
                  filtered: feed.filtered,
                  ignored: ign.hidden,
                  canLoadMore:
                      list.length >= ref.watch(feedLimitProvider(id)) ||
                      (mirrorHistory && !_mirrorDone),
                  loadingMore: _loadingMore,
                  onLoadMore: () => _loadMore(list.length),
                  nodes: nodes,
                  canWrite: blocked == null,
                  onReply: (m) => setState(() => _replyTo = m),
                  onReact: (m, emoji) {
                    rememberReaction(ref, emoji);
                    _send(emoji, replyTo: m, emoji: true);
                  },
                );
              },
            ),
          ),
          if (target case DirectTarget(
            :final num,
          ) when nodes[num]?.newPublicKey != null)
            _KeyMismatchBar(num),
          if (blocked != null)
            _Notice(blocked)
          else
            _Composer(
              // Свой черновик у каждого чата.
              key: ValueKey('composer:${widget.id}'),
              chatId: widget.id,
              replyTo: _replyTo,
              replyAuthor: _replyTo == null
                  ? null
                  : _authorName(nodes, _replyTo!.fromNum),
              onCancelReply: () => setState(() => _replyTo = null),
              onSticker: _sendSticker,
              onSend: (text, {required first}) async {
                // Цитата — только у первой части. Следующие уходят с паузой,
                // и за это время могли выбрать «ответить» на другое
                // сообщение: та цитата — уже для следующей отправки.
                if (!first) return _send(text);
                switch (await _pingChoice(text)) {
                  case _PingChoice.cancel:
                    return false;
                  case _PingChoice.services:
                    return _sendToServices(text);
                  case _PingChoice.send:
                    break;
                }
                final r = _replyTo;
                setState(() => _replyTo = null);
                return _send(text, replyTo: r);
              },
            ),
        ],
      ),
    );
  }

  ChatChannel? _channel(String key) => ref
      .read(chatChannelsProvider)
      .value
      ?.where((c) => c.key == key)
      .firstOrNull;

  /// Пинг в основном канале: предложить сервисный канал.
  Future<_PingChoice> _pingChoice(String text) async {
    final strings = context.l10n;
    final target = ChatTarget.parse(widget.id);
    final primary =
        target is ChannelTarget && (_channel(target.key)?.primary ?? false);
    if (!PingGuard.shouldAsk(text, primary: primary)) return _PingChoice.send;
    final services = _channel(PingGuard.servicesKey)?.index != null;
    final choice = await showDialog<_PingChoice>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(strings.sendAPingToServices_afe5a4),
        content: Text(
          strings.pingsAreUsuallySentToThe_159914(
            (services
                    ? ''
                    : '\n\nКанала Services на ноде нет — добавьте '
                          'его в настройках каналов.')
                .toString(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, _PingChoice.cancel),
            child: Text(strings.cancel_0ec753),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, _PingChoice.send),
            child: Text(strings.sendAnyway_c6bcaa),
          ),
          if (services)
            FilledButton(
              onPressed: () => Navigator.pop(ctx, _PingChoice.services),
              child: Text(strings.sendToServices_7ae0e3),
            ),
        ],
      ),
    );
    return choice ?? _PingChoice.cancel;
  }

  /// Отправить в сервисный канал и перейти в него.
  Future<bool> _sendToServices(String text) async {
    final c = _channel(PingGuard.servicesKey);
    if (c?.index == null) return false;
    setState(() => _replyTo = null);
    final sending = ref
        .read(messageSenderProvider)
        .sendToChannel(channel: c!.index!, channelKey: c.key, text: text);
    sending.catchError((Object e) => _error(e));
    if (mounted) context.go(ChatPage.location(c.key));
    return true;
  }

  Future<bool> _send(
    String text, {
    Message? replyTo,
    bool emoji = false,
  }) async {
    final sender = ref.read(messageSenderProvider);
    try {
      // Не ждём доставки: статус обновится в ленте.
      final Future<void> sending;
      switch (ChatTarget.parse(widget.id)) {
        case ChannelTarget(:final key):
          final index = ref
              .read(chatChannelsProvider)
              .value
              ?.where((c) => c.key == key)
              .firstOrNull
              ?.index;
          if (index == null) return false;
          sending = sender.sendToChannel(
            channel: index,
            channelKey: key,
            text: text,
            replyId: replyTo?.packetId,
            emoji: emoji,
          );
        case DirectTarget(:final num):
          sending = sender.sendDirect(
            to: num,
            text: text,
            replyId: replyTo?.packetId,
            emoji: emoji,
          );
      }
      sending.catchError((Object e) => _error(e));
      return true;
    } catch (e) {
      _error(e);
      return false;
    }
  }

  Future<bool> _sendSticker(StickerSelection selection) async {
    try {
      if (!ref.read(canSendProvider)) return false;
      final feed = widget.id;
      final reply = _replyTo;
      final sticker = await ref
          .read(stickerPackRepositoryProvider)
          .envelopeFor(selection.packSha256, selection.stickerId);
      if (!mounted || feed != widget.id || !ref.read(canSendProvider)) {
        return false;
      }
      final sender = ref.read(messageSenderProvider);
      final Future<void> sending;
      switch (ChatTarget.parse(feed)) {
        case ChannelTarget(:final key):
          final channel = _channel(key);
          if (channel?.index == null) return false;
          sending = sender.sendStickerToChannel(
            channel: channel!.index!,
            channelKey: key,
            sticker: sticker,
            replyId: reply?.packetId,
          );
        case DirectTarget(:final num):
          sending = sender.sendStickerDirect(
            to: num,
            sticker: sticker,
            replyId: reply?.packetId,
          );
      }
      final recentDb = ref.read(appDatabaseProvider);
      sending
          .then((_) async {
            try {
              await recordRecentSticker(recentDb, selection);
            } catch (_) {
              // A history write must not turn a successful send into an error.
            }
          })
          .catchError((Object error) => _stickerError(error));
      if (_replyTo == reply) setState(() => _replyTo = null);
      return true;
    } catch (error) {
      _stickerError(error);
      return false;
    }
  }

  void _stickerError(Object error) {
    if (!mounted) return;
    toasts.error(
      error is FormatException
          ? context.l10n.stickerShorterSource
          : error is StateError && error.message == 'Sticker source is blocked'
          ? context.l10n.stickerSendingBlocked
          : context.l10n.stickerOperationFailed,
    );
  }

  void _error(Object e) {
    if (!mounted) return;
    toasts.error(context.l10n.notSent_04b25a((e).toString()));
  }
}

enum _PingChoice { services, send, cancel }

String _authorName(Map<int, Node> nodes, int num) {
  final n = nodes[num];
  return n?.longName.isNotEmpty == true ? n!.longName : nodeIdString(num);
}

class _MessageList extends ConsumerStatefulWidget {
  const _MessageList({
    super.key,
    required this.feedId,
    required this.unreadAfter,
    required this.unread,
    required this.onSeen,
    required this.messages,
    required this.canLoadMore,
    required this.loadingMore,
    required this.onLoadMore,
    required this.nodes,
    required this.canWrite,
    required this.onReply,
    required this.onReact,
    this.filtered = const {},
    this.ignored = const {},
  });

  final String feedId;

  /// Скрытые фильтром, но показанные по «Показать отфильтрованные».
  final Set<Message> filtered;

  /// От игнорируемых нод — показываются свёрнутыми.
  final Set<Message> ignored;

  /// Входящие новее — «новые»: над самым старым из них разделитель.
  final DateTime? unreadAfter;

  /// Непрочитанных сейчас — счётчик на кнопке «вниз».
  final int unread;
  final ValueChanged<DateTime?> onSeen;
  final List<Message> messages;
  final bool canLoadMore;
  final bool loadingMore;
  final VoidCallback onLoadMore;
  final Map<int, Node> nodes;
  final bool canWrite;
  final ValueChanged<Message> onReply;
  final void Function(Message m, String emoji) onReact;

  @override
  ConsumerState<_MessageList> createState() => _MessageListState();
}

// Позиции живут между открытиями чатов, отдельно для каждой базы ноды.
final _chatPositionsProvider = Provider((ref) {
  ref.watch(databaseProvider);
  return <String, ({int packetId, double top})>{};
});

class _MessageListState extends ConsumerState<_MessageList> {
  late final _positions = ref.read(_chatPositionsProvider);
  // Восстанавливаем по сообщению: пиксельный offset устаревает при новых данных.
  final _scroll = ScrollController(keepScrollOffset: false);
  final _listKey = GlobalKey();
  final _keys = <int, GlobalKey>{};
  int? _highlight;
  List<Message> _visible = const [];

  /// Начальная позиция выставлена (к первому непрочитанному или как была).
  bool _positioned = false;

  /// Можно отмечать прочитанное: до позиционирования на экране «низ».
  bool _settled = false;
  bool _atBottom = true;

  GlobalKey _keyFor(int packetId) => _keys[packetId] ??= GlobalKey();

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    final bottom = !_scroll.hasClients || _scroll.offset < 150;
    if (bottom != _atBottom) setState(() => _atBottom = bottom);
  }

  /// Индекс самого свежего сообщения, видного на экране.
  int? _newestOnScreen() {
    final list = _listKey.currentContext?.findRenderObject() as RenderBox?;
    if (list == null || !list.attached) return null;
    final h = list.size.height;
    for (var i = 0; i < _visible.length; i++) {
      final ctx = _keys[_visible[i].packetId]?.currentContext;
      final box = ctx?.findRenderObject() as RenderBox?;
      if (box == null || !box.attached) continue;
      final top = box.localToGlobal(Offset.zero, ancestor: list).dy;
      if (top < h && top + box.size.height > 0) return i;
    }
    return null;
  }

  void _reportSeen() {
    if (!_settled || !mounted) return;
    final i = _newestOnScreen();
    if (i == null) return;
    _rememberPosition();
    // Внизу — прочитано всё, вместе с реакциями (их нет среди пузырей).
    widget.onSeen(
      i == 0 ? readUpTo(widget.messages, 0) : readUpTo(_visible, i),
    );
  }

  void _rememberPosition() {
    if (!_settled || !_scroll.hasClients) return;
    if (_scroll.offset <= 1) {
      _positions.remove(widget.feedId);
      return;
    }
    final list = _listKey.currentContext?.findRenderObject() as RenderBox?;
    if (list == null || !list.attached) return;
    // Верхнее видимое сообщение — якорь, не зависящий от новых сообщений.
    for (final m in _visible.reversed) {
      final box =
          _keys[m.packetId]?.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.attached) continue;
      final top = box.localToGlobal(Offset.zero, ancestor: list).dy;
      if (top < list.size.height && top + box.size.height > 0) {
        _positions[widget.feedId] = (packetId: m.packetId, top: top);
        return;
      }
    }
  }

  /// При возврате — место остановки, при первом входе — непрочитанные.
  Future<void> _position() async {
    if (!mounted) return;
    if (_visible.isEmpty) {
      _positioned = false;
      return;
    }
    final saved = _positions[widget.feedId];
    final anchor = saved == null
        ? -1
        : _visible.indexWhere((m) => m.packetId == saved.packetId);
    final i = anchor >= 0
        ? anchor
        : firstUnreadIndex(_visible, widget.unreadAfter);
    if (i != null) {
      final list = _visible;
      final found = await scrollToItem(
        _scroll,
        i,
        list.length,
        (j) => _keyFor(list[j].packetId),
        alignment: 0.9,
        duration: Duration.zero,
      );
      // jumpTo меняет offset сразу, геометрию пузырей — на следующем кадре.
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      if (!found) {
        // Лента могла измениться во время прокрутки. Повторим при следующей
        // сборке списка, не записывая прочитанное с промежуточного экрана.
        _positioned = false;
        return;
      }
      if (anchor >= 0) {
        final viewport =
            _listKey.currentContext?.findRenderObject() as RenderBox?;
        final box =
            _keys[saved!.packetId]?.currentContext?.findRenderObject()
                as RenderBox?;
        if (viewport != null && box != null && _scroll.hasClients) {
          final top = box.localToGlobal(Offset.zero, ancestor: viewport).dy;
          final p = _scroll.position;
          _scroll.jumpTo(
            (p.pixels + saved.top - top).clamp(
              p.minScrollExtent,
              p.maxScrollExtent,
            ),
          );
          await WidgetsBinding.instance.endOfFrame;
        }
      }
    }
    if (!mounted) return;
    _settled = true;
    _onScroll();
    _reportSeen();
  }

  /// Вниз — и всё прочитано.
  void _toBottom() {
    if (!_scroll.hasClients) return;
    if (_scroll.offset > 3 * _scroll.position.viewportDimension) {
      _scroll.jumpTo(0);
    } else {
      _scroll.animateTo(
        0,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );
    }
    widget.onSeen(readUpTo(widget.messages, 0));
  }

  /// Тап по цитате: прокрутить к исходному сообщению и подсветить его.
  Future<void> _jumpTo(List<Message> visible, int packetId) async {
    final target = visible.indexWhere((m) => m.packetId == packetId);
    if (target < 0) return;
    final ok = await scrollToItem(
      _scroll,
      target,
      visible.length,
      (i) => _keyFor(visible[i].packetId),
    );
    if (!ok || !mounted) return;
    setState(() => _highlight = packetId);
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    if (mounted && _highlight == packetId) setState(() => _highlight = null);
  }

  @override
  Widget build(BuildContext context) {
    final w = widget;
    final (feedId, messages, canLoadMore, loadingMore, onLoadMore, nodes) = (
      w.feedId,
      w.messages,
      w.canLoadMore,
      w.loadingMore,
      w.onLoadMore,
      w.nodes,
    );
    final (canWrite, onReply) = (w.canWrite, w.onReply);
    final infoAccent = ref.watch(messageInfoColorProvider).value;
    final infoColor = infoAccent == null
        ? null
        : messageInfoTextColor(infoAccent.color, Theme.of(context).brightness);
    final incoming = ref.watch(incomingColorProvider).value;
    final incomingFill = incoming == null
        ? null
        : mentionBubble(incoming.color, Theme.of(context).brightness);
    final mentionColor = ref.watch(mentionColorProvider);
    final mc = mentionColor.hasValue
        ? mentionColor.value
        : parseMentionColor(null);
    final mentionFill = mc == null
        ? null
        : mentionBubble(mc.color, Theme.of(context).brightness);
    final mirror = ref.watch(mirrorActiveProvider);
    final me = ref.watch(radioProvider.select((r) => r.myNodeNum));
    final myNode = me == null ? null : nodes[me];
    final byPacket = {for (final m in messages) m.packetId: m};
    final reactions = <int, List<Message>>{};
    final visible = <Message>[];
    for (final m in messages) {
      if (isReaction(m)) {
        (reactions[m.replyId!] ??= []).add(m);
      } else {
        visible.add(m);
      }
    }
    _visible = visible;
    if (visible.isEmpty && !canLoadMore) {
      return EmptyState(
        icon: Icons.chat_bubble_outline,
        text: context.l10n.noMessagesYet_165664,
      );
    }
    final more = canLoadMore ? 1 : 0;
    final positions = bubblePositions(visible);
    final firstNew = firstUnreadIndex(visible, w.unreadAfter);
    if (!_positioned && visible.isNotEmpty) {
      _positioned = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _position());
    } else if (_settled) {
      // Новые данные (пришло сообщение) — видно ли его.
      WidgetsBinding.instance.addPostFrameCallback((_) => _reportSeen());
    }
    // Переход к результату поиска — когда сообщение уже в ленте.
    final jump = ref.watch(chatJumpProvider(feedId));
    if (jump != null && visible.any((m) => m.packetId == jump)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ref.read(chatJumpProvider(feedId).notifier).state = null;
        _jumpTo(visible, jump);
      });
    }
    final list = NotificationListener<ScrollNotification>(
      // Долистали почти до верха (список перевёрнут — это конец) — подгружаем.
      onNotification: (n) {
        if (n is ScrollEndNotification) {
          WidgetsBinding.instance.addPostFrameCallback((_) => _reportSeen());
        }
        if (_settled &&
            canLoadMore &&
            !loadingMore &&
            n.metrics.extentAfter < 400 &&
            n is ScrollUpdateNotification) {
          onLoadMore();
        }
        return false;
      },
      child: ListView.builder(
        // Позиция прокрутки своя у каждого канала.
        key: PageStorageKey('feed:$feedId'),
        controller: _scroll,
        reverse: true, // свежие снизу; список отсортирован по убыванию времени
        padding: const EdgeInsets.all(Tokens.s8),
        itemCount: visible.length + more,
        itemBuilder: (_, i) {
          if (i == visible.length) {
            return Center(
              child: loadingMore
                  ? const Padding(
                      padding: EdgeInsets.all(Tokens.s8),
                      child: CircularProgressIndicator(),
                    )
                  : TextButton(
                      onPressed: onLoadMore,
                      child: Text(context.l10n.loadMore_010963),
                    ),
            );
          }
          final m = visible[i];
          final bubble = SwipeToReply(
            onReply: canWrite ? () => onReply(m) : null,
            child: _Bubble(
              key: _keyFor(m.packetId),
              pos: positions[i],
              incoming: incomingFill,
              infoColor: infoColor,
              mention: !m.isOutgoing && _toMe(m, byPacket, me, myNode)
                  ? mentionFill
                  : null,
              highlighted: _highlight == m.packetId,
              filtered: widget.filtered.contains(m),
              ignored: widget.ignored.contains(m),
              onOpenQuote: m.replyId == null || byPacket[m.replyId] == null
                  ? null
                  : () => _jumpTo(visible, m.replyId!),
              message: m,
              author: _authorName(nodes, m.fromNum),
              shortName: nodes[m.fromNum]?.shortName,
              quoted: m.replyId == null ? null : byPacket[m.replyId],
              quotedAuthor: m.replyId == null || byPacket[m.replyId] == null
                  ? null
                  : _authorName(nodes, byPacket[m.replyId]!.fromNum),
              reactions: groupReactions(reactions[m.packetId] ?? const []),
              onOpenReactions: (groups, emoji) => showReactionsSheet(
                context,
                groups: groups,
                nodes: nodes,
                initial: emoji,
                mirror: mirror,
                onOpenRelays: _openRelays,
              ),
              mirror: mirror,
              onMenu: () => _showMenu(context, ref, m),
              onOpenNode: () => openNode(context, m.fromNum),
              onOpenRelays: () => _openRelays(m),
            ),
          );
          // Первое сообщение дня — плашка с датой над ним; первое
          // непрочитанное — разделитель «Новые сообщения».
          final day = startsDay(visible, i);
          if (!day && i != firstNew) return bubble;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (day) _DayChip(context.dayLabel(m.rxTime, DateTime.now())),
              if (i == firstNew) const _NewDivider(),
              bubble,
            ],
          );
        },
      ),
    );
    return Stack(
      children: [
        KeyedSubtree(key: _listKey, child: list),
        if (!_atBottom)
          Positioned(
            right: Tokens.s12,
            bottom: Tokens.s12,
            child: Badge(
              isLabelVisible: w.unread > 0,
              label: Text(w.unread > 999 ? '999+' : '${w.unread}'),
              child: FloatingActionButton.small(
                heroTag: 'feedDown:$feedId',
                tooltip: context.l10n.scrollDownAllMessagesRead_292955,
                onPressed: _toBottom,
                child: const Icon(Icons.keyboard_arrow_down),
              ),
            ),
          ),
      ],
    );
  }

  /// Карта шлюзов зеркала, принявших сообщение (или реакцию).
  void _openRelays(Message m) {
    final cfg = ref.read(mirrorConfigProvider).value;
    final url = cfg == null || m.mirrorId == null
        ? null
        : relayMapUrl(cfg, m.mirrorId!);
    if (url != null) showRelayMap(context, url);
  }

  void _showMenu(BuildContext context, WidgetRef ref, Message m) {
    final (canWrite, onReply, onReact) = (
      widget.canWrite,
      widget.onReply,
      widget.onReact,
    );
    final failed =
        isSupportedMessage(m) &&
        m.isOutgoing &&
        const [
          AckState.failed,
          AckState.timeout,
          AckState.notSent,
        ].contains(m.ackState);
    final canSend = canWrite && ref.read(canSendProvider);
    final capabilities = ref.read(mirrorCapabilitiesProvider).value;
    final reportApi = capabilities?.messageReports == true && m.heardOnMirror
        ? ref.read(mirrorApiProvider)
        : null;
    final reportId = m.mirrorId;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      useRootNavigator: true,
      // На маленьких экранах (iPhone 7) пункты не помещаются — прокрутка.
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (canSend)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
                  // Два ряда по 6: 11 частых реакций и «+» — полный выбор.
                  child: Builder(
                    builder: (_) {
                      final emojis = quickReactions(
                        ref.read(recentReactionsProvider).value ?? const [],
                      );
                      final buttons = <Widget>[
                        for (final e in emojis)
                          IconButton(
                            onPressed: () {
                              Navigator.pop(ctx);
                              onReact(m, e);
                            },
                            icon: Text(e, style: const TextStyle(fontSize: 24)),
                          ),
                        IconButton(
                          tooltip: context.l10n.moreEmoji_2bfd6b,
                          onPressed: () async {
                            Navigator.pop(ctx);
                            final e = await pickEmoji(context);
                            if (e != null) onReact(m, e);
                          },
                          icon: const Icon(Icons.add_reaction_outlined),
                        ),
                      ];
                      return Column(
                        children: [
                          for (var r = 0; r < buttons.length; r += 6)
                            Row(
                              children: [
                                for (final b in buttons.skip(r).take(6))
                                  Expanded(child: b),
                              ],
                            ),
                        ],
                      );
                    },
                  ),
                ),
              if (canWrite)
                ListTile(
                  leading: const Icon(Icons.reply),
                  title: Text(context.l10n.reply_c6f466),
                  onTap: () {
                    Navigator.pop(ctx);
                    onReply(m);
                  },
                ),
              ListTile(
                leading: const Icon(Icons.copy),
                title: Text(context.l10n.copyText_667f44),
                onTap: () {
                  Navigator.pop(ctx);
                  Clipboard.setData(
                    ClipboardData(text: messagePreview(context, m)),
                  );
                  toasts.success(context.l10n.copied_892254);
                },
              ),
              if (reportApi != null && reportId != null)
                ListTile(
                  leading: const Icon(Icons.flag_outlined),
                  title: Text(context.l10n.reportMessageAction),
                  onTap: () async {
                    Navigator.pop(ctx);
                    final strings = context.l10n;
                    final reason = await askReportReason(
                      context,
                      title: strings.reportMessageTitle,
                      contact: capabilities?.contact,
                    );
                    if (reason == null) return;
                    try {
                      await reportApi.reportMessage(reportId, reason);
                      toasts.show(strings.reportSent_050a2d);
                    } catch (_) {
                      toasts.error(strings.contentReportFailed);
                    }
                  },
                ),
              const Divider(height: 1),
              for (final (label, value) in messageIds(m))
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.tag),
                  title: Text(context.builtIn(label)),
                  subtitle: Text(
                    value,
                    style: const TextStyle(fontFamily: 'monospace'),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    Clipboard.setData(ClipboardData(text: value));
                    toasts.success(context.l10n.copied_892254);
                  },
                ),
              if (failed && canSend)
                ListTile(
                  leading: const Icon(Icons.refresh),
                  title: Text(context.l10n.sendAgain_625609),
                  onTap: () {
                    Navigator.pop(ctx);
                    final strings = context.l10n;
                    ref
                        .read(messageSenderProvider)
                        .retry(m)
                        .catchError(
                          (Object error) => toasts.error(
                            error is StateError &&
                                    error.message == 'Sticker source is blocked'
                                ? strings.stickerSendingBlocked
                                : strings.stickerOperationFailed,
                          ),
                        );
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Bubble extends StatelessWidget {
  const _Bubble({
    super.key,
    required this.pos,
    required this.mention,
    required this.incoming,
    required this.infoColor,
    required this.highlighted,
    this.filtered = false,
    this.ignored = false,
    required this.onOpenQuote,
    required this.message,
    required this.author,
    required this.shortName,
    required this.quoted,
    required this.quotedAuthor,
    required this.reactions,
    required this.onOpenReactions,
    required this.mirror,
    required this.onMenu,
    required this.onOpenNode,
    required this.onOpenRelays,
  });

  final Message message;

  /// Место в серии сообщений одного автора.
  final BubblePos pos;

  /// Обращено ко мне (упомянуто короткое имя своей ноды или ответ
  /// с цитатой на моё сообщение) — цвет пузыря; null — обычный.
  final Color? mention;
  final Color? incoming;
  final Color? infoColor;
  final String author;
  final String? shortName;
  final Message? quoted;
  final String? quotedAuthor;
  final List<ReactionGroup> reactions;
  final void Function(List<ReactionGroup> groups, String emoji) onOpenReactions;
  final bool mirror;
  final VoidCallback onMenu;
  final VoidCallback onOpenNode;
  final VoidCallback onOpenRelays;

  /// Подсветка после перехода по цитате.
  final bool highlighted;

  /// Скрыто фильтром сообщений, показано по запросу — пометка.
  final bool filtered;

  /// От игнорируемой ноды: текст свёрнут, раскрывается нажатием.
  final bool ignored;

  /// Тап по цитате; null — исходного сообщения нет в загруженной ленте.
  final VoidCallback? onOpenQuote;

  /// Внутри серии углы со стороны автора острые: там у серии ровный край,
  /// а с другой стороны пузыри разной ширины — острые углы торчали бы.
  BorderRadius _radius(bool out) {
    const big = Radius.circular(Tokens.radiusL);
    const small = Radius.circular(Tokens.s4);
    final top = pos.joinedAbove ? small : big;
    final bottom = pos.joinedBelow ? small : big;
    return out
        ? BorderRadius.only(
            topLeft: big,
            bottomLeft: big,
            topRight: top,
            bottomRight: bottom,
          )
        : BorderRadius.only(
            topRight: big,
            bottomRight: big,
            topLeft: top,
            bottomLeft: bottom,
          );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final out = message.isOutgoing;
    final t = message.rxTime;
    final time =
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

    final bubble = AnimatedContainer(
      duration: const Duration(milliseconds: 250),
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s12,
        vertical: Tokens.s8,
      ),
      decoration: BoxDecoration(
        color: highlighted
            ? scheme.tertiaryContainer
            : out
            ? scheme.primaryContainer
            // Обращение ко мне — цветом пузыря, а не рамкой: рамка рвёт
            // склеенную серию.
            : mention ?? incoming ?? scheme.surfaceContainerHigh,
        borderRadius: _radius(out),
      ),
      child: IntrinsicWidth(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!out && !pos.joinedAbove)
              Text(
                author,
                style: text.labelMedium?.copyWith(color: scheme.primary),
              ),
            if (message.replyId != null)
              GestureDetector(
                onTap: onOpenQuote,
                child: _Quote(quoted, quotedAuthor),
              ),
            if (filtered)
              Text(
                context.l10n.filtered_a13eeb,
                style: text.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            if (ignored)
              _HiddenBody(message)
            else if (messageContent(message) case StickerMessageContent(
              :final envelope,
            ))
              StickerMessageBody(envelope: envelope)
            else if (!isTextMessage(message))
              Text(context.l10n.unsupportedMessage)
            else ...[
              LinkText(message.body),
              MessageImages(message.body),
            ],
            if (reactions.isNotEmpty)
              Align(
                alignment: Alignment.centerLeft,
                child: ReactionChips(
                  groups: reactions,
                  outgoing: out,
                  onOpen: (e) => onOpenReactions(reactions, e),
                ),
              ),
            const SizedBox(height: Tokens.s4),
            // Слева источник (и хопы), по центру шлюзы, справа время.
            Row(
              children: [
                if (message.pkiEncrypted) ...[
                  const _PkiIcon(true, size: 12),
                  const SizedBox(width: Tokens.s4),
                ],
                if (message.xeddsaSigned) ...[
                  Tooltip(
                    message: context.l10n.senderSignatureVerified_96ee0d,
                    child: Icon(Icons.draw_outlined, size: 12),
                  ),
                  const SizedBox(width: Tokens.s4),
                ],
                _SourceIcons(
                  message: message,
                  mirror: mirror,
                  color: infoColor,
                ),
                const Spacer(),
                if (showRelays(message, mirror: mirror)) ...[
                  const SizedBox(width: Tokens.s8),
                  RelayChip(
                    count: message.relayCount,
                    onTap: onOpenRelays,
                    color: infoColor,
                  ),
                  const SizedBox(width: Tokens.s8),
                  const Spacer(),
                ] else
                  const SizedBox(width: Tokens.s12),
                Text(time, style: text.labelSmall?.copyWith(color: infoColor)),
                if (out && message.ackState != AckState.none) ...[
                  const SizedBox(width: Tokens.s4),
                  _AckIcon(message),
                ],
              ],
            ),
          ],
        ),
      ),
    );

    return Padding(
      // В серии пузыри стоят плотно.
      padding: EdgeInsets.only(
        top: pos.joinedAbove ? 1 : Tokens.s4,
        bottom: pos.joinedBelow ? 1 : Tokens.s4,
      ),
      child: Row(
        mainAxisAlignment: out
            ? MainAxisAlignment.end
            : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (!out) ...[
            // Аватар — у нижнего пузыря серии, над остальными — отступ.
            if (pos.joinedBelow)
              const SizedBox(width: _avatarSize)
            else
              GestureDetector(
                onTap: onOpenNode,
                child: FramedNodeAvatar(
                  nodeNum: message.fromNum,
                  shortName: shortName,
                  size: _avatarSize,
                ),
              ),
            const SizedBox(width: Tokens.s8),
          ],
          Flexible(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: GestureDetector(
                onLongPress: onMenu,
                onSecondaryTap: onMenu,
                child: bubble,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

const _avatarSize = 36.0;

/// Плашка дня между сообщениями: «Сегодня», «Вчера», «20 окт.».
/// Граница прочитанного: над первым сообщением, пришедшим без вас.
class _NewDivider extends StatelessWidget {
  const _NewDivider();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s8),
      child: Row(
        children: [
          Expanded(child: Divider(color: scheme.primary)),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
            child: Text(
              context.l10n.newMessages_f8bbc3,
              style: Theme.of(
                context,
              ).textTheme.labelMedium?.copyWith(color: scheme.primary),
            ),
          ),
          Expanded(child: Divider(color: scheme.primary)),
        ],
      ),
    );
  }
}

class _DayChip extends StatelessWidget {
  const _DayChip(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: Tokens.s8),
        padding: const EdgeInsets.symmetric(
          horizontal: Tokens.s12,
          vertical: Tokens.s4,
        ),
        decoration: ShapeDecoration(
          color: scheme.surfaceContainerHighest,
          shape: const StadiumBorder(),
        ),
        child: Text(
          label,
          style: Theme.of(
            context,
          ).textTheme.labelMedium?.copyWith(color: scheme.onSurfaceVariant),
        ),
      ),
    );
  }
}

/// Чужое сообщение обращено ко мне: упоминание имени или ID своей ноды
/// (как для уведомлений) или ответ на моё сообщение.
bool _toMe(Message m, Map<int, Message> byPacket, int? me, Node? myNode) {
  if (isTextMessage(m) &&
      me != null &&
      NodeMentions.mentions(
        m.body,
        me,
        longName: myNode?.longName ?? '',
        shortName: myNode?.shortName ?? '',
        userId: myNode?.userId ?? '',
      )) {
    return true;
  }
  final q = m.replyId == null ? null : byPacket[m.replyId];
  return q != null && (q.isOutgoing || (me != null && q.fromNum == me));
}

class _Quote extends StatelessWidget {
  const _Quote(this.quoted, this.author);

  final Message? quoted;
  final String? author;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return Container(
      margin: const EdgeInsets.symmetric(vertical: Tokens.s4),
      padding: const EdgeInsets.only(left: Tokens.s8),
      decoration: BoxDecoration(
        border: Border(left: BorderSide(color: scheme.primary, width: 3)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (quoted != null)
            if (messageContent(quoted!) case StickerMessageContent(
              :final envelope,
            ))
              Padding(
                padding: const EdgeInsets.only(right: Tokens.s8),
                child: StickerMessageBody(envelope: envelope, compact: true),
              ),
          Flexible(
            child: Text(
              quoted == null
                  ? context.l10n.replyToMessage_4e6ac3
                  : '${author ?? ''}: ${messagePreview(context, quoted!)}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }
}

class _AckIcon extends StatelessWidget {
  const _AckIcon(this.message);

  final Message message;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (icon, color) = switch (deliveryOf(message)) {
      Delivery.sending => (Icons.schedule, scheme.outline),
      Delivery.delivered => (Icons.done_all, scheme.primary),
      Delivery.proven => (Icons.verified, StatusColors.ok),
      Delivery.forged => (Icons.gpp_bad_outlined, scheme.error),
      Delivery.failed => (Icons.error_outline, scheme.error),
    };
    return Tooltip(
      message: context.builtIn(deliveryHint(message)),
      child: Icon(icon, size: 14, color: color),
    );
  }
}

class _SourceIcons extends StatelessWidget {
  const _SourceIcons({required this.message, required this.mirror, this.color});

  final Color? color;

  final Message message;
  final bool mirror;

  @override
  Widget build(BuildContext context) {
    final color = this.color ?? Theme.of(context).colorScheme.outline;
    final style = Theme.of(
      context,
    ).textTheme.labelSmall?.copyWith(color: color);
    final hops = messageHops(message);
    final signal = context.builtInOrNull(directSignal(message));
    Widget label(IconData icon, String text, String hint) => Tooltip(
      message: hint,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: color),
          const SizedBox(width: 3),
          Text(text, style: style),
        ],
      ),
    );
    // Как в iOS: RX и хопы для эфира, иначе зеркало.
    final items = [
      if (message.heardOnRadio && !message.isOutgoing) ...[
        label(
          CupertinoIcons.dot_radiowaves_right,
          'RX',
          context.l10n.heardOverTheAir_d31ee9,
        ),
        if (hops != null)
          label(
            CupertinoIcons.arrow_branch,
            '$hops',
            context.l10n.hops_3baa0e((hops).toString()),
          ),
        if (signal != null) Text(signal, style: style),
      ] else if (mirror && message.heardOnMirror)
        // Своё сообщение ушло через свою ноду: зеркало лишь услышало его
        // эфир. «NET», а не «MQTT»: это зеркало, а не прямой MQTT.
        message.isOutgoing
            ? label(
                CupertinoIcons.dot_radiowaves_right,
                'TX',
                context.l10n.sentOverTheAir_740ec0,
              )
            : label(
                CupertinoIcons.globe,
                'NET',
                context.l10n.fromMirror_f5296f,
              ),
    ];
    // Row, а не Wrap: Wrap не учитывает spacing в intrinsic-ширине,
    // и пузырь (IntrinsicWidth) получался уже футера.
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final (i, w) in items.indexed) ...[
          if (i > 0) const SizedBox(width: Tokens.s8),
          w,
        ],
      ],
    );
  }
}

/// Меню фильтра сообщений в шапке чата (как у Android).
class _FilterMenu extends StatelessWidget {
  const _FilterMenu({
    required this.count,
    required this.shown,
    required this.offHere,
    required this.onToggleShown,
    required this.onToggleHere,
  });

  final int count;
  final bool shown;
  final bool offHere;
  final VoidCallback onToggleShown;
  final VoidCallback onToggleHere;

  @override
  Widget build(BuildContext context) => PopupMenuButton<VoidCallback>(
    tooltip: context.l10n.messageFilter_cf2a46,
    icon: Badge(
      isLabelVisible: count > 0 && !shown && !offHere,
      label: Text('$count'),
      child: Icon(
        offHere ? Icons.filter_alt_off_outlined : Icons.filter_alt_outlined,
      ),
    ),
    onSelected: (f) => f(),
    itemBuilder: (_) => [
      if (count > 0 && !offHere)
        PopupMenuItem(
          value: onToggleShown,
          child: Text(
            shown
                ? context.l10n.hideFilteredMessages_3a8226((count).toString())
                : context.l10n.showFilteredMessages_0be3c1((count).toString()),
          ),
        ),
      PopupMenuItem(
        value: onToggleHere,
        child: Text(
          offHere
              ? context.l10n.enableFilterHere_f6dfd3
              : context.l10n.disableFilterHere_24f1d5,
        ),
      ),
    ],
  );
}

/// Сколько шлюзов зеркала приняли сообщение; нажатие — карта ретрансляций.
class RelayChip extends StatelessWidget {
  const RelayChip({
    super.key,
    required this.count,
    required this.onTap,
    this.color,
  });

  final Color? color;

  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = this.color ?? scheme.outline;
    return Tooltip(
      message: context.l10n.gatewaysShowOnMap_6e8104((count).toString()),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: ShapeDecoration(
            color: scheme.onSurface.withValues(alpha: 0.08),
            shape: const StadiumBorder(),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                CupertinoIcons.antenna_radiowaves_left_right,
                size: 13,
                color: color,
              ),
              const SizedBox(width: 3),
              Text(
                '$count',
                style: Theme.of(
                  context,
                ).textTheme.labelSmall?.copyWith(color: color),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Ключ собеседника не совпал с записанным (как в iOS: писать можно,
/// но предупреждаем). Тексты — из перевода официального iOS.
class _KeyMismatchBar extends StatelessWidget {
  const _KeyMismatchBar(this.num);

  final int num;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Tokens.s12),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            Icons.key_off,
            size: 14,
            color: Theme.of(context).colorScheme.error,
          ),
          const SizedBox(width: Tokens.s4),
          Flexible(
            child: Text(
              context.l10n.thereIsAnIssueWithThis_da58d6,
              style: t.bodySmall,
            ),
          ),
          TextButton(
            onPressed: () => openNode(context, num),
            child: Text(context.l10n.details_abaf4c),
          ),
        ],
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.all(Tokens.s12),
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: TextStyle(color: Theme.of(context).colorScheme.outline),
        ),
      ),
    );
  }
}

/// Поле ввода: лимит в байтах, Enter — отправить, Shift+Enter — перенос.
class _Composer extends ConsumerStatefulWidget {
  const _Composer({
    super.key,
    required this.chatId,
    required this.replyTo,
    required this.replyAuthor,
    required this.onCancelReply,
    required this.onSend,
    required this.onSticker,
  });

  final Future<bool> Function(StickerSelection selection) onSticker;
  final String chatId;
  final Message? replyTo;
  final String? replyAuthor;
  final VoidCallback onCancelReply;

  /// [first] — первая часть сообщения (только она несёт цитату).
  final Future<bool> Function(String text, {required bool first}) onSend;

  @override
  ConsumerState<_Composer> createState() => _ComposerState();
}

class _ComposerState extends ConsumerState<_Composer> {
  final _text = TextEditingController();
  final _focus = AndroidInputFocus();
  final _emojiMenu = MenuController();
  String? _dismissedMentionPrefix;
  int _mentionIndex = 0;

  @override
  void initState() {
    super.initState();
    final drafts = ref.read(chatDraftsProvider);
    _text.text = drafts[widget.chatId] ?? '';
    _text.addListener(() {
      // Черновик переживает уход с вкладки и переход в другой чат.
      final t = _text.text;
      if (t.isEmpty) {
        drafts.remove(widget.chatId);
      } else {
        drafts[widget.chatId] = t;
      }
      setState(() {});
    });
  }

  @override
  void didUpdateWidget(_Composer old) {
    super.didUpdateWidget(old);
    if (widget.replyTo != null && old.replyTo != widget.replyTo) {
      _focus.requestFocus();
    }
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  int get _zip => ref.read(glyphZipLevelProvider).value ?? 0;

  /// Текст из поля без невидимых символов — его считаем и отправляем.
  String get _clean => stripInvisible(_text.text).trim();

  /// Что реально уйдёт в эфир.
  String _outgoing(int zip) => GlyphZip.apply(_clean, zip);

  /// Части для отправки: длинный текст — несколькими сообщениями.
  List<String> _parts(int zip) => MessageSplit.split(_outgoing(zip));

  bool _valid(int zip) {
    final n = _parts(zip).length;
    return n > 0 && n <= MessageSplit.maxParts;
  }

  /// Идёт отправка частей: (отправлено, всего).
  (int, int)? _progress;
  bool _pickingSticker = false;

  Future<void> _submit(int delaySeconds) async {
    final strings = context.l10n;
    final zip = _zip;
    if (_progress != null ||
        _pickingSticker ||
        !_valid(zip) ||
        !ref.read(canSendProvider)) {
      return;
    }
    final text = _clean;
    final parts = MessageSplit.split(
      GlyphZip.apply(text, zipLevelToSend(text, zip)),
    );
    var sent = 0;
    setState(() => _progress = (0, parts.length));
    // Одна пауза на всю серию, даже если в процессе изменили настройку.
    final delay = Duration(seconds: delaySeconds);
    for (final part in parts) {
      if (sent > 0) await Future<void>.delayed(delay);
      if (!mounted || !await widget.onSend(part, first: sent == 0)) break;
      sent++;
      if (mounted) setState(() => _progress = (sent, parts.length));
    }
    if (!mounted) return;
    setState(() => _progress = null);
    if (sent == parts.length) {
      _text.clear();
    } else if (sent > 0) {
      toasts.show(
        strings.sentOf_167cc7((sent).toString(), (parts.length).toString()),
      );
    }
    _focus.requestFocus();
  }

  Future<void> _openStickerPicker() async {
    if (_progress != null || _pickingSticker || !ref.read(canSendProvider)) {
      return;
    }
    _focus.unfocus();
    final chat = widget.chatId;
    setState(() => _pickingSticker = true);
    try {
      final selection = await showStickerPicker(context);
      if (selection != null &&
          mounted &&
          widget.chatId == chat &&
          _progress == null &&
          ref.read(canSendProvider)) {
        await widget.onSticker(selection);
      }
    } finally {
      if (mounted) setState(() => _pickingSticker = false);
    }
  }

  bool _uploading = false;

  /// Выбрать картинку, загрузить и вставить ссылку в поле.
  Future<void> _attachImage(ImageUploads images) async {
    final strings = context.l10n;
    // Поле в фокусе, пока открыт системный выбор фото: после возврата iOS
    // поднимает клавиатуру сама, а Flutter не получает её высоту — поле
    // ввода оказывается под клавиатурой. Снимаем фокус заранее и
    // возвращаем его, когда окно выбора уже закрылось.
    _focus.unfocus();
    try {
      final files = await FilePicker.pickFiles(type: FileType.image);
      if (files.isEmpty) return _refocusAfterPicker();
      setState(() => _uploading = true);
      final img = await images.upload(await files.first.readAsBytes());
      final t = _text.text;
      final sep = t.isEmpty || t.endsWith(' ') || t.endsWith('\n') ? '' : ' ';
      _text.text = '$t$sep${img.url}';
      _text.selection = TextSelection.collapsed(offset: _text.text.length);
      toasts.success(strings.imageUploadedStoredForDays_144c69);
    } catch (e) {
      toasts.error('$e');
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
    _refocusAfterPicker();
  }

  /// Вернуть фокус после закрытия системного окна (анимация ~0,3 с).
  void _refocusAfterPicker() {
    Future.delayed(const Duration(milliseconds: 400), () {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final canSend = ref.watch(canSendProvider);
    final images = ref.watch(imageUploadsProvider);
    final zip = ref.watch(glyphZipLevelProvider).value ?? 0;
    final delaySeconds =
        ref.watch(messagePartDelayProvider).value ??
        MessageSplit.defaultDelaySeconds;
    final bytes = messageBytes(_outgoing(zip));
    final parts = _parts(zip).length;
    final over = parts > MessageSplit.maxParts;
    final progress = _progress;
    final reply = widget.replyTo;
    var query = !widget.chatId.startsWith('dm:') && _text.selection.isCollapsed
        ? NodeMentions.query(_text.text, _text.selection.baseOffset)
        : null;
    if (query != null &&
        _dismissedMentionPrefix != null &&
        _text.text.startsWith(_dismissedMentionPrefix!) &&
        query.start < _dismissedMentionPrefix!.length &&
        query.end >= _dismissedMentionPrefix!.length) {
      query = null;
    }
    final activeQuery = query;
    final candidates = query == null
        ? <Node>[]
        : NodeMentions.candidates(
            ref.watch(nodesProvider).value ?? <Node>[],
            query.query,
          );
    void selectMention(Node node) {
      final query = activeQuery;
      if (query == null) return;
      final name = NodeMentions.insertion(
        node,
        ref.read(mentionFormatProvider).value ?? 'longName',
      );
      final replacement = '$name ';
      _dismissedMentionPrefix =
          _text.text.substring(0, query.start) + replacement;
      _mentionIndex = 0;
      _text.value = TextEditingValue(
        text: _text.text.replaceRange(query.start, query.end, replacement),
        selection: TextSelection.collapsed(
          offset: query.start + replacement.length,
        ),
      );
      _focus.requestFocus();
    }

    // Свайп вниз по строке ввода прячет клавиатуру.
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onVerticalDragUpdate: (d) {
        if (d.delta.dy > 4 && _focus.hasFocus) _focus.unfocus();
      },
      child: SafeArea(
        top: false,
        child: Container(
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: scheme.outlineVariant)),
          ),
          padding: const EdgeInsets.fromLTRB(
            Tokens.s12,
            Tokens.s4,
            Tokens.s4,
            Tokens.s4,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (candidates.isNotEmpty)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 200),
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: candidates.length,
                    itemBuilder: (context, index) {
                      final node = candidates[index];
                      return ListTile(
                        dense: true,
                        selected: index == _mentionIndex % candidates.length,
                        title: Text(NodeMentions.insertion(node, 'longName')),
                        subtitle: Text(
                          '${node.shortName} · ${NodeMentions.nodeId(node.num)}',
                        ),
                        onTap: () => selectMention(node),
                      );
                    },
                  ),
                ),
              if (reply != null)
                Row(
                  children: [
                    Icon(Icons.reply, size: 16, color: scheme.primary),
                    const SizedBox(width: Tokens.s8),
                    if (messageContent(reply) case StickerMessageContent(
                      :final envelope,
                    ))
                      Padding(
                        padding: const EdgeInsets.only(right: Tokens.s8),
                        child: StickerMessageBody(
                          envelope: envelope,
                          compact: true,
                        ),
                      ),
                    Expanded(
                      child: Text(
                        '${widget.replyAuthor}: ${messagePreview(context, reply)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      tooltip: context.l10n.cancelReply_d5465b,
                      icon: const Icon(Icons.close, size: 18),
                      onPressed: widget.onCancelReply,
                    ),
                  ],
                ),
              // Счётчик над строкой: внутри поля он менял его высоту и
              // сбивал выравнивание с кнопками.
              if (bytes > 0)
                Align(
                  alignment: Alignment.centerRight,
                  child: Padding(
                    padding: const EdgeInsets.only(
                      top: Tokens.s4,
                      right: Tokens.s12,
                    ),
                    child: Text(
                      parts <= 1
                          ? '$bytes / $maxMessageBytes'
                          : over
                          ? context.l10n.tooLongMoreThanMessages_f438b3(
                              (MessageSplit.maxParts).toString(),
                            )
                          : context.l10n.bytesWillSendAsMessages_e34c7b(
                              (bytes).toString(),
                              (parts).toString(),
                            ),
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: over ? scheme.error : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
              IconButtonTheme(
                data: IconButtonThemeData(
                  style: IconButton.styleFrom(
                    fixedSize: const Size.square(_rowHeight),
                    visualDensity: VisualDensity.standard,
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: CallbackShortcuts(
                        bindings: {
                          const SingleActivator(LogicalKeyboardKey.escape): () {
                            if (_emojiMenu.isOpen) {
                              _emojiMenu.close();
                            } else if (candidates.isNotEmpty) {
                              setState(
                                () => _dismissedMentionPrefix = _text.text
                                    .substring(0, activeQuery!.end),
                              );
                            }
                          },
                          if (candidates.isNotEmpty) ...{
                            const SingleActivator(
                              LogicalKeyboardKey.arrowDown,
                            ): () => setState(
                              () => _mentionIndex =
                                  (_mentionIndex + 1) % candidates.length,
                            ),
                            const SingleActivator(
                              LogicalKeyboardKey.arrowUp,
                            ): () => setState(
                              () => _mentionIndex =
                                  (_mentionIndex - 1) % candidates.length,
                            ),
                            const SingleActivator(LogicalKeyboardKey.tab): () =>
                                selectMention(
                                  candidates[_mentionIndex % candidates.length],
                                ),
                          },
                          const SingleActivator(
                            LogicalKeyboardKey.enter,
                          ): candidates.isEmpty
                              ? () => _submit(delaySeconds)
                              : () => selectMention(
                                  candidates[_mentionIndex % candidates.length],
                                ),
                          const SingleActivator(
                            LogicalKeyboardKey.numpadEnter,
                          ): candidates.isEmpty
                              ? () => _submit(delaySeconds)
                              : () => selectMention(
                                  candidates[_mentionIndex % candidates.length],
                                ),
                        },
                        child: TextField(
                          controller: _text,
                          focusNode: _focus,
                          minLines: 1,
                          maxLines: 5,
                          keyboardType: TextInputType.multiline,
                          decoration: InputDecoration(
                            hintText: canSend
                                ? context.l10n.message_dc7234
                                : context.l10n.connectToANodeToSend_67b4d9,
                            border: InputBorder.none,
                            // Одна строка — ровно высота кнопок (48), текст
                            // по центру вровень с ними.
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(
                              vertical: 14,
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (switch (Theme.of(context).platform) {
                      TargetPlatform.macOS ||
                      TargetPlatform.windows ||
                      TargetPlatform.linux => true,
                      _ => false,
                    })
                      EmojiButton(
                        controller: _text,
                        focusNode: _focus,
                        menuController: _emojiMenu,
                        enabled:
                            canSend && progress == null && !_pickingSticker,
                      ),
                    IconButton(
                      tooltip: context.l10n.stickersTitle,
                      icon: const Icon(Icons.sticky_note_2_outlined),
                      onPressed: canSend && progress == null && !_pickingSticker
                          ? _openStickerPicker
                          : null,
                    ),
                    if (images != null)
                      _uploading
                          ? const SizedBox(
                              width: _rowHeight,
                              height: _rowHeight,
                              child: Center(
                                child: SizedBox.square(
                                  dimension: 20,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                ),
                              ),
                            )
                          : IconButton(
                              tooltip: context.l10n.image_690092,
                              icon: const Icon(Icons.image_outlined),
                              onPressed: canSend && !_pickingSticker
                                  ? () => _attachImage(images)
                                  : null,
                            ),
                    SizedBox(
                      height: _rowHeight,
                      child: Center(child: _ZipButton(level: zip)),
                    ),
                    if (progress != null)
                      SizedBox(
                        width: _rowHeight,
                        height: _rowHeight,
                        child: Center(
                          child: Text(
                            '${progress.$1}/${progress.$2}',
                            style: Theme.of(context).textTheme.labelMedium,
                          ),
                        ),
                      )
                    else
                      IconButton(
                        tooltip: context.l10n.send_76dcf7,
                        icon: const Icon(Icons.send),
                        onPressed: canSend && !_pickingSticker && _valid(zip)
                            ? () => _submit(delaySeconds)
                            : null,
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Высота строки ввода: как у IconButton.
const _rowHeight = 48.0;

/// Переключатель GlyphZip: цвет — уровень (серый, зелёный, жёлтый, красный).
class _ZipButton extends ConsumerWidget {
  const _ZipButton({required this.level});

  final int level;

  static const _colors = [Colors.grey, Colors.green, Colors.amber, Colors.red];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final color = _colors[level.clamp(0, GlyphZip.maxLevel)];
    return Tooltip(
      message: GlyphZip.hints[level.clamp(0, GlyphZip.maxLevel)],
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: () => ref
            .read(databaseProvider)
            .setSetting(
              AppSettingKeys.glyphZipLevel,
              '${(level + 1) % (GlyphZip.maxLevel + 1)}',
            ),
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: Tokens.s8,
            vertical: Tokens.s4,
          ),
          decoration: ShapeDecoration(
            color: color.withValues(alpha: 0.18),
            shape: StadiumBorder(
              side: BorderSide(color: color.withValues(alpha: 0.6)),
            ),
          ),
          child: Text(
            'ZIP',
            style: TextStyle(
              color: color,
              fontWeight: FontWeight.bold,
              fontSize: 12,
            ),
          ),
        ),
      ),
    );
  }
}

/// Замок PKI: зелёный — личное шифруется ключом ноды, жёлтый открытый — ключа нет.
class _PkiIcon extends StatelessWidget {
  const _PkiIcon(this.encrypted, {this.size = 18});

  final bool encrypted;
  final double size;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: encrypted
        ? context.l10n.encrypted_347a1a
        : context.l10n.notEncrypted_c40021,
    child: Icon(
      encrypted ? Icons.lock : Icons.lock_open,
      size: size,
      color: encrypted ? StatusColors.ok : StatusColors.warn,
    ),
  );
}

/// Свёрнутое сообщение игнорируемой ноды; нажатие раскрывает текст.
class _HiddenBody extends StatefulWidget {
  const _HiddenBody(this.message);

  final Message message;

  @override
  State<_HiddenBody> createState() => _HiddenBodyState();
}

class _HiddenBodyState extends State<_HiddenBody> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    if (_open) {
      final message = widget.message;
      return switch (messageContent(message)) {
        TextMessageContent(:final text) => LinkText(text),
        StickerMessageContent(:final envelope) => StickerMessageBody(
          envelope: envelope,
        ),
        UnsupportedMessageContent() => Text(context.l10n.unsupportedMessage),
      };
    }
    final t = Theme.of(context);
    return InkWell(
      onTap: () => setState(() => _open = true),
      child: Text(
        context.l10n.messageFromAnIgnoredNodeTap_0685fd,
        style: t.textTheme.bodySmall?.copyWith(
          color: t.colorScheme.onSurfaceVariant,
          fontStyle: FontStyle.italic,
        ),
      ),
    );
  }
}
