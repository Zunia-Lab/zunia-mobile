import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zunia_mobile/chains/chain_catalog.dart';
import 'package:zunia_mobile/prices/price_service.dart';
import 'package:zunia_mobile/screens/chain_detail_screen.dart';
import 'package:zunia_mobile/services/chain_client.dart';
import 'package:zunia_mobile/state/chain_data.dart';
import 'package:zunia_mobile/state/wallet_state.dart';
import 'package:zunia_ui/zunia_ui.dart';

import 'support/catalog.dart';

/// A network's page reads top to bottom on a small phone: what is held there
/// and its value, the actions, the coin's split, the validators, the other
/// tokens, the latest activity, then the facts about the network.
const osmoAtom = 'ibc/27394FB092D2ECCD56123C74F36E4C1F926001CEADA9CA97EA622B25F41E5EB2';
const validator = 'osmovaloper1qyqszqgpqyqszqgpqyqszqgpqyqszqgpd8wzr6';

void main() {
  setUpAll(loadBundledData);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  ChainBalance osmosis() => const ChainBalance(
        chainId: 'osmosis-1',
        available: '2000000',
        staked: '4000000',
        rewards: '500000',
        unbonding: '1000000',
        unbondingKnown: true,
        tokens: [
          HeldToken(denom: 'uosmo', amount: '2000000'),
          HeldToken(denom: osmoAtom, amount: '1000000'),
        ],
      );

  Future<void> pumpPage(WidgetTester tester, {String initialTab = 'assets', List<ActivityItem>? rows}) async {
    tester.view.physicalSize = const Size(320, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final osmo = ChainCatalog.instance.find('osmosis-1')!;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          chainAccountsProvider.overrideWithValue([ChainAccount(chain: osmo, address: 'osmo1me')]),
          balanceFetcherProvider.overrideWithValue((chain, _) async => BalanceLoaded(osmosis())),
          tokenNamerProvider.overrideWithValue((_, _) async => null),
          balanceCacheProvider.overrideWith((ref) => BalanceCache()),
          pricesProvider.overrideWith(
            (ref) async => PriceSnapshot(
              currency: 'usd',
              prices: const {
                'osmosis-1': SpotPrice(price: 0.5, change24h: 10),
                'cosmoshub-4': SpotPrice(price: 4, change24h: -5),
              },
            ),
          ),
          activityProvider.overrideWith(
            (ref, chainId) async =>
                rows ??
                [
                  ActivityItem(
                    chainId: 'osmosis-1',
                    hash: 'A',
                    kind: ActivityKind.received,
                    title: 'Receive OSMO',
                    subtitle: 'from osmo1them',
                    timestamp: DateTime.utc(2026, 12, 20),
                    success: true,
                    amount: '2000000',
                    denom: 'uosmo',
                    decimals: 6,
                    decimalsKnown: true,
                    symbol: 'OSMO',
                  ),
                ],
          ),
          delegationsProvider.overrideWith(
            (ref, chainId) async => const [
              DelegationInfo(validatorAddress: validator, moniker: 'Polkachu', amount: '4000000', rewards: '500000'),
            ],
          ),
          unbondingProvider.overrideWith(
            (ref, chainId) async => [
              UnbondingInfo(validatorAddress: validator, amount: '1000000', completionTime: DateTime.utc(2027, 1, 5)),
            ],
          ),
        ],
        child: MaterialApp(
          theme: ZuniaTheme.dark(),
          home: ChainDetailScreen(chainId: 'osmosis-1', initialTab: initialTab),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('adds everything held here at the prices that apply, on a 320dp phone', (tester) async {
    await pumpPage(tester);
    expect(tester.takeException(), isNull);
    expect(find.text('Total balance'), findsOneWidget);
    // (2 + 4 staked + 1 unbonding + 0.5 rewards) OSMO × 0.5 + 1 ATOM × 4 = 7.75.
    expect(find.text(r'$7.75'), findsOneWidget);
    for (final label in ['Send', 'Receive', 'Stake']) {
      expect(find.text(label), findsOneWidget);
    }
    for (final part in ['Available', 'Staked', 'Unbonding', 'Rewards']) {
      expect(find.text(part), findsOneWidget);
    }
    expect(find.text('Claim rewards'), findsOneWidget);
  });

  testWidgets('draws the split bar at full height, one part per holding', (tester) async {
    await pumpPage(tester);
    final bar = find.byWidgetPredicate((w) => w is SizedBox && w.height == 8 && w.child is Row);
    expect(bar, findsOneWidget);
    final parts = find.descendant(of: bar, matching: find.byType(ColoredBox));
    // Available, staked, unbonding and rewards.
    expect(parts, findsNWidgets(4));
    for (final part in parts.evaluate()) {
      expect((part.renderObject! as RenderBox).size.height, 8);
    }
  });

  testWidgets('shows the day change with an icon for its direction and no sign', (tester) async {
    await pumpPage(tester);
    expect(find.byIcon(Icons.trending_up_rounded), findsOneWidget);
    expect(find.textContaining('10.0%'), findsOneWidget);
    expect(find.textContaining('+10'), findsNothing);
  });

  testWidgets('lists the validators by name, the tokens, the activity and the network facts', (tester) async {
    await pumpPage(tester);
    final list = find.byType(Scrollable).first;
    await tester.scrollUntilVisible(find.text('Polkachu'), 200, scrollable: list);
    expect(find.text('Polkachu'), findsOneWidget);
    // The heading carries its count: "Tokens  1".
    await tester.scrollUntilVisible(find.textContaining('Tokens'), 200, scrollable: list);
    expect(find.textContaining('Tokens'), findsOneWidget);
    expect(find.text('ATOM'), findsWidgets);
    await tester.scrollUntilVisible(find.text('Receive OSMO'), 200, scrollable: list);
    await tester.scrollUntilVisible(find.text("m/44'/118'/0'/0"), 200, scrollable: list);
    expect(find.text('About this network'), findsOneWidget);
    expect(find.text('osmo'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('opened from a staking row, the page brings the validators into view', (tester) async {
    await pumpPage(tester, initialTab: 'stake');
    final rect = tester.getRect(find.text('Polkachu'));
    expect(rect.top, greaterThanOrEqualTo(0));
    expect(rect.bottom, lessThanOrEqualTo(720));
  });

  testWidgets('shows five transactions, then all of them on request', (tester) async {
    await pumpPage(
      tester,
      rows: [
        for (var i = 0; i < 8; i++)
          ActivityItem(
            chainId: 'osmosis-1',
            hash: 'H$i',
            kind: ActivityKind.sent,
            title: 'Send OSMO #$i',
            subtitle: 'to osmo1them',
            timestamp: DateTime.utc(2026, 12, 20 - i),
            success: true,
          ),
      ],
    );
    final list = find.byType(Scrollable).first;
    await tester.scrollUntilVisible(find.text('See all 8'), 200, scrollable: list);
    expect(find.text('Send OSMO #4'), findsOneWidget);
    expect(find.text('Send OSMO #5'), findsNothing);
    await tester.tap(find.text('See all 8'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Send OSMO #7'), 200, scrollable: list);
    expect(find.text('Send OSMO #7'), findsOneWidget);
  });
}
