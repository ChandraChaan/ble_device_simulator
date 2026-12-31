// A device's clock has no time zone. It shows a date and a time, and an
// hour later it shows one hour more, on every day of the year.
//
// A local DateTime follows the daylight-saving rules of the computer the
// code runs on, so a sum done on it can be an hour off, and some hours of
// the year don't exist on it at all. The simulator therefore keeps what a
// device's clock shows as a UTC DateTime with the clock's fields, and
// makes a local DateTime of it only to hand it out.

/// What [time] shows, as a UTC [DateTime] with the same year, month, day,
/// hour, minute, second and fraction.
DateTime onDeviceClock(DateTime time) => time.isUtc
    ? time
    : DateTime.utc(
        time.year,
        time.month,
        time.day,
        time.hour,
        time.minute,
        time.second,
        time.millisecond,
        time.microsecond,
      );

/// A local [DateTime] with the fields of [clockTime], which is what an app
/// gets when it parses the device's bytes.
///
/// For an hour that the computer's time zone skips when its clocks go
/// forward, this is the hour after it. The bytes the device sends are not
/// touched by that.
DateTime asLocalTime(DateTime clockTime) => DateTime(
      clockTime.year,
      clockTime.month,
      clockTime.day,
      clockTime.hour,
      clockTime.minute,
      clockTime.second,
      clockTime.millisecond,
      clockTime.microsecond,
    );
