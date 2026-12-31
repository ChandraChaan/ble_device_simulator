## 0.2.0

- Adds `SimulatedGlucoseMeter`. Like a real glucose meter it stores its readings and sends them only when the app asks through the Record Access Control Point, and it keeps the Glucose Service's rules on pairing, notifications, time offsets, filters, aborting and errors.
- Devices can be written to: `write()` on every device, and `AttErrorResponse` when a device refuses a read or a write.
- The blood pressure monitor, the scale and the glucose meter have a clock, `deviceTime`, that an app can read and set through the Current Time Service (0x1805). They stamp their readings with it. The clock has no time zone and runs on by itself, like a real device's. Pass `clock:` to get a fixed time in tests.
- `SimulatedBloodPressureMonitor` has the Blood Pressure Feature characteristic (0x2A49), which the Blood Pressure Service asks of every monitor. Set what the cuff claims with `features`, and build the value with `GattEncoder.bloodPressureFeature`. Its Blood Pressure service now lists two characteristics.
- `GattEncoder` adds glucose measurement, glucose measurement context, glucose feature, Record Access Control Point answers and current time. `sfloat` and `float` send NaN and infinity as the IEEE 11073 special values.
- A listener can write to a device from inside its callback, for example the next command when an answer arrives. What the device sends in answer arrives in order, after the callback returns.
- **Changed**: `SimulatedBloodPressureMonitor` and `SimulatedWeightScale` now list the Current Time Service in `services`, and stamp their readings with `deviceTime`.
- **Changed**: `dispose()` also ends the connection. Afterwards `isConnected` is false, the device sends nothing more, and `connect()` and `start()` throw a `StateError`. Its future completes when the streams are closed, and no longer waits for every listener, so a paused listener can't hold it up.
- **Fixed**: `connect()` or `disconnect()` called from inside a `connectionState` listener, as an app does to connect again, no longer throws.
- **Fixed**: `dispose()` called from inside a listener failed and left some streams open. It now closes them all once that listener returns.
- **Fixed**: `GattEncoder.sfloat` and `float` send a number too large for its decimals with fewer, and one too large for the format as infinity. Before, such a number came out as wrong bytes.
- **Fixed**: `GattEncoder.dateTime`, and every value with a time stamp, throws a `RangeError` for a year the Bluetooth date format can't hold, which has the years 1582 to 9999. Before, such a year was sent as it was, and a year above 65,535 as another year.

## 0.1.1

- Shortens the package description to the length pub.dev recommends.

## 0.1.0

- First release: simulated heart-rate monitor, blood pressure monitor, thermometer, pulse oximeter, power meter, running pod and weight scale.
- `GattEncoder` for building spec-correct characteristic values by hand.
