import 'package:ble_device_simulator/ble_device_simulator.dart';
import 'package:ble_gatt_parser/ble_gatt_parser.dart';
import 'package:test/test.dart';

// Every encoder is checked by parsing its bytes with ble_gatt_parser, an
// independent implementation of the same Bluetooth SIG specs.
void main() {
  test('refuses a year the date format cannot hold', () {
    expect(GattEncoder.dateTime(DateTime(1582)).sublist(0, 2), [0x2E, 0x06]);
    expect(
      GattEncoder.dateTime(DateTime(9999, 12, 31, 23, 59, 59)),
      [0x0F, 0x27, 12, 31, 23, 59, 59],
    );
    // Before, year 70000 went out as the year 4464.
    for (final year in [0, 1581, 10000, 70000]) {
      expect(
        () => GattEncoder.dateTime(DateTime(year, 6, 15)),
        throwsRangeError,
        reason: 'year $year',
      );
    }
    expect(
      () => GattEncoder.bloodPressure(
        systolic: 120,
        diastolic: 80,
        timestamp: DateTime(70000),
      ),
      throwsRangeError,
    );
    expect(() => GattEncoder.currentTime(DateTime(1000)), throwsRangeError);
  });

  final time = DateTime(2026, 10, 27, 9, 30, 15);

  test('heart rate round-trips, including RR-intervals and contact', () {
    final hr = HeartRateMeasurement.parse(GattEncoder.heartRate(
      bpm: 72,
      skinContact: true,
      energyExpendedKj: 310,
      rrIntervalsMs: [833.0, 812.5],
    ));
    expect(hr.bpm, 72);
    expect(hr.sensorContact, SensorContact.detected);
    expect(hr.energyExpendedKj, 310);
    expect(hr.rrIntervalsMs[0], closeTo(833, 1));
    expect(hr.rrIntervalsMs[1], closeTo(812.5, 1));
  });

  test('heart rate uses the 16-bit format above 255 bpm', () {
    final bytes = GattEncoder.heartRate(bpm: 300);
    expect(bytes.first & 0x01, 1);
    expect(HeartRateMeasurement.parse(bytes).bpm, 300);
    expect(
      HeartRateMeasurement.parse(GattEncoder.heartRate(bpm: 60)).sensorContact,
      SensorContact.notSupported,
    );
  });

  test('blood pressure round-trips in mmHg and kPa', () {
    final mmHg = BloodPressureMeasurement.parse(GattEncoder.bloodPressure(
      systolic: 121,
      diastolic: 79,
      timestamp: time,
      pulseRate: 66,
      userId: 2,
    ));
    expect(mmHg.systolic, 121);
    expect(mmHg.diastolic, 79);
    expect(mmHg.meanArterialPressure, 93);
    expect(mmHg.timestamp, time);
    expect(mmHg.pulseRate, 66);
    expect(mmHg.userId, 2);

    final kPa = BloodPressureMeasurement.parse(
      GattEncoder.bloodPressure(systolic: 16.1, diastolic: 10.5, kPa: true),
    );
    expect(kPa.unit, PressureUnit.kPa);
    expect(kPa.systolic, closeTo(16.1, 1e-9));
  });

  test('temperature round-trips with type and time stamp', () {
    final t = TemperatureMeasurement.parse(
      GattEncoder.temperature(value: 36.85, timestamp: time, type: 3),
    );
    expect(t.value, closeTo(36.85, 1e-9));
    expect(t.unit, TemperatureUnit.celsius);
    expect(t.timestamp, time);
    expect(t.type, TemperatureType.ear);
    expect(
      TemperatureMeasurement.parse(
        GattEncoder.temperature(value: 98.6, fahrenheit: true),
      ).unit,
      TemperatureUnit.fahrenheit,
    );
  });

  test('pulse oximeter round-trips', () {
    final plx = PlxContinuousMeasurement.parse(
      GattEncoder.pulseOximeter(spo2: 97, pulseRate: 64, perfusionIndex: 3.2),
    );
    expect(plx.spo2, 97);
    expect(plx.pulseRate, 64);
    expect(plx.pulseAmplitudeIndex, closeTo(3.2, 1e-9));
  });

  test('weight round-trips with BMI and height', () {
    final w = WeightMeasurement.parse(GattEncoder.weight(
      weight: 72.4,
      timestamp: time,
      userId: 1,
      bmi: 23.6,
      height: 1.752,
    ));
    expect(w.weight, closeTo(72.4, 0.005));
    expect(w.unit, WeightUnit.kilograms);
    expect(w.userId, 1);
    expect(w.bmi, closeTo(23.6, 1e-9));
    expect(w.height, closeTo(1.752, 1e-9));
    expect(
      WeightMeasurement.parse(GattEncoder.weight(weight: 160.2, imperial: true))
          .weight,
      closeTo(160.2, 0.01),
    );
  });

  test('cycling speed and cadence round-trips and wraps', () {
    final csc = CscMeasurement.parse(GattEncoder.cyclingSpeedAndCadence(
      wheelRevolutions: 0x100000000 + 5,
      lastWheelEventTime: 70000,
      crankRevolutions: 0x10000 + 3,
      lastCrankEventTime: 1024,
    ));
    expect(csc.wheelRevolutions, 5);
    expect(csc.lastWheelEventTime, 70000 - 0x10000);
    expect(csc.crankRevolutions, 3);
    expect(csc.lastCrankEventTime, 1024);
  });

  test('cycling power round-trips, including negative power', () {
    final cp = CyclingPowerMeasurement.parse(GattEncoder.cyclingPower(
      watts: 245,
      crankRevolutions: 812,
      lastCrankEventTime: 4096,
    ));
    expect(cp.powerWatts, 245);
    expect(cp.crankRevolutions, 812);
    expect(cp.lastCrankEventTime, 4096);
    expect(
      CyclingPowerMeasurement.parse(GattEncoder.cyclingPower(watts: -12))
          .powerWatts,
      -12,
    );
  });

  test('running speed and cadence round-trips', () {
    final rsc = RscMeasurement.parse(GattEncoder.runningSpeedAndCadence(
      speedMps: 3.5,
      cadence: 172,
      strideLengthM: 1.21,
      totalDistanceM: 5012.3,
      running: true,
    ));
    expect(rsc.speedMps, 3.5);
    expect(rsc.cadence, 172);
    expect(rsc.strideLengthM, closeTo(1.21, 1e-9));
    expect(rsc.totalDistanceM, closeTo(5012.3, 1e-9));
    expect(rsc.isRunning, isTrue);
  });

  test('glucose measurement round-trips in mg/dL and mmol/L', () {
    final mgPerDl = GlucoseMeasurement.parse(GattEncoder.glucoseMeasurement(
      sequenceNumber: 258,
      baseTime: time,
      timeOffsetMinutes: -90,
      mgPerDl: 104,
      sensorStatus: 0x0021,
      hasContext: true,
    ));
    expect(mgPerDl.sequenceNumber, 258);
    expect(mgPerDl.baseTime, time);
    expect(mgPerDl.timeOffset, const Duration(minutes: -90));
    expect(mgPerDl.time, time.subtract(const Duration(minutes: 90)));
    expect(mgPerDl.unit, GlucoseUnit.kgPerLiter);
    expect(mgPerDl.mgPerDl, closeTo(104, 1e-9));
    expect(mgPerDl.type, GlucoseType.capillaryWholeBlood);
    expect(mgPerDl.sampleLocation, SampleLocation.finger);
    expect(mgPerDl.status!.batteryLow, isTrue);
    expect(mgPerDl.status!.resultTooHigh, isTrue);
    expect(mgPerDl.hasContext, isTrue);

    final mmolPerL = GlucoseMeasurement.parse(GattEncoder.glucoseMeasurement(
      sequenceNumber: 1,
      baseTime: time,
      mmolPerL: 5.8,
      type: 10,
      sampleLocation: 4,
    ));
    expect(mmolPerL.unit, GlucoseUnit.molPerLiter);
    expect(mmolPerL.mmolPerL, closeTo(5.8, 1e-9));
    expect(mmolPerL.timeOffset, isNull);
    expect(mmolPerL.sensorStatus, isNull);
    expect(mmolPerL.hasContext, isFalse);
    expect(mmolPerL.isControlSolution, isTrue);

    final noResult = GlucoseMeasurement.parse(
      GattEncoder.glucoseMeasurement(sequenceNumber: 2, baseTime: time),
    );
    expect(noResult.concentration, isNull);
    expect(noResult.type, isNull);
    expect(
      () => GattEncoder.glucoseMeasurement(
        sequenceNumber: 3,
        baseTime: time,
        mgPerDl: 100,
        mmolPerL: 5.5,
      ),
      throwsArgumentError,
    );
  });

  test('glucose measurement context round-trips every field', () {
    final context = GlucoseMeasurementContext.parse(
      GattEncoder.glucoseMeasurementContext(
        sequenceNumber: 258,
        carbohydrateId: 3,
        carbohydrateGrams: 62,
        meal: 2,
        tester: 1,
        health: 5,
        exerciseSeconds: 2700,
        exerciseIntensity: 55,
        medicationId: 4,
        medicationMg: 12,
        hba1c: 6.8,
      ),
    );
    expect(context.sequenceNumber, 258);
    expect(context.carbohydrateType, CarbohydrateType.dinner);
    expect(context.carbohydrateGrams, closeTo(62, 1e-9));
    expect(context.meal, GlucoseMeal.postprandial);
    expect(context.tester, GlucoseTester.self);
    expect(context.health, GlucoseHealth.noHealthIssues);
    expect(context.exerciseDuration, const Duration(minutes: 45));
    expect(context.exerciseIntensity, 55);
    expect(context.medicationType, MedicationType.longActingInsulin);
    expect(context.medicationUnit, MedicationUnit.kilograms);
    expect(context.medicationMg, closeTo(12, 1e-9));
    expect(context.hba1c, closeTo(6.8, 1e-9));

    final volume = GlucoseMeasurementContext.parse(
      GattEncoder.glucoseMeasurementContext(
        sequenceNumber: 1,
        health: 4,
        medicationId: 1,
        medicationMl: 0.25,
      ),
    );
    expect(volume.medicationUnit, MedicationUnit.liters);
    expect(volume.medicationMl, closeTo(0.25, 1e-9));
    expect(volume.health, GlucoseHealth.underStress);
    expect(volume.tester, GlucoseTester.notAvailable);
    expect(volume.meal, isNull);
    expect(volume.carbohydrateType, isNull);
    expect(volume.exerciseDuration, isNull);
    expect(volume.hba1c, isNull);

    expect(
      GlucoseMeasurementContext.parse(GattEncoder.glucoseMeasurementContext(
        sequenceNumber: 1,
        exerciseSeconds: 70000,
        exerciseIntensity: 80,
      )).exerciseDurationOverrun,
      isTrue,
    );
    expect(
      () => GattEncoder.glucoseMeasurementContext(
        sequenceNumber: 1,
        medicationId: 1,
        medicationMg: 10,
        medicationMl: 0.1,
      ),
      throwsArgumentError,
    );
  });

  test('blood pressure feature round-trips', () {
    expect(GattEncoder.bloodPressureFeature(0x0125), [0x25, 0x01]);
    final feature = BloodPressureFeature.parse(
      GattEncoder.bloodPressureFeature(0x0125),
    );
    expect(feature.raw, 0x0125);
    expect(feature.bodyMovementDetection, isTrue);
    expect(feature.irregularPulseDetection, isTrue);
    expect(feature.multipleBonds, isTrue);
    expect(feature.userFacingTime, isTrue);
    expect(feature.e2eCrc, isFalse);
  });

  test('glucose feature and record access answers round-trip', () {
    final feature = GlucoseFeature.parse(GattEncoder.glucoseFeature(0x0421));
    expect(feature.lowBatteryDetection, isTrue);
    expect(feature.resultHighLowDetection, isTrue);
    expect(feature.multipleBonds, isTrue);
    expect(feature.timeFaultDetection, isFalse);

    final done = RecordAccessControlPoint.parse(
      GattEncoder.recordAccessResponse(requestOpCode: 1, responseCode: 1),
    );
    expect(done.requestOpCode, RacpOpCode.reportStoredRecords);
    expect(done.responseCode, RacpResponseCode.success);
    final none = RecordAccessControlPoint.parse(
      GattEncoder.recordAccessResponse(requestOpCode: 1, responseCode: 6),
    );
    expect(none.responseCode, RacpResponseCode.noRecordsFound);

    final count = RecordAccessControlPoint.parse(
      GattEncoder.numberOfStoredRecords(1234),
    );
    expect(count.opCode, RacpOpCode.numberOfStoredRecordsResponse);
    expect(count.numberOfRecords, 1234);
  });

  test('current time round-trips with weekday and adjust reason', () {
    final half = DateTime(2026, 10, 27, 9, 30, 15, 500);
    final current = CurrentTime.parse(
      GattEncoder.currentTime(half, adjustReason: 0x05),
    );
    expect(current.time, half);
    expect(current.dayOfWeek, DateTime.tuesday);
    expect(current.adjustReason.manualTimeUpdate, isTrue);
    expect(current.adjustReason.timeZoneChange, isTrue);
    expect(current.adjustReason.dstChange, isFalse);
    expect(
      CurrentTime.parse(GattEncoder.currentTime(time)).adjustReason.raw,
      0,
    );
    // What the parser builds to set a clock is what this encoder sends.
    expect(
      CurrentTime.encode(half, reason: const TimeAdjustReason(0x05)),
      GattEncoder.currentTime(half, adjustReason: 0x05),
    );
  });

  test('a number too large for its decimals is sent with fewer', () {
    // 2045 is the largest whole number the 16-bit format holds.
    expect(GattEncoder.sfloat(2045, 0), [0xFD, 0x07]);
    expect(GattEncoder.sfloat(-2045, 0), [0x03, 0x08]);
    // 3000 goes as 300 x 10, and 204.6 as 205 x 1.
    expect(GattEncoder.sfloat(3000, 0), [0x2C, 0x11]);
    expect(GattEncoder.sfloat(204.6, 1), [0xCD, 0x00]);
    expect(
      BloodPressureMeasurement.parse(
        GattEncoder.bloodPressure(systolic: 3000, diastolic: 80),
      ).systolic,
      closeTo(3000, 1e-9),
    );
    for (final (mg, ml) in [
      (0.04, 0.0004),
      (0.5, 0.005),
      (12.0, 0.25),
      (250.0, 5.0),
    ]) {
      final mass = GlucoseMeasurementContext.parse(
        GattEncoder.glucoseMeasurementContext(
          sequenceNumber: 1,
          medicationId: 1,
          medicationMg: mg,
        ),
      );
      expect(mass.medicationMg, closeTo(mg, 1e-9));
      final volume = GlucoseMeasurementContext.parse(
        GattEncoder.glucoseMeasurementContext(
          sequenceNumber: 1,
          medicationId: 1,
          medicationMl: ml,
        ),
      );
      expect(volume.medicationMl, closeTo(ml, 1e-9));
    }
    // Beyond 2045 x 10^7 the format has only "infinity" left, however
    // large the number is.
    expect(GattEncoder.sfloat(3e10, 0), [0xFE, 0x07]);
    expect(GattEncoder.sfloat(-3e10, 0), [0x02, 0x08]);
    expect(GattEncoder.sfloat(1e30, 0), [0xFE, 0x07]);
    expect(GattEncoder.sfloat(-1e30, 0), [0x02, 0x08]);
    expect(GattEncoder.sfloat(-1e300, 5), [0x02, 0x08]);
    // 2045.4 still goes as 2045, and 2045.5 as 205 x 10.
    expect(GattEncoder.sfloat(2045.4, 0), [0xFD, 0x07]);
    expect(GattEncoder.sfloat(2045.5, 0), [0xCD, 0x10]);
    expect(GattEncoder.sfloat(-2045.5, 0), [0x33, 0x1F]);
  });

  test('small amounts keep their digits', () {
    final context = GlucoseMeasurementContext.parse(
      GattEncoder.glucoseMeasurementContext(
        sequenceNumber: 1,
        carbohydrateId: 1,
        carbohydrateGrams: 12.5,
        medicationId: 1,
        medicationMg: 0.04,
        hba1c: 6.85,
      ),
    );
    expect(context.carbohydrateGrams, closeTo(12.5, 1e-9));
    expect(context.medicationMg, closeTo(0.04, 1e-12));
    expect(context.hba1c, closeTo(6.85, 1e-9));
    // Larger amounts go in coarser steps: 250.4 g as 250 g.
    expect(
      GlucoseMeasurementContext.parse(GattEncoder.glucoseMeasurementContext(
        sequenceNumber: 1,
        carbohydrateId: 1,
        carbohydrateGrams: 250.4,
      )).carbohydrateGrams,
      closeTo(250, 1e-9),
    );
  });

  test('the 32-bit format also sends a large number with fewer decimals', () {
    expect(GattEncoder.float(36.6, 2), [0x4C, 0x0E, 0x00, 0xFE]);
    expect(GattEncoder.float(-12.5, 1), [0x83, 0xFF, 0xFF, 0xFF]);
    expect(
      TemperatureMeasurement.parse(
        GattEncoder.temperature(value: 123456789),
      ).value,
      closeTo(123456800, 1),
    );
    expect(GattEncoder.float(1e300, 2), [0xFE, 0xFF, 0x7F, 0x00]);
    expect(GattEncoder.float(-1e300, 2), [0x02, 0x00, 0x80, 0x00]);
  });

  test('special values stand for a reading a device could not take', () {
    expect(GattEncoder.sfloat(double.nan, 0), [0xFF, 0x07]);
    expect(GattEncoder.sfloat(double.infinity, 0), [0xFE, 0x07]);
    expect(GattEncoder.sfloat(double.negativeInfinity, 0), [0x02, 0x08]);
    expect(GattEncoder.float(double.nan, 0), [0xFF, 0xFF, 0x7F, 0x00]);
    expect(GattEncoder.float(double.infinity, 0), [0xFE, 0xFF, 0x7F, 0x00]);
    expect(
      GattEncoder.float(double.negativeInfinity, 0),
      [0x02, 0x00, 0x80, 0x00],
    );
    final noResult = GlucoseMeasurement.parse(GattEncoder.glucoseMeasurement(
      sequenceNumber: 1,
      baseTime: time,
      mgPerDl: double.nan,
    ));
    expect(noResult.concentration, isNaN);
    expect(
      BloodPressureMeasurement.parse(
        GattEncoder.bloodPressure(systolic: double.nan, diastolic: double.nan),
      ).systolic,
      isNaN,
    );
    expect(
      TemperatureMeasurement.parse(
        GattEncoder.temperature(value: double.nan),
      ).value,
      isNaN,
    );
  });

  test('battery level is clamped and strings are UTF-8', () {
    expect(BatteryLevel.parse(GattEncoder.batteryLevel(140)).percent, 100);
    expect(
      (GattParser.parse(
        GattCharacteristics.manufacturerName,
        GattEncoder.string('Acme Health'),
      ) as GattString)
          .value,
      'Acme Health',
    );
  });

  test('uuid128 expands short UUIDs the way BLE plugins report them', () {
    expect(uuid128(0x2A37), '00002a37-0000-1000-8000-00805f9b34fb');
  });
}
