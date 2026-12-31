import 'dart:collection';

import 'device.dart';
import 'encoder.dart';
import 'uuids.dart';
import 'wall_clock.dart';

/// A reading stored in a [SimulatedGlucoseMeter].
class StoredGlucoseReading {
  /// [baseTime] is taken as the date and time it shows, whatever its time
  /// zone.
  StoredGlucoseReading({
    required this.sequenceNumber,
    required DateTime baseTime,
    required this.timeOffset,
    required this.mgPerDl,
    this.meal,
    this.controlSolution = false,
    this.sensorStatus,
  }) : _baseTime = onDeviceClock(baseTime);

  /// The number the meter gave the reading. It goes up by one with each
  /// reading, and this meter never uses one twice.
  final int sequenceNumber;

  // What the clock the meter started with showed, as a UTC DateTime with
  // the clock's fields.
  final DateTime _baseTime;

  /// When the reading was taken, on the clock the meter started with.
  DateTime get baseTime => asLocalTime(_baseTime);

  /// How far the clock the meter showed was from [baseTime], in whole
  /// minutes.
  final Duration timeOffset;

  /// The concentration in mg/dL. NaN stands for a reading without a
  /// result.
  final double mgPerDl;

  /// The meal code the person picked, such as 1 for before a meal, 2 for
  /// after a meal and 3 for fasting, or null if they picked none.
  final int? meal;

  /// Whether this was a test with control solution, not with blood.
  final bool controlSolution;

  /// The Sensor Status Annunciation bit field, or null to send none. The
  /// meter sends only the bits its features say it can detect.
  final int? sensorStatus;

  /// When the reading was taken, as the meter showed it to the person.
  DateTime get time => asLocalTime(_baseTime.add(timeOffset));
}

/// A blood glucose meter. Like a real one, it keeps its readings and only
/// sends them when the app asks through the Record Access Control Point
/// (0x2A52).
///
/// Take readings with [measure], connected or not. To fetch them, listen to
/// Glucose Measurement, Glucose Measurement Context and the Record Access
/// Control Point, then [write] a command to the control point: the meter
/// notifies the readings that match and indicates its answer.
///
/// It follows the Glucose Service on the points apps get wrong: it refuses
/// a command until notifications are on, sends the time offset only when it
/// has to, counts a second command during a transfer as an error, and wants
/// to be paired.
///
/// Its clock, [deviceTime], can be read and set through the Current Time
/// Service. As the Glucose Service asks, setting it never changes the time
/// base of the readings, only an offset in whole minutes that each reading
/// carries. Two things follow from that:
///
/// - The clock moves in whole minutes. An app that writes a time which is
///   not a whole number of minutes from the clock the meter started with
///   gets the nearest minute, and then ATT error 0x80, Data field ignored:
///   the clock is set, but not to the second.
/// - The offset is a 16-bit number, so the clock can be set at most 32,767
///   minutes, about 22 days, away from the clock the meter started with.
///   A time further away is refused with the same error and sets nothing.
class SimulatedGlucoseMeter extends SimulatedBleDevice {
  SimulatedGlucoseMeter({
    super.name = 'Simulated Glucose Meter',
    super.id,
    super.seed,
    super.batteryLevel,
    super.clock,
    this.mmolPerL = false,
    this.features = 0x0021,
    this.supportsContext = true,
    this.capacity = 500,
    int firstSequenceNumber = 0,
  }) : _nextSequenceNumber = firstSequenceNumber {
    RangeError.checkValueInInterval(
      firstSequenceNumber,
      0,
      0xFFFF,
      'firstSequenceNumber',
    );
    if (capacity < 1) {
      throw RangeError.value(capacity, 'capacity', 'Must be at least 1');
    }
  }

  /// Whether the meter sends its readings in mmol/L, rounded to 0.1, where
  /// it would otherwise send mg/dL.
  bool mmolPerL;

  /// The Glucose Feature (0x2A51) bit field: which problems the meter says
  /// it can detect. The default is low battery, and results too high or too
  /// low.
  ///
  /// As the Glucose Service asks, the meter sends a sensor status bit only
  /// for a problem named here, and zero for the others.
  int features;

  /// Whether the meter has the optional Glucose Measurement Context
  /// characteristic. Without it, a meal passed to [measure] is not sent.
  final bool supportsContext;

  /// How many readings the meter keeps. A new reading pushes out the oldest
  /// one once the meter is full.
  final int capacity;

  /// Set to false to test the "pair first" path. An unpaired meter refuses
  /// reads and writes on the Glucose Service with ATT error 0x05,
  /// Insufficient Authentication.
  bool paired = true;

  /// Set to false for a meter that only has the filters every meter must
  /// have: all records, and from a sequence number on. It answers the
  /// others (first, last, up to, range) with Operator Not Supported.
  bool supportsOptionalFilters = true;

  /// How many readings the meter sends on each [tick] while it answers a
  /// command. Null, the default, sends them all at once, inside [write].
  ///
  /// With a number here a transfer takes time, so you can test an abort, a
  /// second command during a transfer and a lost connection. Zero makes
  /// the meter fall silent, to test a timeout.
  ///
  /// It can be changed during a transfer, also from inside a listener.
  /// Zero silences the meter at once. A number set where there was none
  /// makes the meter wait for the next [tick]. Set back to null, the rest
  /// goes out on the next [tick].
  ///
  /// Either way the meter sends one reading at a time, and a listener gets
  /// each reading, and its context, before the meter goes on to the next.
  /// So an abort, another command or a lost connection from inside a
  /// listener finds the meter in the middle of the transfer.
  int? recordsPerTick;

  /// Makes the meter give up after this many readings of a transfer when
  /// more are left, and answer Procedure Not Completed.
  int? interruptAfter;

  /// Whether the meter sends the Time Offset field with every reading. By
  /// default it sends it only when the spec says it must: with the first
  /// reading of a transfer, and when the offset changes.
  bool alwaysSendTimeOffset = false;

  final _readings = <StoredGlucoseReading>[];
  int _nextSequenceNumber;

  /// The readings in the meter, oldest first.
  List<StoredGlucoseReading> get readings => List.unmodifiable(_readings);

  /// Whether the meter is in the middle of sending readings.
  bool get isTransferring => _pending != null;
  Queue<StoredGlucoseReading>? _pending;
  int _sent = 0;
  Duration? _lastSentOffset;

  // How many readings may go out before the next tick, or null for all
  // that are left.
  int? _allowance;

  // Counts the times the meter set out to send readings: once for a
  // command, and once for each tick. A step that was planned before a
  // later tick took over stops when it sees a higher number.
  int _run = 0;

  @override
  Map<int, List<int>> get measurementServices => {
        GattServices.glucose: [
          GattCharacteristicIds.glucoseMeasurement,
          if (supportsContext) GattCharacteristicIds.glucoseMeasurementContext,
          GattCharacteristicIds.glucoseFeature,
          GattCharacteristicIds.recordAccessControlPoint,
        ],
      };

  @override
  bool get hasCurrentTimeService => true;

  // A meter keeps the time the person sees as a base time plus an offset
  // in whole minutes that fits 16 bits, which is what a reading carries.
  @override
  Duration? acceptClockOffset(Duration offset) {
    final minutes = (offset.inSeconds / 60).round();
    if (minutes < -0x8000 || minutes > 0x7FFF) return null;
    return Duration(minutes: minutes);
  }

  /// Takes a reading and stores it. Nothing is sent until the app asks.
  ///
  /// [mgPerDl] is the result, a value in the normal range if you leave it
  /// out. It is sent rounded the way meters show it: to a whole mg/dL, or
  /// to 0.1 mmol/L with [mmolPerL]. Pass NaN for a reading without a
  /// result, and infinity for one too high for the meter to show.
  ///
  /// [at] is the time the meter shows when the reading is taken,
  /// [deviceTime] if you leave it out. It throws a [RangeError] for a time
  /// the Bluetooth date format can't hold, which has the years 1582 to
  /// 9999. [meal] is the meal code from the
  /// spec, such as 1 for before a meal, 2 for after a meal and 3 for
  /// fasting. [sensorStatus] is the Sensor Status Annunciation bit field;
  /// the meter sends only the bits its [features] say it can detect.
  StoredGlucoseReading measure({
    double? mgPerDl,
    DateTime? at,
    int? meal,
    bool controlSolution = false,
    int? sensorStatus,
  }) {
    // The spec does not let the sequence number roll over.
    if (_nextSequenceNumber > 0xFFFF) {
      throw StateError('$name has used up its sequence numbers');
    }
    final shown = at == null ? wallClockTime : onDeviceClock(at);
    final baseTime = shown.subtract(clockOffset);
    // The meter's clock can't show such a year, and a reading carries its
    // base time as a date.
    RangeError.checkValueInInterval(shown.year, 1582, 9999, 'at.year');
    RangeError.checkValueInInterval(baseTime.year, 1582, 9999, 'at.year');
    final reading = StoredGlucoseReading(
      sequenceNumber: _nextSequenceNumber,
      // A reading carries its time in whole seconds.
      baseTime: baseTime.subtract(Duration(
        milliseconds: baseTime.millisecond,
        microseconds: baseTime.microsecond,
      )),
      timeOffset: clockOffset,
      mgPerDl: mgPerDl ??
          drift(82, 148, phase: _nextSequenceNumber * 11.0).roundToDouble(),
      meal: meal,
      controlSolution: controlSolution,
      sensorStatus: sensorStatus,
    );
    _nextSequenceNumber++;
    _readings.add(reading);
    if (_readings.length > capacity) _readings.removeAt(0);
    return reading;
  }

  /// Removes a stored reading, like a person deleting it on the meter.
  /// Returns whether there was one with that [sequenceNumber].
  bool deleteReading(int sequenceNumber) {
    final index =
        _readings.indexWhere((r) => r.sequenceNumber == sequenceNumber);
    if (index < 0) return false;
    _readings.removeAt(index);
    return true;
  }

  void _requirePairing() {
    if (!paired) {
      throw const AttErrorResponse(0x05, 'Insufficient Authentication');
    }
  }

  @override
  List<int>? readMeasurement(int characteristic) {
    if (characteristic != GattCharacteristicIds.glucoseFeature) return null;
    _requirePairing();
    return GattEncoder.glucoseFeature(features);
  }

  @override
  Map<int, List<int>> onTick(int second) {
    if (_pending != null) {
      final pace = recordsPerTick;
      // Without a number any more, the rest goes out at once.
      _allowance =
          pace == null ? null : (_allowance ?? 0) + (pace < 0 ? 0 : pace);
      _sendNext(++_run);
    }
    return const {};
  }

  @override
  void onDisconnected() => _pending = null;

  @override
  bool writeCharacteristic(int characteristic, List<int> value) {
    if (characteristic != GattCharacteristicIds.recordAccessControlPoint) {
      return false;
    }
    _requirePairing();
    if (value.isEmpty) {
      throw const AttErrorResponse(0x0D, 'Invalid Attribute Value Length');
    }
    if (![
      GattCharacteristicIds.glucoseMeasurement,
      if (supportsContext) GattCharacteristicIds.glucoseMeasurementContext,
      GattCharacteristicIds.recordAccessControlPoint,
    ].every(isSubscribed)) {
      throw const AttErrorResponse(
        0x81,
        'Client Characteristic Configuration descriptor improperly '
        'configured',
      );
    }
    final opCode = value[0];
    if (_pending != null && opCode != _abortOperation) {
      throw const AttErrorResponse(0x80, 'Procedure already in progress');
    }
    try {
      switch (opCode) {
        case _reportStoredRecords:
          final selected = _select(value);
          if (selected.isEmpty) throw const _Refusal(_noRecordsFound);
          _pending = Queue.of(selected);
          _sent = 0;
          _lastSentOffset = null;
          _run++;
          // With a number the meter waits for a tick before it sends.
          _allowance = recordsPerTick == null ? null : 0;
          if (recordsPerTick == null) _sendNext(_run);
        case _reportNumberOfStoredRecords:
          notify(
            GattCharacteristicIds.recordAccessControlPoint,
            GattEncoder.numberOfStoredRecords(_select(value).length),
          );
        case _abortOperation:
          if (value.length < 2 || value[1] != 0x00) {
            throw const _Refusal(_invalidOperator);
          }
          if (value.length > 2) throw const _Refusal(_invalidOperand);
          _pending = null;
          _respond(opCode, _success);
        default:
          // Deleting records is optional for a meter, and this one keeps
          // its readings.
          throw const _Refusal(_opCodeNotSupported);
      }
    } on _Refusal catch (refusal) {
      _respond(opCode, refusal.responseCode);
    }
    return true;
  }

  void _respond(int requestOpCode, int responseCode) => notify(
        GattCharacteristicIds.recordAccessControlPoint,
        GattEncoder.recordAccessResponse(
          requestOpCode: requestOpCode,
          responseCode: responseCode,
        ),
      );

  /// The stored readings a command's operator and operand pick.
  List<StoredGlucoseReading> _select(List<int> command) {
    if (command.length < 2) throw const _Refusal(_invalidOperator);
    final operator = command[1];
    final operand = command.sublist(2);
    switch (operator) {
      case 0x00: // Null: a filter is needed here.
        throw const _Refusal(_invalidOperator);
      case 0x01: // All records.
        if (operand.isNotEmpty) throw const _Refusal(_invalidOperand);
        return List.of(_readings);
      case 0x05 || 0x06: // First (oldest) or last (newest) record.
        if (!supportsOptionalFilters) {
          throw const _Refusal(_operatorNotSupported);
        }
        if (operand.isNotEmpty) throw const _Refusal(_invalidOperand);
        if (_readings.isEmpty) return const [];
        return [operator == 0x05 ? _readings.first : _readings.last];
      case 0x02 || 0x03 || 0x04: // Up to, from, or within a range.
        if (operator != 0x03 && !supportsOptionalFilters) {
          throw const _Refusal(_operatorNotSupported);
        }
        if (operand.isEmpty) throw const _Refusal(_invalidOperand);
        // Filter type 1 is the sequence number. Filtering by the time the
        // person saw (type 2) is optional, and this meter leaves it out.
        if (operand[0] != 0x01) throw const _Refusal(_operandNotSupported);
        if (operand.length != (operator == 0x04 ? 5 : 3)) {
          throw const _Refusal(_invalidOperand);
        }
        final first = operand[1] | (operand[2] << 8);
        final (minimum, maximum) = switch (operator) {
          0x02 => (0, first),
          0x03 => (first, 0xFFFF),
          _ => (first, operand[3] | (operand[4] << 8)),
        };
        if (minimum > maximum) throw const _Refusal(_invalidOperand);
        return [
          for (final reading in _readings)
            if (reading.sequenceNumber >= minimum &&
                reading.sequenceNumber <= maximum)
              reading,
        ];
      default:
        throw const _Refusal(_operatorNotSupported);
    }
  }

  /// Sends the next reading of the transfer, or the answer that ends it
  /// once none is left, and plans the step after it.
  ///
  /// Each reading is a step of its own, and listeners get the reading
  /// before the next step. That keeps the meter where a real one would be
  /// when a listener acts on a reading: in the middle of the transfer.
  void _sendNext(int run) {
    final transfer = _pending;
    // The transfer may have been aborted since this step was planned, and
    // a later tick may have taken over from it.
    if (transfer == null || run != _run) return;
    if (transfer.isEmpty) {
      _pending = null;
      _respond(_reportStoredRecords, _success);
      return;
    }
    // The pace may have been changed since the last step. Zero silences
    // the meter at once, and a transfer that had no pace waits for a tick
    // once it has one.
    final pace = recordsPerTick;
    if (pace != null && (pace <= 0 || _allowance == null)) _allowance = 0;
    final allowance = _allowance;
    if (allowance != null && allowance <= 0) return;
    final limit = interruptAfter;
    if (limit != null && _sent >= limit) {
      _pending = null;
      _respond(_reportStoredRecords, _procedureNotCompleted);
      return;
    }
    _send(transfer.removeFirst());
    _sent++;
    if (allowance != null) _allowance = allowance - 1;
    afterDelivery(() => _sendNext(run));
  }

  /// The Sensor Status Annunciation bits a meter with [features] may set.
  static int _statusBitsFor(int features) {
    // The first five features have one status bit each, in the same place.
    var bits = features & 0x001F;
    if (features & 0x0020 != 0) bits |= 0x0060; // Result too high, too low.
    if (features & 0x0040 != 0) bits |= 0x0180; // Too hot, too cold.
    if (features & 0x0080 != 0) bits |= 0x0200; // Read interrupted.
    if (features & 0x0100 != 0) bits |= 0x0400; // General device fault.
    if (features & 0x0200 != 0) bits |= 0x0800; // Time fault.
    return bits;
  }

  void _send(StoredGlucoseReading reading) {
    final sendOffset =
        alwaysSendTimeOffset || reading.timeOffset != _lastSentOffset;
    _lastSentOffset = reading.timeOffset;
    final hasContext = supportsContext && reading.meal != null;
    final concentration = reading.mgPerDl;
    final status = reading.sensorStatus;
    notify(
      GattCharacteristicIds.glucoseMeasurement,
      GattEncoder.glucoseMeasurement(
        sequenceNumber: reading.sequenceNumber,
        baseTime: reading._baseTime,
        timeOffsetMinutes: sendOffset ? reading.timeOffset.inMinutes : null,
        mgPerDl: mmolPerL ? null : concentration,
        mmolPerL: mmolPerL
            ? (concentration / _mgPerDlPerMmol * 10).roundToDouble() / 10
            : null,
        type: reading.controlSolution ? 10 : 1,
        sampleLocation: reading.controlSolution ? 4 : 1,
        sensorStatus: status == null ? null : status & _statusBitsFor(features),
        hasContext: hasContext,
      ),
    );
    if (hasContext) {
      notify(
        GattCharacteristicIds.glucoseMeasurementContext,
        GattEncoder.glucoseMeasurementContext(
          sequenceNumber: reading.sequenceNumber,
          meal: reading.meal,
        ),
      );
    }
  }

  // Glucose has a molar mass of 180.156 g/mol.
  static const _mgPerDlPerMmol = 18.0156;

  // Record Access Control Point op codes.
  static const _reportStoredRecords = 0x01;
  static const _abortOperation = 0x03;
  static const _reportNumberOfStoredRecords = 0x04;

  // Record Access Control Point response code values.
  static const _success = 0x01;
  static const _opCodeNotSupported = 0x02;
  static const _invalidOperator = 0x03;
  static const _operatorNotSupported = 0x04;
  static const _invalidOperand = 0x05;
  static const _noRecordsFound = 0x06;
  static const _procedureNotCompleted = 0x08;
  static const _operandNotSupported = 0x09;
}

/// A command the meter answers with an error Response Code.
class _Refusal implements Exception {
  const _Refusal(this.responseCode);
  final int responseCode;
}
