class PosPrintResult {
  const PosPrintResult._internal(this.value);
  final int value;
  static const success = PosPrintResult._internal(1);
  static const timeout = PosPrintResult._internal(2);
  static const printerConnected = PosPrintResult._internal(3);
  static const ticketEmpty = PosPrintResult._internal(4);
  static const printInProgress = PosPrintResult._internal(5);
  static const scanInProgress = PosPrintResult._internal(6);
  static const connectionRefused = PosPrintResult._internal(7);
  static const socketError = PosPrintResult._internal(8);
  static const disconnectError = PosPrintResult._internal(9);

  /// The printer's name could not be resolved. A mistyped IP address such as
  /// `192.168.1.300` also ends here, because it is looked up as a name.
  static const hostNotFound = PosPrintResult._internal(10);

  /// There is no route to the printer, or the network or the printer is down.
  static const hostUnreachable = PosPrintResult._internal(11);

  /// The printer says that it has no paper. Nothing was sent.
  static const paperOut = PosPrintResult._internal(12);

  /// The printer says that its cover is open. Nothing was sent.
  static const coverOpen = PosPrintResult._internal(13);

  /// The printer is connected, but takes nothing. It has no paper, its cover is
  /// open, or it is busy. Nothing was sent.
  static const notReady = PosPrintResult._internal(14);

  /// The printer stopped before the end of the ticket, for example because the
  /// paper ran out. Most printers print the rest when they go on, some lose it.
  static const notFinished = PosPrintResult._internal(15);

  String get msg {
    if (value == PosPrintResult.success.value) {
      return 'Success';
    } else if (value == PosPrintResult.timeout.value) {
      return 'Error. Printer connection timeout';
    } else if (value == PosPrintResult.printerConnected.value) {
      return 'Error. Printer not connected';
    } else if (value == PosPrintResult.ticketEmpty.value) {
      return 'Error. Ticket is empty';
    } else if (value == PosPrintResult.printInProgress.value) {
      return 'Error. Another print in progress';
    } else if (value == PosPrintResult.scanInProgress.value) {
      return 'Error. Printer scanning in progress';
    } else if (value == PosPrintResult.connectionRefused.value) {
      return 'Error. Printer connection refused';
    } else if (value == PosPrintResult.socketError.value) {
      return 'Error. Socket error';
    } else if (value == PosPrintResult.disconnectError.value) {
      return 'Error. Connection lost. Check what is printed';
    } else if (value == PosPrintResult.hostNotFound.value) {
      return 'Error. Printer address not found';
    } else if (value == PosPrintResult.hostUnreachable.value) {
      return 'Error. Printer not reachable';
    } else if (value == PosPrintResult.paperOut.value) {
      return 'Error. Printer is out of paper';
    } else if (value == PosPrintResult.coverOpen.value) {
      return 'Error. Printer cover is open';
    } else if (value == PosPrintResult.notReady.value) {
      return 'Error. Printer is not ready. Check the paper and the cover';
    } else if (value == PosPrintResult.notFinished.value) {
      return 'Error. Ticket is not finished. Check the paper and the cover';
    } else {
      return 'Unknown error';
    }
  }
}
