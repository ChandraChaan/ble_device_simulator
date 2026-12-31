import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'encoder.dart';
import 'uuids.dart';
import 'wall_clock.dart';

/// The answer of a device that refuses a read or a write: an Attribute
/// Protocol (ATT) error response.
class AttErrorResponse implements Exception {
  const AttErrorResponse(this.code, this.message);

  /// The ATT error code, such as 0x05 for Insufficient Authentication.
  final int code;

  /// The name of the error, for logs.
  final String message;

  @override
  String toString() => 'AttErrorResponse('
      '0x${code.toRadixString(16).toUpperCase().padLeft(2, '0')}: $message)';
}

/// A simulated Bluetooth LE peripheral.
///
/// It offers services and characteristics like a real device: values you can
/// [read] and [write], [notifications] you can listen to, and a connection
/// you can [connect] and [disconnect]. Readings change over simulated time,
/// which moves one second each time you call [tick], or on a timer after
/// [start].
///
/// The same [seed] always produces the same readings, so tests are
/// repeatable.
abstract class SimulatedBleDevice {
  SimulatedBleDevice({
    required this.name,
    String? id,
    this.manufacturer = 'Simulated Devices',
    this.model = 'SIM-1',
    this.firmware = '1.0.0',
    int seed = 1,
    int batteryLevel = 100,
    DateTime Function()? clock,
  })  : id = id ?? 'SIM:${name.hashCode.toRadixString(16).toUpperCase()}',
        _random = math.Random(seed),
        _batteryLevel = batteryLevel,
        _clock = clock ?? DateTime.now,
        _startedAt = (clock ?? DateTime.now)();

  final String name;
  final String id;
  final String manufacturer;
  final String model;
  final String firmware;
  final math.Random _random;

  /// Seconds of simulated time since the device was created.
  int get elapsedSeconds => _elapsed;
  int _elapsed = 0;

  /// Services and the characteristics each one contains, by 16-bit UUID.
  Map<int, List<int>> get services => {
        GattServices.deviceInformation: const [
          GattCharacteristicIds.manufacturerName,
          GattCharacteristicIds.modelNumber,
          GattCharacteristicIds.firmwareRevision,
        ],
        GattServices.battery: const [GattCharacteristicIds.batteryLevel],
        if (hasCurrentTimeService)
          GattServices.currentTime: const [GattCharacteristicIds.currentTime],
        ...measurementServices,
      };

  /// The device-specific services, such as Heart Rate.
  @protected
  Map<int, List<int>> get measurementServices;

  bool get isConnected => _connected;
  var _connected = false;
  final _connection = StreamController<bool>.broadcast(sync: true);

  /// Emits true on connect and false on disconnect.
  Stream<bool> get connectionState => _connection.stream;

  // Counts the connections, so that a value on its way to listeners can
  // tell whether the connection it was sent on is still the current one.
  var _session = 0;

  /// Connects. Throws a [StateError] after [dispose].
  void connect() {
    if (_disposal != null) throw StateError('$name was disposed');
    if (_connected) return;
    _whole(() {
      _connected = true;
      _session++;
      _outbox.add(() => _connection.add(true));
    });
  }

  /// Disconnects, like a device going out of range. Notifications stop until
  /// you [connect] again.
  void disconnect() {
    if (!_connected) return;
    _whole(() {
      _connected = false;
      onDisconnected();
      _outbox.add(() => _connection.add(false));
    });
  }

  // What is on its way to listeners, in the order the device sent it:
  // values, connection changes, and the steps of a device that sends a
  // series of values.
  final _outbox = Queue<void Function()>();
  var _busy = false;

  /// Runs [action], and then hands listeners what the device sent in it.
  ///
  /// The device finishes what it is doing before any listener hears of it,
  /// so a listener never finds the device halfway through an answer. A
  /// listener may call back into the device, for example to write the next
  /// command when an answer arrives, or to connect again when the
  /// connection drops. What the device sends then waits in the outbox and
  /// goes out once that listener returns, in the order it was sent.
  T _whole<T>(T Function() action) {
    if (_busy) return action();
    _busy = true;
    try {
      return action();
    } finally {
      try {
        while (_outbox.isNotEmpty) {
          _outbox.removeFirst()();
        }
      } finally {
        _outbox.clear();
        _busy = false;
      }
    }
  }

  /// Runs [step] once everything the device has sent so far has reached
  /// its listeners. For a device that sends a series of values, and has to
  /// see what a listener did on getting one of them, such as stopping the
  /// series, before it sends the next.
  ///
  /// The step is dropped if the connection ends before its turn.
  @protected
  void afterDelivery(void Function() step) {
    if (!_connected) return;
    final session = _session;
    _whole(() {
      _outbox.add(() {
        if (_connected && session == _session) step();
      });
    });
  }

  /// Called when the connection ends, for devices that have something under
  /// way to drop.
  @protected
  void onDisconnected() {}

  int get batteryLevel => _batteryLevel;
  int _batteryLevel;

  /// Changes the battery level and notifies listeners of Battery Level
  /// (0x2A19), for testing low-battery handling.
  set batteryLevel(int percent) {
    _batteryLevel = percent.clamp(0, 100);
    _emit(
      GattCharacteristicIds.batteryLevel,
      GattEncoder.batteryLevel(_batteryLevel),
    );
  }

  /// Reads a characteristic's current value.
  ///
  /// Throws a [StateError] if the device isn't connected, and an
  /// [ArgumentError] if it has no readable characteristic with that UUID.
  List<int> read(int characteristic) {
    if (!_connected) throw StateError('$name is not connected');
    return switch (characteristic) {
      GattCharacteristicIds.manufacturerName =>
        GattEncoder.string(manufacturer),
      GattCharacteristicIds.modelNumber => GattEncoder.string(model),
      GattCharacteristicIds.firmwareRevision => GattEncoder.string(firmware),
      GattCharacteristicIds.batteryLevel =>
        GattEncoder.batteryLevel(_batteryLevel),
      GattCharacteristicIds.currentTime when hasCurrentTimeService =>
        GattEncoder.currentTime(wallClockTime, adjustReason: _adjustReason),
      _ => readMeasurement(characteristic) ??
          (throw ArgumentError.value(
            characteristic,
            'characteristic',
            '$name has no readable characteristic with this UUID',
          )),
    };
  }

  /// Device-specific readable values, or null if [characteristic] isn't one.
  @protected
  List<int>? readMeasurement(int characteristic) => null;

  /// Writes [value] to a characteristic, like a write with response. The
  /// device deals with it before this returns, so anything it sends in
  /// answer has already arrived on [notifications] by then.
  ///
  /// The one exception is a write from inside a listener of this device,
  /// for example the next command written when an answer arrives. The
  /// device takes that write at once, and what it sends in answer arrives
  /// after the listener returns.
  ///
  /// Throws a [StateError] if the device isn't connected, an
  /// [ArgumentError] if it has no writable characteristic with that UUID,
  /// and an [AttErrorResponse] if the device refuses the write.
  void write(int characteristic, List<int> value) {
    if (!_connected) throw StateError('$name is not connected');
    final bytes = List<int>.unmodifiable(value);
    _whole(() {
      if (characteristic == GattCharacteristicIds.currentTime &&
          hasCurrentTimeService) {
        _writeCurrentTime(bytes);
      } else if (!writeCharacteristic(characteristic, bytes)) {
        throw ArgumentError.value(
          characteristic,
          'characteristic',
          '$name has no writable characteristic with this UUID',
        );
      }
    });
  }

  /// Deals with a write to a device-specific characteristic. Returns false
  /// if [characteristic] isn't one this device lets an app write.
  @protected
  bool writeCharacteristic(int characteristic, List<int> value) => false;

  /// Whether the device has a clock that an app can read and set through
  /// the Current Time Service (0x1805).
  @protected
  bool get hasCurrentTimeService => false;

  final DateTime Function() _clock;

  // What `clock` gave when the device was created, and what the device's
  // clock showed then.
  final DateTime _startedAt;
  late final DateTime _startedShowing = onDeviceClock(_startedAt);
  Duration _clockOffset = Duration.zero;
  int _adjustReason = 0;

  /// Set to false for a device that shows its clock but doesn't let an app
  /// set it. A write to Current Time (0x2A2B) is then refused with ATT
  /// error 0x03, Write Not Permitted.
  bool clockWritable = true;

  /// Set to true for a device that sets its clock to the minute only.
  ///
  /// When an app writes a time with seconds or fractions of a second, the
  /// device sets its clock without them and then answers with ATT error
  /// 0x80, Data field ignored, as the Current Time Service asks. The write
  /// did work, so this tests an app that takes every error for a failure.
  bool clockIgnoresSeconds = false;

  /// The date and time on the device's own clock, as a local [DateTime]
  /// that shows what the clock shows. A device's clock has no time zone.
  ///
  /// The clock starts on the date and time that `clock` shows when the
  /// device is created: the `clock` given to the constructor, or the real
  /// time without one. From then on it runs by itself, by the time that
  /// passes on `clock`. An hour later it shows one hour more, also on a
  /// night when this computer's clocks change, so after such a night it is
  /// an hour away from the computer's time, as a real device's clock is.
  ///
  /// It is set by an app that writes Current Time (0x2A2B), or here, like a
  /// person setting the clock on the device. A device that has the Current
  /// Time Service notifies Current Time when its clock is set, with the
  /// reason: set by hand when set here, and the reason the app wrote when
  /// set by an app.
  ///
  /// Setting it throws an [ArgumentError] for a time the device can't
  /// keep: a year the Bluetooth date format doesn't have, which is one
  /// before 1582 or after 9999, or for a glucose meter a time too far from
  /// the clock it started with.
  DateTime get deviceTime => asLocalTime(wallClockTime);

  set deviceTime(DateTime time) {
    if (_setClock(onDeviceClock(time), adjustReason: 0x01) == null) {
      throw ArgumentError.value(
        time,
        'deviceTime',
        '$name cannot keep this time on its clock',
      );
    }
  }

  /// What the device's clock shows now, as a UTC [DateTime] with the
  /// clock's fields. Use it for sums and for the values the device sends:
  /// unlike [deviceTime], it is not bent by the daylight-saving rules of
  /// the computer the code runs on.
  @protected
  DateTime get wallClockTime => _startingClock().add(_clockOffset);

  // What the clock the device started with shows now: what it showed when
  // the device was created, and the time that has passed since. The time
  // that has passed is real time, which no clock change on this computer
  // bends.
  DateTime _startingClock() =>
      _startedShowing.add(_clock().difference(_startedAt));

  /// How far [deviceTime] is from the time the device started with.
  @protected
  Duration get clockOffset => _clockOffset;

  /// The clock offset the device keeps when it is asked for [offset]. A
  /// device can keep it in coarser steps, or return null for an offset too
  /// large for it to keep.
  @protected
  Duration? acceptClockOffset(Duration offset) => offset;

  /// Sets the clock to show [time], a UTC [DateTime] with the clock's
  /// fields. Returns whether the device keeps exactly that time, or null,
  /// with the clock left alone, if it can't keep that time at all.
  bool? _setClock(DateTime time, {required int adjustReason}) {
    final starting = _startingClock();
    final asked = time.difference(starting);
    final kept = acceptClockOffset(asked);
    if (kept == null) return null;
    // The date format has the years 1582 to 9999, and so has the clock.
    final year = starting.add(kept).year;
    if (year < 1582 || year > 9999) return null;
    _clockOffset = kept;
    _adjustReason = adjustReason;
    if (hasCurrentTimeService) {
      _emit(
        GattCharacteristicIds.currentTime,
        GattEncoder.currentTime(wallClockTime, adjustReason: adjustReason),
      );
    }
    return kept == asked;
  }

  void _writeCurrentTime(List<int> value) {
    if (!clockWritable) {
      throw const AttErrorResponse(0x03, 'Write Not Permitted');
    }
    if (value.length != 10) {
      throw const AttErrorResponse(0x0D, 'Invalid Attribute Value Length');
    }
    final year = value[0] | (value[1] << 8);
    final [month, day, hours, minutes, seconds] = value.sublist(2, 7);
    final dayOfWeek = value[7];
    final fractions = value[8];
    // In UTC every hour of every day exists, as on a device's clock.
    final wholeSeconds =
        DateTime.utc(year, month, day, hours, minutes, seconds);
    // A date that is unknown (zero), outside the years the format allows,
    // or not a real one can't set a clock.
    if (year < 1582 ||
        year > 9999 ||
        wholeSeconds.month != month ||
        wholeSeconds.day != day ||
        wholeSeconds.hour != hours ||
        wholeSeconds.minute != minutes ||
        wholeSeconds.second != seconds) {
      throw const AttErrorResponse(0x80, 'Data field ignored');
    }
    final time = clockIgnoresSeconds
        ? DateTime.utc(year, month, day, hours, minutes)
        : wholeSeconds.add(
            Duration(milliseconds: (fractions * 1000 / 256).round()),
          );
    // Only the four reasons the format names are kept.
    final keptExactly = _setClock(time, adjustReason: value[9] & 0x0F);
    final droppedSeconds =
        clockIgnoresSeconds && (seconds != 0 || fractions != 0);
    // The device works the weekday out from the date, so it has no use for
    // one that says something else. Zero means the app doesn't know it.
    final droppedWeekday = dayOfWeek != 0 && dayOfWeek != wholeSeconds.weekday;
    // The error tells the app that the device did not use all of the value,
    // or, for a time the device can't keep, any of it.
    if (keptExactly != true || droppedSeconds || droppedWeekday) {
      throw const AttErrorResponse(0x80, 'Data field ignored');
    }
  }

  final _streams = <int, StreamController<List<int>>>{};

  /// Values the device sends for [characteristic], while connected. Both
  /// notifications and indications arrive here. Listening is how an app
  /// turns them on: the device sends a value only while something listens.
  Stream<List<int>> notifications(int characteristic) =>
      _streams.putIfAbsent(characteristic, () {
        final controller = StreamController<List<int>>.broadcast(sync: true);
        // A device that was disposed of has nothing more to send.
        if (_disposal != null) unawaited(controller.close());
        return controller;
      }).stream;

  void _emit(int characteristic, List<int> value) {
    if (!_connected) return;
    final stream = _streams[characteristic];
    // A device sends nothing while notifications are off.
    if (stream == null || !stream.hasListener) return;
    final session = _session;
    final bytes = List<int>.unmodifiable(value);
    _whole(() {
      _outbox.add(() {
        // The connection may have ended while this waited its turn.
        if (_connected && session == _session) stream.add(bytes);
      });
    });
  }

  /// Whether something listens to [notifications] of [characteristic], the
  /// way an app turns notifications or indications on.
  @protected
  bool isSubscribed(int characteristic) =>
      _streams[characteristic]?.hasListener ?? false;

  /// Sends a value on [characteristic] if the device is connected. For
  /// measurements a device sends on demand, like a blood pressure reading.
  @protected
  void notify(int characteristic, List<int> value) =>
      _emit(characteristic, value);

  /// Moves simulated time forward by one second and sends that second's
  /// notifications.
  void tick() {
    _whole(() {
      _elapsed++;
      onTick(_elapsed).forEach(_emit);
    });
  }

  /// The notifications to send at [second], by characteristic.
  @protected
  Map<int, List<int>> onTick(int second);

  Timer? _timer;

  /// Calls [tick] every [interval] until [stop]. A shorter interval runs
  /// simulated time faster than real time. Throws a [StateError] after
  /// [dispose].
  void start({Duration interval = const Duration(seconds: 1)}) {
    if (_disposal != null) throw StateError('$name was disposed');
    _timer?.cancel();
    _timer = Timer.periodic(interval, (_) => tick());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  Completer<void>? _disposal;

  /// Stops the timer, ends the connection and closes every stream. The
  /// device sends nothing after this, what was still on its way is
  /// dropped, and the device can't be connected or started again.
  ///
  /// It can be called from inside a listener. The value that listener was
  /// handed still goes to the others listening for it, and nothing after
  /// it. [connectionState] gets no last event, it just closes.
  ///
  /// The future completes when the streams are closed. It does not wait
  /// for every listener to have heard of it, so a paused listener can't
  /// hold it up.
  Future<void> dispose() {
    stop();
    final earlier = _disposal;
    if (earlier != null) return earlier.future;
    final disposal = _disposal = Completer<void>();
    if (_connected) {
      _connected = false;
      onDisconnected();
    }
    _whole(() {
      _outbox
        ..clear()
        // A stream can't be closed from inside one of its own listeners,
        // so this waits until the listener that called dispose returns.
        ..add(() {
          try {
            // A copy: a listener may ask for another stream on hearing
            // that this one is closed.
            for (final controller in [_connection, ..._streams.values]) {
              controller.close().ignore();
            }
          } finally {
            disposal.complete();
          }
        });
    });
    return disposal.future;
  }

  /// A value that drifts smoothly between [min] and [max] over [period]
  /// seconds, with a little noise, like a real reading.
  @protected
  double drift(double min, double max, {double period = 60, double phase = 0}) {
    final position =
        (math.sin((_elapsed + phase) * 2 * math.pi / period) + 1) / 2;
    final noise = (_random.nextDouble() - 0.5) * 0.06;
    return min + (max - min) * (position + noise).clamp(0.0, 1.0);
  }
}
