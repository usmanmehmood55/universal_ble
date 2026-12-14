import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:universal_ble/universal_ble.dart';
import 'package:universal_ble_hil/src/hil_peripheral.dart';

/// The fixture's duplicate-UUID service is a second instance of the HIL
/// service UUID, holding two instances of the deterministic-value
/// characteristic UUID. The public API names a service and a characteristic
/// by UUID only, so it cannot address those instances. What it must do is
/// report them, and keep every request by UUID on the original HIL service,
/// the only one with a control, write or notify characteristic. A request
/// that lands on the duplicate shows: it fails, or reads `DUPLICATE-A` or
/// `DUPLICATE-B`.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  group('UniversalBle duplicate UUID tests (DUP)', () {
    late HilPeripheral peripheral;
    var setupSucceeded = false;

    setUp(() async {
      setupSucceeded = false;
      await UniversalBle.requestPermissions();
      peripheral = await HilPeripheral.open();
      setupSucceeded = true;
      await peripheral.setDuplicateUuidService(enabled: true);
      await _eventually(() async =>
          _hilInstances(await peripheral.discover(withDescriptors: false))
              .length ==
          2);
    });

    tearDown(() async {
      if (!setupSucceeded) return;
      setupSucceeded = false;
      try {
        // Reset removes it too, but only once the next test connects.
        await peripheral.setDuplicateUuidService(enabled: false);
      } catch (_) {
        // A scenario may leave the fixture disconnected.
      }
      try {
        await peripheral.close();
      } catch (_) {}
    });

    testWidgets(
      '[DUP-001] discovers both instances of a service UUID, each with its '
      'own characteristics',
      (_) async {
        final instances =
            _hilInstances(await peripheral.discover(withDescriptors: true));
        expect(instances, hasLength(2));

        final original = instances.singleWhere((service) =>
            service.characteristics.any((c) => _is(c.uuid, HilUuid.control)));
        final duplicate =
            instances.singleWhere((service) => !identical(service, original));
        expect(original.characteristics, hasLength(11),
            reason: 'the duplicate adds nothing to the original service');

        // Two instances of one characteristic UUID, kept apart.
        expect(duplicate.characteristics, hasLength(2));
        for (final characteristic in duplicate.characteristics) {
          expect(_is(characteristic.uuid, HilUuid.read), isTrue);
          expect(characteristic.properties, [CharacteristicProperty.read]);
          expect(characteristic.descriptors.where((d) => _is(d.uuid, '2901')),
              hasLength(1),
              reason: 'each instance keeps its own User Description');
        }
        // The original's 0004 has its User Description and the custom
        // descriptor; the duplicates have only theirs.
        final originalRead = original.characteristics
            .singleWhere((c) => _is(c.uuid, HilUuid.read));
        expect(originalRead.descriptors.map((d) => d.uuid),
            containsAll([_uuid('2901'), _uuid(HilUuid.descriptor)]));
      },
      timeout: const Timeout(Duration(minutes: 1)),
    );

    testWidgets(
      '[DUP-002] sends every request by UUID to the original instance',
      (_) async {
        // A read the duplicate would answer with DUPLICATE-A or -B.
        expect(utf8.decode(await peripheral.read(HilUuid.read)), 'HIL-READ-V1');
        await peripheral.setReadValue(utf8.encode('ORIGINAL'));
        expect(utf8.decode(await peripheral.read(HilUuid.read)), 'ORIGINAL');

        // The control, write, mirror and notify characteristics exist only in
        // the original: resolving the duplicate service first fails here.
        expect((await peripheral.readState()).contractRevision,
            HilPeripheral.contractRevision);
        await peripheral.write(HilUuid.write, [0xd1, 0x9a]);
        expect(await peripheral.read(HilUuid.writeMirror), [0xd1, 0x9a]);

        // A descriptor of the original 0004 that the duplicates lack.
        expect(utf8.decode(await peripheral.readDescriptor()),
            'HIL-DESCRIPTOR-V1');

        await peripheral.subscribe(HilUuid.notify);
        final value = peripheral.values(HilUuid.notify).first;
        await peripheral.requestNotification(utf8.encode('DUP-NOTIFY'));
        expect(utf8.decode(await value.timeout(HilPeripheral.operationTimeout)),
            'DUP-NOTIFY');
        await peripheral.unsubscribe(HilUuid.notify);
      },
      timeout: const Timeout(Duration(minutes: 1)),
    );

    testWidgets(
      '[DUP-003] keeps both instances apart after a reconnect',
      (_) async {
        // Connect-time discovery and any per-connection cache start again
        // with the duplicate already in the database.
        await UniversalBle.disconnect(peripheral.deviceId,
            timeout: HilPeripheral.operationTimeout);
        await peripheral.reconnect();

        expect(_hilInstances(await peripheral.discover(withDescriptors: false)),
            hasLength(2));
        expect(utf8.decode(await peripheral.read(HilUuid.read)), 'HIL-READ-V1');
        await peripheral.write(HilUuid.write, [0x3c]);
        expect(await peripheral.read(HilUuid.writeMirror), [0x3c]);
      },
      timeout: const Timeout(Duration(minutes: 1)),
    );

    testWidgets(
      '[DUP-004] reports one instance again once the duplicate is removed',
      (_) async {
        // Requests resolved while the duplicate was there must not stay on a
        // service that is gone.
        expect(utf8.decode(await peripheral.read(HilUuid.read)), 'HIL-READ-V1');
        await peripheral.setDuplicateUuidService(enabled: false);
        await _eventually(() async =>
            _hilInstances(await peripheral.discover(withDescriptors: false))
                .length ==
            1);

        final services = await peripheral.discover(withDescriptors: false);
        expect(_hilInstances(services).single.characteristics, hasLength(11));
        expect(utf8.decode(await peripheral.read(HilUuid.read)), 'HIL-READ-V1');
        await peripheral.write(HilUuid.write, [0x4b]);
        expect(await peripheral.read(HilUuid.writeMirror), [0x4b]);
      },
      timeout: const Timeout(Duration(minutes: 1)),
    );
  }, skip: kIsWeb);
}

/// Every discovered instance of the HIL service UUID, in discovery order.
List<BleService> _hilInstances(List<BleService> services) =>
    services.where((service) => _is(service.uuid, HilUuid.service)).toList();

bool _is(String uuid, String expected) =>
    BleUuidParser.compareStrings(uuid, expected);

String _uuid(String uuid) => BleUuidParser.string(uuid);

/// Repeats [condition] until it holds. Adding or removing a service raises
/// Service Changed, which a host handles in its own time.
Future<void> _eventually(
  Future<bool> Function() condition, {
  Duration timeout = const Duration(seconds: 15),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (await condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  fail('Condition was not satisfied within $timeout');
}
