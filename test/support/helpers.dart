import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// Waits until [condition] is true, but not longer than [limit].
Future<void> waitUntil(bool Function() condition,
    [Duration limit = const Duration(seconds: 2)]) async {
  final watch = Stopwatch()..start();
  while (!condition() && watch.elapsed < limit) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// The number of files and sockets this process has open.
int openDescriptors() {
  var open = 0;
  for (var i = 0; i < 1024; i++) {
    final type = FileSystemEntity.typeSync('/dev/fd/$i', followLinks: false);
    if (type != FileSystemEntityType.notFound) open++;
  }
  return open;
}

/// Closes [socket] with a reset, like a printer that loses its power.
void reset(Socket socket) {
  // SO_LINGER with { l_onoff: 1, l_linger: 0 }
  final option = Platform.isMacOS ? 0x80 : 13;
  final value = Uint8List.fromList([1, 0, 0, 0, 0, 0, 0, 0]);
  try {
    socket.setRawOption(
        RawSocketOption(RawSocketOption.levelSocket, option, value));
  } catch (_) {
    // Already closed
  }
  socket.destroy();
}

/// A connection that fails with [error], which a real one inside of one computer
/// never does.
class FailingSocket extends StreamView<Uint8List> implements Socket {
  FailingSocket(OSError error, Duration after)
      : super(Stream.fromFuture(Future.delayed(
            after, () => throw SocketException('', osError: error))));

  @override
  final done = Completer<void>().future;

  @override
  void add(List<int> data) {}

  @override
  Future<void> close() async {}

  @override
  void destroy() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
