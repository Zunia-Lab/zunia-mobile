/// What a transaction did, as the chain recorded it: the coins its `transfer`
/// events moved and the contracts its `wasm` events name.
///
/// Port of `zunia-extension/lib/tx-events.ts`. Messages say what the signer
/// asked for; events say what happened. The history needs both: a contract
/// paying the user, a reward claim, a swap's output arriving through ibc-hooks
/// are only visible in the events, because no message names the user as the
/// recipient.
///
/// Nodes write events three ways, and all three are read:
/// - SDK <= 0.47: `logs[i].events`, grouped by message. On <= 0.46 one
///   `transfer` event per message repeats `recipient`/`sender`/`amount` once
///   per movement, so the entries are read in order, not by key.
/// - SDK 0.50+: `logs` is empty and the flat `events` carry a `msg_index`
///   attribute on every message event; fee events carry none.
/// - Some older nodes base64-encode the flat events' keys and values.
///
/// `logs` wins when it has events, so a node that fills both is not counted
/// twice. `decodeTxEvents` in the interchain tracker keeps the first value of
/// each key, which is right for packets and loses all but one movement of a
/// merged transfer event, hence this reader.
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';

/// One coin amount in base units.
typedef TxCoin = ({String denom, String amount});

/// A coin an account received, and who sent it.
typedef IncomingCoin = ({String denom, String amount, String sender});

/// One movement the bank recorded: an entry of a `transfer` event.
@immutable
class TxTransfer {
  const TxTransfer({
    required this.sender,
    required this.recipient,
    required this.coins,
    this.msgIndex,
  });

  final String sender;
  final String recipient;
  final List<TxCoin> coins;

  /// The message that caused it, when the node says; null for the fee.
  final int? msgIndex;
}

class _TxEvent {
  const _TxEvent(this.type, this.attributes, this.msgIndex);

  final String type;
  final List<(String, String)> attributes;
  final int? msgIndex;
}

Map<String, Object?>? _record(Object? value) =>
    value is Map ? value.map((key, item) => MapEntry('$key', item)) : null;

String _text(Object? value) => value is String ? value : value is num ? '$value' : '';

/// A key the way nodes spell event attributes: `recipient`, `_contract_address`, `msg_index`.
final RegExp _plainKey = RegExp(r'^[A-Za-z_][A-Za-z0-9_.-]{0,63}$');

/// Strict base64 of at least one byte.
final RegExp _base64 = RegExp(
  r'^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=|[A-Za-z0-9+/]{4})$',
);

String? _decodedKey(String raw) {
  if (!_base64.hasMatch(raw)) return null;
  try {
    final key = utf8.decode(base64.decode(raw));
    return _plainKey.hasMatch(key) ? key : null;
  } on Object {
    return null;
  }
}

/// An event's attributes in order. When every key decodes from base64 to a
/// plain name, the node encoded them, and the values are decoded too; a plain
/// `recipient` is never base64 of a name, so a node that did not encode is
/// read as is.
List<(String, String)> _attributesOf(Object? raw) {
  final rows = <Map<String, Object?>>[
    if (raw is List)
      for (final row in raw)
        if (_record(row) != null) _record(row)!,
  ];
  final keys = [for (final row in rows) _text(row['key'])];
  final decoded = [for (final key in keys) _decodedKey(key)];
  final encoded = rows.isNotEmpty && decoded.every((key) => key != null);
  return [
    for (var index = 0; index < rows.length; index++)
      if (!encoded)
        (keys[index], _text(rows[index]['value']))
      else
        (decoded[index] ?? '', _plainValue(_text(rows[index]['value']))),
  ];
}

String _plainValue(String value) {
  if (value.isEmpty) return value;
  try {
    return utf8.decode(base64.decode(value));
  } on Object {
    return value;
  }
}

int? _msgIndexOf(List<(String, String)> attributes) {
  var raw = '';
  for (final (key, value) in attributes) {
    if (key == 'msg_index') {
      raw = value;
      break;
    }
  }
  return RegExp(r'^\d{1,4}$').hasMatch(raw) ? int.parse(raw) : null;
}

/// The transaction response inside a `/txs/{hash}` envelope, or a bare search row.
Map<String, Object?>? _responseOf(Object? body) {
  final root = _record(body);
  return _record(root?['tx_response']) ?? root;
}

List<_TxEvent> _eventsOf(Object? body) {
  final response = _responseOf(body);
  if (response == null) return const [];
  final fromLogs = <_TxEvent>[];
  final logs = response['logs'];
  if (logs is List) {
    for (var position = 0; position < logs.length; position++) {
      final log = _record(logs[position]);
      final given = log?['msg_index'];
      final index = given is num ? given.toInt() : position;
      final events = log?['events'];
      if (events is! List) continue;
      for (final event in events) {
        final row = _record(event);
        final type = _text(row?['type']);
        if (type.isNotEmpty) fromLogs.add(_TxEvent(type, _attributesOf(row?['attributes']), index));
      }
    }
  }
  if (fromLogs.isNotEmpty) return fromLogs;
  final flat = <_TxEvent>[];
  final events = response['events'];
  if (events is List) {
    for (final event in events) {
      final row = _record(event);
      final rawType = _text(row?['type']);
      if (rawType.isEmpty) continue;
      final attributes = _attributesOf(row?['attributes']);
      flat.add(_TxEvent(_decodedKey(rawType) ?? rawType, attributes, _msgIndexOf(attributes)));
    }
  }
  return flat;
}

/// A denom as banks write them after an amount: `uatom`, `ibc/27...`, `factory/osmo1.../x`, `cw20:...`.
final RegExp _coin = RegExp(r'^(\d{1,78})([A-Za-z][A-Za-z0-9/:._-]{1,127})$');

/// `"5uatom,7ibc/27..."`, the way a `transfer` event and Injective's compat funds write coins.
List<TxCoin> parseCoins(String raw) {
  final coins = <TxCoin>[];
  for (final part in raw.split(',')) {
    final match = _coin.firstMatch(part.trim());
    final amount = match?.group(1);
    final denom = match?.group(2);
    if (amount != null && denom != null && amount != '0') coins.add((denom: denom, amount: amount));
  }
  return coins;
}

/// Every coin movement in the transaction, in the order the chain recorded
/// them. Entries are read in sequence, so a merged event's repeated triples
/// each become one movement.
List<TxTransfer> readTxTransfers(Object? body) {
  final transfers = <TxTransfer>[];
  for (final event in _eventsOf(body)) {
    if (event.type != 'transfer') continue;
    String? sender;
    String? recipient;
    String? amount;
    void flush() {
      if (recipient != null && recipient!.isNotEmpty && amount != null && amount!.isNotEmpty) {
        final coins = parseCoins(amount!);
        if (coins.isNotEmpty) {
          transfers.add(TxTransfer(
            sender: sender ?? '',
            recipient: recipient!,
            coins: coins,
            msgIndex: event.msgIndex,
          ));
        }
      }
      sender = null;
      recipient = null;
      amount = null;
    }

    for (final (key, value) in event.attributes) {
      if (key != 'sender' && key != 'recipient' && key != 'amount') continue;
      final seen = switch (key) {
        'sender' => sender != null,
        'recipient' => recipient != null,
        _ => amount != null,
      };
      if (seen) flush();
      switch (key) {
        case 'sender':
          sender = value;
        case 'recipient':
          recipient = value;
        default:
          amount = value;
      }
      if (sender != null && recipient != null && amount != null) flush();
    }
    flush();
  }
  return transfers;
}

/// Event types that name the contract they ran in `_contract_address`.
bool _namesContract(String type) =>
    type == 'wasm' ||
    type == 'execute' ||
    type == 'instantiate' ||
    type == 'migrate' ||
    type == 'reply' ||
    type.startsWith('wasm-');

/// The contracts the transaction ran, as its events name them, so a coin one
/// of them sent can be told from a coin a person or a module sent.
Set<String> contractAddressesOf(Object? body) {
  final contracts = <String>{};
  for (final event in _eventsOf(body)) {
    if (!_namesContract(event.type)) continue;
    for (final (key, value) in event.attributes) {
      if ((key == '_contract_address' || key == 'contract_address') && value.isNotEmpty) {
        contracts.add(value);
      }
    }
  }
  return contracts;
}

/// The coins [address] received, summed per denom in first-seen order. A coin
/// the address sent to itself is not income. [from] narrows the senders;
/// [msgIndex] narrows to one message when the node says which message moved
/// each coin, and is ignored when it does not.
List<IncomingCoin> incomingCoins(
  List<TxTransfer> transfers,
  String address, {
  bool Function(String sender)? from,
  int? msgIndex,
}) {
  final scoped = msgIndex != null && transfers.any((transfer) => transfer.msgIndex != null)
      ? transfers.where((transfer) => transfer.msgIndex == msgIndex)
      : transfers;
  final totals = <String, ({BigInt amount, String sender})>{};
  for (final transfer in scoped) {
    if (transfer.recipient != address || transfer.sender == address) continue;
    if (from != null && !from(transfer.sender)) continue;
    for (final coin in transfer.coins) {
      final prior = totals[coin.denom];
      totals[coin.denom] = (
        amount: (prior?.amount ?? BigInt.zero) + BigInt.parse(coin.amount),
        sender: prior?.sender ?? transfer.sender,
      );
    }
  }
  return [
    for (final MapEntry(:key, :value) in totals.entries)
      (denom: key, amount: value.amount.toString(), sender: value.sender),
  ];
}
