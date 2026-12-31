import 'dart:convert';
import 'dart:math' as math;

/// Builds characteristic values in the byte layouts the Bluetooth SIG specs
/// define, the same bytes a real device would send.
abstract final class GattEncoder {
  /// Heart Rate Measurement (0x2A37).
  ///
  /// [skinContact] null means the sensor doesn't report contact. Rates above
  /// 255 bpm are sent in the 16-bit format.
  static List<int> heartRate({
    required int bpm,
    bool? skinContact,
    int? energyExpendedKj,
    List<double> rrIntervalsMs = const [],
  }) {
    var flags = 0;
    if (bpm > 0xFF) flags |= 0x01;
    if (skinContact != null) flags |= skinContact ? 0x06 : 0x04;
    if (energyExpendedKj != null) flags |= 0x08;
    if (rrIntervalsMs.isNotEmpty) flags |= 0x10;
    return [
      flags,
      if (bpm > 0xFF) ...uint16(bpm) else bpm,
      if (energyExpendedKj != null) ...uint16(energyExpendedKj),
      for (final rr in rrIntervalsMs) ...uint16((rr * 1024 / 1000).round()),
    ];
  }

  /// Blood Pressure Measurement (0x2A35).
  static List<int> bloodPressure({
    required double systolic,
    required double diastolic,
    double? meanArterialPressure,
    bool kPa = false,
    DateTime? timestamp,
    double? pulseRate,
    int? userId,
  }) {
    final mean = meanArterialPressure ?? diastolic + (systolic - diastolic) / 3;
    final decimals = kPa ? 1 : 0;
    var flags = kPa ? 0x01 : 0;
    if (timestamp != null) flags |= 0x02;
    if (pulseRate != null) flags |= 0x04;
    if (userId != null) flags |= 0x08;
    return [
      flags,
      ...sfloat(systolic, decimals),
      ...sfloat(diastolic, decimals),
      ...sfloat(mean, decimals),
      if (timestamp != null) ...dateTime(timestamp),
      if (pulseRate != null) ...sfloat(pulseRate, 0),
      if (userId != null) userId,
    ];
  }

  /// Temperature Measurement (0x2A1C).
  ///
  /// [type] is the body site code from the spec, such as 2 for body or 3 for
  /// ear.
  static List<int> temperature({
    required double value,
    bool fahrenheit = false,
    DateTime? timestamp,
    int? type,
  }) {
    var flags = fahrenheit ? 0x01 : 0;
    if (timestamp != null) flags |= 0x02;
    if (type != null) flags |= 0x04;
    return [
      flags,
      ...float(value, 2),
      if (timestamp != null) ...dateTime(timestamp),
      if (type != null) type,
    ];
  }

  /// PLX Continuous Measurement (0x2A5F).
  static List<int> pulseOximeter({
    required double spo2,
    required double pulseRate,
    double? perfusionIndex,
  }) {
    return [
      perfusionIndex == null ? 0 : 0x10,
      ...sfloat(spo2, 0),
      ...sfloat(pulseRate, 0),
      if (perfusionIndex != null) ...sfloat(perfusionIndex, 1),
    ];
  }

  /// Weight Measurement (0x2A9D), in kilograms or, with [imperial], pounds.
  ///
  /// [height] is in meters, or inches with [imperial], and is sent together
  /// with [bmi].
  static List<int> weight({
    required double weight,
    bool imperial = false,
    DateTime? timestamp,
    int? userId,
    double? bmi,
    double? height,
  }) {
    var flags = imperial ? 0x01 : 0;
    if (timestamp != null) flags |= 0x02;
    if (userId != null) flags |= 0x04;
    if (bmi != null && height != null) flags |= 0x08;
    return [
      flags,
      ...uint16((weight * (imperial ? 100 : 200)).round()),
      if (timestamp != null) ...dateTime(timestamp),
      if (userId != null) userId,
      if (bmi != null && height != null) ...[
        ...uint16((bmi * 10).round()),
        ...uint16((height * (imperial ? 10 : 1000)).round()),
      ],
    ];
  }

  /// Cycling Speed and Cadence Measurement (0x2A5B). Event times are in
  /// 1/1024ths of a second.
  static List<int> cyclingSpeedAndCadence({
    int? wheelRevolutions,
    int? lastWheelEventTime,
    int? crankRevolutions,
    int? lastCrankEventTime,
  }) {
    final wheel = wheelRevolutions != null && lastWheelEventTime != null;
    final crank = crankRevolutions != null && lastCrankEventTime != null;
    return [
      (wheel ? 0x01 : 0) | (crank ? 0x02 : 0),
      if (wheel) ...[
        ...uint32(wheelRevolutions % 0x100000000),
        ...uint16(lastWheelEventTime % 0x10000),
      ],
      if (crank) ...[
        ...uint16(crankRevolutions % 0x10000),
        ...uint16(lastCrankEventTime % 0x10000),
      ],
    ];
  }

  /// Cycling Power Measurement (0x2A63), with optional crank data. Crank
  /// event times are in 1/1024ths of a second.
  static List<int> cyclingPower({
    required int watts,
    int? crankRevolutions,
    int? lastCrankEventTime,
  }) {
    final crank = crankRevolutions != null && lastCrankEventTime != null;
    return [
      ...uint16(crank ? 0x0020 : 0),
      ...uint16(watts & 0xFFFF),
      if (crank) ...[
        ...uint16(crankRevolutions % 0x10000),
        ...uint16(lastCrankEventTime % 0x10000),
      ],
    ];
  }

  /// RSC Measurement (0x2A53).
  static List<int> runningSpeedAndCadence({
    required double speedMps,
    required int cadence,
    double? strideLengthM,
    double? totalDistanceM,
    bool running = false,
  }) {
    var flags = running ? 0x04 : 0;
    if (strideLengthM != null) flags |= 0x01;
    if (totalDistanceM != null) flags |= 0x02;
    return [
      flags,
      ...uint16((speedMps * 256).round()),
      cadence,
      if (strideLengthM != null) ...uint16((strideLengthM * 100).round()),
      if (totalDistanceM != null) ...uint32((totalDistanceM * 10).round()),
    ];
  }

  /// Glucose Measurement (0x2A18), one stored reading of a glucose meter.
  ///
  /// Give the concentration as [mgPerDl] or as [mmolPerL]: the one you give
  /// is the unit the reading is sent in, rounded to a whole mg/dL or to
  /// 0.1 mmol/L, which is how meters show it. [timeOffsetMinutes] is how
  /// far the time the meter shows is from [baseTime]. [type] and [sampleLocation]
  /// are the codes from the spec, such as type 1 for capillary whole blood
  /// and 10 for control solution, and location 1 for finger.
  /// [sensorStatus] is the Sensor Status Annunciation bit field. Set
  /// [hasContext] when a Glucose Measurement Context with the same
  /// [sequenceNumber] follows.
  static List<int> glucoseMeasurement({
    required int sequenceNumber,
    required DateTime baseTime,
    int? timeOffsetMinutes,
    double? mgPerDl,
    double? mmolPerL,
    int type = 1,
    int sampleLocation = 1,
    int? sensorStatus,
    bool hasContext = false,
  }) {
    if (mgPerDl != null && mmolPerL != null) {
      throw ArgumentError('Give mgPerDl or mmolPerL, not both');
    }
    final hasConcentration = mgPerDl != null || mmolPerL != null;
    var flags = 0;
    if (timeOffsetMinutes != null) flags |= 0x01;
    if (hasConcentration) flags |= 0x02;
    if (mmolPerL != null) flags |= 0x04;
    if (sensorStatus != null) flags |= 0x08;
    if (hasContext) flags |= 0x10;
    return [
      flags,
      ...uint16(sequenceNumber),
      ...dateTime(baseTime),
      if (timeOffsetMinutes != null) ...uint16(timeOffsetMinutes),
      // The spec's base units are kg/L and mol/L.
      if (mgPerDl != null) ...sfloat(mgPerDl / 100000, 5),
      if (mmolPerL != null) ...sfloat(mmolPerL / 1000, 4),
      if (hasConcentration) ((sampleLocation & 0x0F) << 4) | (type & 0x0F),
      if (sensorStatus != null) ...uint16(sensorStatus),
    ];
  }

  /// Glucose Measurement Context (0x2A34), what the person told the meter
  /// about the reading with the same [sequenceNumber].
  ///
  /// The spec wants at least one field besides the sequence number.
  /// [carbohydrateId], [meal], [tester], [health] and [medicationId] are
  /// the codes from the spec, such as meal 1 for before a meal, 2 for after
  /// a meal and 3 for fasting. Carbohydrate needs both its ID and its
  /// grams, exercise both its seconds and its intensity in percent, and
  /// medication its ID with either [medicationMg] or [medicationMl].
  ///
  /// The format holds about three digits of a number. Carbohydrate is sent
  /// to 0.1 g up to 204.5 g, medication to 0.01 mg up to 20.45 mg or to
  /// 0.01 microliters up to 20.45 microliters, and HbA1c to 0.01 % up to
  /// 20.45 %. Larger amounts are sent in coarser steps.
  static List<int> glucoseMeasurementContext({
    required int sequenceNumber,
    int? carbohydrateId,
    double? carbohydrateGrams,
    int? meal,
    int? tester,
    int? health,
    int? exerciseSeconds,
    int? exerciseIntensity,
    int? medicationId,
    double? medicationMg,
    double? medicationMl,
    double? hba1c,
  }) {
    if (medicationMg != null && medicationMl != null) {
      throw ArgumentError('Give medicationMg or medicationMl, not both');
    }
    final carbohydrate = carbohydrateId != null && carbohydrateGrams != null;
    final testerHealth = tester != null || health != null;
    final exercise = exerciseSeconds != null && exerciseIntensity != null;
    final medication =
        medicationId != null && (medicationMg != null || medicationMl != null);
    var flags = 0;
    if (carbohydrate) flags |= 0x01;
    if (meal != null) flags |= 0x02;
    if (testerHealth) flags |= 0x04;
    if (exercise) flags |= 0x08;
    if (medication) flags |= 0x10;
    if (medication && medicationMl != null) flags |= 0x20;
    if (hba1c != null) flags |= 0x40;
    return [
      flags,
      ...uint16(sequenceNumber),
      // The spec's base units are kilograms and liters.
      if (carbohydrate) ...[
        carbohydrateId,
        ...sfloat(carbohydrateGrams / 1000, 4),
      ],
      if (meal != null) meal,
      // 15 means "not available".
      if (testerHealth)
        (((health ?? 15) & 0x0F) << 4) | ((tester ?? 15) & 0x0F),
      if (exercise) ...[
        ...uint16(exerciseSeconds.clamp(0, 0xFFFF)),
        exerciseIntensity,
      ],
      if (medication) ...[
        medicationId,
        if (medicationMg != null) ...sfloat(medicationMg / 1000000, 8),
        if (medicationMl != null) ...sfloat(medicationMl / 1000, 8),
      ],
      if (hba1c != null) ...sfloat(hba1c, 2),
    ];
  }

  /// Glucose Feature (0x2A51): the bit field of problems a meter can
  /// detect.
  static List<int> glucoseFeature(int features) => uint16(features);

  /// Blood Pressure Feature (0x2A49): the bit field of what a blood
  /// pressure monitor supports. Bit 0 is body movement detection, bit 2
  /// irregular pulse detection and bit 5 more than one bond.
  static List<int> bloodPressureFeature(int features) => uint16(features);

  /// Record Access Control Point (0x2A52): the Response Code a device
  /// indicates to say how the command with [requestOpCode] went.
  ///
  /// Both are the codes from the spec: request op code 1 is Report Stored
  /// Records, and response code 1 is Success and 6 is No Records Found.
  static List<int> recordAccessResponse({
    required int requestOpCode,
    required int responseCode,
  }) =>
      [0x06, 0x00, requestOpCode, responseCode];

  /// Record Access Control Point (0x2A52): the Number of Stored Records
  /// Response a device indicates after it is asked to count its records.
  static List<int> numberOfStoredRecords(int count) =>
      [0x05, 0x00, ...uint16(count)];

  /// Current Time (0x2A2B): a device's clock, with the weekday and the
  /// [adjustReason] bit field, where 1 means the time was set by hand.
  static List<int> currentTime(DateTime time, {int adjustReason = 0}) => [
        ...dateTime(time),
        time.weekday,
        math.min(255, (time.millisecond * 256 / 1000).round()),
        adjustReason & 0xFF,
      ];

  /// Battery Level (0x2A19).
  static List<int> batteryLevel(int percent) => [percent.clamp(0, 100)];

  /// A UTF-8 string, such as Manufacturer Name (0x2A29).
  static List<int> string(String value) => utf8.encode(value);

  static List<int> uint16(int value) => [value & 0xFF, (value >> 8) & 0xFF];

  static List<int> uint32(int value) => [
        value & 0xFF,
        (value >> 8) & 0xFF,
        (value >> 16) & 0xFF,
        (value >> 24) & 0xFF,
      ];

  /// IEEE 11073 16-bit SFLOAT with [decimals] decimal places.
  ///
  /// The format holds numbers up to 2045 times a power of ten, so a value
  /// too large for [decimals] places is sent with fewer. NaN and the
  /// infinities are sent as the special values the format has for them,
  /// which devices use for a reading they could not take.
  static List<int> sfloat(double value, int decimals) {
    if (value.isNaN) return uint16(0x07FF);
    if (value.isInfinite) return uint16(value > 0 ? 0x07FE : 0x0802);
    var exponent = (-decimals).clamp(-8, 7);
    // Sized as a double: a huge number turned into an int first would not
    // be the same number any more.
    bool tooLarge() => value.abs() * math.pow(10.0, -exponent) >= 2045.5;
    while (tooLarge() && exponent < 7) {
      exponent++;
    }
    // Larger than the format can hold at all.
    if (tooLarge()) return uint16(value > 0 ? 0x07FE : 0x0802);
    final mantissa = (value * math.pow(10.0, -exponent)).round();
    return uint16(((exponent & 0xF) << 12) | (mantissa & 0x0FFF));
  }

  /// IEEE 11073 32-bit FLOAT with [decimals] decimal places.
  ///
  /// The format holds numbers up to 8,388,605 times a power of ten, so a
  /// value too large for [decimals] places is sent with fewer. NaN and the
  /// infinities are sent as the special values the format has for them.
  static List<int> float(double value, int decimals) {
    if (value.isNaN) return uint32(0x007FFFFF);
    if (value.isInfinite) return uint32(value > 0 ? 0x007FFFFE : 0x00800002);
    var exponent = (-decimals).clamp(-128, 127);
    bool tooLarge() => value.abs() * math.pow(10.0, -exponent) >= 8388605.5;
    while (tooLarge() && exponent < 127) {
      exponent++;
    }
    if (tooLarge()) return uint32(value > 0 ? 0x007FFFFE : 0x00800002);
    final mantissa = (value * math.pow(10.0, -exponent)).round();
    return [
      ...uint16(mantissa & 0xFFFF),
      (mantissa >> 16) & 0xFF,
      exponent & 0xFF,
    ];
  }

  /// GATT Date Time: year, month, day, hours, minutes, seconds.
  ///
  /// Throws a [RangeError] for a year the format can't hold. It has the
  /// years 1582 to 9999.
  static List<int> dateTime(DateTime time) {
    RangeError.checkValueInInterval(time.year, 1582, 9999, 'time.year');
    return [
      ...uint16(time.year),
      time.month,
      time.day,
      time.hour,
      time.minute,
      time.second,
    ];
  }
}
