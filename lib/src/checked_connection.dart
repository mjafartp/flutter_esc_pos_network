import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'enums.dart';

/// How long a slow printer needs. It starts within a second and then prints
/// about 2 KB per second. Only tests change this.
Duration Function(int bytes) printingTime =
    (bytes) => Duration(milliseconds: 1000 + bytes ~/ 2);

/// Whether the other side has cut off the connection.
bool isReset(Object error) {
  // Dart does not put the error into a SocketException when the printer cuts
  // off the connection right after it was opened
  final cause = error is SocketException ? error.osError : error;
  return cause is OSError &&
      const [
        54, // Connection reset by peer: macOS, iOS
        104, // Linux, Android
        10054, // Windows
        32, // Broken pipe, when something is sent after that
      ].contains(cause.errorCode);
}

/// What the connections for one ticket have found out about the printer.
class PrinterHabits {
  /// It has answered a question about its status. From then on only answers
  /// count.
  bool answers = false;

  /// It ends every connection with a reset.
  bool endsWithReset = false;
}

enum _End { closed, reset, failed }

/// A connection that finds out whether the printer can print, and whether it
/// has taken the whole ticket.
///
/// Printers show it in one of three ways:
/// * They answer questions about their status.
/// * They answer them on a port of its own, like many cheap Ethernet printers.
/// * They say nothing, like many cheap printers with Wi-Fi. They do not go on
///   with a connection while they cannot print, and end it after they have taken
///   everything.
///
/// The network part of the first two may take a ticket and close the connection
/// while nothing can be printed, so only the answers count.
class CheckedConnection {
  CheckedConnection._(this._socket, this._host, this._statusPort, this._habits,
      this._answerTime) {
    _socket.done.ignore();
    _socket.listen(
      _read,
      onError: (Object error) {
        _error = error;
        _end(isReset(error) ? _End.reset : _End.failed);
      },
      onDone: () => _end(_End.closed),
    );
  }

  static Future<CheckedConnection> open(
    String host,
    int port,
    Duration timeout,
    PrinterHabits habits, {
    int? statusPort,
  }) async {
    final watch = Stopwatch()..start();
    final socket = await Socket.connect(host, port, timeout: timeout);
    // Answers take longer in a network that needs long for a connection
    final answerTime = min(500 + 4 * watch.elapsedMilliseconds, 2000);
    return CheckedConnection._(
        socket, host, statusPort, habits, Duration(milliseconds: answerTime));
  }

  final Socket _socket;
  final String _host;
  final int? _statusPort;
  final PrinterHabits _habits;

  /// How long an answer may take. A later answer to the first question still
  /// counts, see [_checkByEnd].
  final Duration _answerTime;

  /// The same for the status port. It can be longer, because a port that does
  /// not exist mostly refuses at once. A lost packet costs a second.
  static const _statusTime = Duration(seconds: 2);

  final _ended = Completer<_End>();
  Object? _error;

  /// The questions that wait for an answer
  Completer<int>? _status;
  Completer<int>? _inOrder;

  /// The number of the last question about the status
  int? _asked;

  /// How many bytes are left of a status that nobody asked for
  int _unasked = 0;

  bool _isOpen = false;
  bool _answersInOrder = false;
  int _length = 0;

  /// Whether [print] can use this connection after [check].
  bool get isOpen => _isOpen;

  /// Whether the printer answers questions about its status.
  bool get isAnswering => _habits.answers;

  /// Whether the printer has printed a ticket when [print] says so. Otherwise it
  /// only has taken it, and has to be asked again.
  bool get isSure => _answersInOrder || !_habits.answers;

  /// The length of the ticket.
  int get length => _length;

  /// Completes when the printer has taken the rest of an unfinished ticket.
  Future<void> get isOver => Future.any([
        _ended.future,
        if (_answersInOrder) _inOrder!.future,
      ]);

  void _end(_End end) {
    if (!_ended.isCompleted) _ended.complete(end);
  }

  /// Null when the connection is still there after [wait].
  Future<_End?> _endWithin(Duration wait) => _ended.future
      .then<_End?>((end) => end)
      .timeout(wait, onTimeout: () => null);

  void _read(List<int> bytes) {
    for (final byte in bytes) {
      // Some bits are always the same, so that the kinds can be told apart
      if (_unasked > 0) {
        _unasked--;
      } else if (byte & 0x93 == 0x12) {
        _complete(_status, byte);
      } else if (byte & 0x93 == 0x10) {
        _unasked = 3;
      } else if (byte & 0x90 == 0) {
        _complete(_inOrder, byte);
      }
    }
  }

  static void _complete(Completer<int>? question, int byte) {
    if (question != null && !question.isCompleted) question.complete(byte);
  }

  /// DLE EOT, which the printer answers at once, also while it cannot print.
  Future<int?> _askStatus(int n) {
    // The question may still wait behind a ticket. The answer to a second one
    // would be taken for the answer to the next question
    if (n != _asked || _status!.isCompleted) {
      _asked = n;
      _status = Completer<int>();
      _socket.add([0x10, 0x04, n]);
    }
    return _answerTo(_status!, _answerTime);
  }

  /// GS r, which the printer answers after it has processed everything before.
  void _askInOrder() {
    _inOrder = Completer<int>();
    _socket.add(const [0x1D, 0x72, 0x01]);
  }

  /// Null when there is no answer in time, or no connection any more.
  Future<int?> _answerTo(Completer<int> question, Duration wait) =>
      Future.any<int?>([
        question.future,
        _ended.future.then((_) => null),
      ]).timeout(wait, onTimeout: () => null);

  /// Finds out whether the printer can print. Nothing is printed.
  ///
  /// With [ask] set to false it sends no question, for a printer that never
  /// answers. Throws the error when the network fails.
  Future<PosPrintResult> check(Duration wait, {bool ask = true}) async {
    if (!ask) {
      return await _endWithin(_answerTime) == null
          ? _checkByEnd(wait)
          : _endedEarly();
    }
    final watch = Stopwatch()..start();
    PosPrintResult? here, state;
    do {
      // At the same time, because most printers only answer on one of them
      final onStatusPort = _askStatusPort();
      here = await _askState();
      if (here == null && _ended.isCompleted) return _endedEarly();
      state = here ?? await onStatusPort;
    } while (state == null && _habits.answers && watch.elapsed < wait);

    if (state == null && !_habits.answers) return _checkByEnd(wait);
    if (state != PosPrintResult.success) {
      _socket.destroy();
      return state ?? PosPrintResult.notReady;
    }
    _habits.answers = true;
    _isOpen = true;
    if (here != null) {
      _askInOrder();
      _answersInOrder = await _answerTo(_inOrder!, _answerTime) != null;
    }
    return PosPrintResult.success;
  }

  /// Printers cut off new connections when too many wait because nothing can be
  /// printed.
  Future<PosPrintResult> _endedEarly() async {
    _socket.destroy();
    return await _ended.future == _End.failed
        ? throw _error!
        : PosPrintResult.notReady;
  }

  /// Null when the printer says nothing.
  Future<PosPrintResult?> _askState() async {
    final printer = await _askStatus(1);
    if (printer == null) return null;
    final cause = await _askStatus(2) ?? 0;
    final paper = await _askStatus(4) ?? 0;
    // First the cover, because the paper sensor sees nothing while it is open
    if (cause & 0x04 != 0) return PosPrintResult.coverOpen;
    if (cause & 0x20 != 0 || paper & 0x60 == 0x60) {
      return PosPrintResult.paperOut;
    }
    if (cause & 0x40 != 0 || printer & 0x08 != 0) {
      return PosPrintResult.notReady;
    }
    return PosPrintResult.success;
  }

  /// Asks with ESC v on the port for the status. Null when there is no such
  /// port, or something else behind it.
  Future<PosPrintResult?> _askStatusPort() async {
    final port = _statusPort;
    if (port == null) return null;
    Socket? socket;
    try {
      socket = await Socket.connect(_host, port, timeout: _statusTime);
      socket.done.ignore();
      socket.add(const [0x1B, 0x76]);
      return _readState(await socket
          .expand((bytes) => bytes)
          .take(4)
          .toList()
          .timeout(_statusTime));
    } catch (_) {
      return null;
    } finally {
      socket?.destroy();
    }
  }

  static PosPrintResult? _readState(List<int> answer) {
    // Some bits are always the same
    if (answer.length < 4 ||
        answer[0] & 0x93 != 0x10 ||
        answer.skip(1).any((byte) => byte & 0x90 != 0)) {
      return null;
    }
    if (answer[0] & 0x20 != 0) return PosPrintResult.coverOpen;
    if (answer[2] & 0x0C != 0) return PosPrintResult.paperOut;
    // Offline or fed by hand, the cutter is blocked, or the head is too hot
    if (answer[0] & 0x48 != 0 || answer[1] & 0x68 != 0) {
      return PosPrintResult.notReady;
    }
    return PosPrintResult.success;
  }

  /// For printers that say nothing: closes this side and waits for the other.
  Future<PosPrintResult> _checkByEnd(Duration wait) async {
    _socket.close().ignore();
    final sign = await Future.any<Object?>([
      _ended.future,
      if (_status case final status?) status.future,
    ]).timeout(wait, onTimeout: () => null);
    sign == null ? _cutOff() : _socket.destroy();
    switch (sign) {
      case _End.closed:
        return PosPrintResult.success;
      case _End.reset:
        _habits.endsWithReset = true;
        return PosPrintResult.success;
      case _End.failed:
        throw _error!;
      case final int status:
        // The printer was busy, so its answer came late
        _habits.answers = true;
        return status & 0x08 == 0
            ? PosPrintResult.success
            : PosPrintResult.notReady;
      default:
        return PosPrintResult.notReady;
    }
  }

  /// Sends [ticket] and waits until the printer has taken all of it, but not
  /// longer than [wait] while the printer stands still.
  ///
  /// After [PosPrintResult.notFinished] the system still sends the rest when
  /// the printer goes on. Without the rest the printer could take the next
  /// ticket for a part of a picture in this one.
  Future<PosPrintResult> print(List<int> ticket, Duration wait) {
    _length = ticket.length;
    return _answersInOrder
        ? _printInOrder(ticket, wait)
        : _printInParts(ticket, wait);
  }

  Future<PosPrintResult> _printInOrder(List<int> ticket, Duration wait) async {
    _socket.add(ticket);
    _askInOrder();
    final limit = wait + printingTime(ticket.length);
    final standstill = Stopwatch()..start();
    // The question is never answered when a broken picture swallows it
    final total = Stopwatch()..start();
    while (standstill.elapsed < limit && total.elapsed < limit * 10) {
      final paper = await _answerTo(_inOrder!, const Duration(seconds: 1));
      if (paper != null) {
        close();
        // Without paper it did not wait, but threw the rest away
        return paper & 0x0C == 0x0C
            ? PosPrintResult.notFinished
            : PosPrintResult.success;
      }
      if (_ended.isCompleted) {
        _socket.close().ignore();
        return PosPrintResult.disconnectError;
      }
      final hasStopped = await _hasStopped();
      // It can have printed the ticket before it stopped
      if ((hasStopped ?? false) && !_inOrder!.isCompleted) break;
      if (hasStopped != null) standstill.reset();
    }
    _socket.close().ignore();
    return PosPrintResult.notFinished;
  }

  /// Null when there is no answer, because the question waits behind the ticket.
  ///
  /// Asks twice, because a picture can contain the bytes of a question by
  /// chance, and its answer looks like one to this question.
  Future<bool?> _hasStopped() async {
    for (var i = 0; i < 2; i++) {
      // Drops the answers to other questions
      if (i > 0) await Future<void>.delayed(_answerTime);
      final state = await _askState();
      if (state == null) return null;
      if (state == PosPrintResult.success) return false;
    }
    return true;
  }

  /// With little memory for the connection, the system only takes a part when
  /// the printer has taken an earlier one. So every part shows that the printer
  /// goes on.
  Future<PosPrintResult> _printInParts(List<int> ticket, Duration wait) async {
    _setSendMemory(16 * 1024);
    final watch = Stopwatch()..start();
    var limit = wait;
    for (var sent = 0; sent < ticket.length;) {
      final part = ticket.sublist(sent, min(sent + 4096, ticket.length));
      sent += part.length;
      // The parts of the first second mostly wait in the memory of the system
      // and of the printer, which may need this long for them
      if (watch.elapsed < const Duration(seconds: 1)) {
        limit = wait + printingTime(sent);
      }
      _socket.add(part);
      final taken = _socket.flush();
      final isTaken = await Future.any<bool?>([
        taken.then((_) => true, onError: (_) => false),
        _ended.future.then((_) => false),
      ]).timeout(limit, onTimeout: () => null);
      if (isTaken == null) {
        unawaited(_sendLater(taken, ticket.sublist(sent)));
        return PosPrintResult.notFinished;
      }
      if (!isTaken) {
        _socket.destroy();
        return PosPrintResult.disconnectError;
      }
    }

    _socket.close().ignore();
    return switch (await _endWithin(limit)) {
      null => PosPrintResult.notFinished,
      _End.closed => PosPrintResult.success,
      _End.reset when _habits.endsWithReset => PosPrintResult.success,
      _ => PosPrintResult.disconnectError,
    };
  }

  /// Gives the rest to the system, so that it is also sent when the app is
  /// closed before the printer goes on.
  Future<void> _sendLater(Future<void> taken, List<int> rest) async {
    _setSendMemory(1024 * 1024);
    // SO_SNDLOWAT with its default. Without it macOS and iOS only use the new
    // memory when the printer goes on. The other systems do not know it
    _setOption(
        RawSocketOption.fromInt(RawSocketOption.levelSocket, 0x1003, 2048));
    try {
      await taken;
      _socket.add(rest);
      await _socket.close();
    } catch (_) {
      // The connection failed. The app already knows that a part is missing
    }
  }

  /// Gives up the rest of a ticket.
  void drop() => _socket.destroy();

  /// Closes a connection that is not needed any more. Does not wait long for
  /// the printer, because some never close their side.
  void close() {
    _socket.close().ignore();
    _ended.future
        .timeout(const Duration(seconds: 2), onTimeout: () => _End.failed)
        .whenComplete(_socket.destroy)
        .ignore();
  }

  /// Ends the connection with a reset. After a normal end it could take up one
  /// of the few places in a printer that does not go on.
  void _cutOff() {
    // SO_LINGER, on without any time. Its two numbers are shorter on Windows
    final value = Uint8List(Platform.isWindows ? 4 : 8)..[0] = 1;
    _setOption(RawSocketOption(
        RawSocketOption.levelSocket, _isLinux ? 13 : 0x80, value));
    _socket.destroy();
  }

  /// SO_SNDBUF
  void _setSendMemory(int bytes) => _setOption(RawSocketOption.fromInt(
      RawSocketOption.levelSocket, _isLinux ? 7 : 0x1001, bytes));

  void _setOption(RawSocketOption option) {
    try {
      _socket.setRawOption(option);
    } catch (_) {
      // The connection is gone, or the system does not know the option. It works
      // without, only the results come later
    }
  }

  static final _isLinux = Platform.isLinux || Platform.isAndroid;
}
