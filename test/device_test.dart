import 'package:ble_device_simulator/ble_device_simulator.dart';
import 'package:ble_gatt_parser/ble_gatt_parser.dart';
import 'package:test/test.dart';

List<GattValue> _collect(SimulatedBleDevice device, int uuid, int ticks) {
  final values = <GattValue>[];
  final sub = device.notifications(uuid).listen(
        (bytes) => values.add(GattParser.parse(uuid, bytes)),
      );
  for (var i = 0; i < ticks; i++) {
    device.tick();
  }
  sub.cancel();
  return values;
}

/// A device of this test's own. It sends a series of numbers one step at
/// a time, the way the glucose meter sends its readings.
class _Counter extends SimulatedBleDevice {
  _Counter() : super(name: 'Counter');

  static const number = 0xFFF1;

  @override
  Map<int, List<int>> get measurementServices => const {
        0xFFF0: [number],
      };

  @override
  Map<int, List<int>> onTick(int second) => const {};

  /// Sends the numbers from [next] up to [last], each one after the
  /// listeners have had the one before.
  void countTo(int last, [int next = 1]) {
    if (next > last) return;
    notify(number, [next]);
    afterDelivery(() => countTo(last, next + 1));
  }
}

void main() {
  group('SimulatedBleDevice', () {
    test('only notifies while connected', () {
      final strap = SimulatedHeartRateMonitor();
      const hr = GattCharacteristicIds.heartRateMeasurement;
      expect(_collect(strap, hr, 3), isEmpty);
      strap.connect();
      expect(_collect(strap, hr, 3), hasLength(3));
      strap.disconnect();
      expect(_collect(strap, hr, 3), isEmpty);
    });

    test('reports connection changes', () {
      final strap = SimulatedHeartRateMonitor();
      final states = <bool>[];
      strap.connectionState.listen(states.add);
      strap
        ..connect()
        ..connect()
        ..disconnect();
      expect(states, [true, false]);
    });

    test('can be connected again from inside a connection listener', () {
      final strap = SimulatedHeartRateMonitor();
      final states = <bool>[];
      final beats = <List<int>>[];
      strap
          .notifications(GattCharacteristicIds.heartRateMeasurement)
          .listen(beats.add);
      var reconnected = false;
      strap.connectionState.listen((connected) {
        states.add(connected);
        // An app that connects again the moment the connection drops.
        if (!connected && !reconnected) {
          reconnected = true;
          strap.connect();
        }
      });
      strap
        ..connect()
        ..disconnect();
      expect(states, [true, false, true]);
      expect(strap.isConnected, isTrue);
      strap.tick();
      expect(beats, hasLength(1));

      // And one that hangs up as soon as it is connected.
      final scale = SimulatedWeightScale();
      final scaleStates = <bool>[];
      scale.connectionState.listen((connected) {
        scaleStates.add(connected);
        if (connected) scale.disconnect();
      });
      scale.connect();
      expect(scaleStates, [true, false]);
      expect(scale.isConnected, isFalse);
    });

    test('reads device information and battery', () {
      final strap = SimulatedHeartRateMonitor(batteryLevel: 64)..connect();
      final manufacturer = GattParser.parse(
        GattCharacteristics.manufacturerName,
        strap.read(GattCharacteristicIds.manufacturerName),
      ) as GattString;
      expect(manufacturer.value, 'Simulated Devices');
      expect(
        BatteryLevel.parse(strap.read(GattCharacteristicIds.batteryLevel))
            .percent,
        64,
      );
      expect(
        BodySensorLocation.parse(
          strap.read(GattCharacteristicIds.bodySensorLocation),
        ).location,
        SensorLocation.chest,
      );
    });

    test('rejects reads when disconnected or unknown', () {
      final strap = SimulatedHeartRateMonitor();
      expect(
        () => strap.read(GattCharacteristicIds.batteryLevel),
        throwsStateError,
      );
      strap.connect();
      expect(() => strap.read(0x2A99), throwsArgumentError);
    });

    test('rejects writes when disconnected or not writable', () {
      final strap = SimulatedHeartRateMonitor();
      expect(
        () => strap.write(GattCharacteristicIds.batteryLevel, [50]),
        throwsStateError,
      );
      strap.connect();
      expect(
        () => strap.write(GattCharacteristicIds.batteryLevel, [50]),
        throwsArgumentError,
      );
      // A strap has no clock an app can reach.
      expect(
        strap.services.keys,
        isNot(contains(GattServices.currentTime)),
      );
      expect(
        () => strap.read(GattCharacteristicIds.currentTime),
        throwsArgumentError,
      );
      expect(
        () => strap.write(
          GattCharacteristicIds.currentTime,
          CurrentTime.encode(DateTime(2026, 12, 31, 8)),
        ),
        throwsArgumentError,
      );
    });

    test('notifies battery changes', () {
      final strap = SimulatedHeartRateMonitor()..connect();
      final levels = <int>[];
      strap
          .notifications(GattCharacteristicIds.batteryLevel)
          .listen((bytes) => levels.add(BatteryLevel.parse(bytes).percent));
      strap.batteryLevel = 15;
      expect(levels, [15]);
      expect(strap.batteryLevel, 15);
    });

    test('lists its services', () {
      final services = SimulatedHeartRateMonitor().services;
      expect(services.keys, contains(GattServices.heartRate));
      expect(services.keys, contains(GattServices.battery));
      expect(services.keys, contains(GattServices.deviceInformation));
    });

    test('the same seed gives the same readings', () {
      List<int> bpms(int seed) => _collect(
            SimulatedHeartRateMonitor(seed: seed)..connect(),
            GattCharacteristicIds.heartRateMeasurement,
            10,
          ).map((v) => (v as HeartRateMeasurement).bpm).toList();
      expect(bpms(7), bpms(7));
    });

    test('start runs on a timer until stop', () async {
      final strap = SimulatedHeartRateMonitor()..connect();
      var count = 0;
      strap
          .notifications(GattCharacteristicIds.heartRateMeasurement)
          .listen((_) => count++);
      strap.start(interval: const Duration(milliseconds: 10));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      strap.stop();
      final stopped = count;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(stopped, greaterThan(2));
      expect(count, stopped);
      await strap.dispose();
    });
  });

  group('listeners', () {
    const heartRate = GattCharacteristicIds.heartRateMeasurement;
    const battery = GattCharacteristicIds.batteryLevel;

    test('get a value only if something listened when it was sent', () {
      final strap = SimulatedHeartRateMonitor()..connect();
      // Asked for, but not listened to yet: notifications are still off.
      final batteryLevels = strap.notifications(battery);
      final late = <List<int>>[];
      var listening = false;
      strap.notifications(heartRate).listen((_) {
        if (listening) return;
        listening = true;
        strap.batteryLevel = 7;
        batteryLevels.listen(late.add);
      });
      strap.tick();
      expect(late, isEmpty);
      strap.batteryLevel = 6;
      expect(late, [
        [6],
      ]);
    });

    test('of a series end it when they drop the connection', () {
      final counter = _Counter()..connect();
      final seen = <int>[];
      var dropped = false;
      counter.notifications(_Counter.number).listen((bytes) {
        seen.add(bytes.single);
        if (bytes.single != 2 || dropped) return;
        dropped = true;
        counter
          ..disconnect()
          ..connect();
      });
      counter.countTo(5);
      // The rest of the series went with the connection it was sent on.
      expect(seen, [1, 2]);
      seen.clear();
      counter.countTo(3);
      expect(seen, [1, 2, 3]);
    });

    test('can dispose of the device', () async {
      final strap = SimulatedHeartRateMonitor()..connect();
      final values = <List<int>>[];
      final states = <bool>[];
      final closed = <String>[];
      Future<void>? disposal;
      strap.connectionState
          .listen(states.add, onDone: () => closed.add('connection'));
      strap.notifications(battery).listen(
            values.add,
            onDone: () => closed.add('battery'),
          );
      strap.notifications(heartRate).listen(
        (bytes) {
          values.add(bytes);
          strap.batteryLevel = 50; // on its way when the device goes
          disposal ??= strap.dispose();
        },
        onDone: () => closed.add('heart rate'),
      );
      strap.tick();
      await disposal;

      expect(values, hasLength(1));
      expect(closed, unorderedEquals(['connection', 'battery', 'heart rate']));
      // The connection ends without a last event.
      expect(states, isEmpty);
      expect(strap.isConnected, isFalse);

      // What is left of the device does nothing, and throws nothing odd.
      strap
        ..tick()
        ..batteryLevel = 40
        ..disconnect();
      expect(values, hasLength(1));
      expect(strap.connect, throwsStateError);
      expect(strap.start, throwsStateError);
      expect(() => strap.read(battery), throwsStateError);
      var done = false;
      strap
          .notifications(GattCharacteristicIds.bodySensorLocation)
          .listen((_) {}, onDone: () => done = true);
      await strap.dispose();
      expect(done, isTrue);
    });

    test('all get a value, also when the first of them disposes', () async {
      final strap = SimulatedHeartRateMonitor()..connect();
      final first = <List<int>>[];
      final second = <List<int>>[];
      Future<void>? disposal;
      strap.notifications(battery).listen((bytes) {
        first.add(bytes);
        strap.batteryLevel = 50; // on its way when the device goes
        disposal ??= strap.dispose();
      });
      strap.notifications(battery).listen(second.add);
      strap.batteryLevel = 5;
      await disposal;
      expect(first, [
        [5],
      ]);
      expect(second, [
        [5],
      ]);
    });

    test('in an await for loop can dispose of the device', () async {
      final strap = SimulatedHeartRateMonitor()..connect();
      var seen = 0;
      Future<void> listen() async {
        // The loop holds its listener still while its body runs.
        await for (final _ in strap.notifications(battery)) {
          seen++;
          await strap.dispose();
        }
      }

      final loop = listen();
      await pumpEventQueue();
      strap.batteryLevel = 5;
      await loop.timeout(const Duration(seconds: 2));
      expect(seen, 1);
    });

    test('that are paused do not hold up dispose', () async {
      final strap = SimulatedHeartRateMonitor()..connect();
      var done = false;
      final subscription = strap
          .notifications(battery)
          .listen((_) {}, onDone: () => done = true)
        ..pause();
      await strap.dispose().timeout(const Duration(seconds: 2));
      expect(done, isFalse);
      subscription.resume();
      await pumpEventQueue();
      expect(done, isTrue);
    });

    test('can ask for another stream when one closes', () async {
      final strap = SimulatedHeartRateMonitor()..connect();
      final closed = <String>[];
      strap.notifications(battery).listen(
        (_) {},
        onDone: () {
          closed.add('battery');
          // A stream of a disposed device is closed from the start.
          strap
              .notifications(heartRate)
              .listen((_) {}, onDone: () => closed.add('heart rate'));
        },
      );
      strap
          .notifications(GattCharacteristicIds.bodySensorLocation)
          .listen((_) {}, onDone: () => closed.add('location'));
      await strap.dispose().timeout(const Duration(seconds: 2));
      await pumpEventQueue();
      expect(closed, unorderedEquals(['battery', 'heart rate', 'location']));
      // A second call gets the same answer.
      await strap.dispose().timeout(const Duration(seconds: 2));
    });

    test('of the connection can dispose of the device', () async {
      final strap = SimulatedHeartRateMonitor();
      Future<void>? disposal;
      var closed = false;
      strap.connectionState.listen(
        (connected) => disposal ??= strap.dispose(),
        onDone: () => closed = true,
      );
      strap.notifications(heartRate).listen((_) {});
      strap.connect();
      await disposal;
      expect(closed, isTrue);
      expect(strap.isConnected, isFalse);
    });
  });

  test('heart rate stays in range and reports lost contact', () {
    final strap = SimulatedHeartRateMonitor(minBpm: 60, maxBpm: 80)..connect();
    final readings = _collect(
      strap,
      GattCharacteristicIds.heartRateMeasurement,
      120,
    ).cast<HeartRateMeasurement>();
    for (final hr in readings) {
      expect(hr.bpm, inInclusiveRange(60, 80));
      expect(hr.rrIntervalsMs.single, closeTo(60000 / hr.bpm, 1));
    }
    strap.skinContact = false;
    final lost = _collect(strap, GattCharacteristicIds.heartRateMeasurement, 1)
        .single as HeartRateMeasurement;
    expect(lost.sensorContact, SensorContact.notDetected);
  });

  test('blood pressure cuff sends a reading only when measuring', () {
    final cuff = SimulatedBloodPressureMonitor()..connect();
    final readings = <BloodPressureMeasurement>[];
    cuff
        .notifications(GattCharacteristicIds.bloodPressureMeasurement)
        .listen((b) => readings.add(BloodPressureMeasurement.parse(b)));
    cuff.tick();
    expect(readings, isEmpty);
    final at = DateTime(2026, 10, 27, 8);
    cuff.measure(at: at);
    expect(readings, hasLength(1));
    expect(readings.single.systolic, inInclusiveRange(110, 132));
    expect(readings.single.diastolic, inInclusiveRange(70, 86));
    expect(readings.single.timestamp, at);
    expect(readings.single.pulseRate, isNotNull);
  });

  test('thermometer simulates a fever', () {
    final thermometer = SimulatedThermometer()..connect();
    const uuid = GattCharacteristicIds.temperatureMeasurement;
    final normal =
        _collect(thermometer, uuid, 30).cast<TemperatureMeasurement>();
    expect(normal.every((t) => t.celsius >= 36.4 && t.celsius <= 37.2), isTrue);
    thermometer.fever = true;
    final fever =
        _collect(thermometer, uuid, 30).cast<TemperatureMeasurement>();
    expect(fever.every((t) => t.celsius >= 38.5 && t.celsius <= 39.5), isTrue);
  });

  test('pulse oximeter simulates low oxygen', () {
    final oximeter = SimulatedPulseOximeter()..connect();
    const uuid = GattCharacteristicIds.plxContinuousMeasurement;
    oximeter.lowOxygen = true;
    final readings =
        _collect(oximeter, uuid, 30).cast<PlxContinuousMeasurement>();
    expect(readings.every((r) => r.spo2 >= 86 && r.spo2 <= 91), isTrue);
  });

  test('power meter crank data gives a realistic cadence', () {
    final meter = SimulatedPowerMeter(minRpm: 80, maxRpm: 90)..connect();
    final readings = _collect(
      meter,
      GattCharacteristicIds.cyclingPowerMeasurement,
      60,
    ).cast<CyclingPowerMeasurement>();
    for (var i = 1; i < readings.length; i++) {
      final cadence = readings[i].cadenceSince(readings[i - 1]);
      if (cadence != null) expect(cadence, inInclusiveRange(70, 100));
      expect(readings[i].powerWatts, inInclusiveRange(160, 320));
    }
  });

  test('running pod accumulates distance', () {
    final pod = SimulatedRunningPod()..connect();
    final readings = _collect(pod, GattCharacteristicIds.rscMeasurement, 20)
        .cast<RscMeasurement>();
    expect(readings.last.totalDistanceM, closeTo(pod.distanceM, 0.1));
    expect(readings.last.totalDistanceM,
        greaterThan(readings.first.totalDistanceM!));
    expect(readings.every((r) => r.isRunning), isTrue);
  });

  group('device clock', () {
    const currentTime = GattCharacteristicIds.currentTime;
    final start = DateTime(2026, 12, 31, 8);
    Matcher refusesWith(int code) =>
        throwsA(isA<AttErrorResponse>().having((e) => e.code, 'code', code));

    test('stamps readings until an app sets it, and then stamps the new time',
        () {
      final cuff = SimulatedBloodPressureMonitor(clock: () => start)..connect();
      final readings = <BloodPressureMeasurement>[];
      cuff
          .notifications(GattCharacteristicIds.bloodPressureMeasurement)
          .listen((b) => readings.add(BloodPressureMeasurement.parse(b)));
      expect(cuff.services[GattServices.currentTime], [currentTime]);

      // The cuff's clock is a year behind, as after a battery change.
      cuff.deviceTime = DateTime(2025, 12, 31, 8);
      cuff.measure();
      expect(readings.last.timestamp, DateTime(2025, 12, 31, 8));
      final before = CurrentTime.parse(cuff.read(currentTime));
      expect(before.time, DateTime(2025, 12, 31, 8));
      expect(before.adjustReason.manualTimeUpdate, isTrue);

      cuff.write(currentTime, CurrentTime.encode(start));
      expect(CurrentTime.parse(cuff.read(currentTime)).time, start);
      cuff.measure();
      expect(readings.last.timestamp, start);
      // A time given by hand still wins.
      cuff.measure(at: DateTime(2026, 1, 2, 3, 4, 5));
      expect(readings.last.timestamp, DateTime(2026, 1, 2, 3, 4, 5));
    });

    test('keeps running after it is set', () {
      var now = start;
      final scale = SimulatedWeightScale(clock: () => now)..connect();
      scale.write(
        currentTime,
        CurrentTime.encode(DateTime(2026, 6, 1, 12, 0, 30, 500)),
      );
      expect(scale.deviceTime, DateTime(2026, 6, 1, 12, 0, 30, 500));
      now = now.add(const Duration(hours: 2));
      expect(scale.deviceTime, DateTime(2026, 6, 1, 14, 0, 30, 500));
      final readings = <WeightMeasurement>[];
      scale
          .notifications(GattCharacteristicIds.weightMeasurement)
          .listen((b) => readings.add(WeightMeasurement.parse(b)));
      scale.weigh(70);
      expect(readings.single.timestamp, DateTime(2026, 6, 1, 14, 0, 30));
    });

    test('starts with no adjust reason and notifies each change', () {
      final cuff = SimulatedBloodPressureMonitor(clock: () => start)..connect();
      final initial = CurrentTime.parse(cuff.read(currentTime));
      expect(initial.time, start);
      expect(initial.dayOfWeek, start.weekday);
      expect(initial.adjustReason.raw, 0);

      final notified = <CurrentTime>[];
      cuff
          .notifications(currentTime)
          .listen((b) => notified.add(CurrentTime.parse(b)));
      cuff.write(
        currentTime,
        CurrentTime.encode(
          DateTime(2026, 12, 31, 9),
          reason: const TimeAdjustReason(0x03),
        ),
      );
      cuff.deviceTime = DateTime(2026, 12, 31, 10);
      expect(notified.map((n) => n.time), [
        DateTime(2026, 12, 31, 9),
        DateTime(2026, 12, 31, 10),
      ]);
      expect(notified.map((n) => n.adjustReason.raw), [0x03, 0x01]);
    });

    test('refuses a write it cannot use', () {
      final cuff = SimulatedBloodPressureMonitor(clock: () => start)..connect();
      final valid = CurrentTime.encode(DateTime(2026, 12, 31, 9));
      expect(
        () => cuff.write(currentTime, valid.sublist(0, 7)),
        refusesWith(0x0D),
      );
      expect(() => cuff.write(currentTime, [...valid, 0]), refusesWith(0x0D));
      // Year 0 means "unknown", and there is no 31st of February.
      expect(
        () => cuff.write(currentTime, [0, 0, ...valid.sublist(2)]),
        refusesWith(0x80),
      );
      expect(
        () => cuff.write(
            currentTime, [...valid.sublist(0, 2), 2, 31, 9, 0, 0, 0, 0, 0]),
        refusesWith(0x80),
      );
      // The format allows the years 1582 to 9999, and no hour 24.
      for (final year in [1581, 10000, 0xFFFF]) {
        expect(
          () => cuff.write(
            currentTime,
            [year & 0xFF, year >> 8, ...valid.sublist(2)],
          ),
          refusesWith(0x80),
          reason: 'year $year',
        );
      }
      expect(
        () => cuff
            .write(currentTime, [...valid.sublist(0, 4), 24, 0, 0, 0, 0, 0]),
        refusesWith(0x80),
      );
      expect(cuff.deviceTime, start);
      // The first and the last moment the format allows are fine.
      cuff.write(currentTime, [0x2E, 0x06, 1, 1, 0, 0, 0, 0, 0, 0]);
      expect(cuff.deviceTime, DateTime(1582));
      cuff.write(currentTime, [0x0F, 0x27, 12, 31, 23, 59, 59, 0, 0, 0]);
      expect(cuff.deviceTime, DateTime(9999, 12, 31, 23, 59, 59));
      cuff.write(currentTime, valid);
      cuff.write(currentTime, CurrentTime.encode(start));
      expect(cuff.deviceTime, start);

      cuff.clockWritable = false;
      expect(() => cuff.write(currentTime, valid), refusesWith(0x03));
      expect(cuff.deviceTime, start);
      expect(CurrentTime.parse(cuff.read(currentTime)).time, start);
    });

    test('cannot be set by hand to a year the date format lacks', () {
      final cuff = SimulatedBloodPressureMonitor(clock: () => start)..connect();
      final notified = <List<int>>[];
      cuff.notifications(currentTime).listen(notified.add);
      for (final year in [1000, 1581, 10000, 70000]) {
        expect(
          () => cuff.deviceTime = DateTime(year, 6, 15),
          throwsArgumentError,
          reason: 'year $year',
        );
      }
      // The clock is left alone, and nothing is notified.
      expect(cuff.deviceTime, start);
      expect(notified, isEmpty);
      expect(() => cuff.measure(at: DateTime(1000)), throwsRangeError);
      cuff.deviceTime = DateTime(1582);
      cuff.deviceTime = DateTime(9999, 12, 31, 23, 59, 59);
      expect(CurrentTime.parse(cuff.read(currentTime)).time,
          DateTime(9999, 12, 31, 23, 59, 59));
    });

    test('works the weekday out by itself, and keeps only known reasons', () {
      final cuff = SimulatedBloodPressureMonitor(clock: () => start)..connect();
      // Thursday 31 December 2026, 09:00.
      const date = [0xEA, 0x07, 12, 31, 9, 0, 0];
      // The right weekday, and "unknown", leave nothing to ignore.
      cuff.write(currentTime, [...date, 4, 0, 0]);
      cuff.write(currentTime, [...date, 0, 0, 0]);
      expect(cuff.read(currentTime), [...date, 4, 0, 0]);

      // A wrong weekday, or a number that is no weekday, is not used: the
      // clock is set, and the cuff says that it ignored something.
      for (final weekday in [5, 8, 255]) {
        cuff.deviceTime = start;
        expect(
          () => cuff.write(currentTime, [...date, weekday, 0, 0]),
          refusesWith(AttError.dataFieldIgnored),
          reason: 'weekday $weekday',
        );
        expect(cuff.read(currentTime), [...date, 4, 0, 0]);
      }

      // Bits 4 to 7 of the adjust reason are reserved.
      cuff.write(currentTime, [...date, 4, 0, 0xF2]);
      expect(cuff.read(currentTime), [...date, 4, 0, 0x02]);
    });

    test('can be set again from inside a listener of its notifications', () {
      final cuff = SimulatedBloodPressureMonitor(clock: () => start)..connect();
      final notified = <DateTime?>[];
      var corrected = false;
      cuff.notifications(currentTime).listen((bytes) {
        final time = CurrentTime.parse(bytes).time;
        notified.add(time);
        // An app that puts the clock right the moment it sees a wrong one.
        if (time != start && !corrected) {
          corrected = true;
          cuff.write(currentTime, CurrentTime.encode(start));
        }
      });
      cuff.deviceTime = DateTime(2020, 1, 1);
      expect(notified, [DateTime(2020, 1, 1), start]);
      expect(cuff.deviceTime, start);
    });

    test('adds up on its own clock, not on this computer\'s', () {
      // The nights when clocks change in America and in Europe.
      for (final (month, day) in [(3, 7), (10, 31), (3, 28), (10, 24)]) {
        var now = DateTime(2026, month, day, 20);
        final scale = SimulatedWeightScale(clock: () => now)..connect();
        final readings = <WeightMeasurement>[];
        scale
            .notifications(GattCharacteristicIds.weightMeasurement)
            .listen((b) => readings.add(WeightMeasurement.parse(b)));
        // Set ten hours ahead: 06:00 the next day.
        final morning = DateTime(2026, month, day + 1, 6);
        scale.write(currentTime, CurrentTime.encode(morning));
        expect(scale.deviceTime, morning, reason: '$now');
        expect(CurrentTime.parse(scale.read(currentTime)).time, morning);
        scale.weigh(70);
        expect(readings.last.timestamp, morning);
        // Set by hand, back to the time it started with.
        scale.deviceTime = now;
        expect(scale.deviceTime, now);
        scale.weigh(70);
        expect(readings.last.timestamp, now);
      }
    });

    test('runs on by itself on the nights this computer\'s clocks change', () {
      // Half past midnight on the nights clocks go forward and back, in
      // America and in Europe.
      for (final (month, day) in [(3, 8), (3, 29), (11, 1), (10, 25)]) {
        var now = DateTime(2026, month, day, 0, 30);
        final cuff = SimulatedBloodPressureMonitor(clock: () => now)..connect();
        final shown = <List<int>>[];
        for (var i = 0; i < 5; i++) {
          // Day, hours and minutes of Current Time.
          shown.add(cuff.read(currentTime).sublist(3, 6));
          now = now.add(const Duration(hours: 1));
        }
        expect(
          shown,
          [
            [day, 0, 30],
            [day, 1, 30],
            [day, 2, 30],
            [day, 3, 30],
            [day, 4, 30],
          ],
          reason: '$month/$day',
        );
      }
    });

    test('starts on what the given clock shows, in any time zone', () {
      final utc = DateTime.utc(2026, 3, 8, 2, 30, 15);
      final cuff = SimulatedBloodPressureMonitor(clock: () => utc)..connect();
      expect(cuff.read(currentTime), [0xEA, 0x07, 3, 8, 2, 30, 15, 7, 0, 0]);
    });

    test('has every hour, also one this computer\'s time zone skips', () {
      // 02:30 on the nights clocks go forward in America and in Europe.
      for (final day in [8, 29]) {
        final cuff = SimulatedBloodPressureMonitor(
          clock: () => DateTime(2026, 3, day, 1),
        )..connect();
        // Sunday 02:30:00, set by hand.
        final written = [0xEA, 0x07, 3, day, 2, 30, 0, 7, 0, 1];
        cuff.write(currentTime, written);
        expect(cuff.read(currentTime), written);
        final sent = <List<int>>[];
        cuff
            .notifications(GattCharacteristicIds.bloodPressureMeasurement)
            .listen(sent.add);
        cuff.measure();
        // The time stamp follows the flags and the three pressures.
        expect(sent.single.sublist(7, 14), written.sublist(0, 7));
      }
    });

    test('can set its clock and still answer "data field ignored"', () {
      final cuff = SimulatedBloodPressureMonitor(clock: () => start)
        ..connect()
        ..clockIgnoresSeconds = true;
      AttErrorResponse? error;
      try {
        cuff.write(
          currentTime,
          CurrentTime.encode(DateTime(2026, 12, 31, 9, 30, 42)),
        );
      } on AttErrorResponse catch (e) {
        error = e;
      }
      expect(error!.code, AttError.dataFieldIgnored);
      expect(
        AttError.describe(error.code, service: GattServices.currentTime),
        startsWith('Data Field Ignored'),
      );
      // The clock was set all the same, without the seconds.
      expect(
        CurrentTime.parse(cuff.read(currentTime)).time,
        DateTime(2026, 12, 31, 9, 30),
      );

      // A time in whole minutes leaves nothing to ignore.
      cuff.write(currentTime, CurrentTime.encode(DateTime(2026, 12, 31, 11)));
      expect(cuff.deviceTime, DateTime(2026, 12, 31, 11));
    });
  });

  test('scale sends a weight with BMI', () {
    final scale = SimulatedWeightScale()..connect();
    final readings = <WeightMeasurement>[];
    scale
        .notifications(GattCharacteristicIds.weightMeasurement)
        .listen((b) => readings.add(WeightMeasurement.parse(b)));
    scale.weigh(70, heightM: 1.75);
    expect(readings.single.weight, closeTo(70, 0.005));
    expect(readings.single.bmi, closeTo(22.9, 0.05));
  });
}
