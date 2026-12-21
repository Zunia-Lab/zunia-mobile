import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:zunia_mobile/activity/activity_model.dart';
import 'package:zunia_mobile/activity/bundled_links.dart';
import 'package:zunia_mobile/activity/contract_calls.dart';
import 'package:zunia_mobile/swap/one_signature.dart';
import 'package:zunia_mobile/tokens/token_identity.dart';

import '../support/catalog.dart';
import '../support/swap_fixtures.dart' show bech;

/// Contract activity, transactions someone else signed, swaps through Skip,
/// rewards and liquidity, against the extension's own cases
/// (lib/__tests__/contract-activity.test.ts). Addresses are synthetic.
final me = bech('osmo', 1);
final keeper = bech('osmo', 2);
final relayer = bech('osmo', 3);
final validator = bech('osmovaloper', 4);
final distribution = bech('osmo', 5);
final pool = bech('osmo', 6, 32);
final circle = bech('osmo', 7, 32);
final token = bech('osmo', 8, 32);
final hubMe = bech('cosmos', 1);
const skip = kSkipEntryPoint;
const xcs = 'osmo1uwk8xc6q0s6t5qcpr6rht3sczu6du83xq8pwxjua0hfj5hzcnh3sqxwvxs';
const usdcInj = 'ibc/794C7D7F3B857713878A3A1927251FA6AC1EEE520424C1F6FAFE9BA26D476138';
const atomOnOsmosis = 'ibc/27394FB092D2ECCD56123C74F36E4C1F926001CEADA9CA97EA622B25F41E5EB2';

List<Map<String, String>> attrs(List<(String, String)> pairs) => [
      for (final (key, value) in pairs) {'key': key, 'value': value},
    ];

Map<String, Object?> transfer(String sender, String recipient, String amount, [int? msgIndex]) => {
      'type': 'transfer',
      'attributes': attrs([
        ('recipient', recipient),
        ('sender', sender),
        ('amount', amount),
        if (msgIndex != null) ('msg_index', '$msgIndex'),
      ]),
    };

Map<String, Object?> ran(String contract, [int msgIndex = 0]) => {
      'type': 'execute',
      'attributes': attrs([('_contract_address', contract), ('msg_index', '$msgIndex')]),
    };

/// A tx search row, as SDK 0.50 nodes return it.
Map<String, Object?> txRow(List<Object?> messages, [List<Object?> events = const [], String memo = '']) => {
      'txhash': 'HASH',
      'code': 0,
      'timestamp': '2026-12-20T10:00:00Z',
      'tx': {
        'body': {'memo': memo, 'messages': messages},
      },
      'logs': [],
      'events': events,
    };

Map<String, Object?> execute(String sender, String contract, Object? msg, [List<Object?> funds = const []]) => {
      '@type': '/cosmwasm.wasm.v1.MsgExecuteContract',
      'sender': sender,
      'contract': contract,
      'msg': msg,
      'funds': funds,
    };

String b64(Object value) => base64.encode(utf8.encode(jsonEncode(value)));

void main() {
  setUpAll(() async {
    await loadBundledData();
    setBundledLinks(xcsContracts: const [xcs]);
  });

  DescribedMessage? row(Object? body, String address, String chainId) =>
      describeTx(body, address, chainId)?.described;

  group("the account's own contract calls", () {
    test('names the action and shows what was attached as paid', () {
      final result = describeTx(
        txRow(
          [
            execute(me, circle, {'deposit_contribution': {}}, [
              {'denom': 'uosmo', 'amount': '5000000'},
            ]),
          ],
          [ran(circle)],
        ),
        me,
        'osmosis-1',
      )!;
      final described = result.described;
      expect(described.kind, ActivityKind.contract);
      expect(described.title, 'Deposit contribution');
      expect(described.subtitle, 'on $circle');
      expect(described.amount, '-5000000');
      expect(described.denom, 'uosmo');
      expect(described.symbol, 'OSMO');
      expect(described.to, circle);
      expect(described.contract, circle);
      expect(result.messageType, 'MsgExecuteContract');
    });

    test('shows what the contract paid back when nothing was attached', () {
      final described = row(
        txRow(
          [
            execute(me, circle, {
              'claim_payout': {'circle_id': 1},
            }),
          ],
          [ran(circle), transfer(circle, me, '12000000uosmo', 0)],
        ),
        me,
        'osmosis-1',
      )!;
      expect(described.kind, ActivityKind.contract);
      expect(described.title, 'Claim payout');
      expect(described.amount, '12000000');
      expect(described.from, circle);
    });

    test('never quotes an action name that is not a plain short name', () {
      for (final msg in <Map<String, Object?>>[
        {'visit evil.example': <String, Object?>{}},
        {'a' * 60: <String, Object?>{}},
        {'one': <String, Object?>{}, 'two': <String, Object?>{}},
      ]) {
        expect(describeMessage(execute(me, circle, msg), me, 'osmosis-1').title, 'Contract call');
      }
      expect(contractActionWords('joinCircle'), 'Join circle');
      expect(contractActionWords('increase-allowance'), 'Increase allowance');
      expect(contractActionWords('deposit_contribution'), 'Deposit contribution');
    });

    test("reads the ExecuteMsg as base64, as Injective's JSON string, and not at all when encrypted", () {
      expect(describeMessage(execute(me, circle, b64({'stake': {}})), me, 'osmosis-1').title, 'Stake');
      final compat = <String, Object?>{
        '@type': '/injective.wasmx.v1.MsgExecuteContractCompat',
        'sender': 'inj1me',
        'contract': 'inj1contract',
        'msg': jsonEncode({'deposit': {}}),
        'funds': '1000000inj',
      };
      final call = contractCallOf(compat)!;
      expect(call.action, 'deposit');
      expect(call.funds, [(denom: 'inj', amount: '1000000')]);
      final described = describeMessage(compat, 'inj1me', 'injective-1');
      expect(described.kind, ActivityKind.contract);
      expect(described.title, 'Deposit');
      expect(described.amount, '-1000000');
      expect(described.denom, 'inj');
      final secret = <String, Object?>{
        '@type': '/secret.compute.v1beta1.MsgExecuteContract',
        'sender': 'secret1me',
        'contract': 'secret1contract',
        'msg': base64.encode([0, 159, 146, 150]),
      };
      expect(describeMessage(secret, 'secret1me', 'secret-4').title, 'Private contract call');
    });

    test('reads CW20 and CW721 moves as sends', () {
      final cw20 = identityOf('osmosis-1', 'cw20:$token').ticker;
      final sent = describeMessage(
        execute(me, token, {
          'transfer': {'recipient': keeper, 'amount': '250'},
        }),
        me,
        'osmosis-1',
      );
      expect(sent.kind, ActivityKind.sent);
      expect(sent.title, 'Send $cw20');
      expect(sent.amount, '-250');
      expect(sent.denom, 'cw20:$token');
      expect(sent.to, keeper);
      // `send` hands the token to a contract; a swap inside reads as a swap.
      final swap = describeMessage(
        execute(me, token, {
          'send': {
            'contract': circle,
            'amount': '250',
            'msg': b64({
              'swap': {'belief_price': '1'},
            }),
          },
        }),
        me,
        'osmosis-1',
      );
      expect(swap.kind, ActivityKind.swap);
      expect(swap.title, 'Swap $cw20');
      expect(swap.amount, '-250');
      final plain = describeMessage(
        execute(me, token, {
          'send': {
            'contract': circle,
            'amount': '250',
            'msg': b64({'bond': {}}),
          },
        }),
        me,
        'osmosis-1',
      );
      expect(plain.kind, ActivityKind.contract);
      expect(plain.title, 'Send $cw20 to a contract');
      expect(plain.to, circle);
      final nft = describeMessage(
        execute(me, token, {
          'transfer_nft': {'recipient': keeper, 'token_id': '7'},
        }),
        me,
        'osmosis-1',
      );
      expect(nft.kind, ActivityKind.sent);
      expect(nft.title, 'Send NFT #7');
      expect(nft.to, keeper);
    });

    test('reads contract creation and upgrades', () {
      final create = describeMessage(
        {
          '@type': '/cosmwasm.wasm.v1.MsgInstantiateContract',
          'sender': me,
          'code_id': '42',
          'label': 'x',
          'msg': <String, Object?>{},
          'funds': <Object?>[],
        },
        me,
        'osmosis-1',
      );
      expect(create.kind, ActivityKind.contract);
      expect(create.title, 'Create contract');
      expect(create.subtitle, 'from code #42');
      final migrate = describeMessage(
        {'@type': '/cosmwasm.wasm.v1.MsgMigrateContract', 'sender': me, 'contract': circle, 'code_id': '43'},
        me,
        'osmosis-1',
      );
      expect(migrate.kind, ActivityKind.contract);
      expect(migrate.title, 'Upgrade contract');
      expect(migrate.contract, circle);
      expect(
        describeMessage({'@type': '/cosmwasm.wasm.v1.MsgStoreCode', 'sender': me}, me, 'osmosis-1').title,
        'Upload contract code',
      );
      expect(
        describeMessage({'@type': '/cosmwasm.wasm.v1.MsgClearAdmin', 'sender': me, 'contract': circle}, me, 'osmosis-1')
            .title,
        'Remove contract admin',
      );
    });
  });

  group('transactions someone else signed', () {
    test("reads a keeper's settlement that pays the account as a payout, without their action name", () {
      final body = txRow(
        [
          execute(keeper, circle, {'claim_your_prize_at_example': <String, Object?>{}}),
        ],
        [ran(circle), transfer(circle, me, '10000000uosmo', 0)],
      );
      final described = row(body, me, 'osmosis-1')!;
      expect(described.kind, ActivityKind.contract);
      expect(described.title, 'Receive OSMO from a contract');
      expect(described.subtitle, 'from $circle');
      expect(described.amount, '10000000');
      expect(described.from, circle);
      expect(described.to, me);
      expect(described.contract, circle);
      expect(jsonEncode([described.title, described.subtitle, described.summary]), isNot(contains('prize')));
      // The detail's headline agrees with the row, and its message list does not quote them either.
      final detail = parseTxDetail({'tx': body['tx'], 'tx_response': body}, 'osmosis-1', me)!;
      expect(detail.headline?.described.kind, ActivityKind.contract);
      expect(detail.headline?.described.title, 'Receive OSMO from a contract');
      expect(detail.headline?.described.from, circle);
      expect(detail.messages.first.described.kind, ActivityKind.contract);
      expect(detail.messages.first.described.title, 'Contract call');
      expect(detail.messages.first.described.from, keeper);
      expect(
        [for (final m in detail.messages) '${m.described.title} ${m.described.subtitle} ${m.described.summary}']
            .join(' '),
        isNot(contains('prize')),
      );
    });

    test('reads a swap\'s output that Skip pays through ibc-hooks as a swap, not as a client update', () {
      final packet = {
        '@type': '/ibc.core.channel.v1.MsgRecvPacket',
        'signer': relayer,
        'packet': {
          'destination_channel': 'channel-0',
          'data': base64.encode(utf8.encode(jsonEncode({
            'denom': 'uatom',
            'amount': '49750000',
            'sender': hubMe,
            'receiver': skip,
            'memo': '{}',
          }))),
        },
      };
      final body = txRow(
        [
          {'@type': '/ibc.core.client.v1.MsgUpdateClient', 'signer': relayer, 'client_id': '07-tendermint-1'},
          packet,
        ],
        [ran(skip, 1), transfer(skip, me, '48989977$usdcInj', 1)],
      );
      final described = row(body, me, 'osmosis-1')!;
      expect(described.kind, ActivityKind.swap);
      expect(described.title, 'Receive USDC.inj from a swap');
      expect(described.subtitle, 'via Skip Go');
      expect(described.amount, '48989977');
      expect(described.denom, usdcInj);
      expect(described.from, skip);
    });

    test('names a payout from the crosschain-swaps contract as a swap too', () {
      final body = txRow(
        [
          execute(keeper, circle, {'tick': <String, Object?>{}}),
        ],
        [ran(circle), transfer(xcs, me, '5uosmo', 0)],
      );
      final described = row(body, me, 'osmosis-1')!;
      expect(described.kind, ActivityKind.swap);
      expect(described.subtitle, 'via Osmosis swaps');
    });

    test("keeps a plain delivery a receipt, and a relayer's other work as it was", () {
      final plain = row(
        txRow(
          [send(keeper, me, 'uosmo', '3')],
          [transfer(keeper, me, '3uosmo', 0)],
        ),
        me,
        'osmosis-1',
      )!;
      expect(plain.kind, ActivityKind.received);
      expect(plain.title, 'Receive OSMO');
      expect(plain.amount, '3');
      final update = row(
        txRow([
          {'@type': '/ibc.core.client.v1.MsgUpdateClient', 'signer': relayer, 'client_id': '07-tendermint-1'},
        ]),
        me,
        'osmosis-1',
      )!;
      expect(update.kind, ActivityKind.other);
      expect(update.title, 'Update Client');
    });

    test('reads a coin from someone else\'s transaction that no contract sent as a receipt', () {
      final body = txRow(
        [
          {'@type': '/cosmos.gov.v1beta1.MsgVote', 'voter': keeper, 'proposal_id': '1', 'option': 'VOTE_OPTION_YES'},
        ],
        [transfer(keeper, me, '9uosmo', 0)],
      );
      final described = row(body, me, 'osmosis-1')!;
      expect(described.kind, ActivityKind.received);
      expect(described.subtitle, 'from $keeper');
    });
  });

  group('swaps through Skip', () {
    String skipMemo(String outDenom) => jsonEncode({
          'wasm': {
            'contract': skip,
            'msg': {
              'swap_and_action': {
                'user_swap': {
                  'swap_exact_asset_in': {
                    'swap_venue_name': 'osmosis-poolmanager',
                    'operations': [
                      {'pool': '1', 'denom_in': atomOnOsmosis, 'denom_out': outDenom},
                    ],
                  },
                },
                'min_asset': {
                  'native': {'denom': outDenom, 'amount': '1'},
                },
                'timeout_timestamp': 1,
                'post_swap_action': {
                  'transfer': {'to_address': me},
                },
                'affiliates': <Object?>[],
              },
            },
          },
        });
    Map<String, Object?> hubSwap(String memo) => {
          '@type': '/ibc.applications.transfer.v1.MsgTransfer',
          'source_port': 'transfer',
          'source_channel': 'channel-141',
          'sender': hubMe,
          'receiver': skip,
          'token': {'denom': 'uatom', 'amount': '49750000'},
          'memo': memo,
        };

    test('reads a transfer whose memo swaps on Osmosis as the swap it is', () {
      final described = row(txRow([hubSwap(skipMemo(usdcInj))]), hubMe, 'cosmoshub-4')!;
      expect(described.kind, ActivityKind.swap);
      expect(described.title, 'Swap ATOM for USDC.inj');
      expect(described.subtitle, 'via Skip Go');
      expect(described.amount, '-49750000');
      expect(described.channel, 'channel-141');
      expect(isSwapTx([hubSwap(skipMemo(usdcInj))]), isTrue);
    });

    test('follows packet-forward hops to the swap, and names no output nothing lists', () {
      final forwarded = jsonEncode({
        'forward': {
          'receiver': 'pfm',
          'port': 'transfer',
          'channel': 'channel-0',
          'next': jsonDecode(skipMemo(usdcInj)),
        },
      });
      final intent = swapOfMemo(forwarded)!;
      expect(intent.contract, skip);
      expect(intent.outDenom, usdcInj);
      expect(intent.venue, SwapVia.skip);
      expect(row(txRow([hubSwap(forwarded)]), hubMe, 'cosmoshub-4')!.title, 'Swap ATOM for USDC.inj');
      expect(row(txRow([hubSwap(skipMemo('factory/osmo1nobody/fake'))]), hubMe, 'cosmoshub-4')!.title, 'Swap ATOM');
      // A memo that is plain text, or JSON that swaps nothing, is a transfer.
      expect(swapOfMemo('Swap ATOM · by Zunia-wallet'), isNull);
      final other = jsonEncode({
        'wasm': {
          'contract': skip,
          'msg': {'other': <String, Object?>{}},
        },
      });
      expect(row(txRow([hubSwap(other)]), hubMe, 'cosmoshub-4')!.kind, ActivityKind.ibc);
    });

    test('reads a swap_and_action call on Osmosis as a swap', () {
      final msg = (jsonDecode(skipMemo(usdcInj)) as Map)['wasm']['msg'];
      final call = execute(me, skip, msg, [
        {'denom': 'uosmo', 'amount': '9950000'},
      ]);
      expect(isSwapTx([call]), isTrue);
      final described = row(txRow([call]), me, 'osmosis-1')!;
      expect(described.kind, ActivityKind.swap);
      expect(described.title, 'Swap OSMO for USDC.inj');
      expect(described.subtitle, 'via Skip Go');
      expect(described.amount, '-9950000');
    });
  });

  group('rewards and liquidity', () {
    test('shows the reward a claim paid, from the events', () {
      final claim = {
        '@type': '/cosmos.distribution.v1beta1.MsgWithdrawDelegatorReward',
        'delegator_address': me,
        'validator_address': validator,
      };
      final described = row(txRow([claim], [transfer(distribution, me, '71384uosmo', 0)]), me, 'osmosis-1')!;
      expect(described.kind, ActivityKind.claim);
      expect(described.title, 'Claim rewards');
      expect(described.amount, '71384');
      expect(described.denom, 'uosmo');
    });

    test('reads Osmosis positions as liquidity, ahead of the swap that zaps into them', () {
      final swap = {
        '@type': '/osmosis.poolmanager.v1beta1.MsgSwapExactAmountIn',
        'sender': me,
        'routes': [
          {'pool_id': '1', 'token_out_denom': 'uosmo'},
        ],
        'token_in': {'denom': usdcInj, 'amount': '100'},
        'token_out_min_amount': '1',
      };
      final create = {
        '@type': '/osmosis.concentratedliquidity.v1beta1.MsgCreatePosition',
        'sender': me,
        'pool_id': '3600',
        'tokens_provided': [
          {'denom': usdcInj, 'amount': '40000000'},
        ],
      };
      expect(identical(pickMessage([swap, create], me), create), isTrue);
      final added = row(txRow([swap, create]), me, 'osmosis-1')!;
      expect(added.kind, ActivityKind.swap);
      expect(added.title, 'Add liquidity');
      expect(added.subtitle, 'in pool #3600');
      expect(added.amount, '-40000000');

      final withdraw = {
        '@type': '/osmosis.concentratedliquidity.v1beta1.MsgWithdrawPosition',
        'sender': me,
        'position_id': '15539054',
        'liquidity_amount': '1',
      };
      final removed = row(
        txRow([withdraw], [transfer(pool, me, '40970096uosmo', 0), transfer(me, keeper, '5uosmo', 1)]),
        me,
        'osmosis-1',
      )!;
      expect(removed.title, 'Remove liquidity');
      expect(removed.subtitle, 'in position #15539054');
      expect(removed.amount, '40970096');

      final collect = [
        {
          '@type': '/osmosis.concentratedliquidity.v1beta1.MsgCollectSpreadRewards',
          'sender': me,
          'position_ids': ['1'],
        },
        {
          '@type': '/osmosis.concentratedliquidity.v1beta1.MsgCollectIncentives',
          'sender': me,
          'position_ids': ['1'],
        },
      ];
      final collected = row(txRow(collect, [transfer(pool, me, '688uion,141853uosmo', 0)]), me, 'osmosis-1')!;
      expect(collected.kind, ActivityKind.claim);
      expect(collected.title, 'Collect pool fees');
      expect(collected.amount, '141853');
      expect(collected.denom, 'uosmo');
    });

    test('titles a pool swap by its tokens, not its message type', () {
      final swap = {
        '@type': '/osmosis.poolmanager.v1beta1.MsgSwapExactAmountIn',
        'sender': me,
        'routes': [
          {'pool_id': '1464', 'token_out_denom': usdcInj},
        ],
        'token_in': {'denom': 'uosmo', 'amount': '1000000'},
        'token_out_min_amount': '1',
      };
      final described = describeMessage(swap, me, 'osmosis-1');
      expect(described.title, 'Swap OSMO for USDC.inj');
      expect(described.subtitle, 'in pool #1464');
      final two = {
        ...swap,
        'routes': [
          {'pool_id': '1', 'token_out_denom': 'uion'},
          {'pool_id': '2', 'token_out_denom': usdcInj},
        ],
      };
      expect(describeMessage(two, me, 'osmosis-1').subtitle, 'through 2 pools');
    });
  });

  group('the contract filter and signs', () {
    ActivityItem item(ActivityKind kind, String? amount) => ActivityItem(
          chainId: 'osmosis-1',
          hash: 'H',
          kind: kind,
          title: 't',
          subtitle: 's',
          timestamp: DateTime.utc(2026, 12, 20),
          success: true,
          amount: amount,
        );

    test('lists contract rows under Contracts, and payouts under Received too', () {
      final payout = item(ActivityKind.contract, '12000000');
      final deposit = item(ActivityKind.contract, '-5000000');
      final plain = item(ActivityKind.contract, null);
      expect(ActivityFilter.values.indexOf(ActivityFilter.contract), lessThan(ActivityFilter.values.indexOf(ActivityFilter.swap)));
      expect(ActivityFilter.contract.label, 'Contracts');
      for (final each in [payout, deposit, plain]) {
        expect(activityMatches(each, ActivityFilter.contract), isTrue);
        expect(activityMatches(each, ActivityFilter.swap), isFalse);
      }
      expect(activityMatches(payout, ActivityFilter.received), isTrue);
      expect(activityMatches(deposit, ActivityFilter.received), isFalse);
      expect(activityMatches(plain, ActivityFilter.received), isFalse);
      expect(activitySign(payout), '+');
      expect(activitySign(deposit), '-');
    });
  });
}

Map<String, Object?> send(String from, String to, String denom, String amount) => {
      '@type': '/cosmos.bank.v1beta1.MsgSend',
      'from_address': from,
      'to_address': to,
      'amount': [
        {'denom': denom, 'amount': amount},
      ],
    };
