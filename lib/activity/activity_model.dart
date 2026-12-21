/// Reading transactions into history rows and a detail.
///
/// Port of the history half of `zunia-extension/lib/chain-queries.ts` (0.1.5):
/// one message per transaction is what the row is about (the delivery to this
/// account in a relayer's batch, else the first message that is not relayer
/// upkeep), and every coin is named by its [TokenIdentity] on the chain, so
/// the title (`Send USDC.n`), the amount and the detail always agree. A coin
/// nothing names keeps its short denom and its amount in base units.
///
/// Inside a swap transaction a bank send to the Zunia treasury configured for
/// that chain (`assets/data/swap-fee.json`) is Zunia's fee and reads so.
///
/// Messages say what the signer asked for, the transaction's events say what
/// happened (`tx_events.dart`), and the row uses both: the account's own
/// contract calls, swaps through Skip, liquidity moves, reward claims, and a
/// payout another account's transaction made to this one (a keeper, a relayer)
/// read as what reached the account. Another account's action name is never
/// quoted.
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:zunia_mobile/activity/contract_calls.dart';
import 'package:zunia_mobile/activity/tx_events.dart';
import 'package:zunia_mobile/chains/chain_catalog.dart';
import 'package:zunia_mobile/services/interchain/tracking.dart';
import 'package:zunia_mobile/tokens/token_amount.dart';
import 'package:zunia_mobile/tokens/token_identity.dart';
import 'package:zunia_mobile/tokens/token_registry.dart';

enum ActivityKind {
  sent,
  received,
  ibc,
  swap,
  staking,
  claim,
  governance,

  /// A smart contract: the account's own call, or a payout from one.
  contract,
  other,
}

/// One row of history.
@immutable
class ActivityItem {
  const ActivityItem({
    required this.chainId,
    required this.hash,
    required this.kind,
    required this.title,
    required this.subtitle,
    required this.timestamp,
    required this.success,
    this.amount,
    this.denom,
    this.decimals = 0,
    this.decimalsKnown = false,
    this.symbol = '',
    this.unknownCoin = false,
    this.from,
    this.to,
    this.channel,
    this.contract,
    this.messageType,
    this.zuniaFee = false,
    this.swap = false,
  });

  final String chainId;
  final String hash;
  final ActivityKind kind;

  /// `Send USDC.n`, `Receive USDC.n over IBC`: named by the coin's identity.
  final String title;
  final String subtitle;
  final DateTime timestamp;
  final bool success;

  /// Signed base-unit delta for the account, when it can be worked out.
  final String? amount;

  /// The exact bank denom on [chainId] that moved; absent when it cannot be
  /// worked out (an IBC receipt whose credited denom is unknown).
  final String? denom;

  /// For [denom]; 0 when [decimalsKnown] is false, and [amount] is base units.
  final int decimals;
  final bool decimalsKnown;

  /// The identity's ticker, the same word the title uses.
  final String symbol;

  /// Nothing names the coin: its unit is the short denom.
  final bool unknownCoin;
  final String? from;
  final String? to;
  final String? channel;

  /// The contract the row is about: called, paid to, or paid by.
  final String? contract;

  /// Short protobuf name, e.g. `MsgSend`.
  final String? messageType;

  /// The row is Zunia's swap fee.
  final bool zuniaFee;

  /// The transaction swaps (contract call, hooks memo, or pool message).
  final bool swap;

  AmountScale get scale => AmountScale(
        decimals: decimalsKnown ? decimals : 0,
        decimalsKnown: decimalsKnown,
        ticker: symbol,
        denom: denom ?? '',
        unknown: unknownCoin,
      );

  bool get outgoing => amount?.startsWith('-') ?? false;
}

/// One message as the history row and the detail list describe it.
@immutable
class DescribedMessage {
  const DescribedMessage({
    required this.kind,
    required this.title,
    required this.subtitle,
    required this.summary,
    this.amount,
    this.denom,
    this.decimals = 0,
    this.decimalsKnown = false,
    this.symbol = '',
    this.unknownCoin = false,
    this.from,
    this.to,
    this.channel,
    this.contract,
    this.proposalId,
    this.vote,
    this.zuniaFee = false,
  });

  final ActivityKind kind;
  final String title;
  final String subtitle;

  /// One sentence for the transaction detail.
  final String summary;
  final String? amount;
  final String? denom;
  final int decimals;
  final bool decimalsKnown;
  final String symbol;
  final bool unknownCoin;
  final String? from;
  final String? to;
  final String? channel;
  final String? contract;
  final String? proposalId;
  final String? vote;
  final bool zuniaFee;
}

/* -------------------------------------------------------------------------- *
 * Helpers
 * -------------------------------------------------------------------------- */

Map<String, Object?>? _record(Object? value) =>
    value is Map ? value.map((key, item) => MapEntry('$key', item)) : null;

String _text(Object? value) =>
    value is String ? value : value is num ? '$value' : '';

final RegExp _digits = RegExp(r'^\d+$');

({String denom, String amount})? _firstCoin(Object? value) {
  final rows = value is List ? value : [value];
  for (final row in rows) {
    final coin = _record(row);
    final denom = _text(coin?['denom']);
    final amount = _text(coin?['amount']).split('.').first;
    if (denom.isNotEmpty && _digits.hasMatch(amount)) return (denom: denom, amount: amount);
  }
  return null;
}

String _typeUrlOf(Map<String, Object?> message) => _text(message['@type']);

/// `MsgSend` from `/cosmos.bank.v1beta1.MsgSend`.
String shortTypeName(String typeUrl) {
  final last = typeUrl.split('.').last;
  return last.isEmpty ? (typeUrl.isEmpty ? 'Unknown message' : typeUrl) : last;
}

/// `Swap Exact Amount In` from `MsgSwapExactAmountIn`.
String humanType(String typeUrl) => shortTypeName(typeUrl)
    .replaceFirst(RegExp('^Msg'), '')
    .replaceAllMapped(RegExp('([a-z])([A-Z])'), (m) => '${m[1]} ${m[2]}')
    .trim();

/// `cosmos1qy35…hx9f2k` for a long address.
String shortAddress(String address) =>
    address.length > 22 ? '${address.substring(0, 12)}…${address.substring(address.length - 6)}' : address;

String _decodeBase64Utf8(String raw) => utf8.decode(base64.decode(raw));

typedef _ReceivedPacket = ({
  Ics20PacketData data,
  bool tracedDenom,
  String channel,
  String sourcePort,
  String sourceChannel,
  String destinationPort,
  String destinationChannel,
});

_ReceivedPacket? _receivedPacket(Map<String, Object?> message) {
  final packet = _record(message['packet']);
  final raw = _text(packet?['data']);
  if (packet == null || raw.isEmpty) return null;
  Ics20PacketData? data;
  var traced = false;
  try {
    final json = _decodeBase64Utf8(raw);
    data = parseIcs20PacketData(json);
    // ICS20 v1 writes the whole trace into `denom`; v2 nests it.
    final decoded = jsonDecode(json);
    traced = decoded is Map && decoded['denom'] is String;
  } on Object {
    return null;
  }
  if (data == null) return null;
  return (
    data: data,
    tracedDenom: traced,
    channel: _text(packet['destination_channel']),
    sourcePort: _text(packet['source_port']),
    sourceChannel: _text(packet['source_channel']),
    destinationPort: _text(packet['destination_port']),
    destinationChannel: _text(packet['destination_channel']),
  );
}

/// A hop's identifier: a channel id, or an IBC v2 client id (`08-wasm-1369`).
final RegExp _hopId = RegExp(r'^(?:channel-\d+|\w+(?:[\w-]+\w)?-\d{1,20})$');

bool _isTracedDenom(String denom) {
  final parts = denom.split('/');
  return parts.length > 2 && _hopId.hasMatch(parts[1]);
}

final RegExp _channelIdPattern = RegExp(r'^channel-\d+$');

/// The bank denom a received ICS20 packet credits on [chainId], by ibc-go's
/// receive rule: a denom starting with the packet's own source `port/channel/`
/// is going home and loses that prefix; anything else becomes the voucher of
/// `destPort/destChannel/denom`. Null when the source end is unknown.
String? receivedDenomOf(
  String chainId,
  String packetDenom, {
  String? sourcePort,
  String? sourceChannel,
  String? destinationPort,
  String? destinationChannel,
}) {
  final destChannel = destinationChannel ?? '';
  if (packetDenom.isEmpty || !_channelIdPattern.hasMatch(destChannel)) return null;
  final destPort = (destinationPort ?? '').isEmpty ? 'transfer' : destinationPort!;
  final srcPort = (sourcePort ?? '').isEmpty ? 'transfer' : sourcePort!;
  final srcChannel = (sourceChannel ?? '').isNotEmpty
      ? sourceChannel
      : destPort == 'transfer'
          ? TokenRegistry.instance?.canonicalCounterpartyChannel(chainId, destChannel)
          : null;
  if (srcChannel == null) return null;
  final prefix = '$srcPort/$srcChannel/';
  if (packetDenom.startsWith(prefix)) {
    final home = packetDenom.substring(prefix.length);
    if (home.isEmpty) return null;
    return _isTracedDenom(home) ? ibcDenomFor('', home) : home;
  }
  return ibcDenomFor('$destPort/$destChannel', packetDenom);
}

/// A relayer delivers a packet with client updates around it.
final RegExp _relayerUpkeep =
    RegExp(r'\.(MsgUpdateClient|MsgAcknowledgement|MsgTimeout|MsgTimeoutOnClose)$');

/// Osmosis liquidity: concentrated positions and the older balancer pools.
final RegExp _liquidityIn = RegExp(
  r'\.(MsgCreatePosition|MsgAddToPosition|MsgJoinPool|MsgJoinSwapExternAmountIn|MsgJoinSwapShareAmountOut)$',
);
final RegExp _liquidityOut =
    RegExp(r'\.(MsgWithdrawPosition|MsgExitPool|MsgExitSwapShareAmountIn|MsgExitSwapExternAmountOut)$');

/// A liquidity provider collecting what its positions earned.
final RegExp _poolRewards = RegExp(r'\.(MsgCollectSpreadRewards|MsgCollectIncentives)$');

/// The message a transaction is about, for this account.
///
/// A relayer's transaction usually opens with a client update and may deliver
/// packets for many people, so the one delivering to this account wins. Then a
/// liquidity move, which apps wrap with a swap and a transfer ("zap"), so the
/// row says "Add liquidity" rather than "Swap". Then the first message that is
/// not relayer upkeep.
Map<String, Object?>? pickMessage(List<Map<String, Object?>> messages, String address) {
  for (final message in messages) {
    if (_typeUrlOf(message).endsWith('.MsgRecvPacket') &&
        _receivedPacket(message)?.data.receiver == address) {
      return message;
    }
  }
  for (final message in messages) {
    final type = _typeUrlOf(message);
    if (_liquidityIn.hasMatch(type) || _liquidityOut.hasMatch(type)) return message;
  }
  for (final message in messages) {
    final type = _typeUrlOf(message);
    if (!_relayerUpkeep.hasMatch(type) && !type.endsWith('.MsgRecvPacket')) return message;
  }
  return messages.isEmpty ? null : messages.first;
}

const List<String> _poolSwapTypes = ['.MsgSwapExactAmountIn', '.MsgSplitRouteSwapExactAmountIn'];

/// Whether a transaction swaps the way Swap signs one: a contract call to
/// Skip's entry point (`swap_and_action`) or the crosschain-swaps contract
/// (`osmosis_swap`) with funds already on Osmosis, an ICS20 transfer whose memo
/// calls either when it arrives (funds on another chain, directly or after
/// packet-forward hops), or poolmanager's own swap message.
bool isSwapTx(List<Map<String, Object?>> messages) {
  for (final message in messages) {
    final type = _typeUrlOf(message);
    if (type.contains('poolmanager') && _poolSwapTypes.any(type.endsWith)) return true;
    if (type.endsWith('.MsgExecuteContract')) {
      if (swapOfExecuteMsg(_text(message['contract']), jsonObjectOf(message['msg'])) != null) {
        return true;
      }
    }
    if (type.endsWith('.MsgTransfer') && swapOfMemo(message['memo']) != null) return true;
  }
  return false;
}

/* -------------------------------------------------------------------------- *
 * describeMessage
 * -------------------------------------------------------------------------- */

typedef _CoinFacts = ({int decimals, bool decimalsKnown, String ticker, bool unknown});

_CoinFacts _factsOf(TokenIdentity identity) => (
      decimals: identity.decimals,
      decimalsKnown: identity.decimalsKnown,
      ticker: identity.ticker,
      unknown: identity.provenance == TokenProvenance.unknown,
    );

_CoinFacts _unknownCoin(String spelling) =>
    (decimals: 0, decimalsKnown: false, ticker: shortDenom(spelling), unknown: true);

String _coinWords(String amount, _CoinFacts facts, String denom) {
  final scale = AmountScale(
    decimals: facts.decimals,
    decimalsKnown: facts.decimalsKnown,
    ticker: facts.ticker,
    denom: denom,
    unknown: facts.unknown && denom.isNotEmpty,
  );
  return formatTokenAmount(amount, scale, TokenAmountVariant.confirm, unit: true);
}

/// The chain an address lives on, by its bech32 prefix; the longest prefix wins.
String? _chainOfAddress(String address) {
  if (!ChainCatalog.isLoaded) return null;
  String? best;
  var length = 0;
  for (final entry in ChainCatalog.instance.registryOnly) {
    if (entry.network != 'mainnet' || entry.bech32Prefix.isEmpty) continue;
    final prefix = '${entry.bech32Prefix}1';
    if (address.startsWith(prefix) && prefix.length > length) {
      best = entry.chainId;
      length = prefix.length;
    }
  }
  return best;
}

/// The ticker a swap pays out in, when a registry or the token table lists its
/// output. An unlisted denom is not named: a memo can ask for any spelling.
String? _swapOutTicker(SwapIntent? swap) {
  final denom = swap?.outDenom;
  if (swap == null || denom == null) return null;
  final chainId = _chainOfAddress(swap.contract);
  if (chainId == null) return null;
  final identity = identityOf(chainId, denom);
  return identity.provenance == TokenProvenance.unknown || !identity.listed ? null : identity.ticker;
}

/// `Swap ATOM for USDC.inj`, `Swap ATOM`, or `Swap` when neither side is named.
String _swapTitle(String inTicker, String? outTicker) {
  if (inTicker.isNotEmpty && outTicker != null) return 'Swap $inTicker for $outTicker';
  if (inTicker.isNotEmpty) return 'Swap $inTicker';
  return outTicker != null ? 'Swap for $outTicker' : 'Swap';
}

/// An NFT id short and plain enough for a title: ` #42`.
String _nftLabel(Object? raw) {
  final id = _text(raw);
  return RegExp(r'^[A-Za-z0-9._:-]{1,32}$').hasMatch(id) ? ' #$id' : '';
}

/// Fields that hold the account that signs a message.
const List<String> _signerFields = [
  'sender',
  'from_address',
  'delegator_address',
  'voter',
  'depositor',
  'proposer',
  'signer',
  'creator',
  'granter',
  'grantee',
];

/// Whether [address] signed [message].
bool _signedBy(Map<String, Object?> message, String address) {
  if (_signerFields.any((field) => _text(message[field]) == address)) return true;
  final inputs = message['inputs'];
  return inputs is List && inputs.any((input) => _text(_record(input)?['address']) == address);
}

/// Read one message into words. Unknown messages keep their type name.
///
/// [transfers], [contracts] and [msgIndex] say what the transaction's events
/// recorded around the message (see `describeTx`): what a reward claim paid,
/// what a contract paid back, which movements were this message's.
DescribedMessage describeMessage(
  Map<String, Object?> message,
  String address,
  String chainId, {
  bool swapTx = false,
  Map<String, String> feeRecipients = const {},
  List<TxTransfer> transfers = const [],
  Set<String> contracts = const {},
  int? msgIndex,
}) {
  final type = _typeUrlOf(message);
  final known = knownContracts();
  String contractName(String contract) => known[contract]?.name ?? contract;
  String contractWords(String contract) => known[contract]?.name ?? shortAddress(contract);
  final entry = ChainCatalog.isLoaded ? ChainCatalog.instance.find(chainId) : null;
  final nativeDenom = entry?.coinMinimalDenom ?? '';
  final native = identityOf(chainId, nativeDenom);
  final plainSymbol = nativeDenom.isEmpty ? '' : native.ticker;

  DescribedMessage build({
    required ActivityKind kind,
    required String title,
    required String subtitle,
    required String summary,
    ({String amount, String denom})? coin,
    _CoinFacts? facts,
    String sign = '',
    String? from,
    String? to,
    String? channel,
    String? contract,
    String? proposalId,
    String? vote,
    bool zuniaFee = false,
    bool denomKnown = true,
  }) {
    final hasCoin = coin != null && facts != null;
    return DescribedMessage(
      kind: kind,
      title: title,
      subtitle: subtitle,
      summary: summary,
      amount: hasCoin ? '$sign${coin.amount}' : null,
      denom: hasCoin && denomKnown ? coin.denom : null,
      decimals: hasCoin ? facts.decimals : native.decimals,
      decimalsKnown: hasCoin ? facts.decimalsKnown : native.decimalsKnown,
      symbol: hasCoin ? facts.ticker : plainSymbol,
      unknownCoin: hasCoin && facts.unknown,
      from: from,
      to: to,
      channel: channel,
      contract: contract,
      proposalId: proposalId,
      vote: vote,
      zuniaFee: zuniaFee,
    );
  }

  ({({String amount, String denom})? coin, _CoinFacts? facts, String words}) withCoin(
    ({String denom, String amount})? coin,
  ) {
    if (coin == null) return (coin: null, facts: null, words: '');
    final facts = _factsOf(identityOf(chainId, coin.denom));
    return (
      coin: (amount: coin.amount, denom: coin.denom),
      facts: facts,
      words: _coinWords(coin.amount, facts, coin.denom),
    );
  }

  /// What came in for [address]: every movement to it in the transaction, or
  /// in one message's movements when the node says which. [contractsOnly]
  /// keeps coins a contract sent.
  IncomingCoin? incomingFor({bool contractsOnly = false, bool ownMessage = false, String? prefer}) {
    final coins = incomingCoins(
      transfers,
      address,
      from: contractsOnly ? (sender) => contracts.contains(sender) || known.containsKey(sender) : null,
      msgIndex: ownMessage ? msgIndex : null,
    );
    for (final coin in coins) {
      if (coin.denom == prefer) return coin;
    }
    return coins.isEmpty ? null : coins.first;
  }

  TxCoin? bare(IncomingCoin? coin) => coin == null ? null : (denom: coin.denom, amount: coin.amount);

  /// What [address] paid out in one message, when the node says which movements are its.
  TxCoin? outgoingFor() {
    for (final transfer in transfers) {
      if (transfer.sender == address &&
          transfer.recipient != address &&
          msgIndex != null &&
          transfer.msgIndex == msgIndex &&
          transfer.coins.isNotEmpty) {
        return transfer.coins.first;
      }
    }
    return null;
  }

  if (type.endsWith('.MsgSend')) {
    final from = _text(message['from_address']);
    final to = _text(message['to_address']);
    final outgoing = from == address;
    final c = withCoin(_firstCoin(message['amount']));
    final symbol = c.facts?.ticker ?? plainSymbol;
    final treasury = feeRecipients[chainId];
    if (swapTx && to.isNotEmpty && treasury != null && to == treasury) {
      return build(
        kind: outgoing ? ActivityKind.sent : ActivityKind.received,
        title: 'Zunia fee',
        subtitle: outgoing ? 'to $to' : 'from $from',
        summary: outgoing
            ? 'Zunia fee: ${c.words} to ${shortAddress(to)}'
            : 'Zunia fee: ${c.words} from ${shortAddress(from)}',
        coin: c.coin,
        facts: c.facts,
        sign: outgoing ? '-' : '',
        from: from,
        to: to,
        zuniaFee: true,
      );
    }
    return build(
      kind: outgoing ? ActivityKind.sent : ActivityKind.received,
      title: '${outgoing ? 'Send' : 'Receive'} $symbol'.trim(),
      subtitle: outgoing ? 'to $to' : 'from $from',
      summary: outgoing
          ? 'Send ${c.words} to ${shortAddress(to)}'
          : 'Receive ${c.words} from ${shortAddress(from)}',
      coin: c.coin,
      facts: c.facts,
      sign: outgoing ? '-' : '',
      from: from,
      to: to,
    );
  }

  if (type.endsWith('.MsgMultiSend')) {
    final inputs = message['inputs'] is List ? message['inputs'] as List : const [];
    final outgoing = inputs.any((input) => _text(_record(input)?['address']) == address);
    return build(
      kind: outgoing ? ActivityKind.sent : ActivityKind.received,
      title: outgoing ? 'Send to several' : 'Receive',
      subtitle: 'multi-send',
      summary: outgoing ? 'Send to several addresses at once' : 'Receive in a multi-send',
    );
  }

  if (type.endsWith('.MsgTransfer')) {
    final receiver = _text(message['receiver']);
    final channel = _text(message['source_channel']);
    final c = withCoin(_firstCoin(message['token']));
    final symbol = c.facts?.ticker ?? plainSymbol;
    final sender = _text(message['sender']);
    // A transfer whose memo swaps on arrival is a swap the user signed here.
    final swap = swapOfMemo(message['memo']);
    if (swap != null) {
      final out = _swapOutTicker(swap);
      return build(
        kind: ActivityKind.swap,
        title: _swapTitle(symbol, out),
        subtitle: 'via ${contractName(swap.contract)}',
        summary: 'Swap ${c.words.isEmpty ? 'tokens' : c.words}${out == null ? '' : ' for $out'} '
            'through ${contractWords(swap.contract)}, sent over IBC on $channel',
        coin: c.coin,
        facts: c.facts,
        sign: '-',
        from: sender.isEmpty ? address : sender,
        to: receiver,
        channel: channel,
      );
    }
    return build(
      kind: ActivityKind.ibc,
      title: 'Send $symbol over IBC'.replaceAll('  ', ' '),
      subtitle: 'to $receiver',
      summary: 'Send ${c.words} over IBC to ${shortAddress(receiver)} on $channel',
      coin: c.coin,
      facts: c.facts,
      sign: '-',
      from: sender.isEmpty ? address : sender,
      to: receiver,
      channel: channel,
    );
  }

  if (type.endsWith('.MsgRecvPacket')) {
    final packet = _receivedPacket(message);
    final data = packet?.data;
    final amount = data?.amount ?? '';
    final packetDenom = data?.denom;
    if (packet != null &&
        data!.receiver == address &&
        packetDenom != null &&
        packetDenom.isNotEmpty &&
        _digits.hasMatch(amount)) {
      final local = packet.tracedDenom
          ? receivedDenomOf(
              chainId,
              packetDenom,
              sourcePort: packet.sourcePort,
              sourceChannel: packet.sourceChannel,
              destinationPort: packet.destinationPort,
              destinationChannel: packet.destinationChannel,
            )
          : null;
      final facts = local != null ? _factsOf(identityOf(chainId, local)) : _unknownCoin(packetDenom);
      final words = _coinWords(amount, facts, local ?? '');
      final sender = data.sender ?? '';
      return build(
        kind: ActivityKind.ibc,
        title: 'Receive ${facts.ticker} over IBC',
        subtitle: 'from $sender',
        summary: 'Receive $words over IBC from ${shortAddress(sender)} on ${packet.channel}',
        coin: (amount: amount, denom: local ?? packetDenom),
        facts: facts,
        denomKnown: local != null,
        from: sender,
        to: data.receiver,
        channel: packet.channel,
      );
    }
    return build(
      kind: ActivityKind.other,
      title: 'Deliver IBC packet',
      subtitle: packet?.channel ?? '',
      summary: 'Deliver an IBC packet${packet != null && packet.channel.isNotEmpty ? ' on ${packet.channel}' : ''}',
    );
  }

  if (_relayerUpkeep.hasMatch(type)) {
    return build(
      kind: ActivityKind.other,
      title: humanType(type),
      subtitle: type,
      summary: type.endsWith('.MsgUpdateClient')
          ? 'Update the IBC client ${_text(message['client_id'])}'.trim()
          : 'IBC relayer step: ${humanType(type).toLowerCase()}',
    );
  }

  if (type.endsWith('.MsgSplitRouteSwapExactAmountIn')) {
    final routes = message['routes'] is List
        ? [for (final route in message['routes'] as List) _record(route)]
        : <Map<String, Object?>?>[];
    var total = BigInt.zero;
    for (final route in routes) {
      final share = _text(route?['token_in_amount']);
      if (_digits.hasMatch(share)) total += BigInt.parse(share);
    }
    final inDenom = _text(message['token_in_denom']);
    final c = withCoin(
      inDenom.isNotEmpty && total > BigInt.zero ? (denom: inDenom, amount: total.toString()) : null,
    );
    final pools = routes.isNotEmpty && routes.first?['pools'] is List
        ? routes.first!['pools'] as List
        : const [];
    final outDenom = pools.isEmpty ? '' : _text(_record(pools.last)?['token_out_denom']);
    final outSymbol = outDenom.isEmpty ? '' : identityOf(chainId, outDenom).ticker;
    final symbol = c.facts?.ticker ?? plainSymbol;
    return build(
      kind: ActivityKind.swap,
      title: outSymbol.isNotEmpty && symbol.isNotEmpty ? 'Swap $symbol for $outSymbol' : 'Swap',
      subtitle: 'on ${routes.length} route${routes.length == 1 ? '' : 's'}',
      summary: c.words.isNotEmpty
          ? 'Swap ${c.words}${outSymbol.isNotEmpty ? ' for $outSymbol' : ''}'
          : 'Swap',
      coin: c.coin,
      facts: c.facts,
      sign: '-',
    );
  }

  if (_liquidityIn.hasMatch(type) || _liquidityOut.hasMatch(type)) {
    final adding = _liquidityIn.hasMatch(type);
    final pool = _text(message['pool_id']);
    final position = _text(message['position_id']);
    final where = pool.isNotEmpty
        ? 'pool #$pool'
        : position.isNotEmpty
            ? 'position #$position'
            : 'a pool';
    // What went in is in the message or the events; what came out only in the events.
    final coinIn = _firstCoin(message['tokens_provided'] ?? message['token_in_maxs'] ?? message['token_in']) ??
        outgoingFor();
    final coinOut = adding ? null : bare(incomingFor(ownMessage: true));
    final c = withCoin(adding ? coinIn : coinOut);
    return build(
      kind: ActivityKind.swap,
      title: adding ? 'Add liquidity' : 'Remove liquidity',
      subtitle: 'in $where',
      summary: adding
          ? 'Add ${c.words.isEmpty ? 'liquidity' : c.words} to $where'
          : 'Remove liquidity from $where${c.words.isEmpty ? '' : ', receiving ${c.words}'}',
      coin: c.coin,
      facts: c.facts,
      sign: adding ? '-' : '',
    );
  }

  if (_poolRewards.hasMatch(type)) {
    final spread = type.endsWith('.MsgCollectSpreadRewards');
    // The row's amount is everything collected; fees and incentives usually
    // come in one transaction.
    final c = withCoin(bare(incomingFor(prefer: nativeDenom)));
    return build(
      kind: ActivityKind.claim,
      title: spread ? 'Collect pool fees' : 'Collect incentives',
      subtitle: 'liquidity rewards',
      summary: spread ? 'Collect the fees your liquidity earned' : 'Collect the incentives your liquidity earned',
      coin: c.coin,
      facts: c.facts,
    );
  }

  if (type.contains('MsgSwap')) {
    final c = withCoin(_firstCoin(message['token_in'] ?? message['token_in_maxs']));
    final routes = message['routes'] is List ? [for (final route in message['routes'] as List) _record(route)] : const <Map<String, Object?>?>[];
    final outDenom = routes.isEmpty ? '' : _text(routes.last?['token_out_denom']);
    final outSymbol = outDenom.isEmpty ? '' : identityOf(chainId, outDenom).ticker;
    final pools = [
      for (final route in routes)
        if (_text(route?['pool_id']).isNotEmpty) _text(route?['pool_id']),
    ];
    return build(
      kind: ActivityKind.swap,
      title: _swapTitle(c.facts?.ticker ?? plainSymbol, outSymbol.isEmpty ? null : outSymbol),
      subtitle: pools.length == 1
          ? 'in pool #${pools.first}'
          : pools.length > 1
              ? 'through ${pools.length} pools'
              : type,
      summary: c.words.isNotEmpty
          ? 'Swap ${c.words}${outSymbol.isNotEmpty ? ' for $outSymbol' : ''}'
          : humanType(type),
      coin: c.coin,
      facts: c.facts,
      sign: '-',
    );
  }

  final call = contractCallOf(message);
  if (call != null) {
    final target = call.contract;
    final args = call.args;
    final where = contractName(target);
    final said = contractWords(target);
    // Someone else's call: what it did for this account is in the events
    // (describeTx). Its action name is theirs to choose, so it is not quoted.
    if (call.sender != address) {
      return build(
        kind: ActivityKind.contract,
        title: 'Contract call',
        subtitle: call.sender.isNotEmpty ? 'by ${call.sender}' : 'on $where',
        summary: '${call.sender.isNotEmpty ? shortAddress(call.sender) : 'Another account'} called $said',
        from: call.sender.isEmpty ? null : call.sender,
        to: target,
        contract: target,
      );
    }

    // A CW20 token is its own contract: `transfer` and `send` move it.
    final tokenAmount = _text(args?['amount']);
    final cw20Coin = _digits.hasMatch(tokenAmount) && tokenAmount != '0'
        ? (denom: 'cw20:$target', amount: tokenAmount)
        : null;
    final recipient = _text(args?['recipient']);
    if (call.action == 'transfer' && cw20Coin != null && recipient.isNotEmpty) {
      final c = withCoin(cw20Coin);
      return build(
        kind: ActivityKind.sent,
        title: 'Send ${c.facts?.ticker ?? ''}'.trim(),
        subtitle: 'to $recipient',
        summary: 'Send ${c.words} to ${shortAddress(recipient)}',
        coin: c.coin,
        facts: c.facts,
        sign: '-',
        from: address,
        to: recipient,
        contract: target,
      );
    }
    final next = _text(args?['contract']);
    if (call.action == 'send' && cw20Coin != null && next.isNotEmpty) {
      final inner = jsonObjectOf(args?['msg']);
      final innerKeys = inner?.keys.toList() ?? const <String>[];
      final innerSwap = swapOfExecuteMsg(next, inner);
      final c = withCoin(cw20Coin);
      final symbol = c.facts?.ticker ?? '';
      if (innerSwap != null || (innerKeys.length == 1 && isSwapAction(innerKeys.first))) {
        final out = _swapOutTicker(innerSwap);
        return build(
          kind: ActivityKind.swap,
          title: _swapTitle(symbol, out),
          subtitle: 'via ${contractName(next)}',
          summary: 'Swap ${c.words}${out == null ? '' : ' for $out'} through ${contractWords(next)}',
          coin: c.coin,
          facts: c.facts,
          sign: '-',
          to: next,
          contract: next,
        );
      }
      return build(
        kind: ActivityKind.contract,
        title: 'Send $symbol to a contract'.replaceAll('  ', ' '),
        subtitle: 'to ${contractName(next)}',
        summary: 'Send ${c.words} to the contract ${contractWords(next)}',
        coin: c.coin,
        facts: c.facts,
        sign: '-',
        from: address,
        to: next,
        contract: next,
      );
    }
    if (call.action == 'transfer_nft' && recipient.isNotEmpty) {
      final label = _nftLabel(args?['token_id']);
      return build(
        kind: ActivityKind.sent,
        title: 'Send NFT$label',
        subtitle: 'to $recipient',
        summary: 'Send NFT$label from $said to ${shortAddress(recipient)}',
        from: address,
        to: recipient,
        contract: target,
      );
    }
    if (call.action == 'send_nft' && next.isNotEmpty) {
      final label = _nftLabel(args?['token_id']);
      return build(
        kind: ActivityKind.contract,
        title: 'Send NFT$label to a contract',
        subtitle: 'to ${contractName(next)}',
        summary: 'Send NFT$label from $said to the contract ${contractWords(next)}',
        from: address,
        to: next,
        contract: next,
      );
    }

    final funds = call.funds.isEmpty ? null : call.funds.first;
    final swap = swapOfExecuteMsg(
      target,
      call.action.isEmpty ? null : {call.action: args ?? <String, Object?>{}},
    );
    if (swap != null || isSwapAction(call.action)) {
      final c = withCoin(funds);
      final out = _swapOutTicker(swap);
      return build(
        kind: ActivityKind.swap,
        title: _swapTitle(funds == null ? '' : c.facts?.ticker ?? '', out),
        subtitle: 'via $where',
        summary: 'Swap ${c.words.isEmpty ? 'tokens' : c.words}${out == null ? '' : ' for $out'} through $said',
        coin: c.coin,
        facts: c.facts,
        sign: '-',
        to: target,
        contract: target,
      );
    }

    // Any other action, in the contract's own words. What it attached left
    // the account; with nothing attached, what contracts paid back came in.
    final title = call.action.isNotEmpty
        ? contractActionWords(call.action)
        : call.unreadable
            ? 'Private contract call'
            : 'Contract call';
    if (call.action == 'burn' && cw20Coin != null) {
      final c = withCoin(cw20Coin);
      return build(
        kind: ActivityKind.contract,
        title: 'Burn ${c.facts?.ticker ?? ''}'.trim(),
        subtitle: 'on $where',
        summary: 'Burn ${c.words}',
        coin: c.coin,
        facts: c.facts,
        sign: '-',
        to: target,
        contract: target,
      );
    }
    if (funds != null) {
      final c = withCoin(funds);
      return build(
        kind: ActivityKind.contract,
        title: title,
        subtitle: 'on $where',
        summary: '$title on $said, paying ${c.words}',
        coin: c.coin,
        facts: c.facts,
        sign: '-',
        to: target,
        contract: target,
      );
    }
    final payout = incomingFor(contractsOnly: true, ownMessage: true);
    if (payout != null) {
      final c = withCoin(bare(payout));
      return build(
        kind: ActivityKind.contract,
        title: title,
        subtitle: 'on $where',
        summary: '$title on $said, receiving ${c.words}',
        coin: c.coin,
        facts: c.facts,
        from: payout.sender,
        to: target,
        contract: target,
      );
    }
    return build(
      kind: ActivityKind.contract,
      title: title,
      subtitle: 'on $where',
      summary: '$title on $said',
      to: target,
      contract: target,
    );
  }

  if (type.endsWith('.MsgInstantiateContract') || type.endsWith('.MsgInstantiateContract2')) {
    final codeId = _text(message['code_id']);
    final c = withCoin(_firstCoin(message['funds']));
    return build(
      kind: ActivityKind.contract,
      title: 'Create contract',
      subtitle: codeId.isEmpty ? type : 'from code #$codeId',
      summary: 'Create a contract${codeId.isEmpty ? '' : ' from code #$codeId'}'
          '${c.words.isEmpty ? '' : ', paying ${c.words}'}',
      coin: c.coin,
      facts: c.facts,
      sign: '-',
    );
  }

  if (type.endsWith('.MsgStoreCode') || type.endsWith('.MsgStoreAndInstantiateContract')) {
    return build(
      kind: ActivityKind.contract,
      title: 'Upload contract code',
      subtitle: type,
      summary: 'Upload contract code',
    );
  }

  if (type.endsWith('.MsgMigrateContract')) {
    final target = _text(message['contract']);
    final codeId = _text(message['code_id']);
    final subtitle = '$target${codeId.isEmpty ? '' : ' to code #$codeId'}'.trim();
    return build(
      kind: ActivityKind.contract,
      title: 'Upgrade contract',
      subtitle: subtitle.isEmpty ? type : subtitle,
      summary: 'Upgrade ${target.isEmpty ? 'a contract' : shortAddress(target)}${codeId.isEmpty ? '' : ' to code #$codeId'}',
      to: target.isEmpty ? null : target,
      contract: target.isEmpty ? null : target,
    );
  }

  if (type.endsWith('.MsgUpdateAdmin') || type.endsWith('.MsgClearAdmin')) {
    final target = _text(message['contract']);
    final clear = type.endsWith('.MsgClearAdmin');
    return build(
      kind: ActivityKind.contract,
      title: clear ? 'Remove contract admin' : 'Change contract admin',
      subtitle: target.isEmpty ? type : 'on $target',
      summary: '${clear ? 'Remove the admin of' : 'Change the admin of'} ${target.isEmpty ? 'a contract' : shortAddress(target)}',
      to: target.isEmpty ? null : target,
      contract: target.isEmpty ? null : target,
    );
  }

  if (type.endsWith('.MsgDelegate') || type.endsWith('.MsgUndelegate')) {
    final delegate = type.endsWith('.MsgDelegate');
    final validator = _text(message['validator_address']);
    final c = withCoin(_firstCoin(message['amount']));
    return build(
      kind: ActivityKind.staking,
      title: delegate ? 'Delegate' : 'Undelegate',
      subtitle: validator,
      summary: delegate
          ? 'Delegate ${c.words} to ${shortAddress(validator)}'
          : 'Undelegate ${c.words} from ${shortAddress(validator)}',
      coin: c.coin,
      facts: c.facts,
      from: delegate ? null : validator,
      to: delegate ? validator : null,
    );
  }

  if (type.endsWith('.MsgBeginRedelegate')) {
    final from = _text(message['validator_src_address']);
    final to = _text(message['validator_dst_address']);
    final c = withCoin(_firstCoin(message['amount']));
    return build(
      kind: ActivityKind.staking,
      title: 'Redelegate',
      subtitle: to,
      summary: 'Move ${c.words} from ${shortAddress(from)} to ${shortAddress(to)}',
      coin: c.coin,
      facts: c.facts,
      from: from,
      to: to,
    );
  }

  if (type.endsWith('.MsgWithdrawDelegatorReward')) {
    final validator = _text(message['validator_address']);
    // The reward is only in the events: everything the claim paid this account.
    final c = withCoin(bare(incomingFor(prefer: nativeDenom)));
    return build(
      kind: ActivityKind.claim,
      title: 'Claim rewards',
      subtitle: validator,
      summary: 'Claim staking rewards from ${shortAddress(validator)}',
      coin: c.coin,
      facts: c.facts,
      from: validator,
    );
  }

  if (type.endsWith('.MsgVote') || type.endsWith('.MsgVoteWeighted')) {
    final proposal = _text(message['proposal_id']);
    final option =
        _text(message['option']).replaceAll('VOTE_OPTION_', '').replaceAll('_', ' ').toLowerCase();
    return build(
      kind: ActivityKind.governance,
      title: 'Vote on #$proposal',
      subtitle: option,
      summary: option.isNotEmpty ? 'Vote $option on proposal #$proposal' : 'Vote on proposal #$proposal',
      proposalId: proposal,
      vote: option,
    );
  }

  return build(
    kind: ActivityKind.other,
    title: humanType(type),
    subtitle: type,
    summary: humanType(type),
  );
}

/// What one transaction means for an account: its history row, and the
/// detail's headline.
@immutable
class TxDescription {
  const TxDescription({required this.described, required this.messageType});

  final DescribedMessage described;

  /// Short protobuf name of the message the row is about, e.g. `MsgUpdateClient`.
  final String messageType;
}

/// The messages of a tx search row or a `/txs/{hash}` body.
List<Map<String, Object?>> _messagesOf(Object? body) {
  final root = _record(body);
  final response = _record(root?['tx_response']) ?? root;
  final tx = _record(root?['tx']) ?? _record(response?['tx']);
  final messages = _record(tx?['body'])?['messages'];
  return [
    if (messages is List)
      for (final message in messages)
        if (_record(message) != null) _record(message)!,
  ];
}

/// Everything [describeMessage] may read about the transaction around a message.
typedef _TxContext = ({bool swapTx, List<TxTransfer> transfers, Set<String> contracts});

_TxContext _txContext(Object? body, List<Map<String, Object?>> messages) {
  final contracts = contractAddressesOf(body);
  for (final message in messages) {
    final contract = _text(message['contract']);
    if (contract.isNotEmpty) contracts.add(contract);
  }
  return (swapTx: isSwapTx(messages), transfers: readTxTransfers(body), contracts: contracts);
}

/// Read one transaction for [address]: the message it is about, put into words
/// with the coins its events show moving.
///
/// When someone else signed it (a relayer, a keeper settling a contract, a
/// contract's owner) and no message names this account as the recipient, the
/// row says what reached the account instead: a swap's output paid by a known
/// swap contract, a payout from a contract, or a plain receipt. That is how a
/// Skip swap arriving through ibc-hooks, or a savings circle paying out, shows
/// as money received rather than as a relayer's "Update Client" or someone
/// else's "Call tick".
TxDescription? describeTx(
  Object? body,
  String address,
  String chainId, {
  Map<String, String> feeRecipients = const {},
}) {
  final messages = _messagesOf(body);
  final message = pickMessage(messages, address);
  if (message == null) return null;
  final shared = _txContext(body, messages);
  final described = describeMessage(
    message,
    address,
    chainId,
    swapTx: shared.swapTx,
    feeRecipients: feeRecipients,
    transfers: shared.transfers,
    contracts: shared.contracts,
    msgIndex: messages.indexOf(message),
  );
  final messageType = shortTypeName(_typeUrlOf(message));
  final arriving = described.kind == ActivityKind.received ||
      (described.kind == ActivityKind.ibc &&
          described.amount != null &&
          !described.amount!.startsWith('-'));
  if (arriving || messages.any((each) => _signedBy(each, address))) {
    return TxDescription(described: described, messageType: messageType);
  }

  final incoming = incomingCoins(shared.transfers, address);
  if (incoming.isEmpty) return TxDescription(described: described, messageType: messageType);
  final coin = incoming.first;
  final sender = coin.sender;
  final known = knownContracts()[sender];
  final fromContract = known != null || shared.contracts.contains(sender);
  final facts = _factsOf(identityOf(chainId, coin.denom));
  final words = _coinWords(coin.amount, facts, coin.denom);

  DescribedMessage receipt(ActivityKind kind, String title, String subtitle, String summary, {String? contract}) =>
      DescribedMessage(
        kind: kind,
        title: title,
        subtitle: subtitle,
        summary: summary,
        amount: coin.amount,
        denom: coin.denom,
        decimals: facts.decimals,
        decimalsKnown: facts.decimalsKnown,
        symbol: facts.ticker,
        unknownCoin: facts.unknown,
        from: sender,
        to: address,
        contract: contract,
      );

  final DescribedMessage row;
  if (known != null && known.swap) {
    row = receipt(
      ActivityKind.swap,
      'Receive ${facts.ticker} from a swap',
      'via ${known.name}',
      'Receive $words, the output of a swap through ${known.name}',
      contract: sender,
    );
  } else if (fromContract) {
    row = receipt(
      ActivityKind.contract,
      'Receive ${facts.ticker} from a contract',
      'from $sender',
      'Receive $words from the contract ${shortAddress(sender)}',
      contract: sender,
    );
  } else {
    row = receipt(
      ActivityKind.received,
      'Receive ${facts.ticker}',
      'from $sender',
      'Receive $words from ${shortAddress(sender)}',
    );
  }
  return TxDescription(described: row, messageType: messageType);
}

/// Turn one tx search response row into a history row for [address].
ActivityItem? activityFromTxResponse(
  Map<String, Object?> tx,
  String chainId,
  String address, {
  Map<String, String> feeRecipients = const {},
}) {
  final hash = _text(tx['txhash']);
  if (hash.isEmpty) return null;
  final description = describeTx(tx, address, chainId, feeRecipients: feeRecipients);
  if (description == null) return null;
  final described = description.described;
  final code = tx['code'];
  return ActivityItem(
    chainId: chainId,
    hash: hash,
    kind: described.kind,
    title: described.title,
    subtitle: described.subtitle,
    timestamp: DateTime.tryParse(_text(tx['timestamp'])) ?? DateTime.fromMillisecondsSinceEpoch(0),
    success: code == null || (code is num && code == 0),
    amount: described.amount,
    denom: described.denom,
    decimals: described.decimals,
    decimalsKnown: described.decimalsKnown,
    symbol: described.symbol,
    unknownCoin: described.unknownCoin,
    from: described.from,
    to: described.to,
    channel: described.channel,
    contract: described.contract,
    messageType: description.messageType,
    zuniaFee: described.zuniaFee,
    swap: isSwapTx(_messagesOf(tx)),
  );
}

/* -------------------------------------------------------------------------- *
 * Showing a row's amount
 * -------------------------------------------------------------------------- */

/// `-` when value left the account, `+` when it arrived, nothing for staking.
String activitySign(ActivityItem item) {
  if (item.outgoing) return '-';
  return item.kind == ActivityKind.received ||
          item.kind == ActivityKind.ibc ||
          item.kind == ActivityKind.claim ||
          (item.amount != null && (item.kind == ActivityKind.contract || item.kind == ActivityKind.swap))
      ? '+'
      : '';
}

/// A row's amount for lists (`history`) or the detail (`confirm`): `-12.34
/// USDC.n`, `+12340000 base units ibc/498A…6BA6E4`. Null when nothing moved.
String? activityAmountText(
  ActivityItem item, {
  TokenAmountVariant variant = TokenAmountVariant.history,
  bool hidden = false,
}) {
  final unsigned = item.amount?.replaceFirst('-', '') ?? '';
  if (!_digits.hasMatch(unsigned) || !unsigned.contains(RegExp('[1-9]'))) return null;
  if (hidden) return maskedAmount;
  final scale = item.scale;
  final value = formatTokenAmount(unsigned, scale, variant);
  final unit = amountUnit(scale);
  return '${activitySign(item)}$value${unit.isEmpty ? '' : ' $unit'}';
}

/* -------------------------------------------------------------------------- *
 * One transaction
 * -------------------------------------------------------------------------- */

@immutable
class TxFeeCoin {
  const TxFeeCoin({required this.denom, required this.amount, required this.scale});
  final String denom;
  final String amount;
  final AmountScale scale;
}

@immutable
class TxDetailMessage {
  const TxDetailMessage({required this.type, required this.described});
  final String type;
  final DescribedMessage described;
}

/// Everything the transaction detail shows, read from the chain.
@immutable
class TxDetailInfo {
  const TxDetailInfo({
    required this.chainId,
    required this.hash,
    required this.height,
    required this.timestamp,
    required this.success,
    required this.error,
    required this.memo,
    required this.fee,
    required this.gasWanted,
    required this.gasUsed,
    required this.messages,
    required this.packets,
    required this.swap,
    this.headline,
  });

  final String chainId;
  final String hash;
  final String? height;
  final DateTime? timestamp;
  final bool success;

  /// The chain's own words when it rejected the transaction.
  final String? error;
  final String memo;
  final List<TxFeeCoin> fee;
  final String? gasWanted;
  final String? gasUsed;
  final List<TxDetailMessage> messages;

  /// IBC packets the transaction sent, to follow them across chains.
  final List<ExtractedPacket> packets;
  final bool swap;

  /// What the transaction means for the account, the way its history row says
  /// it ([describeTx]): a payout another account signed reads as the payout
  /// here too, not as their call.
  final TxDescription? headline;

  /// The Zunia fee rows of a swap, if any.
  List<DescribedMessage> get zuniaFees =>
      [for (final message in messages) if (message.described.zuniaFee) message.described];
}

const int _maxErrorChars = 400;

/// `/cosmos/tx/v1beta1/txs/{hash}` read into the detail. Null when the body
/// is not a transaction.
TxDetailInfo? parseTxDetail(
  Object? body,
  String chainId,
  String address, {
  Map<String, String> feeRecipients = const {},
}) {
  final root = _record(body);
  final response = _record(root?['tx_response']) ?? root;
  final hash = _text(response?['txhash']);
  if (response == null || hash.isEmpty) return null;
  final tx = _record(root?['tx']) ?? _record(response['tx']);
  final txBody = _record(tx?['body']);
  final fee = _record(_record(tx?['auth_info'])?['fee']);
  final code = response['code'] is num ? (response['code'] as num).toInt() : 0;
  final rawLog = _text(response['raw_log']);
  final messages = <Map<String, Object?>>[
    if (txBody?['messages'] is List)
      for (final message in txBody!['messages'] as List)
        if (_record(message) != null) _record(message)!,
  ];
  final shared = _txContext(body, messages);
  final swap = shared.swapTx;
  final headline = describeTx(body, address, chainId, feeRecipients: feeRecipients);
  final feeCoins = <TxFeeCoin>[];
  if (fee?['amount'] is List) {
    for (final raw in fee!['amount'] as List) {
      final coin = _firstCoin(raw);
      if (coin == null) continue;
      feeCoins.add(TxFeeCoin(
        denom: coin.denom,
        amount: coin.amount,
        scale: AmountScale.of(identityOf(chainId, coin.denom)),
      ));
    }
  }
  final error = code == 0
      ? null
      : (rawLog.isNotEmpty ? rawLog : 'The chain rejected it with code $code.');
  return TxDetailInfo(
    chainId: chainId,
    hash: hash,
    height: _text(response['height']).isEmpty ? null : _text(response['height']),
    timestamp: DateTime.tryParse(_text(response['timestamp'])),
    success: code == 0,
    error: error == null || error.length <= _maxErrorChars ? error : error.substring(0, _maxErrorChars),
    memo: _text(txBody?['memo']),
    fee: feeCoins,
    gasWanted: _text(response['gas_wanted']).isEmpty ? null : _text(response['gas_wanted']),
    gasUsed: _text(response['gas_used']).isEmpty ? null : _text(response['gas_used']),
    messages: [
      for (var index = 0; index < messages.length; index++)
        TxDetailMessage(
          type: shortTypeName(_typeUrlOf(messages[index])),
          described: describeMessage(
            messages[index],
            address,
            chainId,
            swapTx: swap,
            feeRecipients: feeRecipients,
            transfers: shared.transfers,
            contracts: shared.contracts,
            msgIndex: index,
          ),
        ),
    ],
    // A failed transaction sends nothing, whatever its messages asked for.
    packets: code == 0 ? extractPacketsFromTx(body) : const [],
    swap: swap,
    headline: headline,
  );
}

/* -------------------------------------------------------------------------- *
 * Filters
 * -------------------------------------------------------------------------- */

/// The Activity screen's filters, in the order they are offered.
enum ActivityFilter { all, sent, received, ibc, staking, claim, governance, contract, swap }

extension ActivityFilterLabel on ActivityFilter {
  String get label => switch (this) {
        ActivityFilter.all => 'All',
        ActivityFilter.sent => 'Sent',
        ActivityFilter.received => 'Received',
        ActivityFilter.ibc => 'IBC',
        ActivityFilter.staking => 'Staking',
        ActivityFilter.claim => 'Claim',
        ActivityFilter.governance => 'Gov',
        ActivityFilter.contract => 'Contracts',
        ActivityFilter.swap => 'Swap',
      };
}

/// Whether [item] belongs under [filter]. A transfer over IBC is still a send
/// or a receipt, claimed rewards count as staking too, and a contract's payout
/// is money received.
bool activityMatches(ActivityItem item, ActivityFilter filter) => switch (filter) {
      ActivityFilter.all => true,
      ActivityFilter.staking => item.kind == ActivityKind.staking || item.kind == ActivityKind.claim,
      ActivityFilter.sent =>
        item.kind == ActivityKind.sent || (item.kind == ActivityKind.ibc && item.outgoing),
      ActivityFilter.received =>
        item.kind == ActivityKind.received ||
            (item.kind == ActivityKind.ibc && !item.outgoing) ||
            (item.kind == ActivityKind.contract && item.amount != null && !item.outgoing),
      ActivityFilter.ibc => item.kind == ActivityKind.ibc,
      ActivityFilter.claim => item.kind == ActivityKind.claim,
      ActivityFilter.governance => item.kind == ActivityKind.governance,
      ActivityFilter.contract => item.kind == ActivityKind.contract,
      ActivityFilter.swap => item.kind == ActivityKind.swap || item.swap,
    };

/// Every word of [query] appears in the row's title, subtitle, coin, chain or hash.
bool activitySearchMatches(ActivityItem item, String query, {String? chainName}) {
  final words = query.toLowerCase().split(RegExp(r'\s+')).where((w) => w.isNotEmpty);
  if (words.isEmpty) return true;
  final haystack = [
    item.title,
    item.subtitle,
    item.symbol,
    item.denom ?? '',
    item.chainId,
    chainName ?? '',
    item.hash,
    item.from ?? '',
    item.to ?? '',
  ].join(' ').toLowerCase();
  return words.every(haystack.contains);
}
