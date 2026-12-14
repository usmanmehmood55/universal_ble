import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:universal_ble/universal_ble.dart';
import 'package:universal_ble_hil/src/hil_peripheral.dart';

/// Whether this host reports BLE 5 extended advertisements. Windows needs
/// Windows 10 2004 or later and a Bluetooth 5 adapter; Android needs a
/// Bluetooth 5 controller. Pass `--dart-define=HIL_EXTENDED_ADVERTISING=false`
/// on a host without them, such as Windows 10 1903/1909: the tests then check
/// that scanning still works and reports no extended advertisement (#411).
const _hostReportsExtended =
    bool.fromEnvironment('HIL_EXTENDED_ADVERTISING', defaultValue: true);

final _platformSupported = !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.android);

/// Skips tests that need extended advertisements reported: they run on
/// Windows and Android, on a host that reports them.
final _needsExtended = !_platformSupported || !_hostReportsExtended;

/// Skips tests that run on Windows and Android whatever the host reports.
final _needsPlatform = !_platformSupported;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  group('UniversalBle extended advertising tests (EXT)', () {
    late HilPeripheral peripheral;
    var setupSucceeded = false;

    setUp(() async {
      setupSucceeded = false;
      await UniversalBle.requestPermissions();
      peripheral = await HilPeripheral.open();
      setupSucceeded = true;
    });

    tearDown(() async {
      if (await UniversalBle.isScanning()) await UniversalBle.stopScan();
      if (setupSucceeded) {
        setupSucceeded = false;
        try {
          await peripheral.extended.close();
        } catch (_) {
          // Only EXT-003 connects to the extended address.
        }
        try {
          await peripheral.close();
        } catch (_) {
          // A scenario may leave the fixture disconnected.
        }
      }
    });

    testWidgets(
      '[EXT-001] reports a non-connectable extended advertisement in full',
      (_) async {
        const length = HilExtendedAdvertising.maxLength;
        await peripheral.setExtendedAdvertising(
            HilExtendedAdvertising.nonConnectable,
            length: length);
        await _leaveForScan(peripheral);
        final seen = await _scan([peripheral.extended.deviceId]);
        final extended = seen[peripheral.extended.deviceId]!;

        expect(extended, isNotEmpty,
            reason: 'the extended set was advertising');
        // 166 bytes of data cannot have come in a legacy PDU, and a result
        // with less of it was cut short.
        for (final device in extended) {
          expect(_payload(device, HilAdvertising.companyId),
              HilExtendedAdvertising.payload(length));
          expect(device.name, HilExtendedAdvertising.name);
          expect(device.connectable, isNot(isTrue));
        }
        await _expectExtendedSetStarted(peripheral);
      },
      timeout: const Timeout(Duration(minutes: 1)),
      skip: _needsExtended,
    );

    testWidgets(
      '[EXT-002] merges a scannable extended advertisement with its scan '
      'response',
      (_) async {
        const length = 100;
        await peripheral.setExtendedAdvertising(
            HilExtendedAdvertising.scannable,
            length: length);
        await _leaveForScan(peripheral);
        final seen = await _scan([peripheral.extended.deviceId]);
        final extended = seen[peripheral.extended.deviceId]!;

        // A scannable extended set may not carry advertising data, so the
        // name and the manufacturer data come only in the scan response.
        final complete = extended.where((device) =>
            device.name == HilExtendedAdvertising.name &&
            _hasPayload(device, HilAdvertising.companyId));
        expect(complete, isNotEmpty,
            reason: 'the scan response is merged into the result');
        for (final device in extended) {
          if (_hasPayload(device, HilAdvertising.companyId)) {
            expect(_payload(device, HilAdvertising.companyId),
                HilExtendedAdvertising.payload(length),
                reason: 'no result carries part of the scan response');
          }
          expect(device.connectable, isNot(isTrue));
        }
        // Once the scan response has been merged, later results keep it.
        final firstComplete = extended.indexOf(complete.first);
        for (final device in extended.skip(firstComplete)) {
          expect(device.name, HilExtendedAdvertising.name);
          expect(_hasPayload(device, HilAdvertising.companyId), isTrue);
        }
        await _expectExtendedSetStarted(peripheral);
      },
      timeout: const Timeout(Duration(minutes: 1)),
      skip: _needsExtended,
    );

    testWidgets(
      '[EXT-003] connects to a device that advertises only with extended '
      'advertising',
      (_) async {
        const length = 40;
        final extended = peripheral.extended;
        await peripheral.setExtendedAdvertising(
            HilExtendedAdvertising.connectable,
            length: length);
        await _leaveForScan(peripheral);
        final seen = await _scan([extended.deviceId, peripheral.deviceId]);

        expect(seen[extended.deviceId], isNotEmpty);
        expect(seen[peripheral.deviceId], isEmpty,
            reason: 'the connectable extended set replaces the legacy one');
        for (final device in seen[extended.deviceId]!) {
          expect(device.connectable, isTrue);
          expect(_payload(device, HilAdvertising.companyId),
              HilExtendedAdvertising.payload(length));
        }

        await extended.reconnect();
        expect(
            await extended.discover(),
            contains(predicate<BleService>((service) =>
                BleUuidParser.compareStrings(service.uuid, HilUuid.service))));
        expect(utf8.decode(await extended.read(HilUuid.read)), 'HIL-READ-V1');
        final telemetry = await extended.readTelemetry();
        expect(telemetry.extendedConnections, 1);
        expect(telemetry.extendedLastError, 0);

        // The extended set lasts until this connection ends; then the fixture
        // advertises at its own address again.
        await extended.requestDisconnect(const Duration(milliseconds: 100));
        await _waitUntil(() async =>
            await UniversalBle.getConnectionState(extended.deviceId) ==
            BleConnectionState.disconnected);
        await peripheral.reconnect();
        expect((await peripheral.readState()).contractRevision,
            HilPeripheral.contractRevision);
      },
      timeout: const Timeout(Duration(minutes: 2)),
      skip: _needsExtended,
    );

    testWidgets(
      '[EXT-004] reports legacy and extended advertisers in one scan, each '
      'with its own data',
      (_) async {
        const length = 100;
        await peripheral.setExtendedAdvertising(
            HilExtendedAdvertising.nonConnectable,
            length: length);
        await _leaveForScan(peripheral);
        final seen =
            await _scan([peripheral.deviceId, peripheral.extended.deviceId]);
        final legacy = seen[peripheral.deviceId]!;
        final extended = seen[peripheral.extended.deviceId]!;

        expect(legacy, isNotEmpty,
            reason: 'legacy advertisements are reported on every host');
        for (final device in legacy) {
          expect(_payload(device, HilAdvertising.companyId),
              HilAdvertising.payloadPrefix,
              reason: 'nothing from the extended set is merged into it');
        }
        if (_hostReportsExtended) {
          expect(extended, isNotEmpty);
          for (final device in extended) {
            expect(_payload(device, HilAdvertising.companyId),
                HilExtendedAdvertising.payload(length));
            expect(device.name, HilExtendedAdvertising.name);
          }
        } else {
          expect(extended, isEmpty,
              reason: 'this host was declared not to report extended '
                  'advertisements');
        }
        // The extended set was on air, so its absence above means the host
        // did not report it, not that the fixture never sent it.
        await _expectExtendedSetStarted(peripheral);
      },
      timeout: const Timeout(Duration(minutes: 1)),
      skip: _needsPlatform,
    );

    testWidgets(
      '[EXT-005] starts and stops a scan repeatedly while an extended '
      'advertiser is present',
      (_) async {
        // StartScan is where Windows 10 1903/1909 crashed on its first call
        // before #412. Each cycle builds a new watcher.
        const cycles = 10;
        await peripheral.setExtendedAdvertising(
            HilExtendedAdvertising.nonConnectable,
            length: 60);
        await _leaveForScan(peripheral);
        final ids = [peripheral.deviceId, peripheral.extended.deviceId];
        final seen = {for (final id in ids) id: 0};
        for (var cycle = 0; cycle < cycles; cycle++) {
          final results = await _scan(ids,
              duration: const Duration(milliseconds: 1500),
              whileScanning: () async =>
                  expect(await UniversalBle.isScanning(), isTrue));
          expect(await UniversalBle.isScanning(), isFalse);
          for (final id in ids) {
            seen[id] = seen[id]! + results[id]!.length;
          }
        }
        expect(seen[peripheral.deviceId], greaterThan(0));
        if (_hostReportsExtended) {
          expect(seen[peripheral.extended.deviceId], greaterThan(0));
        } else {
          expect(seen[peripheral.extended.deviceId], 0);
        }
      },
      timeout: const Timeout(Duration(minutes: 2)),
      skip: _needsPlatform,
    );

    testWidgets(
      '[EXT-006] Android: the legacy scan option hides extended advertisers',
      (_) async {
        await peripheral.setExtendedAdvertising(
            HilExtendedAdvertising.nonConnectable,
            length: 60);
        await _leaveForScan(peripheral);
        final ids = [peripheral.deviceId, peripheral.extended.deviceId];
        final legacyOnly = await _scan(ids,
            platformConfig:
                PlatformConfig(android: AndroidOptions(legacy: true)));
        final all = await _scan(ids,
            platformConfig:
                PlatformConfig(android: AndroidOptions(legacy: false)));

        expect(legacyOnly[peripheral.deviceId], isNotEmpty);
        expect(legacyOnly[peripheral.extended.deviceId], isEmpty);
        expect(all[peripheral.deviceId], isNotEmpty,
            reason: 'legacy: false reports legacy advertisements too');
        expect(all[peripheral.extended.deviceId], isNotEmpty);
      },
      timeout: const Timeout(Duration(minutes: 1)),
      skip: _needsExtended || defaultTargetPlatform != TargetPlatform.android,
    );
  });
}

/// The fixture advertises only without a connection. A peripheral-initiated
/// disconnect drops the link at once; Windows can keep it for a while after
/// the host's own disconnect.
Future<void> _leaveForScan(HilPeripheral peripheral) async {
  await peripheral.requestDisconnect(const Duration(milliseconds: 100));
  await _waitUntil(() async =>
      await UniversalBle.getConnectionState(peripheral.deviceId) ==
      BleConnectionState.disconnected);
}

/// Scans for [duration] and returns each result for [deviceIds], by ID.
/// Windows reports a device about once a second, so a scan that must see a
/// device lasts several seconds.
Future<Map<String, List<BleDevice>>> _scan(
  List<String> deviceIds, {
  Duration duration = const Duration(seconds: 6),
  PlatformConfig? platformConfig,
  Future<void> Function()? whileScanning,
}) async {
  final seen = {for (final id in deviceIds) id: <BleDevice>[]};
  final byCanonicalId = {
    for (final id in deviceIds) UniversalBle.canonicalDeviceId(id): id
  };
  final subscription = UniversalBle.scanStream.listen((device) {
    final id = byCanonicalId[UniversalBle.canonicalDeviceId(device.deviceId)];
    if (id != null) seen[id]!.add(device);
  });
  try {
    await UniversalBle.startScan(platformConfig: platformConfig);
    if (whileScanning != null) await whileScanning();
    await Future<void>.delayed(duration);
  } finally {
    await UniversalBle.stopScan();
    await subscription.cancel();
  }
  return seen;
}

/// Reconnects to the fixture and checks that the extended set went on air
/// without an error, so a test that saw nothing knows the fixture sent it.
Future<void> _expectExtendedSetStarted(HilPeripheral peripheral) async {
  await peripheral.reconnect();
  final telemetry = await peripheral.readTelemetry();
  expect(telemetry.extendedStarts, isNotNull,
      reason: 'the fixture firmware reports extended advertising telemetry');
  expect(telemetry.extendedStarts, greaterThanOrEqualTo(1));
  expect(telemetry.extendedLastError, 0);
}

bool _hasPayload(BleDevice device, int companyId) =>
    device.manufacturerDataList.any((data) => data.companyId == companyId);

List<int> _payload(BleDevice device, int companyId) =>
    device.manufacturerDataList
        .firstWhere((data) => data.companyId == companyId)
        .payload
        .toList();

Future<void> _waitUntil(
  Future<bool> Function() condition, {
  Duration timeout = HilPeripheral.operationTimeout,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (await condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  fail('Condition was not satisfied within $timeout');
}
