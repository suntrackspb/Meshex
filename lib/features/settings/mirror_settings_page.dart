import 'dart:async';

import 'package:meshex/l10n/l10n.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../data/database.dart';
import '../../mirror/mirror_api.dart';
import '../../mirror/mirror_config.dart';
import '../../mirror/mirror_realtime.dart';
import '../../ui/kit/kit.dart';
import '../../app/link_badge.dart';

/// Настройки → Зеркало. По умолчанию выключено и без адреса;
/// включить можно только после успешной проверки адреса.
class MirrorSettingsPage extends ConsumerStatefulWidget {
  const MirrorSettingsPage({super.key});

  @override
  ConsumerState<MirrorSettingsPage> createState() => _MirrorSettingsPageState();
}

class _MirrorSettingsPageState extends ConsumerState<MirrorSettingsPage> {
  final _address = TextEditingController();
  bool _loaded = false;
  AppDatabase? _scope;
  bool _checking = false;
  bool _refreshing = false;
  String? _error;
  String? _ok;
  Timer? _disclosureTapWindow;
  int _disclosureTaps = 0;
  bool _showCapabilities = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The Settings tab can stay mounted when another tab is selected.
    final tabActive = TickerMode.valuesOf(context).enabled;
    final routeCurrent = ModalRoute.isCurrentOf(context);
    if (!tabActive || routeCurrent == false) _resetDisclosure();
  }

  @override
  void dispose() {
    _disclosureTapWindow?.cancel();
    _address.dispose();
    super.dispose();
  }

  void _resetDisclosure() {
    _disclosureTapWindow?.cancel();
    _disclosureTaps = 0;
    _showCapabilities = false;
  }

  void _tapDisclosure() {
    if (_disclosureTaps == 0) {
      _disclosureTapWindow = Timer(const Duration(seconds: 10), () {
        _disclosureTaps = 0;
      });
    }
    if (++_disclosureTaps == 10) {
      _disclosureTapWindow?.cancel();
      setState(() => _showCapabilities = true);
    }
  }

  AppDatabase get _db => ref.read(databaseProvider);

  /// Проверить адрес запросом к API и, если это зеркало, сохранить и включить.
  Future<void> _checkAndEnable() async {
    final db = _db;
    final address = _address.text.trim();
    final strings = context.l10n;
    final url = normalizeMirrorUrl(_address.text);
    if (url == null) {
      setState(() => _error = strings.invalidAddress_e5fb1c);
      return;
    }
    setState(() {
      _checking = true;
      _error = null;
      _ok = null;
    });
    final api = MirrorApi(url);
    try {
      final count = await api.probe();
      if (!mounted || !identical(db, _db)) return;
      await db.saveMirrorConfig(MirrorConfig(enabled: true, address: address));
      if (mounted && identical(db, _db)) {
        setState(
          () => _ok = strings.mirrorRespondingNodes_d2a09d((count).toString()),
        );
      }
    } on MirrorApiException catch (e) {
      if (mounted && identical(db, _db)) {
        setState(() => _error = strings.failed_317897((e).toString()));
      }
    } finally {
      api.close();
      if (mounted && identical(db, _db)) setState(() => _checking = false);
    }
  }

  Future<void> _refreshCapabilities() async {
    final db = _db;
    setState(() {
      _refreshing = true;
      _error = null;
      _ok = null;
    });
    try {
      final result = await ref.refresh(mirrorCapabilitiesLoadProvider.future);
      if (!mounted || !identical(db, _db)) return;
      setState(() {
        if (result.refreshed) {
          _ok = context.l10n.mirrorCapabilitiesUpdated;
        } else {
          _error = context.l10n.mirrorCapabilitiesUnavailable;
        }
      });
    } finally {
      if (mounted && identical(db, _db)) setState(() => _refreshing = false);
    }
  }

  Future<void> _disable() => _db.saveMirrorConfig(
    MirrorConfig(address: ref.read(mirrorConfigProvider).value?.address ?? ''),
  );

  @override
  Widget build(BuildContext context) {
    final db = ref.watch(databaseProvider);
    if (!identical(_scope, db)) {
      _scope = db;
      _resetDisclosure();
      _loaded = false;
      _checking = false;
      _refreshing = false;
      _error = null;
      _ok = null;
      _address.clear();
    }
    final cfg = ref.watch(mirrorConfigProvider).value;
    if (cfg != null && !_loaded) {
      _loaded = true;
      _address.text = cfg.address;
    }
    final enabled = cfg?.enabled ?? false;
    final rt = ref.watch(mirrorRealtimeProvider);
    final draft = normalizeMirrorUrl(_address.text);
    final changed = cfg == null || _address.text.trim() != cfg.address;
    final theme = Theme.of(context);
    final hidden = ref.watch(hiddenChannelsProvider).value ?? const {};

    return Scaffold(
      appBar: AppBar(
        title: Text(context.l10n.mirror_66ace6),
        actions: const [LinkBadge()],
      ),
      body: ListView(
        padding: pagePadding(context),
        children: [
          SectionCard(
            footer:
                '${context.l10n.mirrorSettingsScope}\n\n'
                '${context.l10n.mirrorServerAddressChatMessagesAnd_64453e}',
            children: [
              SwitchListTile.adaptive(
                secondary: const Icon(Icons.public),
                title: Text(context.l10n.mirror_66ace6),
                subtitle: Text(
                  enabled ? _stateText(rt) : context.l10n.disabled_d934ae,
                ),
                value: enabled,
                // Включение — только через проверку адреса.
                onChanged: _checking || cfg == null
                    ? null
                    : (v) => v ? _checkAndEnable() : _disable(),
              ),
              Padding(
                padding: const EdgeInsets.all(Tokens.s16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: Tokens.s12,
                  children: [
                    TextField(
                      controller: _address,
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      decoration: InputDecoration(
                        labelText: context.l10n.address_8db46e,
                        errorText:
                            _address.text.trim().isNotEmpty && draft == null
                            ? context.l10n.invalidAddress_e5fb1c
                            : null,
                        helperText: draft == null
                            ? null
                            : context.l10n.willUse_0a9e87((draft).toString()),
                      ),
                      onChanged: (_) => setState(() {
                        _error = null;
                        _ok = null;
                      }),
                      onSubmitted: (_) => _checkAndEnable(),
                    ),
                    _ServerDisclosure(
                      onTap: _tapDisclosure,
                      showCapabilities: _showCapabilities,
                    ),
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: Tokens.s12,
                      runSpacing: Tokens.s8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        FilledButton(
                          onPressed:
                              _checking ||
                                  draft == null ||
                                  (enabled && !changed)
                              ? null
                              : _checkAndEnable,
                          child: Text(
                            enabled && changed
                                ? context.l10n.checkAndApply_5b616e
                                : context.l10n.checkAndEnable_38d621,
                          ),
                        ),
                        if (cfg?.active == true)
                          OutlinedButton.icon(
                            onPressed: _checking || _refreshing || changed
                                ? null
                                : _refreshCapabilities,
                            icon: const Icon(Icons.refresh),
                            label: Text(context.l10n.mirrorCapabilitiesRefresh),
                          ),
                        if (_checking || _refreshing)
                          const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        if (enabled &&
                            rt != null &&
                            rt.state != MirrorState.connected)
                          TextButton(
                            onPressed: rt.reconnectNow,
                            child: Text(context.l10n.reconnect_91c240),
                          ),
                      ],
                    ),
                    if (_error != null || _ok != null)
                      Text(
                        context.builtIn(_error ?? _ok!),
                        style: TextStyle(
                          color: _error != null
                              ? theme.colorScheme.error
                              : StatusColors.ok,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
          if (hidden.isNotEmpty)
            SectionCard(
              footer: context.l10n.messagesFromHiddenChannelsAreNot_ae5ae7,
              children: [
                for (final k in [...hidden]..sort())
                  ListTile(
                    leading: const Icon(Icons.visibility_off_outlined),
                    title: Text(k),
                    trailing: TextButton(
                      onPressed: () => _db.unhideChannel(k),
                      child: Text(context.l10n.restore_c7aaa9),
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  String _stateText(MirrorRealtime? rt) => switch (rt?.state) {
    null || MirrorState.idle => context.l10n.waiting_5813a9,
    MirrorState.connecting => context.l10n.connecting_40b27e,
    MirrorState.connected =>
      rt?.transport == MirrorTransport.sse
          ? '${context.l10n.connected_1578f2} (SSE)'
          : context.l10n.connected_1578f2,
    MirrorState.waiting => context.l10n.disconnectedRetryingInS_c55f01(
      (rt!.retryIn).toString(),
    ),
    MirrorState.outdated =>
      context.l10n.yourApplicationVersionIsOutdatedPlease_d5ccc4,
  };
}

/// Видно до первой проверки адреса: даже она раскрывает IP серверу.
class _ServerDisclosure extends ConsumerWidget {
  const _ServerDisclosure({
    required this.onTap,
    required this.showCapabilities,
  });

  final VoidCallback onTap;
  final bool showCapabilities;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final strings = context.l10n;
    final response = showCapabilities
        ? ref.watch(mirrorCapabilitiesLoadProvider)
        : null;
    final responseJson = response?.value?.responseJson;
    return GestureDetector(
      onTap: showCapabilities ? null : onTap,
      child: Container(
        padding: const EdgeInsets.all(Tokens.s16),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(Tokens.radiusM),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              showCapabilities
                  ? 'GET /api/v1/capabilities'
                  : strings.connectingToACommunityServer_a8bcbd,
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: Tokens.s8),
            if (showCapabilities)
              if (responseJson != null)
                SelectableText(responseJson, style: Tokens.mono)
              else
                Text(
                  response?.isLoading == true
                      ? strings.waiting_5813a9
                      : strings.mirrorCapabilitiesResponseUnavailable,
                )
            else ...[
              Text(strings.youChooseTheServerItsOperator_f140c4),
              const SizedBox(height: Tokens.s8),
              Text(strings.whenCheckingAnAddressOrConnecting_ac269f),
              const SizedBox(height: Tokens.s8),
              Text(strings.theServerMayAlsoOfferImage_a319bd),
            ],
          ],
        ),
      ),
    );
  }
}
