import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:zunia_mobile/activity/tx_events.dart';

/// The event reader, against the extension's own cases
/// (lib/__tests__/tx-events.test.ts).
const me = 'osmo1me';
const pool = 'osmo1pool';
const feeCollector = 'osmo1feecollector';
const contract = 'osmo1contract';

String b64(String value) => base64.encode(utf8.encode(value));

List<Map<String, String>> attrs(List<(String, String)> pairs) => [
      for (final (key, value) in pairs) {'key': key, 'value': value},
    ];

void main() {
  group('parseCoins', () {
    test('reads the coin lists events and compat funds write', () {
      expect(parseCoins('5uatom,12ibc/27394FB0,7factory/osmo1x/alloyed/allUSDC'), [
        (amount: '5', denom: 'uatom'),
        (amount: '12', denom: 'ibc/27394FB0'),
        (amount: '7', denom: 'factory/osmo1x/alloyed/allUSDC'),
      ]);
      expect(parseCoins('1000000000000000000inj'), [(amount: '1000000000000000000', denom: 'inj')]);
      // Empty, zero and malformed entries are dropped.
      expect(parseCoins(''), isEmpty);
      expect(parseCoins('0uatom,abc,5'), isEmpty);
    });
  });

  group('readTxTransfers', () {
    test('reads SDK 0.50 flat events, each tagged with its message', () {
      final tx = {
        'logs': [],
        'events': [
          // The fee: no msg_index.
          {
            'type': 'transfer',
            'attributes': attrs([('recipient', feeCollector), ('sender', me), ('amount', '500uosmo')]),
          },
          {
            'type': 'transfer',
            'attributes': attrs([
              ('recipient', me),
              ('sender', pool),
              ('amount', '7uosmo,9uion'),
              ('msg_index', '1'),
            ]),
          },
        ],
      };
      final transfers = readTxTransfers(tx);
      expect(transfers, hasLength(2));
      expect(transfers[0].sender, me);
      expect(transfers[0].recipient, feeCollector);
      expect(transfers[0].coins, [(amount: '500', denom: 'uosmo')]);
      expect(transfers[0].msgIndex, isNull);
      expect(transfers[1].sender, pool);
      expect(transfers[1].coins, [(amount: '7', denom: 'uosmo'), (amount: '9', denom: 'uion')]);
      expect(transfers[1].msgIndex, 1);
    });

    test('reads every movement of a merged log event, in order', () {
      // SDK <= 0.46 merges a message's transfers into one event with repeated keys.
      final tx = {
        'logs': [
          {
            'msg_index': 0,
            'events': [
              {
                'type': 'transfer',
                'attributes': attrs([
                  ('recipient', contract),
                  ('sender', me),
                  ('amount', '100uosmo'),
                  ('recipient', me),
                  ('sender', contract),
                  ('amount', '40uion'),
                ]),
              },
            ],
          },
        ],
        // A node that also fills the flat list: logs win, nothing counts twice.
        'events': [
          {
            'type': 'transfer',
            'attributes': attrs([('recipient', me), ('sender', contract), ('amount', '40uion')]),
          },
        ],
      };
      expect(
        [for (final t in readTxTransfers(tx)) (t.sender, t.recipient, t.coins.first.amount)],
        [(me, contract, '100'), (contract, me, '40')],
      );
    });

    test("decodes a node's base64 events, and leaves plain ones alone", () {
      final encoded = {
        'tx_response': {
          'events': [
            {
              'type': 'transfer',
              'attributes': [
                {'key': b64('recipient'), 'value': b64(me)},
                {'key': b64('sender'), 'value': b64(pool)},
                {'key': b64('amount'), 'value': b64('3uosmo')},
              ],
            },
          ],
        },
      };
      final transfers = readTxTransfers(encoded);
      expect(transfers, hasLength(1));
      expect(transfers.single.sender, pool);
      expect(transfers.single.recipient, me);
      expect(transfers.single.coins, [(amount: '3', denom: 'uosmo')]);
      expect(transfers.single.msgIndex, isNull);
    });

    test('reads nothing from a body without events', () {
      expect(readTxTransfers(null), isEmpty);
      expect(
        readTxTransfers({
          'tx_response': {'events': 'no'},
        }),
        isEmpty,
      );
    });
  });

  group('contractAddressesOf', () {
    test('collects the contracts wasm events name', () {
      final tx = {
        'events': [
          {
            'type': 'execute',
            'attributes': attrs([('_contract_address', contract)]),
          },
          {
            'type': 'wasm-payout',
            'attributes': attrs([('_contract_address', 'osmo1other'), ('action', 'tick')]),
          },
          {
            'type': 'transfer',
            'attributes': attrs([('_contract_address', 'osmo1notacontract')]),
          },
        ],
      };
      expect(contractAddressesOf(tx).toList(), [contract, 'osmo1other']);
    });
  });

  group('incomingCoins', () {
    final transfers = [
      const TxTransfer(sender: contract, recipient: me, coins: [(denom: 'uion', amount: '4')], msgIndex: 0),
      const TxTransfer(sender: pool, recipient: me, coins: [(denom: 'uosmo', amount: '6')], msgIndex: 1),
      const TxTransfer(sender: contract, recipient: me, coins: [(denom: 'uion', amount: '5')], msgIndex: 1),
      const TxTransfer(sender: me, recipient: me, coins: [(denom: 'uosmo', amount: '99')], msgIndex: 1),
      const TxTransfer(sender: me, recipient: feeCollector, coins: [(denom: 'uosmo', amount: '1')]),
    ];

    test('sums what the account received per denom, never what it sent itself', () {
      expect(incomingCoins(transfers, me), [
        (denom: 'uion', amount: '9', sender: contract),
        (denom: 'uosmo', amount: '6', sender: pool),
      ]);
    });

    test('narrows to one message and to some senders', () {
      expect(incomingCoins(transfers, me, msgIndex: 1), [
        (denom: 'uosmo', amount: '6', sender: pool),
        (denom: 'uion', amount: '5', sender: contract),
      ]);
      expect(incomingCoins(transfers, me, from: (sender) => sender == contract), [
        (denom: 'uion', amount: '9', sender: contract),
      ]);
    });

    test('reads the whole transaction when the node does not say which message moved what', () {
      final untagged = [
        for (final t in transfers)
          TxTransfer(sender: t.sender, recipient: t.recipient, coins: t.coins),
      ];
      expect(incomingCoins(untagged, me, msgIndex: 1), hasLength(2));
    });
  });
}
