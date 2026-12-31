import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'helpers.dart';

enum FakeKind {
  /// Knows DLE EOT and GS r, like an Epson printer.
  answers('A printer that answers'),

  /// Tells its status on a port of its own, like many cheap Ethernet printers.
  statusPort('A printer with a status port'),

  /// Says nothing, like many cheap printers with a Wi-Fi module.
  silent('A printer that says nothing');

  const FakeKind(this.description);
  final String description;
}

/// A printer on a local port that can run out of paper.
///
/// The network part of the first two kinds takes everything at once and closes
/// the connection, also while nothing can be printed. So only their answers tell
/// the truth.
///
/// A [FakeKind.silent] printer takes little while it cannot print, and closes a
/// connection after it has printed everything. That is how a generic 80 mm
/// printer with a Wi-Fi module behaved without paper. After 6 connections it cut
/// off every new one at once, see [places].
class FakePrinter {
  FakePrinter._(this.kind, this._server, this._statusServer) {
    _server.listen(_serve);
    _statusServer?.listen(_tellStatus);
  }

  static Future<FakePrinter> start(FakeKind kind) async => FakePrinter._(
        kind,
        await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
        kind == FakeKind.statusPort
            ? await ServerSocket.bind(InternetAddress.loopbackIPv4, 0)
            : null,
      );

  final FakeKind kind;
  ServerSocket _server;
  final ServerSocket? _statusServer;

  /// Everything on paper, without the questions about the status.
  final printed = <int>[];

  /// How many connections there were.
  int connections = 0;

  /// How many of them the app cut off, and how many the printer.
  int cutByApp = 0;
  int cutByPrinter = 0;

  /// How many bytes still fit on the roll, or null for a full one.
  int? paperFor;

  /// How many bytes a printer that answers can keep, or null for no limit. A
  /// question waits with the rest of the ticket until there is room.
  int? memory;

  /// Serves one connection after the other, each until its ticket fits into the
  /// memory.
  bool takesOneAtATime = false;
  Future<void> _last = Future.value();

  /// Some printers answer DLE EOT, but not GS r.
  bool knowsGsR = true;

  /// Goes on without paper and throws the rest of the ticket away.
  bool losesRest = false;

  /// Never closes its side of a connection.
  bool neverCloses = false;

  /// Closes every connection at once, without an answer.
  bool closesAtOnce = false;

  /// How long the status port needs for an answer, and to which questions it
  /// gives one. The first has the number 1.
  Duration statusDelay = Duration.zero;
  bool Function(int number) answersStatus = (_) => true;
  int _statusQuestions = 0;

  /// How much was printed each time a silent printer got a question.
  final questionsAt = <int>[];

  /// An error that is neither the paper nor the cover.
  bool hasError = false;

  /// Sends its status without a question when it runs out of paper.
  bool hasAutomaticStatus = false;

  /// How long everything from the app is on its way, as in a slow network.
  Duration latency = Duration.zero;

  /// How long it takes to print a line of [lineLength] bytes.
  Duration timePerLine = Duration.zero;
  int lineLength = 100;

  /// How many connections a silent printer can have. It cuts off the next ones
  /// after [cutsAfter], which was 10 to 20 ms on a real one.
  int places = 1000;
  Duration cutsAfter = const Duration(milliseconds: 15);
  int _open = 0;

  /// A silent printer that ends every connection with a reset.
  bool endsWithReset = false;

  /// A silent printer that closes a connection after this many bytes.
  int? closesAfter;

  bool _isCoverOpen = false;
  bool _isGone = false;
  int _restarts = 0;
  final _waiting = <Completer<void>>[];
  final _sockets = <Socket>[];

  int get port => _server.port;

  int? get statusPort => _statusServer?.port;

  bool get hasPaper => paperFor != 0;

  bool get _canPrint => hasPaper && !_isCoverOpen && !hasError;

  set isCoverOpen(bool value) {
    _isCoverOpen = value;
    _goOn();
  }

  /// Puts in a new roll.
  void changePaper() {
    paperFor = null;
    _goOn();
  }

  /// Refuses new connections for some time.
  Future<void> refuseFor(Duration time) async {
    final port = _server.port;
    await _server.close();
    await Future<void>.delayed(time);
    _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
    _server.listen(_serve);
  }

  /// Switches a silent printer off and on again, with a new roll. It forgets the
  /// old connections, and the app does not hear about it.
  void restart() {
    _restarts++;
    _open = 0;
    changePaper();
  }

  void _goOn() {
    if (!_canPrint) return;
    for (final waiting in _waiting) {
      waiting.complete();
    }
    _waiting.clear();
  }

  Future<void> _untilReady() async {
    while (!_canPrint && !_isGone) {
      final waiting = Completer<void>();
      _waiting.add(waiting);
      await waiting.future;
    }
  }

  /// Also cuts the connections, like a printer that is switched off.
  Future<void> stop() async {
    _isGone = true;
    for (final waiting in _waiting) {
      waiting.complete();
    }
    _waiting.clear();
    _sockets.forEach(reset);
    await _server.close();
    await _statusServer?.close();
  }

  static bool _isReset(Socket socket) {
    try {
      socket.remoteAddress;
      return false;
    } catch (_) {
      return true;
    }
  }

  Future<void> _serve(Socket socket) async {
    connections++;
    socket.done.ignore();
    if (closesAtOnce) {
      socket.listen((_) {}, onError: (_) {});
      return socket.close().ignore();
    }
    if (_open >= places) {
      cutByPrinter++;
      if (cutsAfter > Duration.zero) await Future<void>.delayed(cutsAfter);
      return reset(socket);
    }
    _sockets.add(socket);
    if (kind == FakeKind.silent) return _serveSilently(socket);

    final before = _last;
    final end = Completer<void>();
    _last = end.future;
    if (takesOneAtATime) await before;
    await _serveAtOnce(socket);
    end.complete();
  }

  static void _answer(Socket socket, List<int> bytes) {
    try {
      socket.add(bytes);
    } on StateError {
      // Already closed
    }
  }

  /// Reads ahead a little, and the rest only when it can print.
  Future<void> _serveSilently(Socket socket) async {
    const ahead = 8192;
    final start = _restarts;
    final buffer = <int>[];
    var isComplete = false;
    var isCut = false;
    var news = Completer<void>();
    void wake() => news.isCompleted ? null : news.complete();

    void cut() {
      // Its place is free at once
      if (!isCut) cutByApp++;
      isCut = true;
      wake();
    }

    _open++;
    // Dart does not tell about a reset after the app has closed its side
    final watch = Timer.periodic(const Duration(milliseconds: 5), (_) {
      if (_isReset(socket)) cut();
    });
    void leave() {
      if (watch.isActive && start == _restarts) _open--;
      watch.cancel();
    }

    late final StreamSubscription<List<int>> input;
    input = socket.listen(
      (data) {
        buffer.addAll(data);
        if (buffer.length >= ahead) input.pause();
        wake();
      },
      onError: (_) => cut(),
      onDone: () {
        isComplete = true;
        wake();
      },
      cancelOnError: true,
    );

    while (true) {
      await _untilReady();
      if (isCut || _isGone || start != _restarts) return leave();
      if (buffer.length >= 3 && _startsWith(buffer, const [0x10, 0x04])) {
        questionsAt.add(printed.length);
        buffer.removeRange(0, 3);
      } else if (buffer.isNotEmpty) {
        await _printFrom(buffer);
      } else if (isComplete) {
        // The end only gets here when everything before it did
        break;
      } else {
        news = Completer<void>();
        await news.future;
      }
      if (printed.length == closesAfter) break;
      if (input.isPaused && buffer.length < ahead) input.resume();
    }
    leave();
    endsWithReset ? reset(socket) : socket.close().ignore();
  }

  /// What the connections of a printer that answers have put into its memory: the
  /// bytes to print, and a connection for every GS r.
  final _memory = <Object>[];
  final _takeMore = <void Function()>[];
  bool _isPrinting = false;

  int get _used =>
      _memory.whereType<List<int>>().fold(0, (sum, part) => sum + part.length);

  Future<void> _printMemory() async {
    if (_isPrinting) return;
    _isPrinting = true;
    while (_memory.isNotEmpty) {
      if (!losesRest) await _untilReady();
      if (_isGone) return;
      switch (_memory.first) {
        case final Socket socket:
          _memory.removeAt(0);
          if (knowsGsR) _answer(socket, [hasPaper ? 0x00 : 0x0C]);
        case final List<int> part:
          hasPaper ? await _printFrom(part) : part.clear();
          if (part.isEmpty) _memory.remove(part);
          if (!hasPaper && hasAutomaticStatus) {
            _sockets.last.add(const [0x18, 0x00, 0x0C, 0x00]);
          }
      }
      [..._takeMore].forEach(_call);
    }
    _isPrinting = false;
  }

  static void _call(void Function() function) => function();

  /// Answers DLE EOT at once and everything else in order. Ends when the
  /// connection does.
  Future<void> _serveAtOnce(Socket socket) {
    final incoming = <int>[];
    final end = Completer<void>();
    var taken = 0;
    var isComplete = false;
    var answers = Future<void>.value();

    bool isNext(int first, int second) =>
        taken + 2 < incoming.length &&
        incoming[taken] == first &&
        incoming[taken + 1] == second;

    void take() {
      var room = memory == null ? incoming.length : memory! - _used;
      while (taken < incoming.length && room > 0) {
        if (isNext(0x10, 0x04)) {
          final status = _status(incoming[taken + 2]);
          // One after the other, as a printer sends them
          answers = answers.then((_) async {
            await Future<void>.delayed(const Duration(milliseconds: 2));
            if (kind == FakeKind.answers) _answer(socket, [status]);
          });
          taken += 3;
        } else if (isNext(0x1D, 0x72)) {
          _memory.add(socket);
          taken += 3;
        } else {
          if (_memory.isEmpty || _memory.last is Socket) _memory.add(<int>[]);
          (_memory.last as List<int>).add(incoming[taken++]);
          room--;
        }
      }
      if (taken < incoming.length) return;
      incoming.clear();
      taken = 0;
      if (!isComplete || end.isCompleted) return;
      end.complete();
      _takeMore.remove(take);
      if (!neverCloses) answers.then((_) => socket.close()).ignore();
    }

    _takeMore.add(take);
    socket.listen(
      (data) async {
        if (latency > Duration.zero) await Future<void>.delayed(latency);
        incoming.addAll(data);
        take();
        unawaited(_printMemory());
      },
      onError: (_) {
        _takeMore.remove(take);
        if (!end.isCompleted) end.complete();
      },
      onDone: () async {
        if (latency > Duration.zero) await Future<void>.delayed(latency);
        isComplete = true;
        take();
      },
    );
    return end.future;
  }

  int _status(int n) {
    var status = 0x12;
    // The cash drawer is closed. In the answer to 2 this bit is the open cover
    if (n == 1) status |= 0x04;
    if (n == 1 && !_canPrint) status |= 0x08;
    if (n == 2) {
      if (_isCoverOpen) status |= 0x04;
      if (!hasPaper) status |= 0x20;
      if (hasError) status |= 0x40;
    }
    // Without a closed cover there is no paper at the sensor either
    if (n == 4 && (!hasPaper || _isCoverOpen)) status |= 0x60;
    return status;
  }

  /// Answers ESC v with the four bytes from the manual of these printers.
  void _tellStatus(Socket socket) {
    socket.done.ignore();
    socket.listen((question) async {
      if (!_startsWith(question, const [0x1B, 0x76])) return;
      if (!answersStatus(++_statusQuestions)) return;
      if (statusDelay > Duration.zero) await Future<void>.delayed(statusDelay);
      _answer(socket, [
        0x14 | (_canPrint ? 0 : 0x08) | (_isCoverOpen ? 0x20 : 0),
        hasError ? 0x40 : 0,
        hasPaper ? 0 : 0x0C,
        0,
      ]);
    }, onError: (_) {}, onDone: () => socket.close().ignore());
  }

  /// Prints as much of [buffer] as it can at once, and removes it.
  Future<void> _printFrom(List<int> buffer) async {
    var end = _nextQuestion(buffer);
    if (paperFor case final left?) end = min(end, left);
    if (closesAfter case final last?) end = min(end, last - printed.length);
    final isSlow = timePerLine > Duration.zero;
    if (isSlow) end = min(end, lineLength - printed.length % lineLength);

    printed.addAll(buffer.take(end));
    buffer.removeRange(0, end);
    if (paperFor case final left?) paperFor = left - end;
    if (isSlow && printed.length % lineLength == 0) {
      await Future<void>.delayed(timePerLine);
    }
  }

  /// Where in [buffer] a question may follow, or its end.
  static int _nextQuestion(List<int> buffer) {
    final next = buffer.indexWhere((byte) => byte == 0x10 || byte == 0x1D, 1);
    return next < 0 ? buffer.length : next;
  }

  static bool _startsWith(List<int> data, List<int> start) {
    if (data.length < start.length) return false;
    for (var i = 0; i < start.length; i++) {
      if (data[i] != start[i]) return false;
    }
    return true;
  }
}
