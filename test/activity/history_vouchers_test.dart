import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zunia_mobile/chains/chain_catalog.dart';
import 'package:zunia_mobile/services/chain_client.dart';
import 'package:zunia_mobile/tokens/token_identity.dart';

import '../support/catalog.dart';

/// History rows name the vouchers they mention even when the account no
/// longer holds them. The balance reader traces held vouchers only, so a coin
/// sent away entirely used to read in base units with its hash
/// (`-52875075958703384 base units ibc/8EC2…`).
void main() {
  late HttpServer server;
  late ChainClient client;

  const address = 'test1qyqszqgpqyqszqgpqyqszqgpqyqszqgpxsfa9u';
  // A channel no table lists: only a trace walk can name this voucher.
  final voucher = ibcDenomFor('transfer/channel-9999', 'inj');

  setUpAll(() async {
    await loadBundledData();
    // The test binding answers every HTTP request with 400; this test talks
    // to its own loopback LCD.
    HttpOverrides.global = null;
  });
  setUp(resetTokenIdentityState);

  Future<void> serveSend() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      request.response.headers.contentType = ContentType.json;
      if (request.uri.path.endsWith('/cosmos/tx/v1beta1/txs')) {
        request.response.write(jsonEncode({
          'tx_responses': [
            {
              'txhash': 'SEND',
              'code': 0,
              'timestamp': '2026-12-19T10:00:00Z',
              'tx': {
                'body': {
                  'messages': [
                    {
                      '@type': '/ibc.applications.transfer.v1.MsgTransfer',
                      'source_port': 'transfer',
                      'source_channel': 'channel-9999',
                      'token': {'denom': voucher, 'amount': '52875075958703384'},
                      'sender': address,
                      'receiver': 'inj1qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszq',
                    },
                  ],
                },
              },
            },
          ],
        }));
      } else {
        request.response.statusCode = HttpStatus.notFound;
      }
      await request.response.close();
    });
    client = ChainClient(enabled: true, timeout: const Duration(milliseconds: 400));
  }

  ChainEntry chain() => ChainEntry(
        chainId: 'testchain-1',
        chainName: 'Testchain',
        bech32Prefix: 'test',
        coinType: 118,
        network: 'testnet',
        coinDenom: 'TEST',
        coinMinimalDenom: 'utest',
        coinDecimals: 6,
        feeDenom: 'TEST',
        feeMinimalDenom: 'utest',
        feeDecimals: 6,
        rest: 'http://127.0.0.1:${server.port}',
      );

  tearDown(() async {
    client.close();
    await server.close(force: true);
  });

  test('a voucher the history mentions is traced, then its rows are read again', () async {
    await serveSend();
    final asked = <List<String>>[];
    final rows = await client.activity(chain(), address, nameVouchers: (vouchers) async {
      asked.add(vouchers);
      // What the trace walk learns: channel-9999 leads to Injective.
      debugAddTraceFact(
        'testchain-1',
        voucher,
        TraceFact(
          o: 'injective-1',
          b: 'inj',
          p: 'transfer/channel-9999',
          h: const ['injective-1'],
          at: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      return true;
    });

    expect(asked, [
      [voucher],
    ]);
    expect(rows.single.unknownCoin, isFalse);
    expect(rows.single.title, startsWith('Send INJ'));
    expect(rows.single.decimals, 18);
  });

  test('a voucher nothing traces stays in base units, and the history still reads', () async {
    await serveSend();
    final rows = await client.activity(chain(), address, nameVouchers: (_) async => false);
    expect(rows.single.unknownCoin, isTrue);
    expect(rows.single.denom, voucher);
  });

  test('a history that names every coin asks nothing', () async {
    await serveSend();
    debugAddTraceFact(
      'testchain-1',
      voucher,
      TraceFact(o: 'injective-1', b: 'inj', p: 'transfer/channel-9999', h: const ['injective-1'], at: 1),
    );
    var asked = false;
    await client.activity(chain(), address, nameVouchers: (_) async => asked = true);
    expect(asked, isFalse);
  });
}
