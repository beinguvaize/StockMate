// x-bill-online: 1 (migration 20270207, plan bill limit).
//
// The server refuses a bill over the plan's monthly limit only when the call
// says it is a LIVE first attempt. A queued replay must never say so: that
// bill was already handed to the customer offline, so the server has to accept
// it (and flag it). SupabaseSyncTransport sends the header exactly when
// isLiveBillAttempt() is true; this records that flag per call.

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/sync_service.dart';

import 'support/fake_sync_transport.dart';

class _RecordingTransport extends FakeSyncTransport {
  _RecordingTransport({super.online});

  /// 'rpc_name:p_id:live' or 'rpc_name:p_id:replay', in call order.
  final marks = <String>[];

  @override
  Future<dynamic> rpc(String name, Map<String, dynamic> params) {
    marks.add('$name:${params['p_id']}:${isLiveBillAttempt() ? 'live' : 'replay'}');
    return super.rpc(name, params);
  }
}

void main() {
  late AppDatabase db;
  late _RecordingTransport net;
  late SyncService svc;

  setUp(() {
    db = AppDatabase.connect(NativeDatabase.memory());
    net = _RecordingTransport(online: false);
    svc = SyncService(db, transport: net, autoStart: false);
  });
  tearDown(() async {
    svc.dispose();
    await db.close();
  });

  test('the direct online attempt of a bill is marked live', () async {
    net.online = true;
    final queued = await svc.rpcOnlineOrQueue('process_sale', saleParams('SAL-LIVE'));
    expect(queued, isFalse);
    expect(net.marks, ['process_sale:SAL-LIVE:live']);
  });

  test('a queued bill replayed later is never marked live', () async {
    final queued = await svc.rpcOnlineOrQueue('process_sale', saleParams('SAL-Q'));
    expect(queued, isTrue);
    // The phone tries once (airplane mode fails it before it leaves); that
    // attempt is the live one. The queued job is not.
    expect(net.marks, ['process_sale:SAL-Q:live']);

    net.online = true;
    await svc.sync(force: true);
    expect(net.marks, ['process_sale:SAL-Q:live', 'process_sale:SAL-Q:replay']);
    expect(net.recorded.keys, contains('SAL-Q'));
  });

  test('a bill whose live attempt dropped is replayed without the mark', () async {
    net.online = true;
    net.commitThenTimeout.add('SAL-T');
    final queued = await svc.rpcOnlineOrQueue('process_sale', saleParams('SAL-T'));
    expect(queued, isTrue, reason: 'transport failure: kept for the replay');
    await svc.sync(force: true);
    expect(net.marks, ['process_sale:SAL-T:live', 'process_sale:SAL-T:replay']);
  });

  test('other RPCs are never marked live', () async {
    net.online = true;
    await svc.rpcOnlineOrQueue('settle_client_payment', {'p_id': 'PAY-1', 'p_client_id': null});
    expect(net.marks.where((m) => m.endsWith(':live')), isEmpty);
  });

  test('outside the marker nothing is live', () {
    expect(isLiveBillAttempt(), isFalse);
  });
}
