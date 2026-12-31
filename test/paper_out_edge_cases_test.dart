import 'dart:async';
import 'dart:io';

import 'package:flutter_esc_pos_network/flutter_esc_pos_network.dart';
import 'package:flutter_esc_pos_network/src/checked_connection.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_printer.dart';
import 'support/helpers.dart';

const _wait = Duration(milliseconds: 600);

final _ticket = List<int>.generate(3000, (i) => 0x20 + i % 64);

const _paperOut = 'Error. Printer is out of paper';
const _notReady = 'Error. Printer is not ready. Check the paper and the cover';
const _notFinished =
    'Error. Ticket is not finished. Check the paper and the cover';

PrinterNetworkManager _managerOf(FakePrinter fake) =>
    PrinterNetworkManager('127.0.0.1',
        port: fake.port, statusPort: fake.statusPort);

/// Printers and networks for which the check once said something wrong.
void main() {
  final realPrintingTime = printingTime;
  late FakePrinter fake;
  late PrinterNetworkManager printer;

  Future<void> start(FakeKind kind) async {
    fake = await FakePrinter.start(kind);
    printer = _managerOf(fake);
  }

  setUp(() => printingTime = (bytes) => Duration(milliseconds: bytes ~/ 10));
  tearDown(() async {
    printingTime = realPrintingTime;
    await fake.stop();
  });

  group('A printer that answers', () {
    setUp(() => start(FakeKind.answers));

    test('has too little memory for the ticket', () async {
      printingTime = realPrintingTime;
      // The questions wait behind the ticket, and all their answers come at
      // about the same time
      Future<void> printOne(int length) async {
        final fake = await FakePrinter.start(FakeKind.answers);
        addTearDown(fake.stop);
        fake
          ..memory = 4096
          ..timePerLine = const Duration(milliseconds: 40);
        final result = await _managerOf(fake)
            .printTicket(List.filled(length, 0x41), confirmWithin: _wait);
        expect(result.msg, 'Success', reason: '$length bytes');
        expect(fake.printed, hasLength(length));
      }

      await Future.wait([10000, 10500, 11000].map(printOne));
    });

    test('has little memory, and a picture contains a question', () async {
      printingTime = realPrintingTime;
      fake
        ..memory = 4096
        ..timePerLine = const Duration(milliseconds: 40);
      final picture = List.filled(10500, 0x41)
        ..setRange(9000, 9003, const [0x10, 0x04, 0x01]);
      final result = await printer.printTicket(picture, confirmWithin: _wait);
      expect(result.msg, 'Success');
    });

    test('is slower than expected, but never stands still', () async {
      fake.timePerLine = const Duration(milliseconds: 80);
      final result = await printer.printTicket(_ticket,
          confirmWithin: const Duration(milliseconds: 300));
      expect(result.msg, 'Success');
      expect(fake.printed, _ticket);
    });

    test('never says that the ticket is printed', () async {
      // A broken picture can swallow the question
      fake.timePerLine = const Duration(milliseconds: 20);
      final result = printer.printTicket(_ticket,
          confirmWithin: const Duration(milliseconds: 50));
      await waitUntil(() => fake.printed.isNotEmpty);
      fake.knowsGsR = false;
      expect((await result).msg, _notFinished);
    });

    test('is busy with another till and then runs out of paper', () async {
      // It has all of the ticket in its memory long before the paper ends
      printingTime = (_) => Duration.zero;
      fake
        ..takesOneAtATime = true
        ..memory = 4096
        ..timePerLine = const Duration(milliseconds: 5)
        ..paperFor = 30500;
      final other = await Socket.connect('127.0.0.1', fake.port);
      other.listen((_) {}, onError: (_) {});
      other.add(List.filled(30000, 0x41));
      other.close().ignore();
      final result = await printer.printTicket(_ticket,
          confirmWithin: const Duration(seconds: 5));
      expect(result.msg, _notFinished);
      expect(fake.printed, hasLength(30500));
    });

    test('is busy with another till', () async {
      fake
        ..takesOneAtATime = true
        ..memory = 4096
        ..timePerLine = const Duration(milliseconds: 5);
      final other = await Socket.connect('127.0.0.1', fake.port);
      other.listen((_) {}, onError: (_) {});
      other.add(List.filled(30000, 0x41));
      other.close().ignore();
      final result = await printer.printTicket(_ticket,
          confirmWithin: const Duration(seconds: 5));
      expect(result.msg, 'Success');
      expect(fake.printed, hasLength(33000));
    });

    test('is busy with two other tills', () async {
      fake
        ..takesOneAtATime = true
        ..memory = 4096
        ..timePerLine = const Duration(milliseconds: 5);
      Future<void> printElsewhere() async {
        final other = await Socket.connect('127.0.0.1', fake.port);
        other.listen((_) {}, onError: (_) {});
        other.add(List.filled(30000, 0x41));
        other.close().ignore();
      }

      await printElsewhere();
      final result = printer.printTicket(_ticket,
          confirmWithin: const Duration(seconds: 6));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await printElsewhere();
      expect((await result).msg, 'Success');
      expect(fake.printed, hasLength(63000));
    });

    test('has its cover opened right after the ticket', () async {
      fake.timePerLine = const Duration(milliseconds: 10);
      final result = printer.printTicket(_ticket, confirmWithin: _wait);
      Future<void> pause(int milliseconds) =>
          Future<void>.delayed(Duration(milliseconds: milliseconds));

      // Open when the printer is asked for the first time, after a second, and
      // again half a second later. In between it prints the rest
      await waitUntil(() => fake.printed.length >= 2500);
      final watch = Stopwatch()..start();
      fake.isCoverOpen = true;
      await pause(950);
      fake.isCoverOpen = false;
      await waitUntil(() => fake.printed.length == _ticket.length);
      expect(watch.elapsedMilliseconds, lessThan(1150));
      await pause(20);
      fake.isCoverOpen = true;
      expect((await result).msg, 'Success');
    });

    test('throws the rest away when the paper runs out', () async {
      fake
        ..losesRest = true
        ..paperFor = 1000;
      final result = await printer.printTicket(_ticket, confirmWithin: _wait);
      expect(result.msg, _notFinished);
    });

    test('says at once that the paper is still out after a ticket', () async {
      fake.paperFor = 1000;
      final result = await printer.printTicket(_ticket, confirmWithin: _wait);
      expect(result.msg, _notFinished);

      final watch = Stopwatch()..start();
      final next = await _managerOf(fake)
          .printTicket([1, 2, 3], confirmWithin: const Duration(minutes: 1));
      expect(next.msg, _paperOut);
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('never closes its side', () async {
      fake.neverCloses = true;
      final before = openDescriptors();
      for (var i = 0; i < 10; i++) {
        expect((await printer.checkPrinter(timeout: _wait)).msg, 'Success');
        final result = await printer.printTicket([i], confirmWithin: _wait);
        expect(result.msg, 'Success');
      }
      // One for the printer itself, which is in the same process here
      await waitUntil(() => openDescriptors() <= before + fake.connections,
          const Duration(seconds: 5));
      expect(openDescriptors(), lessThanOrEqualTo(before + fake.connections));
    }, onPlatform: const {'windows': Skip('Has no /dev/fd')});

    test('never closes its side, and the paper runs out', () async {
      fake.neverCloses = true;
      final before = openDescriptors();
      for (var i = 1; i <= 3; i++) {
        fake.paperFor = 1000;
        final result = await printer.printTicket(_ticket, confirmWithin: _wait);
        expect(result.msg, _notFinished);
        fake.changePaper();
        await waitUntil(() => fake.printed.length == i * _ticket.length);
      }
      await waitUntil(() => openDescriptors() <= before + fake.connections,
          const Duration(seconds: 5));
      expect(openDescriptors(), lessThanOrEqualTo(before + fake.connections));
    }, onPlatform: const {'windows': Skip('Has no /dev/fd')});

    test('has one connection only, and the rest of a ticket', () async {
      fake
        ..takesOneAtATime = true
        ..neverCloses = true
        ..paperFor = 1000
        ..timePerLine = const Duration(milliseconds: 45);
      final first = await printer.printTicket(_ticket, confirmWithin: _wait);
      expect(first.msg, _notFinished);
      fake.changePaper();
      final result = await printer
          .printTicket([1], confirmWithin: const Duration(seconds: 3));
      expect(result.msg, 'Success');
      expect(fake.printed, [..._ticket, 1]);
    });

    test('never closes its side, and the last ticket was not checked',
        () async {
      fake.neverCloses = true;
      expect((await printer.printTicket(_ticket)).msg, 'Success');
      final watch = Stopwatch()..start();
      final result = await printer.printTicket(_ticket,
          confirmWithin: const Duration(minutes: 1));
      expect(result.msg, 'Success');
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
    });
  });

  group('A printer with a status port', () {
    setUp(() => start(FakeKind.statusPort));

    test('needs a second for an answer', () async {
      fake
        ..statusDelay = const Duration(seconds: 1)
        ..paperFor = 0;
      final result = await printer.checkPrinter(timeout: _wait);
      expect(result.msg, _paperOut);
    });

    test('does not answer any more after the ticket', () async {
      fake
        ..answersStatus = ((number) => number == 1)
        ..paperFor = 1000;
      final result = await printer.printTicket(_ticket, confirmWithin: _wait);
      expect(result.msg, _notFinished);
    });
  });

  group('A printer with a status port has printed everything', () {
    setUp(() => start(FakeKind.statusPort));

    test('but one answer gets lost', () async {
      fake.answersStatus = (number) => number != 2;
      final result = await printer.printTicket(_ticket,
          confirmWithin: const Duration(seconds: 5));
      expect(result.msg, 'Success');
    });

    test('but then another till has its only connection', () async {
      final result = printer.printTicket(_ticket,
          confirmWithin: const Duration(seconds: 5));
      await waitUntil(() => fake.printed.length == _ticket.length);
      await fake.refuseFor(const Duration(milliseconds: 1500));
      expect((await result).msg, 'Success');
    });

    for (final (name, isBusy) in <(String, void Function(bool))>[
      ('closes', (isBusy) => fake.closesAtOnce = isBusy),
      ('cuts off', (isBusy) => fake.places = isBusy ? 0 : 1000),
    ]) {
      test('but then it $name new connections because of another till',
          () async {
        final result = printer.printTicket(_ticket,
            confirmWithin: const Duration(seconds: 5));
        await waitUntil(() => fake.printed.length == _ticket.length);
        isBusy(true);
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        isBusy(false);
        expect((await result).msg, 'Success');
      });
    }
  });

  group('A printer that says nothing', () {
    setUp(() => start(FakeKind.silent));

    for (final (name, start) in [
      ('waits for paper', const Duration(milliseconds: -200)),
      ('goes on with the last one', const Duration(milliseconds: 20)),
    ]) {
      test('gets a ticket while it $name', () async {
        // The rest needs about a second
        fake
          ..paperFor = 1000
          ..timePerLine = const Duration(milliseconds: 45);
        final first = await printer.printTicket(_ticket, confirmWithin: _wait);
        expect(first.msg, _notFinished);

        if (!start.isNegative) fake.changePaper();
        await Future<void>.delayed(start);
        // Apps make a new one for every ticket
        final next = List.filled(500, 0x7A);
        final result = _managerOf(fake)
            .printTicket(next, confirmWithin: const Duration(seconds: 5));
        await Future<void>.delayed(-start);
        fake.changePaper();
        expect((await result).msg, 'Success');
        expect(fake.printed, [..._ticket, ...next]);
        expect(fake.questionsAt, [0, _ticket.length],
            reason: 'in between they get into the ticket');
      });
    }

    test('needs longer for the rest than it may stand still', () async {
      // Two seconds
      printingTime = (bytes) => Duration(milliseconds: bytes);
      fake
        ..paperFor = 1000
        ..timePerLine = const Duration(milliseconds: 100);
      final first = await printer.printTicket(_ticket, confirmWithin: _wait);
      expect(first.msg, _notFinished);

      fake.changePaper();
      final result = await printer
          .printTicket([1], confirmWithin: const Duration(milliseconds: 100));
      expect(result.msg, 'Success');
      expect(fake.printed, [..._ticket, 1]);
    });

    test('has the rest of two tickets', () async {
      fake
        ..paperFor = 1000
        ..timePerLine = const Duration(milliseconds: 45);
      // The short one gives up last, and its rest is out first
      final results = await Future.wait([
        _managerOf(fake).printTicket(_ticket, confirmWithin: _wait),
        _managerOf(fake)
            .printTicket(List.filled(600, 0x7A), confirmWithin: _wait * 2),
      ]);
      expect(results.map((result) => result.msg), [_notFinished, _notFinished]);

      fake.changePaper();
      final result = await printer
          .printTicket([1], confirmWithin: const Duration(seconds: 5));
      expect(result.msg, 'Success');
      expect(fake.printed, hasLength(3601));
      expect(fake.printed.last, 1);
    });

    test('stops again while the next ticket waits for the rest', () async {
      // The rest needs two seconds
      fake
        ..paperFor = 1000
        ..timePerLine = const Duration(milliseconds: 100);
      final first = await printer.printTicket(_ticket, confirmWithin: _wait);
      expect(first.msg, _notFinished);

      fake.changePaper();
      final result = printer.printTicket([1], confirmWithin: _wait);
      await waitUntil(() => fake.printed.length >= 2000);
      fake.paperFor = 0;
      expect((await result).msg, _notReady);

      fake.changePaper();
      final next = await printer
          .printTicket([2], confirmWithin: const Duration(seconds: 5));
      expect(next.msg, 'Success');
      expect(fake.printed, [..._ticket, 2]);
    });

    test('cuts off connections while the rest of a ticket waits', () async {
      fake
        ..places = 1
        ..paperFor = 1000;
      final first = await printer.printTicket(_ticket, confirmWithin: _wait);
      expect(first.msg, _notFinished);
      expect((await printer.checkPrinter(timeout: _wait)).msg, _notReady);
      final next = await printer.printTicket([1], confirmWithin: _wait);
      expect(next.msg, _notReady);

      fake.changePaper();
      await waitUntil(() => fake.printed.length == _ticket.length);
      final result = await printer.printTicket([1], confirmWithin: _wait);
      expect(result.msg, 'Success');
      expect(fake.printed, [..._ticket, 1]);
    });

    for (final isDisconnect in [true, false]) {
      test(
          'still prints a ticket without a check'
          '${isDisconnect ? '' : ', and the connection is open'}', () async {
        // It needs more than a second
        printingTime = (bytes) => Duration(milliseconds: bytes);
        fake.timePerLine = const Duration(milliseconds: 45);
        final first =
            await printer.printTicket(_ticket, isDisconnect: isDisconnect);
        expect(first.msg, 'Success');

        // Apps make a new one for every ticket
        final next = isDisconnect ? _managerOf(fake) : printer;
        final result = await next
            .printTicket([1], confirmWithin: const Duration(seconds: 5));
        expect(result.msg, 'Success');
        expect(fake.questionsAt, [_ticket.length],
            reason: 'earlier it gets into the ticket');
        expect(fake.printed, [..._ticket, 1]);
      });
    }

    test('still prints two tickets without a check', () async {
      printingTime = (bytes) => Duration(milliseconds: bytes);
      fake.timePerLine = const Duration(milliseconds: 45);
      // The short one is taken first
      await _managerOf(fake).printTicket(_ticket);
      await _managerOf(fake).printTicket(List.filled(500, 0x7A));
      final result = await printer
          .printTicket([1], confirmWithin: const Duration(seconds: 5));
      expect(result.msg, 'Success');
      expect(fake.printed, hasLength(3501));
      expect(fake.printed.last, 1);
    });

    test('still prints two tickets without a check from one connection',
        () async {
      // Together they need 2 seconds, and one of them gets 1.5 seconds
      printingTime = (bytes) => Duration(milliseconds: bytes ~/ 2);
      fake
        ..lineLength = 500
        ..timePerLine = const Duration(milliseconds: 170);
      await printer.printTicket(_ticket, isDisconnect: false);
      await printer.printTicket(_ticket, isDisconnect: false);
      final result = await printer
          .printTicket([1], confirmWithin: const Duration(seconds: 5));
      expect(result.msg, 'Success');
      expect(fake.questionsAt, [2 * _ticket.length],
          reason: 'earlier it gets into the second ticket');
      expect(fake.printed, [..._ticket, ..._ticket, 1]);
    });

    test('waits for paper with a ticket without a check', () async {
      printingTime = (_) => const Duration(minutes: 5);
      fake.paperFor = 0;
      await printer.printTicket(_ticket);
      final result = await printer.printTicket([1], confirmWithin: _wait);
      expect(result.msg, _notReady);
    });

    test('is asked again when the rest is out', () async {
      fake.paperFor = 1000;
      await printer.printTicket(_ticket, confirmWithin: _wait);
      fake.changePaper();
      await waitUntil(() => fake.printed.length == _ticket.length);
      await printer.checkPrinter(timeout: _wait);
      expect(fake.questionsAt, [0, _ticket.length]);
    });

    test('gets the rest although the app was closed', () async {
      // Inside of one computer the printer alone takes up to 700 KB
      final ticket = List.filled(1200000, 0x41);
      fake.paperFor = 1000;
      printingTime = (_) => Duration.zero;
      final connection = await CheckedConnection.open(
          '127.0.0.1', fake.port, _wait, PrinterHabits());
      expect(await connection.print(ticket, _wait), PosPrintResult.notFinished);

      // The system does the same with the sockets of an app that is closed
      await Future<void>.delayed(const Duration(milliseconds: 100));
      connection.drop();
      fake.changePaper();
      await waitUntil(() => fake.printed.length == ticket.length);
      expect(fake.printed.length, ticket.length);
    });

    test('is switched off and on after an unfinished ticket', () async {
      fake.paperFor = 1000;
      final first = await printer.printTicket(_ticket, confirmWithin: _wait);
      expect(first.msg, _notFinished);

      fake
        ..restart()
        ..printed.clear();
      expect((await printer.checkPrinter(timeout: _wait)).msg, 'Success');
      final second = await printer.printTicket([1], confirmWithin: _wait);
      expect(second.msg, 'Success');

      final watch = Stopwatch()..start();
      const wait = Duration(minutes: 1);
      final third = await printer.printTicket([2], confirmWithin: wait);
      expect(third.msg, 'Success');
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)),
          reason: 'the lost rest is only waited for once');
      expect(fake.printed, [1, 2]);
    });

    test('is switched off and on after every unfinished ticket', () async {
      final before = openDescriptors();
      for (var i = 0; i < 3; i++) {
        fake.paperFor = 1000;
        final first = await printer.printTicket(_ticket, confirmWithin: _wait);
        expect(first.msg, _notFinished);
        fake.restart();
        final next = await printer.printTicket([1], confirmWithin: _wait);
        expect(next.msg, 'Success');
      }
      // The printer is in the same process and does not close the old ones
      await waitUntil(
          () => openDescriptors() <= before + 3, const Duration(seconds: 5));
      expect(openDescriptors(), lessThanOrEqualTo(before + 3));
    }, onPlatform: const {'windows': Skip('Has no /dev/fd')});

    test('ends every connection with a reset', () async {
      fake.endsWithReset = true;
      for (var i = 0; i < 2; i++) {
        final result = await printer.printTicket(_ticket, confirmWithin: _wait);
        expect(result.msg, 'Success');
      }
      expect(fake.printed, [..._ticket, ..._ticket]);

      fake.paperFor = 1000;
      final result = await printer.printTicket(_ticket, confirmWithin: _wait);
      expect(result.msg, _notFinished);
    });

    test('ends with a reset before the end of the ticket', () async {
      fake
        ..endsWithReset = true
        ..closesAfter = 1000;
      final ticket = List.filled(3000000, 0x41);
      final result = await printer.printTicket(ticket, confirmWithin: _wait);
      expect(result.msg, 'Error. Connection lost. Check what is printed');
    });

    test('closes every connection at once', () async {
      fake.closesAtOnce = true;
      final before = openDescriptors();
      for (var i = 0; i < 10; i++) {
        expect((await printer.checkPrinter(timeout: _wait)).msg, _notReady);
      }
      await waitUntil(() => openDescriptors() <= before);
      expect(openDescriptors(), lessThanOrEqualTo(before));
    }, onPlatform: const {'windows': Skip('Has no /dev/fd')});

    test('cuts off the connection while it is asked', () async {
      for (final error in const [
        OSError('Connection reset by peer', 54), // macOS, iOS
        OSError('Connection reset by peer', 104), // Linux, Android
        OSError('Connection reset by peer', 10054), // Windows
        OSError('Broken pipe', 32),
      ]) {
        await IOOverrides.runZoned(() async {
          final printer = PrinterNetworkManager('printer', statusPort: null);
          final result = await printer.checkPrinter();
          expect(result.msg, _notReady, reason: '$error');
        },
            socketConnect: (host, port,
                    {sourceAddress, sourcePort = 0, timeout}) async =>
                FailingSocket(error, const Duration(milliseconds: 10)));
      }
    });

    for (final (error, message) in [
      (const OSError('Network is down', 50), 'Error. Printer not reachable'),
      (
        const OSError('Operation timed out', 60),
        'Error. Printer connection timeout'
      ),
      (
        const OSError('Software caused connection abort', 103),
        'Error. Socket error'
      ),
    ]) {
      for (final after in const [100, 800]) {
        test('is not reachable any more after $after ms: ${error.message}',
            () async {
          await IOOverrides.runZoned(() async {
            const wait = Duration(seconds: 5);
            final printer = PrinterNetworkManager('printer', statusPort: null);
            expect((await printer.checkPrinter(timeout: wait)).msg, message);
            final result = await printer.printTicket(_ticket,
                confirmWithin: const Duration(seconds: 5));
            expect(result.msg, message);
          },
              socketConnect: (host, port,
                      {sourceAddress, sourcePort = 0, timeout}) async =>
                  FailingSocket(error, Duration(milliseconds: after)));
        });
      }
    }
  });
}
