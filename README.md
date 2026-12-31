# ble_device_simulator

[![pub package](https://img.shields.io/pub/v/ble_device_simulator.svg)](https://pub.dev/packages/ble_device_simulator)
[![pub points](https://img.shields.io/pub/points/ble_device_simulator)](https://pub.dev/packages/ble_device_simulator/score)
[![likes](https://img.shields.io/pub/likes/ble_device_simulator)](https://pub.dev/packages/ble_device_simulator/score)
[![CI](https://github.com/ChandraChaan/ble_device_simulator/actions/workflows/ci.yml/badge.svg)](https://github.com/ChandraChaan/ble_device_simulator/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-green.svg)](LICENSE)

**Build and test Bluetooth LE health and fitness apps without hardware.**

Simulated heart-rate straps, blood pressure cuffs, glucose meters, thermometers, pulse oximeters, power meters, foot pods and scales that send the exact bytes real devices send, following the Bluetooth SIG specs.

- **Write tests for BLE code**: in CI, on every developer's laptop, with no device in a drawer somewhere
- **Reproduce edge cases on demand**: a slipped strap, a fever, low oxygen, a flat battery, a dropped connection, an unpaired glucose meter, a wrong clock
- **Deterministic**: the same seed always gives the same readings, and simulated time only moves when you say so
- **Real bytes**: every notification is checked in this package's tests by parsing it with [ble_gatt_parser](https://pub.dev/packages/ble_gatt_parser)
- **Pure Dart**: works in Flutter widget tests, plain Dart tests and on the web

```dart
final strap = SimulatedHeartRateMonitor()..connect();

strap.notifications(GattCharacteristicIds.heartRateMeasurement).listen((bytes) {
  print(GattParser.parse('2a37', bytes)); // HeartRateMeasurement(bpm: 74, ...)
});

strap.tick();               // one second of simulated time
strap.skinContact = false;  // the strap slips off
strap.batteryLevel = 5;     // battery warning
strap.disconnect();         // out of range
```

## Install

```bash
dart pub add dev:ble_device_simulator
```

Add it as a regular dependency instead if you also want simulated devices in a demo or debug build.

## Devices

| Class | Service | Sends | Edge cases |
|---|---|---|---|
| `SimulatedHeartRateMonitor` | Heart Rate (0x180D) | bpm and RR-intervals every second | `skinContact = false`, custom bpm range |
| `SimulatedBloodPressureMonitor` | Blood Pressure (0x1810) | A reading when you call `measure()` | Custom systolic and diastolic ranges, custom `features` (0x2A49) |
| `SimulatedThermometer` | Health Thermometer (0x1809) | Ear temperature every second | `fever = true` |
| `SimulatedPulseOximeter` | Pulse Oximeter (0x1822) | SpO2, pulse and perfusion index | `lowOxygen = true` |
| `SimulatedPowerMeter` | Cycling Power (0x1818) | Watts and crank revolutions, for cadence | Custom power and rpm ranges |
| `SimulatedRunningPod` | Running Speed and Cadence (0x1814) | Speed, cadence and distance | Custom speed range |
| `SimulatedWeightScale` | Weight Scale (0x181D) | A measurement when you call `weigh()` | Optional BMI and height |
| `SimulatedGlucoseMeter` | Glucose (0x1808) | Its stored readings, when the app asks | Not paired, slow or broken transfers, a full memory, a changed clock |

Every device also has Device Information (manufacturer, model, firmware) and Battery (0x180F), with `read()`, `write()`, `connect()`, `disconnect()`, `connectionState`, `batteryLevel` and `services`.

## A glucose meter's history

A glucose meter doesn't stream. It stores its readings and sends them only when the app asks through the Record Access Control Point (0x2A52). `SimulatedGlucoseMeter` works the same way:

```dart
final meter = SimulatedGlucoseMeter()
  ..connect()
  ..measure(mgPerDl: 94, meal: 3) // fasting
  ..measure(mgPerDl: 156, meal: 2); // after a meal

// What an app does: listen to the three characteristics, then write a
// command. GlucoseRecordCollector is from ble_gatt_parser.
final collector = GlucoseRecordCollector();
for (final uuid in [
  GattCharacteristicIds.glucoseMeasurement,
  GattCharacteristicIds.glucoseMeasurementContext,
  GattCharacteristicIds.recordAccessControlPoint,
]) {
  meter.notifications(uuid).listen((bytes) => collector.add(uuid, bytes));
}
meter.write(
  GattCharacteristicIds.recordAccessControlPoint,
  RecordAccessControlPoint.reportStoredRecords(),
);

print(collector.state); // GlucoseTransferState.complete
print(collector.records.map((r) => r.measurement.mgPerDl)); // 94, 156
```

It keeps the rules of the Glucose Service that apps tend to get wrong, so your tests can catch those mistakes:

| To test | Do this |
|---|---|
| The app asks before the meter is paired | `meter.paired = false`: reads and writes on the Glucose Service fail with error 0x05 |
| The app forgets to turn notifications on | Write a command without listening first: error 0x81 |
| A long transfer, an abort, a second command | `meter.recordsPerTick = 2`, then `tick()` |
| An app that stops when it has what it wants | Write the abort from inside the listener of Glucose Measurement: the meter stops there |
| A meter that falls silent, for your timeout | `meter.recordsPerTick = 0` during a transfer, also from inside a listener |
| A meter that gives up halfway | `meter.interruptAfter = 3`: it answers Procedure Not Completed |
| A connection lost during a transfer | `recordsPerTick`, then `disconnect()` |
| Only the new readings | Write a command with `RecordFilter.after(last)`: the meter filters |
| A meter with only the filters every meter must have | `meter.supportsOptionalFilters = false` |
| A meter without the context characteristic | `SimulatedGlucoseMeter(supportsContext: false)` |
| A meter that reports mmol/L | `SimulatedGlucoseMeter(mmolPerL: true)` |
| A control solution test, a result too high | `measure(controlSolution: true)`, `measure(mgPerDl: double.infinity, sensorStatus: 0x0020)` |
| A problem the meter reports | `measure(sensorStatus: ...)`: the meter sends only the bits its `features` name |
| A full memory | `SimulatedGlucoseMeter(capacity: 100)`: the oldest readings go |
| A clock the person changed | `meter.deviceTime = ...`: later readings carry a time offset |

A device that refuses a read or a write throws `AttErrorResponse`, with the same error code a real device answers with.

A listener may write the next command, or connect again, from inside its callback, the way an app asks for the readings as soon as the count arrives. What the device sends in answer arrives after that callback returns, in order.

The meter sends one reading at a time, with its context right behind it. So a listener that aborts, writes another command or loses the connection on getting a reading finds the meter where a real one would be: in the middle of the transfer.

## Clocks

The blood pressure monitor, the scale and the glucose meter stamp their readings with their own clock, `deviceTime`, and have the Current Time Service (0x1805) so that an app can read the clock and set it:

```dart
final cuff = SimulatedBloodPressureMonitor(clock: () => DateTime(2026, 1, 1, 8))
  ..connect();
cuff.deviceTime = DateTime(2020, 1, 1); // the clock is wrong, as after a battery change

// The app sets it. CurrentTime is from ble_gatt_parser.
cuff.write(
  GattCharacteristicIds.currentTime,
  CurrentTime.encode(DateTime(2026, 1, 1, 8)),
);
cuff.measure(); // stamped 2026-01-01 08:00
```

Without `clock:` the device starts on the real time. Set `clockWritable = false` for a device that doesn't let an app set its clock, and `clockIgnoresSeconds = true` for one that sets it but answers "data field ignored".

Good to know:

- **A device's clock has no time zone, and it runs on by itself.** It starts on the date and time `clock:` shows when the device is created, and from then on it follows the time that passes. An hour later it shows one hour more, also on a night when your computer's clocks change, so after such a night the device is an hour away from your computer, as a real device is until an app sets it. `deviceTime` is a local `DateTime` that shows what the clock shows.
- **A test that crosses such a night** gives the same result on every computer if it moves the time of its `clock:` with `add(...)`, or uses UTC times. Two local times written out by hand are not the same number of hours apart in every time zone.
- **Error 0x80, Data field ignored, does not mean the clock was left alone.** A device answers it when it set its clock but did not use every part of the value: the seconds with `clockIgnoresSeconds`, or a weekday that does not match the date. Read the clock back to see what it is now.
- **The glucose meter's clock moves in whole minutes.** The Glucose Service keeps each reading's time as a base time plus an offset in minutes, so a time that is not a whole number of minutes from the clock the meter started with is set to the nearest minute and answered with 0x80. The clock can be set at most 32,767 minutes, about 22 days, away from the clock it started with. Further away is refused with 0x80 and sets nothing.

## Testing a Flutter app

Put a small interface between your app and your BLE plugin, and use the simulator in tests:

```dart
abstract class HeartRateSource {
  Stream<List<int>> get measurements;
}

/// In the app: flutter_blue_plus, flutter_reactive_ble or your own plugin.
class BluetoothHeartRateSource implements HeartRateSource {
  BluetoothHeartRateSource(this.characteristic);
  final BluetoothCharacteristic characteristic;

  @override
  Stream<List<int>> get measurements => characteristic.onValueReceived;
}

/// In tests and demos.
class SimulatedHeartRateSource implements HeartRateSource {
  SimulatedHeartRateSource(this.device);
  final SimulatedHeartRateMonitor device;

  @override
  Stream<List<int>> get measurements =>
      device.notifications(GattCharacteristicIds.heartRateMeasurement);
}
```

```dart
testWidgets('shows a warning when the strap slips', (tester) async {
  final strap = SimulatedHeartRateMonitor()..connect();
  await tester.pumpWidget(HeartRateScreen(source: SimulatedHeartRateSource(strap)));

  strap.tick();
  await tester.pump();
  expect(find.textContaining('bpm'), findsOneWidget);

  strap.skinContact = false;
  strap.tick();
  await tester.pump();
  expect(find.text('Check your strap'), findsOneWidget);
});
```

## Time

Simulated time only moves when you call `tick()`, which advances one second and sends that second's notifications synchronously. That keeps tests fast and predictable. For demos, `start(interval: ...)` ticks on a timer: a shorter interval runs simulated time faster. Call `stop()` or `dispose()` when you're done. `dispose()` also ends the connection and closes the streams, and it can be called from inside a listener. After it the device sends nothing more, and it can't be connected or started again.

## Encoders

The devices are built on `GattEncoder`, which you can also use directly to build any measurement by hand:

```dart
final bytes = GattEncoder.bloodPressure(
  systolic: 142,
  diastolic: 91,
  pulseRate: 88,
  timestamp: DateTime(2026, 1, 1, 8),
);
```

It covers heart rate, blood pressure, blood pressure feature, temperature, pulse oximetry, weight, glucose measurements with their context, glucose feature, Record Access Control Point answers, current time, cycling speed and cadence, cycling power, running speed and cadence, battery level and strings, plus the IEEE 11073 SFLOAT and FLOAT number formats.

## About the author

Built by [Chandra ObulaReddy](https://chandrachaan.com), a Flutter architect who has shipped Bluetooth LE and wearable integrations for safety, healthcare and fitness products. See also [ble_gatt_parser](https://pub.dev/packages/ble_gatt_parser), which parses the bytes these devices send.
