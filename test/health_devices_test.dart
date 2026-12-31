import 'package:ble_device_simulator/ble_device_simulator.dart';
import 'package:ble_gatt_parser/ble_gatt_parser.dart';
import 'package:test/test.dart';

// The six kinds of health reading, each taken from a simulated device to a
// typed value the way an app does it: the device sends bytes, and
// ble_gatt_parser reads them by the UUID a BLE plugin would report.

List<T> _receive<T extends GattValue>(
  SimulatedBleDevice device,
  int characteristic,
  void Function() act,
) {
  final values = <T>[];
  final subscription = device.notifications(characteristic).listen(
        (bytes) => values.add(
          GattParser.parse(uuid128(characteristic), bytes) as T,
        ),
      );
  act();
  subscription.cancel();
  return values;
}

void main() {
  final clock = DateTime(2026, 12, 31, 8);

  test('heart rate: strap to HeartRateMeasurement', () {
    final strap = SimulatedHeartRateMonitor(minBpm: 58, maxBpm: 92)..connect();
    final readings = _receive<HeartRateMeasurement>(
      strap,
      GattCharacteristicIds.heartRateMeasurement,
      () {
        for (var i = 0; i < 30; i++) {
          strap.tick();
        }
      },
    );
    expect(readings, hasLength(30));
    for (final reading in readings) {
      expect(reading.bpm, inInclusiveRange(58, 92));
      expect(reading.sensorContact, SensorContact.detected);
      expect(reading.rrIntervalsMs, hasLength(1));
    }
  });

  test('blood pressure: cuff to BloodPressureMeasurement', () {
    final cuff = SimulatedBloodPressureMonitor(clock: () => clock)..connect();
    final reading = _receive<BloodPressureMeasurement>(
      cuff,
      GattCharacteristicIds.bloodPressureMeasurement,
      cuff.measure,
    ).single;
    expect(reading.unit, PressureUnit.mmHg);
    expect(reading.systolic, inInclusiveRange(110, 132));
    expect(reading.diastolic, inInclusiveRange(70, 86));
    expect(reading.meanArterialPressure,
        inInclusiveRange(reading.diastolic, reading.systolic));
    expect(reading.pulseRate, inInclusiveRange(62, 84));
    expect(reading.timestamp, clock);
  });

  test('blood pressure: cuff to BloodPressureFeature', () {
    final cuff = SimulatedBloodPressureMonitor()..connect();
    expect(cuff.services[GattServices.bloodPressure], [
      GattCharacteristicIds.bloodPressureMeasurement,
      GattCharacteristicIds.bloodPressureFeature,
    ]);
    // This cuff sends no measurement status, so it claims no detection.
    final plain = GattParser.parse(
      uuid128(GattCharacteristicIds.bloodPressureFeature),
      cuff.read(GattCharacteristicIds.bloodPressureFeature),
    ) as BloodPressureFeature;
    expect(plain.raw, 0);

    cuff.features = 0x0025;
    final feature = BloodPressureFeature.parse(
      cuff.read(GattCharacteristicIds.bloodPressureFeature),
    );
    expect(feature.bodyMovementDetection, isTrue);
    expect(feature.irregularPulseDetection, isTrue);
    expect(feature.multipleBonds, isTrue);
    expect(feature.cuffFitDetection, isFalse);

    cuff.disconnect();
    expect(
      () => cuff.read(GattCharacteristicIds.bloodPressureFeature),
      throwsStateError,
    );
  });

  test('temperature: thermometer to TemperatureMeasurement', () {
    final thermometer = SimulatedThermometer()..connect();
    final readings = _receive<TemperatureMeasurement>(
      thermometer,
      GattCharacteristicIds.temperatureMeasurement,
      () {
        for (var i = 0; i < 20; i++) {
          thermometer.tick();
        }
      },
    );
    expect(readings, hasLength(20));
    for (final reading in readings) {
      expect(reading.unit, TemperatureUnit.celsius);
      expect(reading.celsius, inInclusiveRange(36.4, 37.2));
      expect(reading.type, TemperatureType.ear);
    }
  });

  test('oxygen: pulse oximeter to PlxContinuousMeasurement', () {
    final oximeter = SimulatedPulseOximeter()..connect();
    final readings = _receive<PlxContinuousMeasurement>(
      oximeter,
      GattCharacteristicIds.plxContinuousMeasurement,
      () {
        for (var i = 0; i < 20; i++) {
          oximeter.tick();
        }
      },
    );
    expect(readings, hasLength(20));
    for (final reading in readings) {
      expect(reading.spo2, inInclusiveRange(95, 100));
      expect(reading.pulseRate, inInclusiveRange(60, 90));
      expect(reading.pulseAmplitudeIndex, inInclusiveRange(1.5, 4.5));
    }
  });

  test('weight: scale to WeightMeasurement', () {
    final scale = SimulatedWeightScale(clock: () => clock)..connect();
    final reading = _receive<WeightMeasurement>(
      scale,
      GattCharacteristicIds.weightMeasurement,
      () => scale.weigh(68.4, heightM: 1.7, userId: 2),
    ).single;
    expect(reading.unit, WeightUnit.kilograms);
    expect(reading.weight, closeTo(68.4, 0.005));
    expect(reading.kilograms, closeTo(68.4, 0.005));
    expect(reading.bmi, closeTo(23.7, 0.05));
    expect(reading.height, closeTo(1.7, 1e-9));
    expect(reading.userId, 2);
    expect(reading.timestamp, clock);
  });

  test('blood sugar: meter history to GlucoseRecord', () {
    final meter = SimulatedGlucoseMeter(clock: () => clock)
      ..connect()
      ..measure(mgPerDl: 94, at: DateTime(2026, 12, 30, 7), meal: 3)
      ..measure(mgPerDl: 156, at: DateTime(2026, 12, 30, 21, 30), meal: 2)
      ..measure(mgPerDl: 101);

    final collector = GlucoseRecordCollector();
    for (final characteristic in [
      GattCharacteristicIds.glucoseMeasurement,
      GattCharacteristicIds.glucoseMeasurementContext,
      GattCharacteristicIds.recordAccessControlPoint,
    ]) {
      meter
          .notifications(characteristic)
          .listen((bytes) => collector.add(uuid128(characteristic), bytes));
    }
    meter.write(
      GattCharacteristicIds.recordAccessControlPoint,
      RecordAccessControlPoint.reportStoredRecords(),
    );

    expect(collector.state, GlucoseTransferState.complete);
    final records = collector.records;
    expect(records.map((r) => r.measurement.mgPerDl!.round()), [94, 156, 101]);
    expect(records.map((r) => r.time), [
      DateTime(2026, 12, 30, 7),
      DateTime(2026, 12, 30, 21, 30),
      clock,
    ]);
    expect(records.map((r) => r.context?.meal), [
      GlucoseMeal.fasting,
      GlucoseMeal.postprandial,
      null,
    ]);
    expect(records.every((r) => r.hasExpectedContext), isTrue);
  });
}
