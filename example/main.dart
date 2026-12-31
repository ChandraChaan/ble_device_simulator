import 'package:ble_device_simulator/ble_device_simulator.dart';

/// Connects to a simulated heart-rate strap and prints its notifications,
/// then fetches the stored readings of a simulated glucose meter.
void main() {
  final strap = SimulatedHeartRateMonitor(minBpm: 60, maxBpm: 90)..connect();

  strap
      .notifications(GattCharacteristicIds.heartRateMeasurement)
      .listen((bytes) {
    // These are the same bytes a real strap sends. Pass them to your parser,
    // for example GattParser.parse from package:ble_gatt_parser.
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
    print('t=${strap.elapsedSeconds}s  0x2A37  $hex');
  });

  // Advance simulated time by five seconds, synchronously.
  for (var i = 0; i < 5; i++) {
    strap.tick();
  }

  strap.skinContact = false;
  strap.tick();
  print('Strap slipped: the flags byte now reports no skin contact.');

  strap.disconnect();

  // A glucose meter is different: it stores its readings and sends them
  // only when the app asks.
  final meter = SimulatedGlucoseMeter()
    ..connect()
    ..measure(mgPerDl: 94, meal: 3) // fasting
    ..measure(mgPerDl: 156, meal: 2); // after a meal

  // The app listens to the readings, their contexts and the meter's answer.
  for (final uuid in [
    GattCharacteristicIds.glucoseMeasurement,
    GattCharacteristicIds.glucoseMeasurementContext,
    GattCharacteristicIds.recordAccessControlPoint,
  ]) {
    meter.notifications(uuid).listen((bytes) {
      final hex =
          bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
      print('0x${uuid.toRadixString(16).toUpperCase()}  $hex');
    });
  }

  // Then it writes "report stored records, all records" to the Record
  // Access Control Point. With package:ble_gatt_parser this command is
  // RecordAccessControlPoint.reportStoredRecords().
  meter.write(GattCharacteristicIds.recordAccessControlPoint, [0x01, 0x01]);
  meter.disconnect();
}
