import 'package:flutter_test/flutter_test.dart';
import 'package:meshex/core/proto/mesh.dart';
import 'package:meshex/core/radio/journal.dart';
import 'package:meshex/core/radio/radio_session.dart';
import 'package:meshex/core/radio/send_queue.dart';

import 'support/fake_transport.dart';

void main() {
  test(
    'время отправляется своей ноде один раз при каждом подключении',
    () async {
      final s = RadioSession(Journal());
      for (final me in [42, 0xf0123456]) {
        final t = FakeTransport();
        await s.connect(RadioTarget('fake', (_) => t));
        final start = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        for (final id in [0, broadcastNum, me, me]) {
          t.reply(FromRadio(myInfo: MyNodeInfo(myNodeNum: id)));
        }
        await pumpEventQueue();
        expect(s.state, RadioState.configuring);
        final packet = t.sent.where((m) => m.hasPacket()).single.packet;
        expect(packet.to, me);
        expect(packet.id, isNonZero);
        expect(packet.decoded.portnum, PortNum.ADMIN_APP);
        expect(
          AdminMessage.fromBuffer(packet.decoded.payload).setTimeOnly,
          inInclusiveRange(
            start,
            DateTime.now().millisecondsSinceEpoch ~/ 1000,
          ),
        );
        await s.disconnect();
      }
    },
  );

  test('ошибка установки времени не прерывает загрузку конфигурации', () async {
    final t = FakeTransport();
    t.onSend = (m) {
      if (m.hasPacket()) throw StateError('write failed');
      if (m.wantConfigId == RadioSession.configNonce) {
        t.reply(FromRadio(myInfo: MyNodeInfo(myNodeNum: 42)));
      }
      if (m.hasWantConfigId()) {
        t.reply(FromRadio(configCompleteId: m.wantConfigId));
      }
    };
    final s = RadioSession(Journal());
    await s.connect(RadioTarget('fake', (_) => t));
    await pumpEventQueue();
    expect(t.sent.where((m) => m.hasPacket()), hasLength(1));
    expect(s.state, RadioState.ready);
    await s.disconnect();
  });

  test('двухфазный want_config: конфиг → база нод → ready', () async {
    final t = FakeTransport();
    t.onSend = (m) {
      if (m.hasWantConfigId()) {
        Future.microtask(
          () => t.reply(FromRadio(configCompleteId: m.wantConfigId)),
        );
      }
    };
    final s = RadioSession(Journal());
    final states = <RadioState>[];
    s.addListener(() => states.add(s.state));
    await s.connect(RadioTarget('fake', (_) => t));
    await pumpEventQueue();

    expect(
      t.sent.where((m) => m.hasWantConfigId()).map((m) => m.wantConfigId),
      [RadioSession.configNonce, RadioSession.nodesNonce],
    );
    expect(
      states,
      containsAllInOrder([
        RadioState.configuring,
        RadioState.loadingNodes,
        RadioState.ready,
      ]),
    );
    await s.disconnect();
  });

  test(
    'нода молчит на запрос базы нод — повтор, затем полный конфиг',
    () async {
      final t = FakeTransport();
      var nodesAsked = 0;
      t.onSend = (m) {
        if (!m.hasWantConfigId()) return;
        final id = m.wantConfigId;
        if (id == RadioSession.nodesNonce) {
          nodesAsked++;
          return; // как 2.7.23 по Wi‑Fi: не отвечает
        }
        Future.microtask(() => t.reply(FromRadio(configCompleteId: id)));
      };
      final s = RadioSession(Journal())
        ..nodesTimeout = const Duration(milliseconds: 20);
      await s.connect(RadioTarget('fake', (_) => t));
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(nodesAsked, 2);
      expect(
        t.sent.where((m) => m.hasWantConfigId()).last.wantConfigId,
        RadioSession.fullNonce,
      );
      expect(s.state, RadioState.ready);
      await s.disconnect();
    },
  );

  test('ACK приходит в sendPacket, разрыв завершает ожидающие', () async {
    final t = FakeTransport();
    t.onSend = (m) {
      if (m.hasPacket()) {
        Future.microtask(() {
          t.reply(
            FromRadio(queueStatus: QueueStatus(meshPacketId: m.packet.id)),
          );
          if (m.packet.channel == 0) {
            t.reply(
              FromRadio(
                packet: MeshPacket(
                  from: 1,
                  decoded: Data(
                    portnum: PortNum.ROUTING_APP,
                    requestId: m.packet.id,
                    payload: Routing(
                      errorReason: Routing_Error.NONE,
                    ).writeToBuffer(),
                  ),
                ),
              ),
            );
          }
        });
      }
    };
    final s = RadioSession(Journal())..autoReconnect = false;
    await s.connect(RadioTarget('fake', (_) => t));

    final ok = await s.sendPacket(MeshPacket(to: broadcastNum, wantAck: true));
    expect(ok.status, DeliveryStatus.acked);

    final pending = s.sendPacket(
      MeshPacket(to: broadcastNum, channel: 1, wantAck: true),
    );
    await pumpEventQueue();
    t.drop('test');
    expect((await pending).status, DeliveryStatus.disconnected);
    s.dispose();
  });

  test('TCP: нода перестала отвечать на heartbeat — разрыв', () async {
    final t = FakeTransport();
    var answer = true;
    t.onSend = (m) {
      if (m.hasWantConfigId()) {
        Future.microtask(
          () => t.reply(FromRadio(configCompleteId: m.wantConfigId)),
        );
      }
      if (m.hasHeartbeat() && answer) {
        Future.microtask(() => t.reply(FromRadio(queueStatus: QueueStatus())));
      }
    };
    final s = RadioSession(Journal())
      ..tcpHeartbeatInterval = const Duration(milliseconds: 30)
      ..heartbeatReply = const Duration(milliseconds: 10)
      ..silentDrop = ((_) => true)
      ..autoReconnect = false;
    await s.connect(RadioTarget('fake', (_) => t));
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(s.state, RadioState.ready);
    answer = false;
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(s.disconnects, 1);
    expect(s.state, RadioState.idle);
    await s.disconnect();
  });

  test('старая прошивка не отвечает на heartbeat — не рвём', () async {
    final t = FakeTransport();
    t.onSend = (m) {
      if (m.hasWantConfigId()) {
        Future.microtask(
          () => t.reply(FromRadio(configCompleteId: m.wantConfigId)),
        );
      }
    };
    final s = RadioSession(Journal())
      ..tcpHeartbeatInterval = const Duration(milliseconds: 20)
      ..heartbeatReply = const Duration(milliseconds: 5)
      ..silentDrop = ((_) => true);
    await s.connect(RadioTarget('fake', (_) => t));
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(s.disconnects, 0);
    expect(s.state, RadioState.ready);
    await s.disconnect();
  });
}
