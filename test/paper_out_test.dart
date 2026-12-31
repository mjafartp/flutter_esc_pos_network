import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_esc_pos_network/flutter_esc_pos_network.dart';
import 'package:flutter_esc_pos_network/src/checked_connection.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_printer.dart';
import 'support/helpers.dart';

const _wait = Duration(milliseconds: 600);

final _ticket = List<int>.generate(3000, (i) => 0x20 + i % 64);

const _paperOut = 'Error. Printer is out of paper';
const _coverOpen = 'Error. Printer cover is open';
const _notReady = 'Error. Printer is not ready. Check the paper and the cover';
const _notFinished =
    'Error. Ticket is not finished. Check the paper and the cover';

PrinterNetworkManager _managerOf(FakePrinter fake) =>
    PrinterNetworkManager('127.0.0.1',
        port: fake.port, statusPort: fake.statusPort);

void main() {
  final realPrintingTime = printingTime;
  setUp(() => printingTime = (bytes) => Duration(milliseconds: bytes ~/ 10));
  tearDown(() => printingTime = realPrintingTime);

  test('the new results have messages and values of their own', () {
    expect(PosPrintResult.paperOut.msg, _paperOut);
    expect(PosPrintResult.coverOpen.msg, _coverOpen);
    expect(PosPrintResult.notReady.msg, _notReady);
    expect(PosPrintResult.notFinished.msg, _notFinished);
    expect({
      for (final result in [
        PosPrintResult.paperOut,
        PosPrintResult.coverOpen,
        PosPrintResult.notReady,
        PosPrintResult.notFinished,
      ])
        result.value
    }, {
      12,
      13,
      14,
      15
    });
  });

  for (final kind in FakeKind.values) {
    final answers = kind != FakeKind.silent;
    group(kind.description, () {
      late FakePrinter fake;
      late PrinterNetworkManager printer;

      setUp(() async {
        fake = await FakePrinter.start(kind);
        printer = _managerOf(fake);
      });
      tearDown(() => fake.stop());

      test('is ready with paper, and checkPrinter prints nothing', () async {
        expect((await printer.checkPrinter(timeout: _wait)).msg, 'Success');
        expect(fake.printed, isEmpty);
      });

      test('is checked before the ticket is sent', () async {
        fake.paperFor = 0;
        final result = await printer.printTicket(_ticket, confirmWithin: _wait);
        expect(result.msg, answers ? _paperOut : _notReady);

        fake.changePaper();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(fake.printed, isEmpty, reason: 'nothing may come out later');
      });

      test('gets the whole ticket once', () async {
        final result = await printer.printTicket(_ticket, confirmWithin: _wait);
        expect(result.msg, 'Success');
        expect(fake.printed, _ticket);
      });

      test('runs out of paper in the middle of the ticket', () async {
        fake.paperFor = 1000;
        final result = await printer.printTicket(_ticket, confirmWithin: _wait);
        expect(result.msg, _notFinished);
        expect(fake.printed, _ticket.take(1000));

        fake.changePaper();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(fake.printed, _ticket, reason: 'the rest must follow');
      });

      test('gets new paper while the check waits', () async {
        fake.paperFor = 0;
        final result = printer.checkPrinter(timeout: _wait);
        Timer(const Duration(milliseconds: 200), fake.changePaper);
        expect((await result).msg, answers ? _paperOut : 'Success');
      });

      test('has its cover open', () async {
        fake.isCoverOpen = true;
        final result = await printer.checkPrinter(timeout: _wait);
        expect(result.msg, answers ? _coverOpen : _notReady);
      });

      test('has another error', () async {
        fake.hasError = true;
        final result = await printer.checkPrinter(timeout: _wait);
        expect(result.msg, _notReady);
      });

      test('may need longer for a long ticket', () async {
        // 40 times 25 ms are longer than confirmWithin
        fake.timePerLine = const Duration(milliseconds: 25);
        printingTime = (bytes) => Duration(milliseconds: bytes ~/ 2);
        final ticket = _ticket + _ticket.take(1000).toList();
        final result = await printer.printTicket(ticket,
            confirmWithin: const Duration(milliseconds: 300));
        expect(result.msg, 'Success');
        expect(fake.printed, ticket);
      });

      test('is switched off in the middle of the ticket', () async {
        fake.timePerLine = const Duration(milliseconds: 50);
        printingTime = (bytes) => Duration(milliseconds: bytes ~/ 2);
        final result = printer.printTicket(_ticket, confirmWithin: _wait);
        await waitUntil(() => fake.printed.length > 500);
        await fake.stop();
        expect((await result).msg,
            'Error. Connection lost. Check what is printed');
      });

      test('gets the ticket once after connect()', () async {
        expect((await printer.connect()).msg, 'Success');
        final result = await printer.printTicket(_ticket, confirmWithin: _wait);
        expect(result.msg, 'Success');
        expect(fake.printed, _ticket);
        expect(printer.isConnected, false);
      });

      test('gets one ticket after the other', () async {
        for (var i = 0; i < 3; i++) {
          final result =
              await printer.printTicket([i, i, i], confirmWithin: _wait);
          expect(result.msg, 'Success');
        }
        expect(fake.printed, [0, 0, 0, 1, 1, 1, 2, 2, 2]);
      });

      test('does one thing at a time', () async {
        final ticket = printer.printTicket(_ticket, confirmWithin: _wait);
        expect((await printer.checkPrinter()).msg,
            'Error. Another print in progress');
        expect((await ticket).msg, 'Success');

        final check = printer.checkPrinter(timeout: _wait);
        expect((await printer.printTicket(_ticket)).msg,
            'Error. Another print in progress');
        expect((await check).msg, 'Success');
      });

      test('gets nothing from an empty ticket', () async {
        final result = await printer.printTicket([], confirmWithin: _wait);
        expect(result, PosPrintResult.ticketEmpty);
      });

      test('leaves no open sockets behind', () async {
        await printer.printTicket(_ticket, confirmWithin: _wait);
        await waitUntil(() => false, const Duration(milliseconds: 100));
        final before = openDescriptors();
        for (var i = 0; i < 3; i++) {
          await printer.checkPrinter(timeout: _wait);
          await printer.printTicket(_ticket, confirmWithin: _wait);
        }
        fake.isCoverOpen = true;
        for (var i = 0; i < 3; i++) {
          await printer.printTicket(_ticket,
              confirmWithin: const Duration(milliseconds: 20));
        }
        fake.isCoverOpen = false;
        await waitUntil(() => openDescriptors() <= before);
        expect(openDescriptors(), lessThanOrEqualTo(before));
      }, onPlatform: const {'windows': Skip('Has no /dev/fd')});
    });
  }

  group('A printer that answers', () {
    late FakePrinter fake;
    late PrinterNetworkManager printer;

    setUp(() async {
      fake = await FakePrinter.start(FakeKind.answers);
      printer = _managerOf(fake);
    });
    tearDown(() => fake.stop());

    test('tells at once that it has no paper', () async {
      fake.paperFor = 0;
      final watch = Stopwatch()..start();
      await printer.checkPrinter(timeout: const Duration(minutes: 1));
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('tells soon that the paper ran out in the middle', () async {
      fake.paperFor = 1000;
      final watch = Stopwatch()..start();
      final result = await printer.printTicket(_ticket,
          confirmWithin: const Duration(minutes: 1));
      expect(result.msg, _notFinished);
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('sends its status without a question', () async {
      fake.hasAutomaticStatus = true;
      fake.paperFor = 1000;
      final result = await printer.printTicket(_ticket, confirmWithin: _wait);
      expect(result.msg, _notFinished);
    });

    test('does not know GS r', () async {
      fake.knowsGsR = false;
      final result = await printer.printTicket(_ticket, confirmWithin: _wait);
      expect(result.msg, 'Success');
      await waitUntil(() => fake.printed.length >= _ticket.length);
      expect(fake.printed, _ticket);
    });

    test('runs out of paper and does not know GS r', () async {
      fake.knowsGsR = false;
      fake.paperFor = 1000;
      final result = await printer.printTicket(_ticket, confirmWithin: _wait);
      expect(result.msg, _notFinished);

      fake.changePaper();
      await waitUntil(() => fake.printed.length >= _ticket.length);
      expect(fake.printed, _ticket, reason: 'the rest must follow');
    });

    test('is far away', () async {
      fake.latency = const Duration(milliseconds: 800);
      const wait = Duration(seconds: 3);
      expect((await printer.checkPrinter(timeout: wait)).msg, 'Success');
      fake.paperFor = 0;
      expect((await printer.checkPrinter(timeout: wait)).msg, _notReady);
    });

    test('finds questions in a picture by chance', () async {
      const picture = [1, 0x10, 0x04, 0x02, 2, 0x10, 0x04, 0x04, 3];
      final result = await printer.printTicket(picture, confirmWithin: _wait);
      expect(result.msg, 'Success');
      expect(fake.printed, [1, 2, 3]);
    });
  });

  group('A printer that says nothing', () {
    late FakePrinter fake;
    late PrinterNetworkManager printer;

    setUp(() async {
      fake = await FakePrinter.start(FakeKind.silent);
      printer = _managerOf(fake);
    });
    tearDown(() => fake.stop());

    test('has its place back after every check without paper', () async {
      fake.paperFor = 0;
      for (var i = 1; i <= 5; i++) {
        final result = await printer.checkPrinter(
            timeout: const Duration(milliseconds: 50));
        expect(result.msg, _notReady);
        await waitUntil(() => fake.cutByApp == i);
        expect(fake.cutByApp, i);
      }
    });

    test('cuts off connections when too many wait', () async {
      fake.places = 2;
      fake.paperFor = 0;
      final others = [
        for (var i = 0; i < 2; i++)
          await Socket.connect('127.0.0.1', fake.port),
      ];
      // Often, because the cut can come while the connection is being opened
      for (var i = 0; i < 20; i++) {
        final watch = Stopwatch()..start();
        final result =
            await printer.checkPrinter(timeout: const Duration(seconds: 10));
        expect(result.msg, _notReady, reason: 'check ${i + 1}');
        expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      }
      expect(fake.cutByPrinter, 20);

      fake.changePaper();
      for (final other in others) {
        await other.close();
        await other.drain<void>();
      }
      final result = await printer.printTicket(_ticket, confirmWithin: _wait);
      expect(result.msg, 'Success');
      expect(fake.printed, _ticket);
    });

    test('can end every connection with a reset', () async {
      fake.endsWithReset = true;
      expect((await printer.checkPrinter(timeout: _wait)).msg, 'Success');
      fake.paperFor = 0;
      expect((await printer.checkPrinter(timeout: _wait)).msg, _notReady);
    });

    test('closes the connection before the end of the ticket', () async {
      fake.closesAfter = 1000;
      final ticket = List.filled(3000000, 0x41);
      final result = await printer.printTicket(ticket, confirmWithin: _wait);
      expect(result.msg, 'Error. Connection lost. Check what is printed');
    });

    // Inside of one computer the system alone takes up to 1 MB before a printer
    // that stands still is noticed. A real printer takes a few KB
    final longTicket =
        Uint8List.fromList(List<int>.generate(4000000, (i) => 0x20 + i % 64));

    test('stops in the middle of a long ticket', () async {
      printingTime = (bytes) => Duration(milliseconds: bytes ~/ 500);
      fake.paperFor = 1000;
      final watch = Stopwatch()..start();
      final result =
          await printer.printTicket(longTicket, confirmWithin: _wait);
      expect(result.msg, _notFinished);
      expect(watch.elapsed, lessThan(printingTime(longTicket.length)));

      fake.changePaper();
      await waitUntil(() => fake.printed.length >= longTicket.length,
          const Duration(seconds: 15));
      expect(listEquals(fake.printed, longTicket), true,
          reason: 'the rest must follow');
    });

    test('goes on with a long ticket', () async {
      const wait = Duration(seconds: 2);
      printingTime = (bytes) => Duration(milliseconds: bytes ~/ 1000);
      fake.lineLength = 20000;
      fake.timePerLine = const Duration(milliseconds: 25);
      final watch = Stopwatch()..start();
      final result = await printer.printTicket(longTicket, confirmWithin: wait);
      expect(result.msg, 'Success');
      expect(listEquals(fake.printed, longTicket), true);
      expect(watch.elapsed, greaterThan(wait + printingTime(1500000)));
    });
  });

  group('The status port', () {
    test('can belong to another program', () async {
      final other = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(other.close);
      var answer = <int>[];
      other.listen((socket) {
        socket.done.ignore();
        socket.listen((_) => socket.add(answer), onError: (_) {});
      });
      final fake = await FakePrinter.start(FakeKind.silent);
      addTearDown(fake.stop);
      final printer = PrinterNetworkManager('127.0.0.1',
          port: fake.port, statusPort: other.port);

      for (final text in ['', 'no', 'HTTP/1.1 400 Bad Request']) {
        answer = text.codeUnits;
        fake.changePaper();
        expect((await printer.checkPrinter(timeout: _wait)).msg, 'Success',
            reason: text);
        fake.paperFor = 0;
        expect((await printer.checkPrinter(timeout: _wait)).msg, _notReady,
            reason: text);
      }
    });

    // The table in the manual of these printers
    const examples = {
      'normal': ([0x14, 0x00, 0x00, 0x00], 'Success'),
      'cash drawer open': ([0x10, 0x00, 0x00, 0x00], 'Success'),
      'cover open': ([0x3C, 0x00, 0x00, 0x00], _coverOpen),
      'out of paper': ([0x1C, 0x00, 0x0C, 0x00], _paperOut),
      'too hot': ([0x1C, 0x40, 0x00, 0x00], _notReady),
      'cutter blocked': ([0x14, 0x28, 0x00, 0x00], _notReady),
      'feed button pressed': ([0x5C, 0x00, 0x00, 0x00], _notReady),
      'roll nearly empty': ([0x14, 0x00, 0x03, 0x00], 'Success'),
    };
    examples.forEach((name, example) {
      test('says $name', () async {
        final status = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(status.close);
        status.listen((socket) {
          socket.done.ignore();
          // In two parts, because a network may do that
          socket.listen((_) async {
            socket.add(example.$1.sublist(0, 1));
            await socket.flush();
            await Future<void>.delayed(const Duration(milliseconds: 20));
            socket.add(example.$1.sublist(1));
          }, onError: (_) {});
        });
        final fake = await FakePrinter.start(FakeKind.silent);
        addTearDown(fake.stop);
        final printer = PrinterNetworkManager('127.0.0.1',
            port: fake.port, statusPort: status.port);
        expect((await printer.checkPrinter(timeout: _wait)).msg, example.$2);
      });
    });
  });

  test('without a printer both functions tell why', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final printer =
        PrinterNetworkManager('127.0.0.1', port: server.port, statusPort: null);
    await server.close();
    expect(await printer.checkPrinter(), PosPrintResult.connectionRefused);
    expect(await printer.printTicket(_ticket, confirmWithin: _wait),
        PosPrintResult.connectionRefused);
  });
}
