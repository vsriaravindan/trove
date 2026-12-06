import 'dart:math';

import 'ids.dart';

/// Hybrid Logical Clock.
///
/// Wall clock time is *not* trustworthy for ordering between devices: two
/// laptops drift, a phone that was off for a day comes back with a stale clock,
/// and NTP can jump backwards. Trove therefore orders every mutation with an
/// HLC — a (wallMillis, counter, node) triple which:
///
///  * stays close to physical time (so the UI's "3 minutes ago" is correct),
///  * is totally ordered across devices (so last-writer-wins is deterministic),
///  * is monotonic per device even if the system clock jumps backwards,
///  * advances past anything it receives, so a peer's local writes always sort
///    after everything that peer has seen.
///
/// Encoded as a 30 character sortable ASCII string:
/// `000001752513920000-00000-a1b2c3d4`
/// which sorts lexicographically exactly like the numeric triple.
class Hlc implements Comparable<Hlc> {
  const Hlc(this.wall, this.counter, this.node);

  final int wall;
  final int counter;
  final String node;

  static const int _wallDigits = 15;
  static const int _counterDigits = 5;

  /// Upper bound for acceptable remote drift: anything further in the future is
  /// clamped. Prevents one device with a broken clock from poisoning the vault
  /// ordering forever.
  static const int maxDriftMs = 60 * 60 * 1000;

  static const Hlc zero = Hlc(0, 0, '00000000');

  String encode() =>
      '${wall.toString().padLeft(_wallDigits, '0')}-'
      '${counter.toString().padLeft(_counterDigits, '0')}-'
      '$node';

  static Hlc? tryDecode(String? text) {
    if (text == null) {
      return null;
    }
    final List<String> parts = text.split('-');
    if (parts.length != 3) {
      return null;
    }
    final int? w = int.tryParse(parts[0]);
    final int? c = int.tryParse(parts[1]);
    if (w == null || c == null) {
      return null;
    }
    return Hlc(w, c, parts[2]);
  }

  static Hlc decode(String text) {
    final Hlc? h = tryDecode(text);
    if (h == null) {
      throw FormatException('bad hlc: $text');
    }
    return h;
  }

  @override
  int compareTo(Hlc other) {
    if (wall != other.wall) {
      return wall < other.wall ? -1 : 1;
    }
    if (counter != other.counter) {
      return counter < other.counter ? -1 : 1;
    }
    return node.compareTo(other.node);
  }

  bool operator >(Hlc other) => compareTo(other) > 0;
  bool operator <(Hlc other) => compareTo(other) < 0;
  bool operator >=(Hlc other) => compareTo(other) >= 0;
  bool operator <=(Hlc other) => compareTo(other) <= 0;

  DateTime get wallTime => DateTime.fromMillisecondsSinceEpoch(wall);

  @override
  String toString() => encode();

  @override
  bool operator ==(Object o) => o is Hlc && compareTo(o) == 0;

  @override
  int get hashCode => Object.hash(wall, counter, node);
}

/// Mutable clock owned by one device.
class HlcClock {
  HlcClock(this.node, {Hlc? persisted}) : _last = persisted ?? Hlc(0, 0, node);

  final String node;
  Hlc _last;
  final Random _rng = Random.secure();

  Hlc get last => _last;

  /// Next timestamp for a local write.
  ///
  /// Uses the real clock when it moved forward, otherwise bumps the logical
  /// counter. The small random jitter keeps two writes in the same millisecond
  /// ordered but is only applied inside the counter, never to wall time.
  Hlc now() {
    final int wall = DateTime.now().millisecondsSinceEpoch;
    if (wall > _last.wall) {
      _last = Hlc(wall, 0, node);
    } else {
      _last = Hlc(_last.wall, _last.counter + 1, node);
      // Guard against absurd counters after a long clock freeze.
      if (_last.counter > 90000) {
        _last = Hlc(_last.wall + 1, _rng.nextInt(8), node);
      }
    }
    return _last;
  }

  /// Fold a timestamp observed from another device into this clock.
  ///
  /// After this call every subsequent local write sorts after [remote], which
  /// is what makes the "push everything newer than cursor" delta sync
  /// transitive.
  void observe(Hlc remote) {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final int remoteWall = remote.wall > nowMs + Hlc.maxDriftMs ? nowMs + Hlc.maxDriftMs : remote.wall;
    final int maxWall = max(_last.wall, remoteWall);
    final int counter;
    if (maxWall == _last.wall && maxWall == remoteWall) {
      counter = max(_last.counter, remote.counter) + 1;
    } else if (maxWall == _last.wall) {
      counter = _last.counter + 1;
    } else {
      counter = remote.counter + 1;
    }
    _last = Hlc(maxWall, counter, node);
  }

  /// Restore a clock value persisted from a previous run.
  void restore(Hlc persisted) {
    if (persisted > _last) {
      _last = persisted;
    }
  }
}

/// Node tag for HLCs: 8 lowercase hex chars derived from the device id.
String hlcNodeFor(String deviceId) {
  final String cleaned = deviceId.replaceAll('-', '');
  if (cleaned.length >= 8) {
    return cleaned.substring(0, 8).toLowerCase();
  }
  return toHex(randomBytes(4));
}
