import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'checked_connection.dart';
import 'enums.dart';

class PrinterNetworkManager {
  final String _host;
  final int _port;
  final int? _statusPort;
  final Duration _timeout;
  Socket? _socket;

  /// Completes when the connection of [_socket] has ended on both sides
  Future<void>? _ended;
  bool _isConnected = false;
  bool _isPrinting = false;

  /// Connections with the rest of a ticket, by the address of the printer. For
  /// all managers, because many apps make a new one for every ticket.
  static final _unfinished = <String, Set<CheckedConnection>>{};

  /// Completes when the printer has taken all tickets that were sent without a
  /// check. By address, too.
  static final _unchecked = <String, Future<void>>{};

  /// Whether a connection failed while nobody was waiting for the result
  bool _hasFailed = false;

  /// Many cheap Ethernet printers only tell on [statusPort] that they have no
  /// paper. [checkPrinter] asks there too, or not when it is null.
  PrinterNetworkManager(
    String host, {
    int port = 9100,
    int? statusPort = 4000,
    Duration timeout = const Duration(seconds: 5),
  })  : _host = host,
        _port = port,
        _statusPort = statusPort,
        _timeout = timeout;

  /// Becomes false when the printer closes the connection.
  bool get isConnected => _isConnected;

  String get _address => '$_host:$_port';

  Set<CheckedConnection> get _rests => _unfinished[_address] ??= {};

  /// Connects to the printer. A connection that is still open is closed first,
  /// which waits for the rest of its data, but not longer than [timeout].
  Future<PosPrintResult> connect({Duration? timeout}) async {
    // Close existing socket before creating a new one to prevent leaks
    if (_socket != null) {
      await _closeSocket().timeout(timeout ?? _timeout, onTimeout: () {});
    }

    try {
      final socket = await Socket.connect(
        _host,
        _port,
        timeout: timeout ?? _timeout,
      );
      // Another connect() may have finished while this one was waiting. Not
      // awaited, so that no third one can come between these two lines.
      unawaited(_closeSocket());
      _socket = socket;
      _isConnected = true;
      _watch(socket);
      return PosPrintResult.success;
    } on SocketException catch (e) {
      await _closeSocket();
      return _connectError(e);
    } catch (e) {
      await _closeSocket();
      return PosPrintResult.socketError;
    }
  }

  /// Every system has its own error numbers. On Windows a refused or failed
  /// connection is reported with a number from WinError.h or from Winsock2.h.
  PosPrintResult _connectError(SocketException e) {
    if (e.message.startsWith('Failed host lookup')) {
      return PosPrintResult.hostNotFound;
    }
    switch (e.osError?.errorCode) {
      case 61: // macOS, iOS
      case 111: // Linux, Android
      case 1225: // Windows
      case 10061:
        return PosPrintResult.connectionRefused;
      case 50: // macOS, iOS: network down, no route to network
      case 51:
      case 64: // host down, no route to host
      case 65:
      case 100: // Linux, Android: the same four
      case 101:
      case 112:
      case 113:
      case 1231: // Windows
      case 1232:
      case 10050:
      case 10051:
      case 10064:
      case 10065:
        return PosPrintResult.hostUnreachable;
      case null: // the timeout of older Dart versions has no number
      case 60: // macOS, iOS
      case 110: // Linux, Android and the timeout of Dart itself
      case 121: // Windows
      case 10060:
        return PosPrintResult.timeout;
      default:
        return PosPrintResult.socketError;
    }
  }

  /// Reads the connection for as long as it is open and drops what arrives.
  ///
  /// Dart only notices that the printer closed the connection when somebody
  /// reads it. Without this every ticket leaves an open socket behind, and a
  /// ticket for a connection that is already gone is lost.
  void _watch(Socket socket) {
    var hasFailed = false;
    final ended = Completer<void>();
    _ended = ended.future;
    // disconnect() reports this error
    socket.done.ignore();
    socket.listen(
      (_) {},
      onError: (_) => hasFailed = true,
      onDone: () {
        ended.complete();
        if (!identical(socket, _socket)) return;
        _isConnected = false;
        // Dart closes a socket that failed. close() here would hide the error.
        if (!hasFailed) socket.close();
      },
    );
  }

  /// Finds out whether the printer can print. Nothing is printed.
  ///
  /// * [PosPrintResult.success]: it can.
  /// * [PosPrintResult.paperOut] or [PosPrintResult.coverOpen]: the printer
  ///   says so.
  /// * [PosPrintResult.notReady]: it cannot print now, but does not say why.
  ///   Many cheap printers never say anything. They only do not go on while
  ///   they have no paper, their cover is open or they print something else.
  ///   [timeout] is how long to wait for them.
  /// * [PosPrintResult.printInProgress]: this manager is still printing or
  ///   checking.
  /// * Any result of [connect].
  ///
  /// An open connection is closed first. Right after a ticket that was not
  /// checked, this also waits up to [timeout] until the printer has taken it.
  Future<PosPrintResult> checkPrinter({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (_isPrinting) return PosPrintResult.printInProgress;
    _isPrinting = true;
    try {
      final (result, connection) = await _check(timeout, PrinterHabits());
      connection?.close();
      return result;
    } finally {
      _isPrinting = false;
    }
  }

  /// The connection is there when it is open and can take a ticket.
  Future<(PosPrintResult, CheckedConnection?)> _check(
      Duration wait, PrinterHabits habits) async {
    if (_socket != null) {
      await _closeSocket().timeout(_timeout, onTimeout: () {});
    }
    // Some printers mix what comes over several connections, so a question could
    // get into a picture
    await _unchecked[_address]?.timeout(wait, onTimeout: () {});
    final canAsk = _rests.every((rest) => rest.isAnswering);
    try {
      var connection = await _openChecked(habits);
      var state = await connection.check(wait, ask: canAsk);
      if (state == PosPrintResult.success &&
          habits.answers &&
          !connection.isOpen) {
        // The printer was busy and answered when this side was already closed.
        // The next connection stays open until it is its turn
        connection = await _openChecked(habits);
        state = await connection.check(wait);
      }
      return (state, connection.isOpen ? connection : null);
    } catch (e) {
      return (_checkError(e), null);
    }
  }

  Future<CheckedConnection> _openChecked(PrinterHabits habits) =>
      CheckedConnection.open(_host, _port, _timeout, habits,
          statusPort: _statusPort);

  PosPrintResult _checkError(Object error) {
    if (isReset(error)) return PosPrintResult.notReady;
    return error is SocketException
        ? _connectError(error)
        : PosPrintResult.socketError;
  }

  Future<PosPrintResult> _printChecked(List<int> data, Duration wait) async {
    final habits = PrinterHabits();
    var (result, connection) = await _check(wait, habits);
    if (result == PosPrintResult.success && _rests.isNotEmpty) {
      connection?.close();
      await _waitForRest(wait);
      // It may have stopped again before the end of the rest
      (result, connection) = await _check(wait, habits);
    }
    if (result != PosPrintResult.success) return result;
    // The printer goes on, so a rest that still did not come is lost, for
    // example because the printer was switched off
    [..._rests].forEach(_dropRest);
    if (connection == null) {
      try {
        connection = await _openChecked(habits);
      } catch (e) {
        return _checkError(e);
      }
    }

    result = await connection.print(data, wait);
    if (result == PosPrintResult.notFinished) _keepRest(connection);
    if (result != PosPrintResult.success || connection.isSure) return result;

    // The printer only has taken the ticket. What fits into its memory may still
    // have to be printed
    await Future<void>.delayed(printingTime(min(data.length, 8192)));
    final watch = Stopwatch()..start();
    while (true) {
      (result, connection) = await _check(wait, habits);
      connection?.close();
      final isLate = watch.elapsed > wait;
      switch (result) {
        case PosPrintResult.success:
          return result;
        case PosPrintResult.paperOut:
        case PosPrintResult.coverOpen:
        case PosPrintResult.notReady when isLate:
          return PosPrintResult.notFinished;
        default:
          // Some printers have only one connection, and another app can use it
          if (isLate) return PosPrintResult.disconnectError;
          await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
  }

  void _keepRest(CheckedConnection connection) {
    _rests.add(connection);
    connection.isOver.whenComplete(() => _dropRest(connection)).ignore();
  }

  void _dropRest(CheckedConnection connection) {
    if (_rests.remove(connection)) connection.drop();
  }

  /// Some printers would mix the rest of earlier tickets with the next one.
  Future<void> _waitForRest(Duration wait) {
    final length = _rests.fold(0, (sum, rest) => sum + rest.length);
    return Future.wait(_rests.map((rest) => rest.isOver))
        .timeout(wait + printingTime(length), onTimeout: () => []);
  }

  /// The next check waits until the printer has ended the connection of this
  /// ticket. Some printers never do that, so it only waits as long as a slow
  /// printer needs for the ticket.
  void _rememberUnchecked(int length) {
    final ended = _ended!;
    // One after the other, because the printer takes them like that
    final earlier = _unchecked[_address] ?? Future<void>.value();
    _unchecked[_address] = earlier
        .then((_) => ended.timeout(printingTime(length), onTimeout: () {}));
  }

  /// Sends [data] to the printer, and connects first if necessary.
  ///
  /// With [isDisconnect] set to false the connection stays open and this
  /// returns before all of [data] is sent. [disconnect] waits for the rest.
  ///
  /// With [confirmWithin] it first checks the printer like [checkPrinter], and
  /// sends nothing when the printer cannot print. Then it waits until the
  /// printer has taken the whole ticket, and closes the connection.
  /// [PosPrintResult.notFinished] means that the printer stopped before the
  /// end, for example because the paper ran out. Most printers print the rest
  /// when they go on, so do not send the ticket again without asking.
  /// [confirmWithin] is how long the printer may stand still. The time to send
  /// the ticket is added.
  Future<PosPrintResult> printTicket(
    List<int> data, {
    bool isDisconnect = true,
    Duration? confirmWithin,
  }) async {
    if (_isPrinting) {
      return PosPrintResult.printInProgress;
    }

    if (data.isEmpty) {
      if (isDisconnect && await _disconnect() != PosPrintResult.success) {
        _hasFailed = true;
      }
      return PosPrintResult.ticketEmpty;
    }

    if (confirmWithin != null) {
      _isPrinting = true;
      try {
        return await _printChecked(data, confirmWithin);
      } finally {
        _isPrinting = false;
      }
    }

    _isPrinting = true;
    try {
      if (!_isConnected || _socket == null) {
        final connectResult = await connect();
        if (connectResult != PosPrintResult.success) {
          _isPrinting = false;
          return connectResult;
        }
      }

      _socket!.add(data);
      _rememberUnchecked(data.length);

      if (isDisconnect) {
        final disconnectResult = await _disconnect();
        if (disconnectResult != PosPrintResult.success) {
          _isPrinting = false;
          return disconnectResult;
        }
      }

      _isPrinting = false;
      return PosPrintResult.success;
    } on SocketException {
      _isPrinting = false;
      await _closeSocket();
      return PosPrintResult.socketError;
    } catch (e) {
      _isPrinting = false;
      await _closeSocket();
      return PosPrintResult.socketError;
    }
  }

  /// Closes the connection after everything is sent, and then waits for
  /// [timeout].
  ///
  /// Returns [PosPrintResult.disconnectError] when this connection failed, or
  /// an earlier one that [connect] or [printTicket] replaced. A ticket may be
  /// missing then.
  Future<PosPrintResult> disconnect({Duration? timeout}) async {
    final result = await _disconnect(timeout: timeout);
    if (!_hasFailed) return result;
    _hasFailed = false;
    return PosPrintResult.disconnectError;
  }

  Future<PosPrintResult> _disconnect({Duration? timeout}) async {
    final socket = _socket;
    final wasConnected = _isConnected;
    _socket = null;
    _isConnected = false;
    try {
      if (socket != null) {
        // flush() never finishes when the connection is already gone
        if (wasConnected) {
          await socket.flush();
        }
        await socket.close();
      }
      if (timeout != null) {
        await Future.delayed(timeout, () => null);
      }
      return PosPrintResult.success;
    } catch (e) {
      return PosPrintResult.disconnectError;
    }
  }

  /// Internal helper to safely close the socket without throwing
  Future<void> _closeSocket() async {
    final socket = _socket;
    _socket = null;
    _isConnected = false;
    try {
      await socket?.close();
    } catch (_) {
      _hasFailed = true;
    }
  }
}
