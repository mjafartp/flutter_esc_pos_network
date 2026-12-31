## 1.1.0
* New: apps can find out that the paper is out. `printTicket(ticket, confirmWithin: ...)` checks the printer first, sends nothing when it cannot print, and waits until the printer has taken the whole ticket. `checkPrinter()` only checks. New results `paperOut`, `coverOpen`, `notReady` and `notFinished`. What you get depends on the printer, see the README
* New: `statusPort`, the port on which many cheap Ethernet printers tell their status. Only `confirmWithin` and `checkPrinter()` use it. The default is 4000
* Works with flutter_esc_pos_utils 2.x as well as 1.x. An app that does not name it in its own `pubspec.yaml` now gets 2.x, which prints some things differently, for example QR codes with letters such as `é` or `ü`, which it sends as UTF-8, and text in `CP1252`. To stay with 1.x, add `flutter_esc_pos_utils: ^1.0.1`
* Fix: every ticket left an open socket behind. After some hundred tickets the app could not connect any more and reported a timeout. A printer that never closes its side still keeps one socket open per ticket, but not with `confirmWithin`
* Fix: a ticket was lost, but reported as `success`, when the printer had closed a connection that was kept open with `isDisconnect: false`. The ticket is now sent over a new connection. It can still be lost when the printer closes the connection at that very moment
* Fix: `printTicket` and `disconnect` never returned after the printer had reset such a connection, and the app got an error it could not catch
* Fix: calling `connect` twice at the same time left one connection open
* New results `hostNotFound` and `hostUnreachable`. Both were reported as `timeout`, so check for them if your app looks for `timeout`
* `connectionRefused` is now also recognised on Windows
* Other connection errors, such as "Permission denied", are now `socketError` instead of `timeout`
* An empty ticket now returns `ticketEmpty` ("Error. Ticket is empty"). Version 1.0.3 returned `success`
* New results `connectionRefused`, `socketError` and `disconnectError`. Version 1.0.3 reported all errors as `timeout`
* A second `printTicket` on the same `PrinterNetworkManager` returns `printInProgress` while the first one is still sending
* `disconnect` returns `disconnectError` instead of throwing, also when an earlier connection that was kept open failed. It can be called without a connection
* `connect(timeout: ...)` now uses its timeout. Version 1.0.3 ignored it
* `connect` on a connection that is still open first waits for the rest of the last ticket, but not longer than its timeout
* New getter `isConnected`
* Needs Dart 3.2.3 and Flutter 3.16.5 or newer
* The fixes in this version are tested with local sockets, not on a printer
## 1.0.3
* flutter_esc_pos_utils version update
## 1.0.2
* flutter_esc_pos_utils version update
## 1.0.1
* Static analysis update
## 1.0.0
* flutter_esc_pos_utils dependency update
* Rewrite printing and connection code for better disconnection handling
## 0.0.3
* flutter_esc_pos_utils dependency update
* Bug Fixes
## 0.0.2
* flutter_esc_pos_utils dependency update
## 0.0.1
* initial release.