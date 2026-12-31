# flutter_esc_pos_network

Prints receipts on ESC/POS thermal printers over Wi-Fi or Ethernet.

It works in Flutter apps for Android, iOS, Windows, Linux and macOS. It does not work on the web. For Bluetooth printers, use the [esc_pos_bluetooth](https://github.com/andrey-ushakov/esc_pos_bluetooth) library.

## Print a Receipt

[flutter_esc_pos_utils](https://github.com/mjafartp/flutter_esc_pos_utils) creates the receipt. It is installed together with this package.

```dart
import 'package:flutter_esc_pos_network/flutter_esc_pos_network.dart';
import 'package:flutter_esc_pos_utils/flutter_esc_pos_utils.dart';

Future<void> printReceipt() async {
  final profile = await CapabilityProfile.load();
  final generator = Generator(PaperSize.mm80, profile);
  final ticket = <int>[
    ...generator.reset(),
    ...generator.text('Align center',
        styles: const PosStyles(align: PosAlign.center)),
    ...generator.text('Bold text', styles: const PosStyles(bold: true)),
    ...generator.text('Text size 200%',
        styles: const PosStyles(
          height: PosTextSize.size2,
          width: PosTextSize.size2,
        )),
    ...generator.feed(2),
    ...generator.cut(),
  ];

  final printer = PrinterNetworkManager('192.168.1.100');
  final result = await printer.printTicket(ticket);
  print(result.msg);
}
```

`printTicket` connects, sends the ticket and disconnects. The default port is 9100, which most ESC/POS printers use. Set another one with `port:`.

For a complete example, see `example/main.dart`. More receipt commands are described in [flutter_esc_pos_utils](https://github.com/mjafartp/flutter_esc_pos_utils).

## Print Several Tickets

Keep the connection open with `isDisconnect: false`, and disconnect at the end:

```dart
import 'package:flutter_esc_pos_network/flutter_esc_pos_network.dart';

Future<void> printAll(List<List<int>> tickets) async {
  final printer = PrinterNetworkManager('192.168.1.100');
  for (final ticket in tickets) {
    final result = await printer.printTicket(ticket, isDisconnect: false);
    if (result != PosPrintResult.success) {
      print(result.msg);
      break;
    }
  }
  final result = await printer.disconnect();
  print(result.msg);
}
```

## Find Out That the Paper Is Out

Without more, `printTicket` returns `success` as soon as the ticket is sent, also when the printer has no paper. With `confirmWithin` it checks the printer first, and then waits until the printer has taken the whole ticket:

```dart
import 'package:flutter_esc_pos_network/flutter_esc_pos_network.dart';

Future<void> printChecked(List<int> ticket) async {
  final printer = PrinterNetworkManager('192.168.1.100');
  final result = await printer.printTicket(ticket,
      confirmWithin: const Duration(seconds: 10));
  switch (result) {
    case PosPrintResult.success:
      break;
    case PosPrintResult.paperOut:
    case PosPrintResult.coverOpen:
    case PosPrintResult.notReady:
      // Nothing was sent. Print the ticket again when the printer is ready
      print(result.msg);
    case PosPrintResult.notFinished:
      // Most printers print the rest when they go on, some lose it. Ask before
      // you print the whole ticket again
      print(result.msg);
    case PosPrintResult.disconnectError:
      // A part of the ticket, or all of it, may be printed. Ask here too
      print(result.msg);
    default:
      // Nothing was sent, for example because there is no connection
      print(result.msg);
  }
}
```

`checkPrinter()` only checks, for example for a list of printers in the settings. Nothing is printed.

What you get depends on the printer:

- Some printers answer questions about their status, for example those of Epson. You get `paperOut` or `coverOpen` at once.
- Many cheap Ethernet printers only answer on port 4000. You get the same results. This follows the manuals of such printers and is not tested on one. `statusPort:` sets another port, or none with `null`. Use `null` when every check takes 2 seconds: then the printer neither answers nor refuses on this port.
- Many cheap printers with Wi-Fi never answer, but they stop taking data when they cannot print. You get `notReady` after `confirmWithin`, or up to twice as late right after a ticket without it. The reason can also be that the printer is busy with another ticket, so do not make this time too short.
- Some printers take everything, also without paper, or never close a connection. They cannot be checked.

So try it once with every printer that is set up. Print a ticket with `confirmWithin` while there is paper. If the result is not `success`, print without `confirmWithin` on this printer. Then call `checkPrinter()` with the cover open. If the result is `success`, the printer cannot be checked.

When the paper ends in the middle of a ticket, a printer that answers on port 9100 tells it within seconds, if the rest of the ticket fits into its memory. Otherwise the printer first has to stand still for `confirmWithin`, plus up to 1 second for every 2 KB of the ticket. For a picture of 60 KB and 10 seconds that is about 40 seconds.

After `notFinished`, the next ticket with `confirmWithin` first waits for the rest of the last one. If the printer was switched off and has lost the rest, this takes that long once: `confirmWithin`, plus 1 second for every 2 KB of the last ticket.

It has limits:

- The end of a ticket fits into the memory of the printer, on some printers even a large part of a long ticket. If the paper ends there, the result can still be `success`. Then the check before the next ticket finds it.
- A printer that needs more than half a second for an answer counts as one that never answers. You can get `success` although it has no paper.
- A slow printer that never answers, for example a needle printer, needs a longer `confirmWithin`.
- On Windows, if a printer never answers and the connection breaks at the very end, the result is `success`.
- Some cheap printers mix the data of several connections. Two tills that print or check at the same time disturb each other there. So does a ticket without `confirmWithin` while another one waits for paper.

## Results

| Result | Meaning |
|---|---|
| `success` | The ticket was sent. Only with `confirmWithin` it also means that the printer has taken it. |
| `timeout` | The printer did not answer in time. The default is 5 seconds, set another one with `timeout:`. |
| `connectionRefused` | The device answers, but accepts no connection on this port. |
| `hostNotFound` | The name is unknown, or the IP address is mistyped. |
| `hostUnreachable` | There is no route to the printer, or the network or the printer is down. |
| `socketError` | Any other connection error. |
| `disconnectError` | The connection failed. A part of the ticket, or all of it, may be printed. Ask before you print it again. |
| `ticketEmpty` | The ticket has no data. |
| `printInProgress` | This `PrinterNetworkManager` is still sending another ticket or checking the printer. Nothing was sent. |
| `paperOut`, `coverOpen` | The printer says so. Nothing was sent. Only with `confirmWithin` and `checkPrinter`. |
| `notReady` | The printer cannot print now: no paper, cover open, another error, or busy. Nothing was sent. Only with `confirmWithin` and `checkPrinter`. |
| `notFinished` | The printer stopped before the end of the ticket. Most printers print the rest when they go on, some lose it. Sometimes the whole ticket is already printed, for example when the cover was opened right after it. Only with `confirmWithin`. |

Without `confirmWithin`, `printTicket` waits until the system has taken over the ticket. A short ticket returns at once, even if the printer then stops or drops the connection. A long one waits until the printer goes on, for example when the paper is out.

With `isDisconnect: false` it does not wait. If a connection fails in between, the next ticket opens a new one, and `disconnect` returns `disconnectError` at the end. A ticket that is sent just when the printer closes the connection can still be lost.

## How to Help

- Report bugs, and printers that work or do not work, as an [issue](https://github.com/mjafartp/flutter_esc_pos_network/issues)
- PRs are welcomed!
