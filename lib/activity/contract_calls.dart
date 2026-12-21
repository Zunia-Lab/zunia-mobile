/// Reading a smart-contract call for the history: which action it ran, what
/// it attached, and whether it swaps.
///
/// Port of `zunia-extension/lib/contract-calls.ts`. Only the signer's own call
/// is ever put into words. An action name or label written by someone else (a
/// keeper paying out, a stranger's airdrop) never becomes a title, because a
/// contract can name an action anything, phishing text included; those rows
/// say only what the chain recorded.
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:zunia_mobile/activity/bundled_links.dart';
import 'package:zunia_mobile/activity/tx_events.dart';
import 'package:zunia_mobile/swap/one_signature.dart';

Map<String, Object?>? _record(Object? value) =>
    value is Map ? value.map((key, item) => MapEntry('$key', item)) : null;

String _text(Object? value) => value is String ? value : value is num ? '$value' : '';

/// A contract this wallet can name, because its own swaps run through it.
@immutable
class KnownContract {
  const KnownContract({required this.name, required this.swap});

  final String name;

  /// It swaps: a coin it pays out is a swap's output.
  final bool swap;
}

/// Contracts named in the history, by exact address. Only contracts whose
/// address this app already trusts for its own swaps (`kSkip*` in
/// `swap/one_signature.dart`, `xcsContractCandidates` in the bundled
/// `interchain.json`), so a look-alike can never borrow a name.
Map<String, KnownContract> knownContracts() => {
      kSkipEntryPoint: const KnownContract(name: 'Skip Go', swap: true),
      kSkipPoolmanagerAdapter: const KnownContract(name: 'Skip Go', swap: true),
      kSkipIbcTransferAdapter: const KnownContract(name: 'Skip Go', swap: true),
      for (final address in bundledXcsContracts)
        address: const KnownContract(name: 'Osmosis swaps', swap: true),
    };

/// Message types that execute a contract: CosmWasm, and Injective's compat form.
final RegExp _executeType = RegExp(r'\.(MsgExecuteContract|MsgExecuteContractCompat)$');

/// An action name short and plain enough to put in a title.
final RegExp _actionName = RegExp(r'^[A-Za-z][A-Za-z0-9_-]{0,47}$');

/// One contract call, as the history reads it.
@immutable
class ContractCall {
  const ContractCall({
    required this.contract,
    required this.sender,
    required this.action,
    required this.args,
    required this.funds,
    required this.unreadable,
  });

  final String contract;
  final String sender;

  /// The ExecuteMsg's single top-level key when it is a plain name, else `''`.
  final String action;

  /// The value under that key.
  final Map<String, Object?>? args;

  /// Coins attached to the call.
  final List<TxCoin> funds;

  /// The message could not be read (Secret Network encrypts it).
  final bool unreadable;
}

/// A JSON object from a message field: an object (a node's JSON), base64 of
/// JSON (CosmWasm's bytes), or a JSON string (Injective's compat message).
Map<String, Object?>? jsonObjectOf(Object? raw) {
  final direct = _record(raw);
  if (direct != null) return direct;
  if (raw is! String || raw.isEmpty) return null;
  for (final read in <String Function(String)>[
    (value) => value,
    (value) => utf8.decode(base64.decode(value)),
  ]) {
    try {
      final parsed = _record(jsonDecode(read(raw)));
      if (parsed != null) return parsed;
    } on Object {
      // Try the next spelling.
    }
  }
  return null;
}

List<TxCoin> _coinsOf(Object? raw) {
  if (raw is String) return parseCoins(raw);
  final coins = <TxCoin>[];
  if (raw is List) {
    for (final row in raw) {
      final coin = _record(row);
      final denom = _text(coin?['denom']);
      final amount = _text(coin?['amount']).split('.').first;
      if (denom.isNotEmpty && RegExp(r'^\d+$').hasMatch(amount) && amount != '0') {
        coins.add((denom: denom, amount: amount));
      }
    }
  }
  return coins;
}

bool isContractCall(String type) => _executeType.hasMatch(type);

/// The call a message makes, or null when it executes no contract.
ContractCall? contractCallOf(Map<String, Object?> message) {
  if (!isContractCall(_text(message['@type']))) return null;
  // Terra's old spelling kept the ExecuteMsg in `execute_msg` and coins in `coins`.
  final raw = message['msg'] ?? message['execute_msg'];
  final body = jsonObjectOf(raw);
  final keys = body?.keys.toList() ?? const <String>[];
  final key = keys.length == 1 ? keys.first : '';
  final action = _actionName.hasMatch(key) ? key : '';
  return ContractCall(
    contract: _text(message['contract']),
    sender: _text(message['sender']),
    action: action,
    args: action.isNotEmpty && body != null ? _record(body[action]) : null,
    funds: _coinsOf(message['funds'] ?? message['coins']),
    unreadable: body == null && raw != null && raw != '',
  );
}

/// `deposit_contribution` to `Deposit contribution`; `joinCircle` to `Join circle`.
String contractActionWords(String action) {
  final words = action
      .replaceAllMapped(RegExp(r'([a-z0-9])([A-Z])'), (m) => '${m[1]} ${m[2]}')
      .replaceAll(RegExp(r'[_-]+'), ' ')
      .trim()
      .toLowerCase();
  return words.isEmpty ? '' : '${words[0].toUpperCase()}${words.substring(1)}';
}

/// Which venue a swap runs through.
enum SwapVia { skip, osmosis }

/// A swap a call or a memo asks for.
@immutable
class SwapIntent {
  const SwapIntent({required this.contract, required this.outDenom, required this.venue});

  /// The contract that swaps.
  final String contract;

  /// What the swap pays out, as a denom on the contract's chain; null when unstated.
  final String? outDenom;
  final SwapVia venue;
}

/// Whether an action name is a swap, whatever contract spells it.
bool isSwapAction(String action) => RegExp('swap', caseSensitive: false).hasMatch(action);

/// The denom a Skip asset names: `{native:{denom}}` or `{cw20:{address}}`.
String? _skipAssetDenom(Object? raw) {
  final asset = _record(raw);
  final native = _text(_record(asset?['native'])?['denom']);
  if (native.isNotEmpty) return native;
  final cw20 = _text(_record(asset?['cw20'])?['address']);
  return cw20.isEmpty ? null : 'cw20:$cw20';
}

/// The last denom a Skip `user_swap` produces, from its operations.
String? _skipSwapOutDenom(Object? userSwap) {
  final swap = _record(userSwap);
  for (final variant in const ['swap_exact_asset_in', 'swap_exact_asset_out', 'smart_swap_exact_asset_in']) {
    final inner = _record(swap?[variant]);
    Object? operations = inner?['operations'];
    final routes = inner?['routes'];
    if (operations is! List && routes is List && routes.isNotEmpty) {
      operations = _record(routes.first)?['operations'];
    }
    final list = operations is List ? operations : const [];
    final last = list.isEmpty ? null : _record(list.last);
    final out = _text(last?['denom_out']);
    if (out.isNotEmpty) return out;
  }
  return null;
}

/// The swap an ExecuteMsg asks [contract] for: Skip's entry point
/// (`swap_and_action`) or Osmosis's crosschain-swaps contract (`osmosis_swap`).
SwapIntent? swapOfExecuteMsg(String contract, Map<String, Object?>? body) {
  if (body == null) return null;
  final skip = _record(body['swap_and_action']);
  if (skip != null) {
    return SwapIntent(
      contract: contract,
      outDenom: _skipAssetDenom(skip['min_asset']) ?? _skipSwapOutDenom(skip['user_swap']),
      venue: SwapVia.skip,
    );
  }
  final xcs = _record(body['osmosis_swap']);
  if (xcs != null) {
    final out = _text(xcs['output_denom']);
    return SwapIntent(contract: contract, outDenom: out.isEmpty ? null : out, venue: SwapVia.osmosis);
  }
  return null;
}

/// How deep a packet-forward memo's `next` is followed: further than any route Swap signs.
const int _maxForwardDepth = 4;

/// The swap an ICS20 memo asks for when the packet arrives, through ibc-hooks
/// directly or after packet-forward hops; null for any other memo.
SwapIntent? swapOfMemo(Object? memo, [int depth = 0]) {
  if (depth > _maxForwardDepth) return null;
  final Map<String, Object?>? parsed = memo is String
      ? jsonObjectOf(memo.trim().startsWith('{') ? memo : '')
      : _record(memo);
  if (parsed == null) return null;
  final wasm = _record(parsed['wasm']);
  if (wasm != null) {
    final swap = swapOfExecuteMsg(_text(wasm['contract']), _record(wasm['msg']));
    if (swap != null) return swap;
  }
  return swapOfMemo(_record(parsed['forward'])?['next'], depth + 1);
}
