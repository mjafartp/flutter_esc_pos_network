import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_esc_pos_network/flutter_esc_pos_network.dart';

import 'support/helpers.dart';

void main() {
  group('PosPrintResult', () {
    test('success message', () {
      expect(PosPrintResult.success.msg, 'Success');
    });

    test('timeout message', () {
      expect(PosPrintResult.timeout.msg, 'Error. Printer connection timeout');
    });

    test('printerConnected message', () {
      expect(
          PosPrintResult.printerConnected.msg, 'Error. Printer not connected');
    });

    test('ticketEmpty message', () {
      expect(PosPrintResult.ticketEmpty.msg, 'Error. Ticket is empty');
    });

    test('printInProgress message', () {
      expect(PosPrintResult.printInProgress.msg,
          'Error. Another print in progress');
    });

    test('scanInProgress message', () {
      expect(PosPrintResult.scanInProgress.msg,
          'Error. Printer scanning in progress');
    });

    test('connectionRefused message', () {
      expect(PosPrintResult.connectionRefused.msg,
          'Error. Printer connection refused');
    });

    test('socketError message', () {
      expect(PosPrintResult.socketError.msg, 'Error. Socket error');
    });

    test('disconnectError message', () {
      expect(PosPrintResult.disconnectError.msg,
          'Error. Connection lost. Check what is printed');
    });

    test('hostNotFound message', () {
      expect(
          PosPrintResult.hostNotFound.msg, 'Error. Printer address not found');
    });

    test('hostUnreachable message', () {
      expect(
          PosPrintResult.hostUnreachable.msg, 'Error. Printer not reachable');
    });

    test('each result has unique value', () {
      final results = [
        PosPrintResult.success,
        PosPrintResult.timeout,
        PosPrintResult.printerConnected,
        PosPrintResult.ticketEmpty,
        PosPrintResult.printInProgress,
        PosPrintResult.scanInProgress,
        PosPrintResult.connectionRefused,
        PosPrintResult.socketError,
        PosPrintResult.disconnectError,
        PosPrintResult.hostNotFound,
        PosPrintResult.hostUnreachable,
      ];
      final values = results.map((r) => r.value).toSet();
      expect(values.length, results.length);
    });
  });

  group('PrinterNetworkManager', () {
    test('constructor sets default values', () {
      final printer = PrinterNetworkManager('192.168.1.100');
      expect(printer.isConnected, false);
    });

    test('constructor accepts custom port and timeout', () {
      final printer = PrinterNetworkManager(
        '192.168.1.100',
        port: 9200,
        timeout: const Duration(seconds: 10),
      );
      expect(printer.isConnected, false);
    });

    test('connect to unreachable host returns timeout', () async {
      final printer = PrinterNetworkManager(
        '192.168.254.254',
        timeout: const Duration(seconds: 1),
      );
      final result = await printer.connect();
      expect(result.value, isNot(PosPrintResult.success.value));
      expect(printer.isConnected, false);
    });

    test('connect to invalid host returns error', () async {
      final printer = PrinterNetworkManager(
        '0.0.0.0',
        port: 1,
        timeout: const Duration(seconds: 1),
      );
      final result = await printer.connect();
      expect(result.value, isNot(PosPrintResult.success.value));
      expect(printer.isConnected, false);
    });

    test('printTicket with empty data returns ticketEmpty', () async {
      final printer = PrinterNetworkManager('192.168.1.100');
      final result = await printer.printTicket([]);
      expect(result, PosPrintResult.ticketEmpty);
    });

    test('printTicket without connection attempts reconnect', () async {
      final printer = PrinterNetworkManager(
        '192.168.254.254',
        timeout: const Duration(seconds: 1),
      );
      final result = await printer.printTicket([1, 2, 3]);
      // Should fail because host is unreachable
      expect(result.value, isNot(PosPrintResult.success.value));
    });

    test('disconnect when not connected succeeds', () async {
      final printer = PrinterNetworkManager('192.168.1.100');
      final result = await printer.disconnect();
      expect(result, PosPrintResult.success);
      expect(printer.isConnected, false);
    });

    test('disconnect with timeout delays', () async {
      final printer = PrinterNetworkManager('192.168.1.100');
      final stopwatch = Stopwatch()..start();
      await printer.disconnect(timeout: const Duration(milliseconds: 200));
      stopwatch.stop();
      expect(stopwatch.elapsedMilliseconds, greaterThanOrEqualTo(150));
    });
  });

  group('connect tells why it failed', () {
    Future<PosPrintResult> connectTo(
      String host, {
      int port = 9100,
      Duration timeout = const Duration(seconds: 20),
    }) async {
      final printer = PrinterNetworkManager(host, port: port, timeout: timeout);
      final result = await printer.connect();
      expect(printer.isConnected, false);
      return result;
    }

    test('nothing listens on the port', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = server.port;
      await server.close();

      final result = await connectTo('127.0.0.1', port: port);
      expect(result, PosPrintResult.connectionRefused);
    });

    test('the printer does not answer', () async {
      // Nobody accepts these connections. Once the queue is full, the next one
      // gets no answer at all.
      final server =
          await ServerSocket.bind(InternetAddress.loopbackIPv4, 0, backlog: 1);
      const wait = Duration(milliseconds: 500);
      final queue = <Socket>[];
      try {
        while (queue.length < 20) {
          queue.add(
              await Socket.connect('127.0.0.1', server.port, timeout: wait));
        }
      } on SocketException {
        // full
      }

      final result =
          await connectTo('127.0.0.1', port: server.port, timeout: wait);
      expect(result, PosPrintResult.timeout);

      for (final socket in queue) {
        socket.destroy();
      }
      await server.close();
    }, testOn: '!windows');

    test('the name is unknown', () async {
      final result = await connectTo('no-such-printer.invalid');
      expect(result, PosPrintResult.hostNotFound);
    });

    test('the IP address is mistyped', () async {
      final result = await connectTo('192.168.1.300');
      expect(result, PosPrintResult.hostNotFound);
    });

    test('there is no route to the address', () async {
      // A link-local address without its interface. macOS refuses it at once.
      final result = await connectTo('fe80::1');
      expect(result, PosPrintResult.hostUnreachable);
    }, testOn: 'mac-os');

    test('printTicket passes the reason on', () async {
      final printer = PrinterNetworkManager('192.168.1.300');
      final result = await printer.printTicket([1, 2, 3]);
      expect(result, PosPrintResult.hostNotFound);
    });

    // Every system has its own numbers: errno.h on macOS and iOS, errno.h on
    // Linux and Android, WinError.h and Winsock2.h on Windows.
    const numbers = {
      PosPrintResult.connectionRefused: [61, 111, 1225, 10061],
      PosPrintResult.hostUnreachable: [
        ...[50, 51, 64, 65],
        ...[100, 101, 112, 113],
        ...[1231, 1232, 10050, 10051, 10064, 10065],
      ],
      PosPrintResult.timeout: [60, 110, 121, 10060],
      // not permitted, permission denied, too many open files
      PosPrintResult.socketError: [1, 13, 24, 10013],
    };

    Future<PosPrintResult> connectWithError(SocketException error) {
      return IOOverrides.runZoned(
        () => connectTo('192.168.1.100'),
        socketConnect: (host, port,
                {sourceAddress, int sourcePort = 0, Duration? timeout}) =>
            Future.error(error),
      );
    }

    numbers.forEach((expected, errorNumbers) {
      for (final number in errorNumbers) {
        test('error number $number is "${expected.msg}"', () async {
          final result = await connectWithError(SocketException(
            'Connection failed',
            osError: OSError('', number),
          ));
          expect(result, expected);
        });
      }
    });

    test('a timeout without an error number, as in Dart 3.2', () async {
      final result = await connectWithError(const SocketException(
          'Connection timed out, host: 192.168.1.100, port: 9100'));
      expect(result, PosPrintResult.timeout);
    });
  });

  group('PrinterNetworkManager with mock server', () {
    late ServerSocket server;
    late int serverPort;

    setUp(() async {
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      serverPort = server.port;
    });

    tearDown(() async {
      await server.close();
    });

    test('connect to local server succeeds', () async {
      final printer = PrinterNetworkManager(
        '127.0.0.1',
        port: serverPort,
      );
      final result = await printer.connect();
      expect(result, PosPrintResult.success);
      expect(printer.isConnected, true);
      await printer.disconnect();
      expect(printer.isConnected, false);
    });

    test('multiple connect calls do not leak sockets', () async {
      final printer = PrinterNetworkManager(
        '127.0.0.1',
        port: serverPort,
      );

      // Connect multiple times - each should close the previous socket
      final result1 = await printer.connect();
      expect(result1, PosPrintResult.success);

      final result2 = await printer.connect();
      expect(result2, PosPrintResult.success);

      final result3 = await printer.connect();
      expect(result3, PosPrintResult.success);

      // Clean up
      await printer.disconnect();
      expect(printer.isConnected, false);
    });

    test('printTicket sends data and disconnects', () async {
      final completer = Completer<List<int>>();
      server.listen((socket) {
        final data = <int>[];
        socket.listen(
          (chunk) => data.addAll(chunk),
          onDone: () => completer.complete(data),
        );
      });

      final printer = PrinterNetworkManager(
        '127.0.0.1',
        port: serverPort,
      );

      final testData = [0x1B, 0x40, 0x48, 0x65, 0x6C, 0x6C, 0x6F];
      final result = await printer.printTicket(testData);
      expect(result, PosPrintResult.success);
      expect(printer.isConnected, false);

      final received = await completer.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => <int>[],
      );
      expect(received, testData);
    });

    test('printTicket with isDisconnect=false keeps connection', () async {
      server.listen((socket) {
        socket.listen((_) {});
      });

      final printer = PrinterNetworkManager(
        '127.0.0.1',
        port: serverPort,
      );

      final result = await printer.printTicket(
        [1, 2, 3],
        isDisconnect: false,
      );
      expect(result, PosPrintResult.success);
      expect(printer.isConnected, true);

      // Clean up
      await printer.disconnect();
    });

    test('connect then disconnect lifecycle', () async {
      server.listen((socket) {
        socket.listen((_) {});
      });

      final printer = PrinterNetworkManager(
        '127.0.0.1',
        port: serverPort,
      );

      // Full lifecycle
      expect(printer.isConnected, false);

      final connectResult = await printer.connect();
      expect(connectResult, PosPrintResult.success);
      expect(printer.isConnected, true);

      final disconnectResult = await printer.disconnect();
      expect(disconnectResult, PosPrintResult.success);
      expect(printer.isConnected, false);
    });

    test('disconnect after server closes handles gracefully', () async {
      server.listen((socket) {
        socket.listen((_) {});
      });

      final printer = PrinterNetworkManager(
        '127.0.0.1',
        port: serverPort,
      );

      await printer.connect();
      expect(printer.isConnected, true);

      // Close server before disconnect
      await server.close();

      // Disconnect should handle error gracefully
      final result = await printer.disconnect();
      // Should succeed or return disconnectError, but not throw
      expect(
        result.value,
        anyOf(
          PosPrintResult.success.value,
          PosPrintResult.disconnectError.value,
        ),
      );
      expect(printer.isConnected, false);
    });

    test('printTicket auto-connects when not connected', () async {
      server.listen((socket) {
        final data = <int>[];
        socket.listen((chunk) => data.addAll(chunk));
      });

      final printer = PrinterNetworkManager(
        '127.0.0.1',
        port: serverPort,
      );

      // Don't call connect() explicitly
      expect(printer.isConnected, false);
      final result = await printer.printTicket([0x1B, 0x40]);
      expect(result, PosPrintResult.success);
    });

    test('tickets leave no open sockets behind', () async {
      // Like a printer: closes its side as soon as the sender is done.
      server.listen((socket) {
        socket.listen((_) {}, onDone: socket.close);
      });
      final printer = PrinterNetworkManager('127.0.0.1', port: serverPort);

      final before = openDescriptors();
      for (var i = 0; i < 20; i++) {
        await printer.connect();
        expect(await printer.printTicket([1, 2, 3]), PosPrintResult.success);
        await printer.disconnect();
      }
      await waitUntil(() => openDescriptors() <= before);
      // Not exactly zero, other parts of the test runner open files as well.
      expect(openDescriptors() - before, lessThan(10));
    }, testOn: '!windows');

    test('an empty ticket closes the connection', () async {
      final closed = Completer<void>();
      server.listen((socket) {
        socket.listen((_) {}, onDone: () {
          socket.close();
          closed.complete();
        });
      });
      final printer = PrinterNetworkManager('127.0.0.1', port: serverPort);

      await printer.connect();
      expect(await printer.printTicket([]), PosPrintResult.ticketEmpty);
      expect(printer.isConnected, false);
      await closed.future.timeout(const Duration(seconds: 2));
    });

    test('an empty ticket keeps the connection with isDisconnect=false',
        () async {
      server.listen((socket) => socket.listen((_) {}, onDone: socket.close));
      final printer = PrinterNetworkManager('127.0.0.1', port: serverPort);

      await printer.connect();
      expect(await printer.printTicket([], isDisconnect: false),
          PosPrintResult.ticketEmpty);
      expect(printer.isConnected, true);
      await printer.disconnect();
    });

    test('connect calls at the same time leave one connection', () async {
      final open = <Socket>{};
      var connections = 0;
      server.listen((socket) {
        connections++;
        open.add(socket);
        socket.listen((_) {}, onDone: () {
          open.remove(socket);
          socket.close();
        });
      });
      final printer = PrinterNetworkManager('127.0.0.1', port: serverPort);

      await printer.connect();
      final results = await Future.wait(
          [printer.connect(), printer.connect(), printer.connect()]);
      expect(results, everyElement(PosPrintResult.success));
      expect(printer.isConnected, true);
      await waitUntil(() => connections == 4 && open.length == 1);
      expect(open, hasLength(1));

      await printer.disconnect();
      await waitUntil(() => open.isEmpty);
      expect(open, isEmpty);
    });

    test('a ticket is not lost after the printer closed the connection',
        () async {
      var connections = 0;
      final received = <int>[];
      server.listen((socket) {
        final isFirst = ++connections == 1;
        socket.listen((data) {
          received.addAll(data);
          // Printers close an idle connection. This one is not patient.
          if (isFirst) socket.destroy();
        });
      });
      final printer = PrinterNetworkManager('127.0.0.1', port: serverPort);

      expect(await printer.printTicket([1], isDisconnect: false),
          PosPrintResult.success);
      await waitUntil(() => !printer.isConnected);
      expect(await printer.printTicket([2]), PosPrintResult.success);
      await waitUntil(() => received.length == 2);
      expect(received, [1, 2]);
    });

    test('the next ticket is printed after the printer reset the connection',
        () async {
      var connections = 0;
      final received = <int>[];
      server.listen((socket) {
        final isFirst = ++connections == 1;
        socket.listen((data) {
          received.addAll(data);
          if (isFirst) reset(socket);
        });
      });
      final printer = PrinterNetworkManager('127.0.0.1', port: serverPort);

      expect(await printer.printTicket([1], isDisconnect: false),
          PosPrintResult.success);
      await waitUntil(() => !printer.isConnected);
      final result =
          await printer.printTicket([2]).timeout(const Duration(seconds: 5));
      expect(result, PosPrintResult.success);
      await waitUntil(() => received.length == 2);
      expect(received, [1, 2]);
    }, testOn: '!windows');

    test('disconnect tells once that an earlier connection failed', () async {
      var connections = 0;
      final received = <int>[];
      server.listen((socket) {
        final isFirst = ++connections == 1;
        socket.listen((data) => isFirst ? reset(socket) : received.addAll(data),
            onDone: isFirst ? null : socket.close);
      });
      final printer = PrinterNetworkManager('127.0.0.1', port: serverPort);

      // Too long to be sent before the printer stops
      final ticket = Uint8List(3000000);
      expect(await printer.printTicket(ticket, isDisconnect: false),
          PosPrintResult.success);
      await waitUntil(() => !printer.isConnected);
      expect(await printer.printTicket([2], isDisconnect: false),
          PosPrintResult.success);
      expect(await printer.disconnect(), PosPrintResult.disconnectError);
      await waitUntil(() => received.isNotEmpty);
      expect(received, [2]);

      expect(await printer.disconnect(), PosPrintResult.success);
    }, testOn: '!windows');

    test('an empty ticket does not hide that an earlier one was lost',
        () async {
      server.listen((socket) => socket.listen((_) => reset(socket)));
      final printer = PrinterNetworkManager('127.0.0.1', port: serverPort);

      expect(await printer.printTicket([1], isDisconnect: false),
          PosPrintResult.success);
      await waitUntil(() => !printer.isConnected);
      expect(await printer.printTicket([]), PosPrintResult.ticketEmpty);
      expect(await printer.disconnect(), PosPrintResult.disconnectError);
      expect(await printer.disconnect(), PosPrintResult.success);
    }, testOn: '!windows');

    test('connect does not wait long for a ticket that is not sent yet',
        () async {
      final sockets = <Socket>[];
      server.listen(sockets.add); // Reads nothing, like without paper
      final printer = PrinterNetworkManager('127.0.0.1', port: serverPort);
      const size = 3000000;
      await printer.printTicket(Uint8List(size), isDisconnect: false);

      final result = await printer
          .connect(timeout: const Duration(milliseconds: 200))
          .timeout(const Duration(seconds: 3));
      expect(result, PosPrintResult.success);

      // It is still sent when the printer goes on
      await waitUntil(() => sockets.length == 2);
      var received = 0;
      sockets[0]
          .listen((data) => received += data.length, onDone: sockets[0].close);
      sockets[1].listen((_) {}, onDone: sockets[1].close);
      await waitUntil(() => received == size);
      expect(received, size);
      expect(await printer.disconnect(), PosPrintResult.success);
    });

    test('disconnect answers after the printer reset the connection', () async {
      server.listen((socket) {
        socket.listen((_) => reset(socket));
      });
      final printer = PrinterNetworkManager('127.0.0.1', port: serverPort);

      expect(await printer.printTicket([1], isDisconnect: false),
          PosPrintResult.success);
      await waitUntil(() => !printer.isConnected);
      final result =
          await printer.disconnect().timeout(const Duration(seconds: 5));
      expect(result, PosPrintResult.disconnectError);
      expect(printer.isConnected, false);
    }, testOn: '!windows');

    test('a long ticket reaches a slow printer that sends its status',
        () async {
      final received = BytesBuilder();
      final done = Completer<void>();
      server.listen((socket) {
        late final StreamSubscription<Uint8List> subscription;
        subscription = socket.listen((data) {
          received.add(data);
          socket.add([0x14, 0x00, 0x00, 0x0F]);
          subscription
              .pause(Future<void>.delayed(const Duration(milliseconds: 5)));
        }, onDone: () {
          socket.destroy();
          done.complete();
        });
      });
      final printer = PrinterNetworkManager('127.0.0.1', port: serverPort);
      final ticket =
          Uint8List.fromList(List.generate(1024 * 1024, (i) => i * 7 % 251));

      expect(await printer.printTicket(ticket), PosPrintResult.success);
      await done.future;
      expect(received.takeBytes(), ticket);
    });
  });
}
