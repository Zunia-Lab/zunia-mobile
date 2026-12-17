import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zunia_mobile/chains/chain_catalog.dart';
import 'package:zunia_mobile/services/chain_client.dart';

/// Endpoint failover: a dead or failing primary falls through to the next
/// endpoint the catalog lists, and the one that answered is remembered.
void main() {
  late List<HttpServer> servers;
  late List<int> hits;
  late ChainClient client;

  Future<HttpServer> start(Future<void> Function(HttpRequest) handler, int index) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      hits[index]++;
      await handler(request);
    });
    servers.add(server);
    return server;
  }

  Future<void> okBank(HttpRequest request) async {
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode({
      'balances': [
        {'denom': 'utest', 'amount': '42'},
      ],
      'pagination': {'next_key': null},
    }));
    await request.response.close();
  }

  Future<void> status(int code, HttpRequest request) async {
    request.response.statusCode = code;
    await request.response.close();
  }

  ChainEntry chain(String rest, List<String> fallbacks, {String? status, String? id}) => ChainEntry(
        chainId: id ?? 'failover-${rest.hashCode}',
        chainName: 'Failover',
        bech32Prefix: 'test',
        coinType: 118,
        network: 'mainnet',
        coinDenom: 'TEST',
        coinMinimalDenom: 'utest',
        coinDecimals: 6,
        feeDenom: 'TEST',
        feeMinimalDenom: 'utest',
        feeDecimals: 6,
        rest: rest,
        restFallbacks: fallbacks,
        status: status,
      );

  String url(int i) => 'http://127.0.0.1:${servers[i].port}';

  setUp(() {
    servers = [];
    hits = [0, 0, 0];
    ChainClient.forgetWorkingEndpoints();
    client = ChainClient(enabled: true, timeout: const Duration(milliseconds: 300));
  });

  tearDown(() async {
    client.close();
    for (final s in servers) {
      await s.close(force: true);
    }
  });

  const address = 'test1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq';

  test('an HTTP 5xx primary falls through to the next endpoint and is then skipped', () async {
    await start((r) => status(502, r), 0);
    await start(okBank, 1);
    final entry = chain(url(0), [url(1)]);

    final first = await client.balance(entry, address);
    expect(first, isA<BalanceLoaded>());
    expect((first as BalanceLoaded).balance.available, '42');
    expect(hits[0], greaterThan(0));

    final before = hits[0];
    await client.balance(entry, address);
    expect(hits[0], before, reason: 'the endpoint that answered is tried first now');
  });

  test('a hung primary times out and the fallback answers', () async {
    await start((_) => Completer<void>().future, 0);
    await start(okBank, 1);
    final read = await client.balance(chain(url(0), [url(1)]), address);
    expect(read, isA<BalanceLoaded>());
  });

  test('an unreachable primary falls through', () async {
    final dead = await start((r) => status(200, r), 0);
    await start(okBank, 1);
    final deadUrl = url(0);
    await dead.close(force: true);
    final read = await client.balance(chain(deadUrl, [url(1)]), address);
    expect(read, isA<BalanceLoaded>());
  });

  test('a 4xx is an answer and does not fail over', () async {
    await start((r) => status(404, r), 0);
    await start(okBank, 1);
    await client.balance(chain(url(0), [url(1)]), address);
    expect(hits[1], 0);
  });

  test('every endpoint failing reports why', () async {
    await start((r) => status(503, r), 0);
    await start((r) => status(503, r), 1);
    final read = await client.balance(chain(url(0), [url(1)]), address);
    expect(read, isA<BalanceUnavailable>());
    expect((read as BalanceUnavailable).failure.kind, ChainReadFailureKind.badStatus);
  });

  test('a retired chain is not asked at all', () async {
    await start(okBank, 0);
    final read = await client.balance(chain(url(0), [], status: 'killed'), address);
    expect((read as BalanceUnavailable).failure.kind, ChainReadFailureKind.retired);
    expect(hits[0], 0);
  });

  test('restBases lists the remembered endpoint first and hides retired chains', () async {
    await start((r) => status(500, r), 0);
    await start(okBank, 1);
    final entry = chain(url(0), [url(1)]);
    await client.balance(entry, address);
    expect(ChainClient.restBases(entry), [url(1), url(0)]);
    expect(ChainClient.restBases(chain(url(0), [], status: 'killed')), isEmpty);
  });

  test("a base two chains list is read as is, never from the other chain's nodes", () async {
    await start((r) => status(503, r), 0);
    await start(okBank, 1);
    await start(okBank, 2);
    final a = chain(url(0), [url(1)], id: 'shared-a');
    final b = chain(url(0), [url(2)], id: 'shared-b');
    expect(await client.balance(b, address), isA<BalanceLoaded>());

    final before = [...hits];
    expect(await client.balance(a, address), isA<BalanceUnavailable>());
    expect(hits[1], before[1], reason: 'the shared base does not fail over');
    expect(hits[2], before[2], reason: "the other chain's node is never asked");
    expect(ChainClient.restBases(b).first, url(2), reason: 'b keeps the node that answered for it');
  });

  test("a dApp chain on a built-in chain's endpoint does not change how that chain fails over", () async {
    await start((r) => status(503, r), 0);
    await start(okBank, 1);
    await client.balance(chain(url(0), [], id: 'dapp-copy'), address);
    expect(await client.balance(chain(url(0), [url(1)], id: 'built-in'), address), isA<BalanceLoaded>());
  });

  test('the longest listed base names the chain', () async {
    await start((r) => status(503, r), 0);
    await start(okBank, 1);
    await start(okBank, 2);
    ChainClient.restBases(chain(url(0), [url(1)], id: 'host'));
    expect(await client.balance(chain('${url(0)}/path', [url(2)], id: 'path'), address), isA<BalanceLoaded>());
    expect(hits[1], 0, reason: "the host chain's node is not asked");
    expect(hits[2], greaterThan(0));
  });

  test('catalog rows carry fallbacks and status', () {
    final parsed = ChainEntry.fromJson({
      'chainId': 'x-1',
      'bech32Prefix': 'x',
      'rest': 'https://a',
      'restFallbacks': ['https://b'],
      'rpcFallbacks': ['https://c'],
      'status': 'killed',
    });
    expect(parsed.restFallbacks, ['https://b']);
    expect(parsed.rpcFallbacks, ['https://c']);
    expect(parsed.isRetired, isTrue);
    expect(ChainEntry.fromJson({'chainId': 'y-1', 'bech32Prefix': 'y'}).isRetired, isFalse);
  });
}
