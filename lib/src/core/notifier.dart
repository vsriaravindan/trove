import 'dart:async';

/// A tiny, Flutter-free replacement for [ValueNotifier].
///
/// The core of Trove (database, blobs, sync) is plain Dart so the quick-capture
/// CLI and headless tests do not need the Flutter engine. The UI layer wraps
/// this in a ChangeNotifier adapter, keeping the dependency one-directional.
class TroveNotifier<T> {
  TroveNotifier(this._value);

  T _value;
  final List<void Function()> _listeners = <void Function()>[];
  final StreamController<T> _stream = StreamController<T>.broadcast();
  bool _disposed = false;

  /// Convenience for widgets that prefer streams (StreamBuilder).
  Stream<T> get stream => _stream.stream;

  T get value => _value;

  set value(T next) {
    if (_disposed) {
      return;
    }
    if (identical(_value, next)) {
      return;
    }
    _value = next;
    if (!_stream.isClosed) {
      _stream.add(_value);
    }
    notifyListeners();
  }

  /// Mutate in place and notify (for maps/lists of fixed identity).
  void update(void Function(T value) mutate) {
    if (_disposed) {
      return;
    }
    mutate(_value);
    if (!_stream.isClosed) {
      _stream.add(_value);
    }
    notifyListeners();
  }

  void notifyListeners() {
    if (_disposed) {
      return;
    }
    for (final void Function() listener in List<void Function()>.of(_listeners)) {
      listener();
    }
  }

  void addListener(void Function() listener) {
    if (!_listeners.contains(listener)) {
      _listeners.add(listener);
    }
  }

  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }

  void dispose() {
    _disposed = true;
    _listeners.clear();
    if (!_stream.isClosed) {
      _stream.close();
    }
  }
}
