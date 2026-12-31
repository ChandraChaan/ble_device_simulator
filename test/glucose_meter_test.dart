import 'package:ble_device_simulator/ble_device_simulator.dart';
import 'package:ble_gatt_parser/ble_gatt_parser.dart';
import 'package:test/test.dart';

const _measurement = GattCharacteristicIds.glucoseMeasurement;
const _context = GattCharacteristicIds.glucoseMeasurementContext;
const _controlPoint = GattCharacteristicIds.recordAccessControlPoint;
const _currentTime = GattCharacteristicIds.currentTime;

/// Stands in for an app: it turns on the three notifications, sends
/// commands, and collects what the meter sends back with ble_gatt_parser.
class _Phone {
  _Phone(this.meter, {bool context = true}) {
    for (final uuid in [_measurement, if (context) _context, _controlPoint]) {
      meter.notifications(uuid).listen((bytes) {
        final value = collector.add(uuid128(uuid), bytes);
        if (value is GlucoseMeasurement) {
          measurements.add(value);
          sentMeasurements.add(bytes);
        }
        if (value is RecordAccessControlPoint) lastResponse = value;
      });
    }
  }

  final SimulatedGlucoseMeter meter;
  var collector = GlucoseRecordCollector();
  final measurements = <GlucoseMeasurement>[];

  /// The bytes of each Glucose Measurement, as the meter sent them.
  final sentMeasurements = <List<int>>[];
  RecordAccessControlPoint? lastResponse;

  /// Writes [command] without starting a new collection.
  void write(List<int> command) => meter.write(_controlPoint, command);

  /// Starts a new collection, writes [command] and returns the collector.
  GlucoseRecordCollector send(List<int> command) {
    collector = GlucoseRecordCollector();
    measurements.clear();
    sentMeasurements.clear();
    lastResponse = null;
    write(command);
    return collector;
  }

  GlucoseRecordCollector fetchAll() =>
      send(RecordAccessControlPoint.reportStoredRecords());
}

Matcher _refusesWith(int code) =>
    throwsA(isA<AttErrorResponse>().having((e) => e.code, 'code', code));

void main() {
  // The clock the meter starts with stands still, so times are exact.
  final start = DateTime(2026, 12, 31, 8);
  SimulatedGlucoseMeter newMeter({bool supportsContext = true}) =>
      SimulatedGlucoseMeter(
          clock: () => start, supportsContext: supportsContext)
        ..connect();

  group('history', () {
    test('is kept in the meter and sent only when asked', () {
      final meter = newMeter();
      final phone = _Phone(meter);
      meter
        ..measure(mgPerDl: 96)
        ..measure(mgPerDl: 131)
        ..tick();
      expect(meter.readings, hasLength(2));
      expect(phone.collector.records, isEmpty);

      final result = phone.fetchAll();
      expect(result.state, GlucoseTransferState.complete);
      expect(
          result.records.map((r) => r.measurement.mgPerDl!.round()), [96, 131]);
      // Asking again sends the same readings again: a copy, not a move.
      expect(phone.fetchAll().records, hasLength(2));
    });

    test('is also kept while nothing is connected', () {
      final meter = SimulatedGlucoseMeter(clock: () => start)
        ..measure(mgPerDl: 88)
        ..measure(mgPerDl: 142);
      final phone = _Phone(meter);
      meter.connect();
      expect(phone.fetchAll().records, hasLength(2));
    });

    test('carries the value, the time and the meal of each reading', () {
      final meter = newMeter();
      final phone = _Phone(meter);
      meter
        ..measure(mgPerDl: 92, at: DateTime(2026, 12, 30, 7, 15), meal: 3)
        ..measure(mgPerDl: 148, at: DateTime(2026, 12, 30, 14, 40), meal: 2)
        ..measure(mgPerDl: 110);

      final records = phone.fetchAll().records;
      expect(records.map((r) => r.sequenceNumber), [0, 1, 2]);
      expect(records.every((r) => r.hasExpectedContext), isTrue);

      expect(records[0].measurement.mgPerDl, closeTo(92, 1e-9));
      expect(records[0].measurement.unit, GlucoseUnit.kgPerLiter);
      expect(records[0].measurement.type, GlucoseType.capillaryWholeBlood);
      expect(records[0].measurement.sampleLocation, SampleLocation.finger);
      expect(records[0].measurement.isControlSolution, isFalse);
      expect(records[0].time, DateTime(2026, 12, 30, 7, 15));
      expect(records[0].context!.meal, GlucoseMeal.fasting);

      expect(records[1].time, DateTime(2026, 12, 30, 14, 40));
      expect(records[1].context!.meal, GlucoseMeal.postprandial);

      expect(records[2].time, start);
      expect(records[2].measurement.hasContext, isFalse);
      expect(records[2].context, isNull);
    });

    test('can be fetched from where the last fetch stopped', () {
      final meter = newMeter();
      final phone = _Phone(meter);
      meter
        ..measure()
        ..measure()
        ..measure();
      final last = phone.fetchAll().lastSequenceNumber!;
      expect(last, 2);

      List<int> newer() => RecordAccessControlPoint.reportStoredRecords(
            RecordFilter.fromSequenceNumber(last + 1),
          );
      final nothingNew = phone.send(newer());
      expect(nothingNew.state, GlucoseTransferState.noRecords);
      expect(nothingNew.records, isEmpty);

      meter
        ..measure(mgPerDl: 101)
        ..measure(mgPerDl: 102);
      final result = phone.send(newer());
      expect(result.state, GlucoseTransferState.complete);
      expect(result.records.map((r) => r.sequenceNumber), [3, 4]);
    });

    test('can be counted', () {
      final meter = newMeter();
      final phone = _Phone(meter);
      expect(
        phone
            .send(RecordAccessControlPoint.reportNumberOfStoredRecords())
            .numberOfStoredRecords,
        0,
      );
      meter
        ..measure()
        ..measure()
        ..measure();
      final all =
          phone.send(RecordAccessControlPoint.reportNumberOfStoredRecords());
      expect(all.numberOfStoredRecords, 3);
      expect(all.state, GlucoseTransferState.counted);
      expect(all.records, isEmpty);
      expect(
        phone
            .send(RecordAccessControlPoint.reportNumberOfStoredRecords(
              RecordFilter.fromSequenceNumber(2),
            ))
            .numberOfStoredRecords,
        1,
      );
    });

    test('can be filtered to the first, the last, up to and a range', () {
      final meter = newMeter();
      final phone = _Phone(meter);
      for (var i = 0; i < 6; i++) {
        meter.measure();
      }
      List<int> picked(RecordFilter filter) => phone
          .send(RecordAccessControlPoint.reportStoredRecords(filter))
          .records
          .map((r) => r.sequenceNumber)
          .toList();
      expect(picked(const RecordFilter.all()), [0, 1, 2, 3, 4, 5]);
      expect(picked(const RecordFilter.first()), [0]);
      expect(picked(const RecordFilter.last()), [5]);
      expect(picked(RecordFilter.upToSequenceNumber(1)), [0, 1]);
      expect(picked(RecordFilter.fromSequenceNumber(4)), [4, 5]);
      expect(picked(RecordFilter.sequenceNumberRange(2, 4)), [2, 3, 4]);
      expect(picked(RecordFilter.sequenceNumberRange(3, 3)), [3]);
      expect(picked(RecordFilter.sequenceNumberRange(9, 12)), isEmpty);
      expect(phone.collector.state, GlucoseTransferState.noRecords);
    });

    test('of an empty meter is "no records found"', () {
      final phone = _Phone(newMeter());
      expect(phone.fetchAll().state, GlucoseTransferState.noRecords);
      expect(
        phone
            .send(RecordAccessControlPoint.reportStoredRecords(
              const RecordFilter.last(),
            ))
            .state,
        GlucoseTransferState.noRecords,
      );
    });

    test('only has the filters a meter must have, if told so', () {
      final meter = newMeter()..supportsOptionalFilters = false;
      final phone = _Phone(meter);
      meter
        ..measure()
        ..measure();
      for (final filter in [
        const RecordFilter.first(),
        const RecordFilter.last(),
        RecordFilter.upToSequenceNumber(1),
        RecordFilter.sequenceNumberRange(0, 1),
      ]) {
        final result =
            phone.send(RecordAccessControlPoint.reportStoredRecords(filter));
        expect(result.state, GlucoseTransferState.failed);
        expect(result.responseCode, RacpResponseCode.operatorNotSupported);
      }
      expect(phone.fetchAll().records, hasLength(2));
      expect(
        phone
            .send(RecordAccessControlPoint.reportStoredRecords(
              RecordFilter.fromSequenceNumber(1),
            ))
            .records,
        hasLength(1),
      );
    });

    test('keeps only the newest readings once the meter is full', () {
      final meter = SimulatedGlucoseMeter(clock: () => start, capacity: 3)
        ..connect();
      final phone = _Phone(meter);
      for (var i = 0; i < 5; i++) {
        meter.measure();
      }
      expect(meter.readings.map((r) => r.sequenceNumber), [2, 3, 4]);
      expect(phone.fetchAll().records.map((r) => r.sequenceNumber), [2, 3, 4]);
    });

    test('has a gap where a reading was deleted on the meter', () {
      final meter = newMeter();
      final phone = _Phone(meter);
      meter
        ..measure()
        ..measure()
        ..measure();
      expect(meter.deleteReading(1), isTrue);
      expect(meter.deleteReading(1), isFalse);
      expect(phone.fetchAll().records.map((r) => r.sequenceNumber), [0, 2]);
      // The number is not given out again.
      expect(meter.measure().sequenceNumber, 3);
    });

    test('stops at the last sequence number, which never rolls over', () {
      final meter = SimulatedGlucoseMeter(
        clock: () => start,
        firstSequenceNumber: 0xFFFE,
      );
      expect(meter.measure().sequenceNumber, 0xFFFE);
      expect(meter.measure().sequenceNumber, 0xFFFF);
      expect(meter.measure, throwsStateError);
      expect(meter.readings, hasLength(2));
      expect(
        () => SimulatedGlucoseMeter(firstSequenceNumber: 0x10000),
        throwsRangeError,
      );
      expect(() => SimulatedGlucoseMeter(capacity: 0), throwsRangeError);
    });

    test('keeps its times in whole seconds, as a reading carries them', () {
      final meter = SimulatedGlucoseMeter(
        clock: () => DateTime(2026, 12, 31, 8, 15, 20, 750, 250),
      )..connect();
      final phone = _Phone(meter);
      final stored = meter.measure();
      expect(stored.baseTime, DateTime(2026, 12, 31, 8, 15, 20));
      expect(phone.fetchAll().records.single.time, stored.time);
    });

    test('can start at another sequence number', () {
      final meter =
          SimulatedGlucoseMeter(clock: () => start, firstSequenceNumber: 1);
      expect(meter.measure().sequenceNumber, 1);
      expect(meter.measure().sequenceNumber, 2);
    });
  });

  group('readings', () {
    test('are in the normal range and repeat with the same seed', () {
      List<double> values(int seed) {
        final meter = SimulatedGlucoseMeter(seed: seed);
        return [for (var i = 0; i < 8; i++) meter.measure().mgPerDl];
      }

      expect(values(3), values(3));
      expect(values(3), everyElement(inInclusiveRange(82, 148)));
      expect(values(3).toSet().length, greaterThan(1));
    });

    test('come in mmol/L from a meter set that way', () {
      final meter = newMeter()..mmolPerL = true;
      final phone = _Phone(meter);
      meter.measure(mgPerDl: 100);
      final reading = phone.fetchAll().records.single.measurement;
      expect(reading.unit, GlucoseUnit.molPerLiter);
      expect(reading.mmolPerL, closeTo(5.6, 1e-9));
      expect(reading.mgPerDl, closeTo(100, 1));
    });

    test('can be a control solution test', () {
      final meter = newMeter();
      final phone = _Phone(meter);
      meter
        ..measure(mgPerDl: 120, controlSolution: true)
        ..measure(mgPerDl: 99);
      final records = phone.fetchAll().records;
      expect(records[0].measurement.isControlSolution, isTrue);
      expect(records[0].measurement.type, GlucoseType.controlSolution);
      expect(records[1].measurement.isControlSolution, isFalse);
    });

    test('can carry a sensor status and no result', () {
      final meter = newMeter();
      final phone = _Phone(meter);
      meter
        ..measure(mgPerDl: double.infinity, sensorStatus: 0x0020)
        ..measure(mgPerDl: double.nan, sensorStatus: 0x0001)
        ..measure(mgPerDl: 99);
      final feature = GlucoseFeature.parse(
        meter.read(GattCharacteristicIds.glucoseFeature),
      );
      expect(feature.lowBatteryDetection, isTrue);
      expect(feature.resultHighLowDetection, isTrue);
      expect(feature.sensorMalfunctionDetection, isFalse);

      final records = phone.fetchAll().records;
      final tooHigh = records[0].measurement;
      expect(tooHigh.concentration, double.infinity);
      expect(tooHigh.hasResult, isFalse);
      expect(tooHigh.status!.resultTooHigh, isTrue);
      expect(tooHigh.status!.supportedBy(feature).resultTooHigh, isTrue);

      expect(records[1].measurement.concentration, isNaN);
      expect(records[1].measurement.hasResult, isFalse);
      expect(records[1].measurement.status!.batteryLow, isTrue);
      expect(records[2].measurement.status, isNull);
      expect(records[2].measurement.hasResult, isTrue);
    });

    test('carry a status bit only for a problem the meter says it detects', () {
      final meter = newMeter();
      final phone = _Phone(meter);
      GlucoseMeasurement fetched() =>
          phone.fetchAll().records.single.measurement;
      // Every status bit, on a meter that detects a low battery and results
      // too high or too low.
      meter.measure(sensorStatus: 0x0FFF);
      expect(fetched().sensorStatus, 0x0061);
      expect(fetched().status!.sensorMalfunction, isFalse);

      // Each feature by itself, and the status bits that belong to it.
      const statusBitsOf = {
        0x0001: 0x0001,
        0x0002: 0x0002,
        0x0004: 0x0004,
        0x0008: 0x0008,
        0x0010: 0x0010,
        0x0020: 0x0060,
        0x0040: 0x0180,
        0x0080: 0x0200,
        0x0100: 0x0400,
        0x0200: 0x0800,
        0x0400: 0x0000,
      };
      statusBitsOf.forEach((feature, statusBits) {
        meter.features = feature;
        expect(fetched().sensorStatus, statusBits, reason: 'feature $feature');
        // The parser's own table says the same.
        expect(
          const GlucoseSensorStatus(0x0FFF)
              .supportedBy(GlucoseFeature(feature))
              .raw,
          statusBits,
          reason: 'feature $feature',
        );
      });
      meter.features = 0x03FF;
      expect(fetched().sensorStatus, 0x0FFF);
      // The meter keeps what it was told, and decides when it sends.
      expect(meter.readings.single.sensorStatus, 0x0FFF);
    });

    test('have no context from a meter without that characteristic', () {
      final meter = newMeter(supportsContext: false);
      final phone = _Phone(meter, context: false);
      meter.measure(mgPerDl: 105, meal: 1);
      final record = phone.fetchAll().records.single;
      expect(record.measurement.hasContext, isFalse);
      expect(record.context, isNull);
      expect(
        meter.services[GattServices.glucose],
        isNot(contains(_context)),
      );
    });
  });

  group('time', () {
    test('offset is sent with the first reading and when it changes', () {
      final meter = newMeter();
      final phone = _Phone(meter);
      meter
        ..measure(mgPerDl: 90)
        ..measure(mgPerDl: 91);
      // The person, or an app, moves the clock 90 minutes ahead.
      meter.write(
        _currentTime,
        CurrentTime.encode(start.add(const Duration(minutes: 90))),
      );
      meter
        ..measure(mgPerDl: 92)
        ..measure(mgPerDl: 93);

      final result = phone.fetchAll();
      expect(
        phone.measurements.map((m) => m.timeOffset),
        [Duration.zero, null, const Duration(minutes: 90), null],
      );
      // Read one at a time, the fourth reading looks 90 minutes too early.
      expect(phone.measurements[3].time, start);
      // The collector carries the offset over.
      expect(
        result.records.map((r) => r.time),
        [
          start,
          start,
          start.add(const Duration(minutes: 90)),
          start.add(const Duration(minutes: 90)),
        ],
      );
      expect(meter.readings.last.time, result.records.last.time);
      expect(meter.readings.last.baseTime, start);
    });

    test('given by hand is the time the meter showed', () {
      final meter = newMeter()
        ..deviceTime = start.add(const Duration(minutes: 90));
      final phone = _Phone(meter);
      final shown = DateTime(2026, 12, 30, 7, 15);
      final stored = meter.measure(at: shown);
      expect(stored.time, shown);
      expect(stored.baseTime, DateTime(2026, 12, 30, 5, 45));
      expect(stored.timeOffset, const Duration(minutes: 90));
      expect(phone.fetchAll().records.single.time, shown);
    });

    test('offset is sent with every reading, if told so', () {
      final meter = newMeter()..alwaysSendTimeOffset = true;
      final phone = _Phone(meter);
      meter
        ..measure()
        ..measure();
      phone.fetchAll();
      expect(
        phone.measurements.map((m) => m.timeOffset),
        [Duration.zero, Duration.zero],
      );
    });

    test('offset of each transfer starts with its first reading', () {
      final meter = newMeter()
        ..deviceTime = start.subtract(const Duration(minutes: 30));
      final phone = _Phone(meter);
      meter
        ..measure()
        ..measure()
        ..measure();
      final result = phone.send(RecordAccessControlPoint.reportStoredRecords(
        RecordFilter.fromSequenceNumber(1),
      ));
      expect(
        phone.measurements.map((m) => m.timeOffset),
        [const Duration(minutes: -30), null],
      );
      expect(
        result.records.map((r) => r.time),
        everyElement(start.subtract(const Duration(minutes: 30))),
      );
    });

    test('can be read and set through the Current Time Service', () {
      final meter = newMeter();
      expect(
        meter.services[GattServices.currentTime],
        [GattCharacteristicIds.currentTime],
      );
      expect(CurrentTime.parse(meter.read(_currentTime)).time, start);

      final notified = <CurrentTime>[];
      meter
          .notifications(_currentTime)
          .listen((bytes) => notified.add(CurrentTime.parse(bytes)));
      final evening = DateTime(2026, 12, 31, 19, 45);
      meter.write(_currentTime, CurrentTime.encode(evening));

      expect(meter.deviceTime, evening);
      final readBack = CurrentTime.parse(meter.read(_currentTime));
      expect(readBack.time, evening);
      expect(readBack.dayOfWeek, evening.weekday);
      expect(readBack.adjustReason.manualTimeUpdate, isTrue);
      expect(notified.single.time, evening);
    });

    test('cannot be set further away than the offset can hold', () {
      final meter = newMeter();
      final limit = start.add(const Duration(minutes: 0x7FFF));
      meter.write(_currentTime, CurrentTime.encode(limit));
      expect(meter.deviceTime, limit);

      final tooFar = start.add(const Duration(minutes: 0x8000));
      expect(
        () => meter.write(_currentTime, CurrentTime.encode(tooFar)),
        _refusesWith(AttError.dataFieldIgnored),
      );
      expect(() => meter.deviceTime = tooFar, throwsArgumentError);
      expect(meter.deviceTime, limit);

      final earliest = start.subtract(const Duration(minutes: 0x8000));
      meter.deviceTime = earliest;
      final phone = _Phone(meter);
      meter.measure();
      expect(phone.fetchAll().records.single.time, earliest);
      expect(
        phone.measurements.single.timeOffset,
        const Duration(minutes: -0x8000),
      );
    });

    test('stays within the years the date format has', () {
      final meter = SimulatedGlucoseMeter(
        clock: () => DateTime(9999, 12, 31, 23, 50),
      )..connect();
      final phone = _Phone(meter);
      // Ten minutes on would be the year 10000.
      expect(
        () => meter.write(
          _currentTime,
          [0x0F, 0x27, 12, 31, 23, 59, 0, 0, 0, 1],
        ),
        returnsNormally,
      );
      expect(
        () => meter.deviceTime =
            DateTime(9999, 12, 31, 23, 50).add(const Duration(minutes: 10)),
        throwsArgumentError,
      );
      expect(meter.deviceTime, DateTime(9999, 12, 31, 23, 59));

      // A reading can't be stamped with such a year either, and none is
      // stored.
      expect(() => meter.measure(at: DateTime(1000)), throwsRangeError);
      expect(() => meter.measure(at: DateTime(10000)), throwsRangeError);
      expect(meter.readings, isEmpty);
      meter.measure();
      expect(
          phone.fetchAll().records.single.time, DateTime(9999, 12, 31, 23, 59));
    });

    test('moves in whole minutes, and says so when an app asks for seconds',
        () {
      final meter = newMeter();
      void set(DateTime time) =>
          meter.write(_currentTime, CurrentTime.encode(time));
      // 09:30:29 is 90 minutes and 29 seconds from the clock the meter
      // started with. The meter sets 09:30 and tells the app that it did
      // not use all of the value.
      expect(
        () => set(DateTime(2026, 12, 31, 9, 30, 29)),
        _refusesWith(AttError.dataFieldIgnored),
      );
      expect(meter.deviceTime, DateTime(2026, 12, 31, 9, 30));
      expect(
        CurrentTime.parse(meter.read(_currentTime)).time,
        DateTime(2026, 12, 31, 9, 30),
      );
      expect(meter.measure().timeOffset, const Duration(minutes: 90));
      // Half a minute and more goes to the next minute.
      expect(
        () => set(DateTime(2026, 12, 31, 9, 30, 30)),
        _refusesWith(AttError.dataFieldIgnored),
      );
      expect(meter.deviceTime, DateTime(2026, 12, 31, 9, 31));
      // A fraction of a second is not a whole minute either.
      expect(
        () => set(DateTime(2026, 12, 31, 9, 45, 0, 500)),
        _refusesWith(AttError.dataFieldIgnored),
      );
      expect(meter.deviceTime, DateTime(2026, 12, 31, 9, 45));
      // A whole number of minutes is taken as it is.
      set(DateTime(2026, 12, 31, 7, 15));
      expect(meter.deviceTime, DateTime(2026, 12, 31, 7, 15));
      // A person who sets the clock on the meter gets the nearest minute.
      meter.deviceTime = DateTime(2026, 12, 31, 12, 0, 40);
      expect(meter.deviceTime, DateTime(2026, 12, 31, 12, 1));
    });

    test('adds up on the meter\'s clock, not on this computer\'s', () {
      // The nights when clocks change in America and in Europe. A meter's
      // clock knows no time zone: ten hours after 20:00 it shows 06:00.
      for (final (month, day) in [(3, 7), (10, 31), (3, 28), (10, 24)]) {
        final evening = DateTime(2026, month, day, 20);
        final morning = DateTime(2026, month, day + 1, 6);
        final meter = SimulatedGlucoseMeter(clock: () => evening)..connect();
        final phone = _Phone(meter);
        meter.write(_currentTime, CurrentTime.encode(morning));
        expect(meter.deviceTime, morning, reason: '$evening');
        expect(CurrentTime.parse(meter.read(_currentTime)).time, morning);

        final stored = meter.measure();
        expect(stored.timeOffset, const Duration(hours: 10));
        expect(stored.baseTime, evening);
        expect(stored.time, morning);
        final record = phone.fetchAll().records.single;
        expect(record.measurement.baseTime, evening);
        expect(record.timeOffset, const Duration(hours: 10));
        expect(record.time, morning);

        // And back: set ten hours behind the clock it started with.
        final before = DateTime(2026, month, day, 10);
        meter.deviceTime = before;
        expect(meter.deviceTime, before);
        expect(
            meter.measure(at: before).timeOffset, const Duration(hours: -10));
        expect(phone.fetchAll().records.last.time, before);
      }
    });

    test('base runs on through the nights this computer\'s clocks change', () {
      // Half past midnight on the nights clocks go forward and back, in
      // America and in Europe.
      for (final (month, day) in [(3, 8), (3, 29), (11, 1), (10, 25)]) {
        var now = DateTime(2026, month, day, 0, 30);
        final meter = SimulatedGlucoseMeter(clock: () => now)..connect();
        final phone = _Phone(meter);
        // A reading every hour, five times.
        for (var i = 0; i < 5; i++) {
          meter.measure();
          now = now.add(const Duration(hours: 1));
        }
        phone.fetchAll();
        // The hour and the minute of the base time each reading was sent
        // with: an hour more each time, with no hour twice and none left
        // out.
        expect(
          [for (final bytes in phone.sentMeasurements) bytes.sublist(7, 9)],
          [
            [0, 30],
            [1, 30],
            [2, 30],
            [3, 30],
            [4, 30],
          ],
          reason: '$month/$day',
        );
        expect(
          phone.sentMeasurements.every((bytes) => bytes[6] == day),
          isTrue,
        );
      }
    });

    test('of a reading can be an hour this computer\'s time zone skips', () {
      // 02:30 on the nights clocks go forward in America and in Europe.
      for (final day in [8, 29]) {
        final meter =
            SimulatedGlucoseMeter(clock: () => DateTime(2026, 3, day, 1, 30))
              ..connect();
        final phone = _Phone(meter);
        // Sunday 02:30:00, set by hand: one hour ahead.
        meter.write(_currentTime, [0xEA, 0x07, 3, day, 2, 30, 0, 7, 0, 1]);
        meter.measure();
        phone.fetchAll();
        final sent = phone.sentMeasurements.single;
        // Base time 01:30, and an offset of +60 minutes.
        expect(sent.sublist(3, 10), [0xEA, 0x07, 3, day, 1, 30, 0]);
        expect(sent.sublist(10, 12), [60, 0]);
        expect(
          meter.read(_currentTime),
          [0xEA, 0x07, 3, day, 2, 30, 0, 7, 0, 1],
        );
      }
    });
  });

  group('rules of the Glucose Service', () {
    test('a command is refused until notifications are on', () {
      final meter = newMeter()..measure();
      final command = RecordAccessControlPoint.reportStoredRecords();
      expect(() => meter.write(_controlPoint, command), _refusesWith(0x81));

      // Two of the three are not enough.
      meter.notifications(_measurement).listen((_) {});
      meter.notifications(_controlPoint).listen((_) {});
      expect(() => meter.write(_controlPoint, command), _refusesWith(0x81));
      expect(
        AttError.describe(0x81, service: uuid128(GattServices.glucose)),
        contains('turn on notifications'),
      );

      meter.notifications(_context).listen((_) {});
      meter.write(_controlPoint, command);
    });

    test('a meter without the context characteristic needs only two', () {
      final meter = newMeter(supportsContext: false)..measure();
      final phone = _Phone(meter, context: false);
      expect(phone.fetchAll().records, hasLength(1));
    });

    test('an unpaired meter refuses to hand over anything', () {
      final meter = newMeter()
        ..measure()
        ..paired = false;
      final phone = _Phone(meter);
      AttErrorResponse? error;
      try {
        phone.fetchAll();
      } on AttErrorResponse catch (e) {
        error = e;
      }
      expect(error, isNotNull);
      final code = error!.code;
      expect(code, AttError.insufficientAuthentication);
      expect(AttError.needsPairing(code), isTrue);
      expect(
        error.toString(),
        'AttErrorResponse(0x05: Insufficient Authentication)',
      );
      expect(
        () => meter.read(GattCharacteristicIds.glucoseFeature),
        _refusesWith(0x05),
      );
      expect(phone.collector.records, isEmpty);

      meter.paired = true;
      expect(phone.fetchAll().records, hasLength(1));
    });

    test('a transfer can take time, and then allows no second command', () {
      final meter = newMeter()..recordsPerTick = 2;
      final phone = _Phone(meter);
      for (var i = 0; i < 5; i++) {
        meter.measure();
      }
      final result = phone.fetchAll();
      expect(result.records, isEmpty);
      expect(meter.isTransferring, isTrue);

      meter.tick();
      expect(result.records, hasLength(2));
      expect(result.isDone, isFalse);
      expect(
        () =>
            phone.write(RecordAccessControlPoint.reportNumberOfStoredRecords()),
        _refusesWith(0x80),
      );
      expect(
        AttError.describe(0x80, service: GattServices.glucose),
        startsWith('Procedure Already in Progress'),
      );

      meter.tick();
      expect(result.records, hasLength(4));
      expect(result.isDone, isFalse);
      meter.tick();
      expect(result.records, hasLength(5));
      expect(result.state, GlucoseTransferState.complete);
      expect(meter.isTransferring, isFalse);
      meter.tick();
      expect(result.records, hasLength(5));
    });

    test('a transfer can be aborted', () {
      final meter = newMeter()..recordsPerTick = 2;
      final phone = _Phone(meter);
      for (var i = 0; i < 5; i++) {
        meter.measure();
      }
      final result = phone.fetchAll();
      meter.tick();
      phone.write(RecordAccessControlPoint.abortOperation());
      expect(result.state, GlucoseTransferState.aborted);
      expect(phone.lastResponse!.requestOpCode, RacpOpCode.abortOperation);
      expect(meter.isTransferring, isFalse);
      meter.tick();
      expect(result.records, hasLength(2));

      // An abort with nothing to stop is still a success.
      final idle = phone.send(RecordAccessControlPoint.abortOperation());
      expect(idle.state, GlucoseTransferState.aborted);
    });

    test('an abort sent from inside a listener stops the transfer', () {
      final meter = newMeter();
      final phone = _Phone(meter);
      for (var i = 0; i < 5; i++) {
        meter.measure();
      }
      // The app aborts as soon as the second reading arrives.
      meter.notifications(_measurement).listen((_) {
        if (phone.measurements.length == 2 && meter.isTransferring) {
          phone.write(RecordAccessControlPoint.abortOperation());
        }
      });
      final result = phone.fetchAll();
      expect(result.state, GlucoseTransferState.aborted);
      expect(result.records, hasLength(2));
      expect(phone.lastResponse!.requestOpCode, RacpOpCode.abortOperation);
      expect(meter.isTransferring, isFalse);
    });

    test('a connection lost inside a listener ends the transfer', () {
      final meter = newMeter();
      final phone = _Phone(meter);
      for (var i = 0; i < 5; i++) {
        meter.measure();
      }
      meter.notifications(_measurement).listen((_) {
        if (phone.measurements.length == 3) meter.disconnect();
      });
      final result = phone.fetchAll();
      expect(result.records, hasLength(3));
      expect(result.isDone, isFalse);
      expect(meter.isTransferring, isFalse);
    });

    test('the next command can be written from inside a listener', () {
      final meter = newMeter();
      final phone = _Phone(meter);
      meter
        ..measure()
        ..measure()
        ..measure();
      // The app counts first, and asks for the readings the moment the
      // count arrives.
      final answers = <RacpOpCode>[];
      meter.notifications(_controlPoint).listen((bytes) {
        final answer = RecordAccessControlPoint.parse(bytes);
        answers.add(answer.opCode);
        if (answer.numberOfRecords == null) return;
        expect(answer.numberOfRecords, 3);
        phone.collector = GlucoseRecordCollector();
        phone.write(RecordAccessControlPoint.reportStoredRecords());
        // The readings arrive once this listener has returned.
        expect(phone.collector.records, isEmpty);
      });
      phone.send(RecordAccessControlPoint.reportNumberOfStoredRecords());

      expect(phone.collector.state, GlucoseTransferState.complete);
      expect(phone.collector.records.map((r) => r.sequenceNumber), [0, 1, 2]);
      expect(answers, [
        RacpOpCode.numberOfStoredRecordsResponse,
        RacpOpCode.responseCode,
      ]);
      expect(meter.isTransferring, isFalse);
      // The meter is ready for the next command.
      expect(phone.fetchAll().records, hasLength(3));
    });

    test('an answer can be followed by commands from the same listener', () {
      final meter = newMeter();
      final phone = _Phone(meter);
      meter
        ..measure()
        ..measure();
      final answers = <RecordAccessControlPoint>[];
      meter.notifications(_controlPoint).listen((bytes) {
        answers.add(RecordAccessControlPoint.parse(bytes));
        // When the transfer ends: an abort that comes too late, and after
        // its answer, a count.
        if (answers.length == 1) {
          phone.write(RecordAccessControlPoint.abortOperation());
        } else if (answers.length == 2) {
          phone.write(RecordAccessControlPoint.reportNumberOfStoredRecords());
        }
      });
      final result = phone.fetchAll();

      expect(answers.map((a) => a.opCode), [
        RacpOpCode.responseCode,
        RacpOpCode.responseCode,
        RacpOpCode.numberOfStoredRecordsResponse,
      ]);
      expect(answers[0].requestOpCode, RacpOpCode.reportStoredRecords);
      expect(answers[1].requestOpCode, RacpOpCode.abortOperation);
      expect(answers[2].numberOfRecords, 2);
      // The transfer was over before the abort: it stays complete.
      expect(result.state, GlucoseTransferState.complete);
      expect(result.records, hasLength(2));
    });

    test('nothing sent on a connection arrives after that connection ended',
        () {
      final meter = newMeter();
      final phone = _Phone(meter);
      meter
        ..measure()
        ..measure();
      final connection = <bool>[];
      meter.connectionState.listen(connection.add);
      var dropped = false;
      meter.notifications(_controlPoint).listen((bytes) {
        if (dropped) return;
        dropped = true;
        // Asks for the readings, and then loses the connection and gets it
        // back before the meter's answer is through.
        phone.collector = GlucoseRecordCollector();
        phone.write(RecordAccessControlPoint.reportStoredRecords());
        meter
          ..disconnect()
          ..connect();
      });
      phone.send(RecordAccessControlPoint.reportNumberOfStoredRecords());

      expect(connection, [false, true]);
      expect(phone.collector.records, isEmpty);
      expect(phone.collector.isDone, isFalse);
      expect(meter.isTransferring, isFalse);
      // On the new connection everything works again.
      expect(phone.fetchAll().records, hasLength(2));
    });

    group('what a listener does on getting a reading', () {
      // A meter with three readings that each have a context, and a list
      // of what it sent, in the order it arrived.
      (SimulatedGlucoseMeter, _Phone, List<String>) threeReadings() {
        final meter = newMeter();
        final phone = _Phone(meter);
        for (var i = 0; i < 3; i++) {
          meter.measure(meal: 3);
        }
        final arrived = <String>[];
        meter.notifications(_measurement).listen((bytes) {
          final number = GlucoseMeasurement.parse(bytes).sequenceNumber;
          arrived.add('reading $number');
        });
        meter.notifications(_context).listen((bytes) {
          final number = GlucoseMeasurementContext.parse(bytes).sequenceNumber;
          arrived.add('context $number');
        });
        meter.notifications(_controlPoint).listen((bytes) {
          final answer = RecordAccessControlPoint.parse(bytes);
          arrived.add(
            answer.numberOfRecords != null
                ? 'count ${answer.numberOfRecords}'
                : '${answer.responseCode!.name} for '
                    '${answer.requestOpCode!.name}',
          );
        });
        meter.connectionState.listen(
          (connected) => arrived.add(connected ? 'connected' : 'disconnected'),
        );
        return (meter, phone, arrived);
      }

      test('finds a transfer that began inside a listener still under way', () {
        final (meter, phone, arrived) = threeReadings();
        // The app counts first, and asks for the readings the moment the
        // count arrives.
        meter.notifications(_controlPoint).listen((bytes) {
          if (RecordAccessControlPoint.parse(bytes).numberOfRecords == null) {
            return;
          }
          phone.collector = GlucoseRecordCollector();
          phone.write(RecordAccessControlPoint.reportStoredRecords());
        });
        final underWay = <bool>[];
        Object? secondCommand;
        meter.notifications(_measurement).listen((_) {
          underWay.add(meter.isTransferring);
          if (underWay.length > 1) return;
          // On the first reading: a second command, and then an abort.
          try {
            phone.write(RecordAccessControlPoint.reportNumberOfStoredRecords());
          } on AttErrorResponse catch (refusal) {
            secondCommand = refusal;
          }
          phone.write(RecordAccessControlPoint.abortOperation());
        });
        phone.send(RecordAccessControlPoint.reportNumberOfStoredRecords());

        expect(arrived, [
          'count 3',
          'reading 0',
          'context 0',
          'success for abortOperation',
        ]);
        expect(underWay, [true]);
        expect(
          secondCommand,
          isA<AttErrorResponse>().having((e) => e.code, 'code', 0x80),
        );
        expect(phone.collector.state, GlucoseTransferState.aborted);
        expect(phone.collector.records.single.context, isNotNull);
        expect(meter.isTransferring, isFalse);
      });

      test('is the same for a transfer that began outside one', () {
        final (meter, phone, arrived) = threeReadings();
        var aborted = false;
        meter.notifications(_measurement).listen((_) {
          if (aborted) return;
          aborted = true;
          expect(meter.isTransferring, isTrue);
          phone.write(RecordAccessControlPoint.abortOperation());
        });
        final result = phone.fetchAll();
        expect(arrived, [
          'reading 0',
          'context 0',
          'success for abortOperation',
        ]);
        expect(result.state, GlucoseTransferState.aborted);
      });

      test('never parts a reading from its context', () {
        final (meter, phone, arrived) = threeReadings();
        // The app aborts on the first reading, and when the abort is
        // answered it asks for the last reading alone.
        var aborted = false;
        meter.notifications(_measurement).listen((_) {
          if (aborted) return;
          aborted = true;
          phone.write(RecordAccessControlPoint.abortOperation());
        });
        meter.notifications(_controlPoint).listen((bytes) {
          final answer = RecordAccessControlPoint.parse(bytes);
          if (answer.requestOpCode != RacpOpCode.abortOperation) return;
          phone.collector = GlucoseRecordCollector();
          phone.write(
            RecordAccessControlPoint.reportStoredRecords(
              RecordFilter.sequenceNumberRange(2, 2),
            ),
          );
        });
        phone.fetchAll();
        expect(arrived, [
          'reading 0',
          'context 0',
          'success for abortOperation',
          'reading 2',
          'context 2',
          'success for reportStoredRecords',
        ]);
        expect(phone.collector.state, GlucoseTransferState.complete);
        expect(phone.collector.records.single.context, isNotNull);
        expect(phone.collector.strayContexts, isEmpty);
      });

      test('can be to let time pass', () {
        final (meter, phone, arrived) = threeReadings();
        meter.recordsPerTick = 1;
        // Each reading makes the app wait a second, which brings the next.
        meter.notifications(_measurement).listen((_) => meter.tick());
        final result = phone.fetchAll();
        expect(arrived, isEmpty);
        meter.tick();
        expect(arrived, [
          'reading 0',
          'context 0',
          'reading 1',
          'context 1',
          'reading 2',
          'context 2',
          'success for reportStoredRecords',
        ]);
        expect(result.state, GlucoseTransferState.complete);
        expect(result.records.every((r) => r.context != null), isTrue);
      });

      test('does not get more readings out of a meter that gives up', () {
        final (meter, phone, arrived) = threeReadings();
        meter
          ..recordsPerTick = 1
          ..interruptAfter = 2;
        meter.notifications(_measurement).listen((_) => meter.tick());
        final result = phone.fetchAll();
        meter.tick();
        expect(arrived, [
          'reading 0',
          'context 0',
          'reading 1',
          'context 1',
          'procedureNotCompleted for reportStoredRecords',
        ]);
        expect(result.state, GlucoseTransferState.failed);
        expect(meter.isTransferring, isFalse);
      });

      test('can be to lose the connection: its context is lost with it', () {
        final (meter, phone, arrived) = threeReadings();
        var dropped = false;
        meter.notifications(_measurement).listen((_) {
          if (dropped) return;
          dropped = true;
          meter
            ..disconnect()
            ..connect();
        });
        final result = phone.fetchAll();
        // Nothing of the old connection arrives on the new one.
        expect(arrived, ['reading 0', 'disconnected', 'connected']);
        expect(result.records.single.context, isNull);
        expect(result.isDone, isFalse);
        expect(meter.isTransferring, isFalse);

        arrived.clear();
        expect(phone.fetchAll().state, GlucoseTransferState.complete);
        expect(arrived, [
          'reading 0',
          'context 0',
          'reading 1',
          'context 1',
          'reading 2',
          'context 2',
          'success for reportStoredRecords',
        ]);
      });

      test('can be to dispose of the meter, which then sends nothing more',
          () async {
        final (meter, phone, arrived) = threeReadings();
        Future<void>? disposal;
        var closed = 0;
        for (final uuid in [_measurement, _context, _controlPoint]) {
          meter.notifications(uuid).listen((_) {}, onDone: () => closed++);
        }
        meter.notifications(_context).listen((_) {
          disposal ??= meter.dispose();
        });
        final result = phone.fetchAll();
        await disposal;
        expect(arrived, ['reading 0', 'context 0']);
        expect(closed, 3);
        expect(result.isDone, isFalse);
        expect(meter.isTransferring, isFalse);
        expect(meter.isConnected, isFalse);
        expect(phone.fetchAll, throwsStateError);
      });
    });

    test('a transfer goes on when its pace is changed in the middle', () {
      final meter = newMeter()..recordsPerTick = 1;
      final phone = _Phone(meter);
      for (var i = 0; i < 5; i++) {
        meter.measure();
      }
      final result = phone.fetchAll();
      meter.tick();
      expect(result.records, hasLength(1));

      // A meter that falls silent: nothing arrives and no answer comes.
      // This is where an app's timeout has to act.
      meter
        ..recordsPerTick = 0
        ..tick()
        ..tick();
      expect(result.records, hasLength(1));
      expect(result.isDone, isFalse);
      expect(meter.isTransferring, isTrue);

      // Without a number, the rest goes out on the next tick.
      meter
        ..recordsPerTick = null
        ..tick();
      expect(result.records, hasLength(5));
      expect(result.state, GlucoseTransferState.complete);
      expect(meter.isTransferring, isFalse);
    });

    test('a meter falls silent the moment its pace is set to zero', () {
      // From inside a listener, in a transfer that had no pace at all.
      final meter = newMeter();
      final phone = _Phone(meter);
      for (var i = 0; i < 5; i++) {
        meter.measure();
      }
      meter.notifications(_measurement).listen((_) {
        if (phone.measurements.length == 2) meter.recordsPerTick = 0;
      });
      final result = phone.fetchAll();
      expect(result.records, hasLength(2));
      expect(result.isDone, isFalse);
      expect(meter.isTransferring, isTrue);
      meter
        ..tick()
        ..tick();
      expect(result.records, hasLength(2));

      // A number gets it going again, at that pace.
      meter
        ..recordsPerTick = 2
        ..tick();
      expect(result.records, hasLength(4));
      meter
        ..recordsPerTick = null
        ..tick();
      expect(result.records, hasLength(5));
      expect(result.state, GlucoseTransferState.complete);
    });

    test('a meter falls silent in the middle of what one tick would send', () {
      final meter = newMeter()..recordsPerTick = 3;
      final phone = _Phone(meter);
      for (var i = 0; i < 5; i++) {
        meter.measure();
      }
      var silenced = false;
      meter.notifications(_measurement).listen((_) {
        if (silenced) return;
        silenced = true;
        meter.recordsPerTick = 0;
      });
      final result = phone.fetchAll();
      meter.tick();
      expect(result.records, hasLength(1));
      meter.tick();
      expect(result.records, hasLength(1));
      expect(meter.isTransferring, isTrue);
    });

    test('a transfer without a pace waits for a tick once it has one', () {
      final meter = newMeter();
      final phone = _Phone(meter);
      for (var i = 0; i < 5; i++) {
        meter.measure();
      }
      meter.notifications(_measurement).listen((_) {
        if (phone.measurements.length == 1) meter.recordsPerTick = 2;
      });
      final result = phone.fetchAll();
      expect(result.records, hasLength(1));
      meter.tick();
      expect(result.records, hasLength(3));
      expect(result.isDone, isFalse);
      meter.tick();
      expect(result.records, hasLength(5));
      expect(result.state, GlucoseTransferState.complete);
    });

    test('a meter that gives up says so, and the rest can be fetched', () {
      final meter = newMeter()..interruptAfter = 2;
      final phone = _Phone(meter);
      for (var i = 0; i < 5; i++) {
        meter.measure();
      }
      final first = phone.fetchAll();
      expect(first.state, GlucoseTransferState.failed);
      expect(first.responseCode, RacpResponseCode.procedureNotCompleted);
      expect(first.records.map((r) => r.sequenceNumber), [0, 1]);

      meter.interruptAfter = null;
      final rest = phone.send(RecordAccessControlPoint.reportStoredRecords(
        RecordFilter.after(first.lastSequenceNumber!),
      ));
      expect(rest.state, GlucoseTransferState.complete);
      expect(rest.records.map((r) => r.sequenceNumber), [2, 3, 4]);
    });

    test('a meter does not give up when nothing is left to send', () {
      final meter = newMeter()..interruptAfter = 2;
      final phone = _Phone(meter);
      meter
        ..measure()
        ..measure();
      expect(phone.fetchAll().state, GlucoseTransferState.complete);
    });

    test('a lost connection ends a transfer without an answer', () {
      final meter = newMeter()..recordsPerTick = 1;
      final phone = _Phone(meter);
      meter
        ..measure()
        ..measure()
        ..measure();
      final result = phone.fetchAll();
      meter
        ..tick()
        ..disconnect()
        ..tick();
      expect(meter.isTransferring, isFalse);
      // The app sees one reading and then silence: a timeout on its side.
      expect(result.records, hasLength(1));
      expect(result.isDone, isFalse);
      expect(
        () => phone.write(RecordAccessControlPoint.reportStoredRecords()),
        throwsStateError,
      );

      meter
        ..connect()
        ..recordsPerTick = null;
      expect(phone.fetchAll().records, hasLength(3));
    });

    test('commands the meter does not take get an error answer', () {
      final meter = newMeter();
      final phone = _Phone(meter);
      meter
        ..measure()
        ..measure();

      void expectAnswer(
        List<int> command,
        RacpOpCode request,
        RacpResponseCode code,
      ) {
        phone.send(command);
        expect(phone.lastResponse!.requestOpCode, request, reason: '$command');
        expect(phone.lastResponse!.responseCode, code, reason: '$command');
        expect(phone.collector.records, isEmpty, reason: '$command');
      }

      // Delete Stored Records is optional, and this meter leaves it out.
      expectAnswer([0x02, 0x01], RacpOpCode.deleteStoredRecords,
          RacpResponseCode.opCodeNotSupported);
      expect(meter.readings, hasLength(2));
      expectAnswer([0x09, 0x01], RacpOpCode.unknown,
          RacpResponseCode.opCodeNotSupported);
      // Report Stored Records needs a filter, not the null operator.
      expectAnswer([0x01, 0x00], RacpOpCode.reportStoredRecords,
          RacpResponseCode.invalidOperator);
      expectAnswer([0x01], RacpOpCode.reportStoredRecords,
          RacpResponseCode.invalidOperator);
      expectAnswer([0x01, 0x07], RacpOpCode.reportStoredRecords,
          RacpResponseCode.operatorNotSupported);
      // "All records" takes no operand.
      expectAnswer([0x01, 0x01, 0x01], RacpOpCode.reportStoredRecords,
          RacpResponseCode.invalidOperand);
      expectAnswer([0x01, 0x05, 0x00], RacpOpCode.reportStoredRecords,
          RacpResponseCode.invalidOperand);
      // A sequence number is two bytes.
      expectAnswer([0x01, 0x03, 0x01, 0x00], RacpOpCode.reportStoredRecords,
          RacpResponseCode.invalidOperand);
      expectAnswer([0x01, 0x03], RacpOpCode.reportStoredRecords,
          RacpResponseCode.invalidOperand);
      // A range must not run backwards.
      expectAnswer([0x01, 0x04, 0x01, 0x05, 0x00, 0x03, 0x00],
          RacpOpCode.reportStoredRecords, RacpResponseCode.invalidOperand);
      // Filter type 2, the time the person saw, is optional.
      expectAnswer([0x01, 0x03, 0x02, 0xEA, 0x07, 0x0C, 0x1F, 0x08, 0x00, 0x00],
          RacpOpCode.reportStoredRecords, RacpResponseCode.operandNotSupported);
      expectAnswer([0x04, 0x00], RacpOpCode.reportNumberOfStoredRecords,
          RacpResponseCode.invalidOperator);
      // Abort takes the null operator and no operand.
      expectAnswer([0x03, 0x01], RacpOpCode.abortOperation,
          RacpResponseCode.invalidOperator);
      expectAnswer([0x03, 0x00, 0x01], RacpOpCode.abortOperation,
          RacpResponseCode.invalidOperand);

      expect(() => phone.write([]), _refusesWith(0x0D));
    });

    test('the meter lists the Glucose Service and its characteristics', () {
      final meter = newMeter();
      expect(meter.services[GattServices.glucose], [
        GattCharacteristicIds.glucoseMeasurement,
        GattCharacteristicIds.glucoseMeasurementContext,
        GattCharacteristicIds.glucoseFeature,
        GattCharacteristicIds.recordAccessControlPoint,
      ]);
      expect(meter.services.keys, contains(GattServices.deviceInformation));
      expect(meter.services.keys, contains(GattServices.battery));
      expect(
        GlucoseFeature.parse(meter.read(GattCharacteristicIds.glucoseFeature))
            .raw,
        0x0021,
      );
    });
  });
}
