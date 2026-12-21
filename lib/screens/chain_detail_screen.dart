/// One network, the page a network on Home opens. Top to bottom, the way a
/// holder reads it: what the account holds here and what it is worth, what
/// can be done with it, how the chain's own coin splits between spendable,
/// staked and earned, the validators it is staked with, the other tokens by
/// value, the latest activity, and the facts about the network last.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:zunia_mobile/chains/chain_catalog.dart';
import 'package:zunia_mobile/portfolio/portfolio.dart';
import 'package:zunia_mobile/prices/fiat.dart';
import 'package:zunia_mobile/prices/price_service.dart';
import 'package:zunia_mobile/screens/asset_detail_screen.dart';
import 'package:zunia_mobile/screens/receive_screen.dart';
import 'package:zunia_mobile/screens/rewards_screen.dart';
import 'package:zunia_mobile/screens/send_screen.dart';
import 'package:zunia_mobile/screens/tx_detail_screen.dart';
import 'package:zunia_mobile/screens/validator_detail_screen.dart';
import 'package:zunia_mobile/screens/validator_list_screen.dart';
import 'package:zunia_mobile/services/chain_client.dart';
import 'package:zunia_mobile/state/chain_data.dart';
import 'package:zunia_mobile/state/preferences.dart';
import 'package:zunia_mobile/state/wallet_state.dart';
import 'package:zunia_mobile/tokens/token_amount.dart';
import 'package:zunia_mobile/tokens/token_identity.dart';
import 'package:zunia_mobile/widgets/activity_row.dart';
import 'package:zunia_mobile/widgets/chain_avatar.dart';
import 'package:zunia_mobile/widgets/portfolio_feedback.dart';
import 'package:zunia_mobile/widgets/token_widgets.dart';
import 'package:zunia_ui/zunia_ui.dart';

/// How many transactions the page shows before "See all".
const _recentRows = 5;

class ChainDetailScreen extends ConsumerStatefulWidget {
  const ChainDetailScreen({super.key, required this.chainId, this.initialTab = 'assets'});

  final String chainId;

  /// The part of the page to bring into view when it opens: `assets` (the
  /// top), `activity`, `stake` or `about`. Named after the tabs the page had.
  final String initialTab;

  @override
  ConsumerState<ChainDetailScreen> createState() => _ChainDetailScreenState();
}

class _ChainDetailScreenState extends ConsumerState<ChainDetailScreen> {
  final _stakeKey = GlobalKey();
  final _activityKey = GlobalKey();
  final _aboutKey = GlobalKey();
  bool _allActivity = false;

  @override
  void initState() {
    super.initState();
    final key = switch (widget.initialTab) {
      'stake' => _stakeKey,
      'activity' || 'overview' => _activityKey,
      'about' => _aboutKey,
      _ => null,
    };
    if (key != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final target = key.currentContext;
        if (!mounted || target == null) return;
        Scrollable.ensureVisible(target, duration: const Duration(milliseconds: 280), curve: Curves.easeOutCubic);
      });
    }
  }

  void _open(Widget screen) => Navigator.of(context).push(MaterialPageRoute(builder: (_) => screen));

  @override
  Widget build(BuildContext context) {
    final prefs = ref.watch(preferencesProvider);
    final accounts = ref.watch(chainAccountsProvider);
    final account = accounts.where((a) => a.chain.chainId == widget.chainId).firstOrNull;
    ref.watch(identityGenerationProvider);

    if (account == null) {
      return Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          bottom: false,
          child: ZuniaScreenScaffold(
            title: widget.chainId,
            onBack: () => Navigator.of(context).pop(),
            body: const Padding(
              padding: EdgeInsets.all(16),
              child: ZuniaEmptyState(
                title: 'Network not enabled',
                description: 'Enable this network to derive an address for it.',
              ),
            ),
          ),
        ),
      );
    }

    final chain = account.chain;
    final read = ref.watch(portfolioProvider.select((state) => state.chains[chain.chainId]));
    final balance = read?.balance;
    final snapshot = ref.watch(pricesProvider).valueOrNull;
    final currency = normaliseCurrency(prefs.currency);
    final hidden = prefs.hideAmounts;
    // The same rows and values Home shows for this chain: the coin's row
    // counts what is staked and earned, and a token is valued only through a
    // proven identity.
    final assets = homeAssets(
      [chain],
      {chain.chainId: ?balance},
      snapshot?.prices ?? const {},
      exchangePriced: snapshot == null ? const {} : exchangePricedChains(snapshot),
    );
    final totals = computePortfolio([chain], {chain.chainId: ?balance}, snapshot?.prices ?? const {}, assets);
    final spot = snapshot?.prices[chain.chainId];
    final tokens = [
      for (final asset in assets)
        if (!asset.staking && asset.held) asset,
    ];
    final retired = read?.failure?.kind == ChainReadFailureKind.retired;

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: SafeArea(
        bottom: false,
        child: ZuniaScreenScaffold(
          title: chain.chainName,
          onBack: () => Navigator.of(context).pop(),
          trailing: Padding(
            padding: const EdgeInsets.only(right: 4),
            child: ZuniaPill(
              retired ? 'Retired' : (chain.isTestnet ? 'Testnet' : 'Mainnet'),
              tone: chain.isTestnet && !retired ? ZuniaPillTone.accent : ZuniaPillTone.neutral,
            ),
          ),
          body: RefreshIndicator.adaptive(
            onRefresh: () async {
              ref.invalidate(activityProvider(chain.chainId));
              ref.invalidate(delegationsProvider(chain.chainId));
              ref.invalidate(unbondingProvider(chain.chainId));
              await ref.read(portfolioProvider.notifier).refresh(force: true);
            },
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
              children: [
                _BalanceCard(
                  chain: chain,
                  balance: balance,
                  loading: balance == null && (read?.loading ?? true),
                  total: totals.hasTotal ? totals.total : null,
                  spot: spot,
                  currency: currency,
                  hidden: hidden,
                  tokenCount: tokens.length,
                  unpriced: tokens.where((asset) => asset.fiatValue == null).length,
                ),
                // Anything that changes how to read the page comes before it.
                if (balance == null && read?.failure != null) ...[
                  const SizedBox(height: 12),
                  ZuniaCallout(
                    tone: retired ? ZuniaCalloutTone.info : ZuniaCalloutTone.warning,
                    title: retired ? 'Network retired' : 'Balance not available',
                    body: retired
                        ? read!.failure!.message
                        : '${read!.failure!.message} This is not a statement that the account is empty.',
                  ),
                ],
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: _Action(
                        label: 'Send',
                        icon: ZuniaActivityIconName.arrowUpRight,
                        primary: true,
                        onTap: () => _open(SendScreen(initialChainId: chain.chainId)),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _Action(
                        label: 'Receive',
                        icon: ZuniaActivityIconName.arrowDownLeft,
                        onTap: () => _open(ReceiveScreen(chainId: chain.chainId)),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _Action(
                        label: 'Stake',
                        icon: ZuniaActivityIconName.piggyBank,
                        onTap: () => _open(ValidatorListScreen(chainId: chain.chainId)),
                      ),
                    ),
                  ],
                ),
                if (balance != null) ...[
                  const SizedBox(height: 12),
                  _Section(
                    title: chainTicker(chain),
                    action: _rewardsPending(balance)
                        ? _SectionLink(label: 'Claim rewards', onTap: () => _open(const RewardsScreen()))
                        : null,
                    child: _CoinBreakdown(
                      chain: chain,
                      balance: balance,
                      spot: spot,
                      currency: currency,
                      hidden: hidden,
                    ),
                  ),
                ],
                KeyedSubtree(key: _stakeKey, child: _staking(chain, hidden)),
                if (tokens.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _Section(
                    title: 'Tokens',
                    count: tokens.length,
                    child: Column(
                      children: [
                        for (final (index, asset) in tokens.indexed) ...[
                          if (index > 0) Divider(height: 1, thickness: 1, color: ZuniaSemanticsExt.of(context).line),
                          _TokenRow(
                            asset: asset,
                            currency: currency,
                            hidden: hidden,
                            onTap: () => _open(AssetDetailScreen(chainId: chain.chainId, denom: asset.denom)),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                KeyedSubtree(key: _activityKey, child: _activity(chain, hidden)),
                const SizedBox(height: 12),
                KeyedSubtree(
                  key: _aboutKey,
                  child: _About(chain: chain, address: account.address),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  bool _rewardsPending(ChainBalance balance) =>
      balance.rewardsKnown && (BigInt.tryParse(balance.rewards) ?? BigInt.zero) > BigInt.zero;

  /// The validators the coin is staked with, and what is on its way back.
  /// Nothing when the account stakes nothing here.
  Widget _staking(ChainEntry chain, bool hidden) {
    final scale = AmountScale.of(nativeIdentity(chain));
    // Grouped and shortened like the split above; a validator's page has the exact figure.
    String fmt(String units) => formatTokenAmount(units, scale, TokenAmountVariant.list, hidden: hidden, unit: true);
    final delegations = ref.watch(delegationsProvider(chain.chainId)).valueOrNull ?? const <DelegationInfo>[];
    final unbonding = ref.watch(unbondingProvider(chain.chainId)).valueOrNull ?? const <UnbondingInfo>[];
    if (delegations.isEmpty && unbonding.isEmpty) return const SizedBox.shrink();
    final s = ZuniaSemanticsExt.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: _Section(
        title: 'Staking',
        count: delegations.length,
        action: _SectionLink(
          label: 'Stake more',
          onTap: () => _open(ValidatorListScreen(chainId: chain.chainId)),
        ),
        child: Column(
          children: [
            for (final (index, row) in delegations.indexed) ...[
              if (index > 0) Divider(height: 1, thickness: 1, color: s.line),
              _PositionRow(
                title: row.moniker.trim().isEmpty
                    ? truncateAddress(row.validatorAddress, left: 14, right: 6)
                    : row.moniker,
                meta: 'Rewards ${fmt(row.rewards)}',
                amount: fmt(row.amount),
                onTap: () =>
                    _open(ValidatorDetailScreen(chainId: chain.chainId, operatorAddress: row.validatorAddress)),
              ),
            ],
            for (final row in unbonding) ...[
              Divider(height: 1, thickness: 1, color: s.line),
              _PositionRow(
                title: truncateAddress(row.validatorAddress, left: 14, right: 6),
                meta: row.completionTime == null
                    ? 'Unbonding'
                    : 'Unbonding · available ${row.completionTime!.toLocal().toString().split(' ').first}',
                amount: fmt(row.amount),
                tone: s.warning,
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _activity(ChainEntry chain, bool hidden) {
    final activity = ref.watch(activityProvider(chain.chainId));
    final rows = activity.valueOrNull ?? const [];
    final shown = _allActivity ? rows : rows.take(_recentRows).toList();
    return _Section(
      title: 'Recent activity',
      action: rows.length > _recentRows
          ? _SectionLink(
              label: _allActivity ? 'Show less' : 'See all ${rows.length}',
              onTap: () => setState(() => _allActivity = !_allActivity),
            )
          : null,
      child: activity.when(
        data: (_) => rows.isEmpty
            ? const Padding(
                padding: EdgeInsets.only(bottom: 8),
                child: ZuniaEmptyState(
                  title: 'No activity yet',
                  description: 'Transfers and signatures on this network show here.',
                ),
              )
            : Column(
                children: [
                  for (final row in shown)
                    ActivityRow(
                      item: row,
                      hidden: hidden,
                      showChain: false,
                      onTap: () => _open(TxDetailScreen(item: row)),
                    ),
                ],
              ),
        loading: () => const ListSkeleton(count: 3, label: 'Loading activity'),
        error: (error, _) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: ZuniaEmptyState(
            title: 'History unavailable',
            description: error is ChainReadException
                ? '${chain.chainName} did not return its history. ${error.failure.message}'
                : '${chain.chainName} did not return its history. Try again later.',
          ),
        ),
      ),
    );
  }
}

/* -------------------------------------------------------------------------- *
 * Balance card
 * -------------------------------------------------------------------------- */

class _BalanceCard extends StatelessWidget {
  const _BalanceCard({
    required this.chain,
    required this.balance,
    required this.loading,
    required this.total,
    required this.spot,
    required this.currency,
    required this.hidden,
    required this.tokenCount,
    required this.unpriced,
  });

  final ChainEntry chain;
  final ChainBalance? balance;
  final bool loading;

  /// Fiat value of everything held here that has a trusted price.
  final double? total;
  final SpotPrice? spot;
  final String currency;
  final bool hidden;
  final int tokenCount;
  final int unpriced;

  @override
  Widget build(BuildContext context) {
    final s = ZuniaSemanticsExt.of(context);
    final ticker = chainTicker(chain);
    final scale = AmountScale.of(nativeIdentity(chain));
    final balance = this.balance;
    final coinUnits = balance == null ? null : _coinTotal(balance);
    final coinText = coinUnits == null
        ? null
        : formatTokenAmount(coinUnits, scale, TokenAmountVariant.list, unit: true);
    final headline = hidden
        ? maskedAmount
        : total != null
        ? formatFiatFull(total!, currency)
        : coinText ?? '—';
    final detail = balance == null
        ? null
        : hidden
        ? null
        : total == null
        ? 'No price for $ticker yet'
        : [
            ?coinText,
            if (tokenCount > 0) '$tokenCount token${tokenCount == 1 ? '' : 's'}',
            if (unpriced > 0) '$unpriced without a price',
          ].join(' · ');
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: s.surfaceRaisedGradient,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: s.line),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                ChainAvatar(chain: chain, size: 34),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Total balance',
                        style: zuniaSans(fontSize: 13, fontWeight: FontWeight.w500, color: s.fgMuted),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        chain.chainId,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: zuniaMono(fontSize: 10.5, color: s.fgDim),
                      ),
                    ],
                  ),
                ),
                if (spot case final spot?) _PriceChip(ticker: ticker, spot: spot, currency: currency),
              ],
            ),
            const SizedBox(height: 16),
            if (loading)
              const SizedBox(
                height: 36,
                child: Align(alignment: Alignment.centerLeft, child: ZuniaSpinner()),
              )
            else
              Text(
                headline,
                style: zuniaSans(
                  fontSize: 34,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -1.4,
                  color: s.fg,
                  tabular: const FontFeature.tabularFigures(),
                ),
              ),
            if (detail != null) ...[
              const SizedBox(height: 8),
              Text(detail, style: zuniaMono(fontSize: 11.5, color: s.fgMuted)),
            ],
          ],
        ),
      ),
    );
  }

  /// The coin's base units the account holds here: spendable, staked,
  /// unbonding (when read) and earned.
  static String _coinTotal(ChainBalance balance) {
    BigInt units(String raw) => BigInt.tryParse(raw) ?? BigInt.zero;
    return (units(balance.available) +
            (balance.stakingKnown ? units(balance.staked) : BigInt.zero) +
            (balance.unbondingKnown ? units(balance.unbonding) : BigInt.zero) +
            (balance.rewardsKnown ? units(balance.rewards) : BigInt.zero))
        .toString();
  }
}

class _PriceChip extends StatelessWidget {
  const _PriceChip({required this.ticker, required this.spot, required this.currency});

  final String ticker;
  final SpotPrice spot;
  final String currency;

  @override
  Widget build(BuildContext context) {
    final s = ZuniaSemanticsExt.of(context);
    final up = spot.change24h >= 0;
    final source = spot.source;
    return Semantics(
      label:
          '1 $ticker is ${formatFiatPrice(spot.price, currency)}, '
          '${up ? 'up' : 'down'} ${formatChange(spot.change24h.abs())} in 24 hours'
          '${source == null ? '' : ', price from ${source.name}'}',
      excludeSemantics: true,
      button: source != null,
      child: InkWell(
        onTap: source == null ? null : () => openExternal(context, source.url),
        borderRadius: BorderRadius.circular(10),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                formatFiatPrice(spot.price, currency),
                style: zuniaMono(fontSize: 12, fontWeight: FontWeight.w600, color: s.fg),
              ),
              const SizedBox(height: 2),
              Text.rich(
                TextSpan(
                  children: [
                    // The icon carries the direction, so the figure has no sign.
                    WidgetSpan(
                      alignment: PlaceholderAlignment.middle,
                      child: Icon(
                        up ? Icons.trending_up_rounded : Icons.trending_down_rounded,
                        size: 13,
                        color: up ? s.success : s.danger,
                      ),
                    ),
                    TextSpan(
                      text: ' ${spot.change24h.abs().toStringAsFixed(1)}%',
                      style: TextStyle(color: up ? s.success : s.danger),
                    ),
                    if (source != null)
                      TextSpan(
                        text: ' · ${source.name}',
                        style: TextStyle(color: s.fgDim),
                      ),
                  ],
                ),
                style: zuniaMono(fontSize: 10.5),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/* -------------------------------------------------------------------------- *
 * Actions and sections
 * -------------------------------------------------------------------------- */

class _Action extends StatelessWidget {
  const _Action({required this.label, required this.icon, required this.onTap, this.primary = false});

  final String label;
  final ZuniaActivityIconName icon;
  final VoidCallback onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final s = ZuniaSemanticsExt.of(context);
    final fg = primary ? s.accentFg : s.fg;
    return Semantics(
      button: true,
      label: label,
      excludeSemantics: true,
      child: Material(
        color: Colors.transparent,
        child: Ink(
          decoration: BoxDecoration(
            gradient: primary ? s.accentGradient : null,
            color: primary ? null : s.glass,
            borderRadius: BorderRadius.circular(14),
            border: primary ? null : Border.all(color: s.line),
          ),
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(14),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Column(
                children: [
                  ZuniaActivityIcon(icon, size: 20, color: fg),
                  const SizedBox(height: 6),
                  Text(
                    label,
                    style: zuniaSans(fontSize: 12.5, fontWeight: FontWeight.w500, color: fg),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A labelled block of the page: a heading, an optional link, then its rows.
class _Section extends StatelessWidget {
  const _Section({required this.title, required this.child, this.count, this.action});

  final String title;
  final int? count;
  final Widget? action;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final s = ZuniaSemanticsExt.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: s.glass,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: s.line),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      text: title,
                      children: [
                        if (count != null)
                          TextSpan(
                            text: '  $count',
                            style: zuniaMono(fontSize: 11, fontWeight: FontWeight.w500, color: s.fgDim),
                          ),
                      ],
                    ),
                    style: zuniaSans(fontSize: 14, fontWeight: FontWeight.w600, color: s.fg),
                  ),
                ),
                ?action,
              ],
            ),
            const SizedBox(height: 6),
            child,
          ],
        ),
      ),
    );
  }
}

class _SectionLink extends StatelessWidget {
  const _SectionLink({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final s = ZuniaSemanticsExt.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(99),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: zuniaSans(fontSize: 12.5, fontWeight: FontWeight.w500, color: s.accent),
            ),
            Icon(Icons.chevron_right_rounded, size: 16, color: s.accent),
          ],
        ),
      ),
    );
  }
}

/* -------------------------------------------------------------------------- *
 * The coin's split
 * -------------------------------------------------------------------------- */

class _Part {
  const _Part(this.label, this.units, this.color, {this.known = true, this.note});

  final String label;
  final BigInt units;
  final Color color;

  /// The chain answered for this part: [units] is a fact.
  final bool known;
  final String? note;
}

/// The chain's own coin split into what can be spent, what is staked or on
/// its way back, and what staking has earned: one bar for the proportions,
/// one row per part with its amount and value.
class _CoinBreakdown extends StatelessWidget {
  const _CoinBreakdown({
    required this.chain,
    required this.balance,
    required this.spot,
    required this.currency,
    required this.hidden,
  });

  final ChainEntry chain;
  final ChainBalance balance;
  final SpotPrice? spot;
  final String currency;
  final bool hidden;

  @override
  Widget build(BuildContext context) {
    final s = ZuniaSemanticsExt.of(context);
    final scale = AmountScale.of(nativeIdentity(chain));
    BigInt units(String raw) => BigInt.tryParse(raw) ?? BigInt.zero;
    final unbonding = balance.unbondingKnown ? units(balance.unbonding) : BigInt.zero;
    final rewards = units(balance.rewards);
    final parts = [
      _Part('Available', units(balance.available), s.accent, note: 'Ready to send or swap'),
      _Part('Staked', units(balance.staked), s.info, known: balance.stakingKnown),
      if (unbonding > BigInt.zero) _Part('Unbonding', unbonding, s.warning, note: 'On its way back to available'),
      _Part(
        'Rewards',
        rewards,
        s.success,
        known: balance.rewardsKnown,
        note: balance.rewardsKnown && rewards > BigInt.zero ? 'Ready to claim' : null,
      ),
    ];
    final counted = [
      for (final part in parts)
        if (part.known && part.units > BigInt.zero) part,
    ];
    final total = counted.fold(BigInt.zero, (sum, part) => sum + part.units);
    String amount(_Part part) => !part.known
        ? 'Not read'
        : formatTokenAmount(part.units.toString(), scale, TokenAmountVariant.list, hidden: hidden, unit: true);
    String? value(_Part part) {
      final spot = this.spot;
      if (hidden || !part.known || spot == null) return null;
      return formatFiatCompact(toWholeCoins(part.units.toString(), chain.coinDecimals) * spot.price, currency);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 4),
        Semantics(
          label: counted.isEmpty
              ? 'Nothing held'
              : counted.map((part) => '${part.label} ${(part.units * BigInt.from(100) ~/ total).toInt()}%').join(', '),
          excludeSemantics: true,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(99),
            child: SizedBox(
              height: 8,
              child: counted.isEmpty
                  ? ColoredBox(color: s.glass2)
                  : Row(
                      // Without stretch an empty box takes no height, and the bar disappears.
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final (index, part) in counted.indexed) ...[
                          if (index > 0) const SizedBox(width: 2),
                          Expanded(
                            // A sliver stays visible: 0.01% of a balance is still there.
                            flex: (part.units * BigInt.from(10000) ~/ total).toInt().clamp(60, 10000),
                            child: ColoredBox(color: part.color),
                          ),
                        ],
                      ],
                    ),
            ),
          ),
        ),
        const SizedBox(height: 6),
        for (final part in parts)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 7),
            child: Row(
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(color: part.color, shape: BoxShape.circle),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(part.label, style: zuniaSans(fontSize: 13.5, color: s.fg)),
                      if (part.note != null) Text(part.note!, style: zuniaSans(fontSize: 11, color: s.fgDim)),
                    ],
                  ),
                ),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      amount(part),
                      style: zuniaMono(fontSize: 12.5, fontWeight: FontWeight.w600, color: part.known ? s.fg : s.fgDim),
                    ),
                    if (value(part) case final value?) Text(value, style: zuniaMono(fontSize: 10.5, color: s.fgMuted)),
                  ],
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/* -------------------------------------------------------------------------- *
 * Rows
 * -------------------------------------------------------------------------- */

class _TokenRow extends StatelessWidget {
  const _TokenRow({required this.asset, required this.currency, required this.hidden, required this.onTap});

  final HomeAsset asset;
  final String currency;
  final bool hidden;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final s = ZuniaSemanticsExt.of(context);
    final identity = asset.identity;
    final amount = asset.amountKnown
        ? formatTokenAmount(asset.amount, asset.scale, TokenAmountVariant.list, hidden: hidden)
        : '—';
    final fiat = asset.fiatValue == null ? null : formatFiatCompact(asset.fiatValue!, currency);
    final subtitle = groupedSubtitle(identity);
    return Semantics(
      button: true,
      label: '${tokenText(identity, TokenTextVariant.a11y)}, ${hidden ? 'amount hidden' : amount}',
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(
            children: [
              TokenAvatar(identity: identity, size: 34, showLocation: false),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(child: TokenTicker.of(identity)),
                        const SizedBox(width: 6),
                        DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(5),
                            border: Border.all(color: s.line),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                            child: Text(
                              tokenKindLabel(identity.kind).toUpperCase(),
                              style: zuniaMono(fontSize: 8.5, letterSpacing: 0.8, color: s.fgDim),
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (subtitle != null)
                      Text(
                        subtitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: zuniaSans(fontSize: 12, color: s.fgMuted),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    amount,
                    style: zuniaSans(
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                      color: s.fg,
                      tabular: const FontFeature.tabularFigures(),
                    ),
                  ),
                  if (fiat != null && !hidden) Text(fiat, style: zuniaMono(fontSize: 11, color: s.fgMuted)),
                ],
              ),
              const SizedBox(width: 2),
              Icon(Icons.chevron_right_rounded, size: 18, color: s.fgDim),
            ],
          ),
        ),
      ),
    );
  }
}

class _PositionRow extends StatelessWidget {
  const _PositionRow({required this.title, required this.amount, required this.meta, this.onTap, this.tone});

  final String title;
  final String amount;
  final String meta;
  final VoidCallback? onTap;

  /// Colour of the line under the title; the muted text colour when null.
  final Color? tone;

  @override
  Widget build(BuildContext context) {
    final s = ZuniaSemanticsExt.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: zuniaSans(fontSize: 13.5, fontWeight: FontWeight.w500, color: s.fg),
                  ),
                  const SizedBox(height: 2),
                  Text(meta, style: zuniaMono(fontSize: 10.5, color: tone ?? s.fgMuted)),
                ],
              ),
            ),
            const SizedBox(width: 10),
            Text(
              amount,
              textAlign: TextAlign.end,
              style: zuniaSans(
                fontSize: 13.5,
                fontWeight: FontWeight.w500,
                color: s.fg,
                tabular: const FontFeature.tabularFigures(),
              ),
            ),
            if (onTap != null) ...[
              const SizedBox(width: 2),
              Icon(Icons.chevron_right_rounded, size: 18, color: s.fgDim),
            ],
          ],
        ),
      ),
    );
  }
}

/* -------------------------------------------------------------------------- *
 * About this network
 * -------------------------------------------------------------------------- */

class _About extends StatelessWidget {
  const _About({required this.chain, required this.address});

  final ChainEntry chain;
  final String address;

  @override
  Widget build(BuildContext context) {
    final s = ZuniaSemanticsExt.of(context);
    final ticker = chainTicker(chain);
    final fee = feeTicker(chain);
    final host = _hostOf(chain.rest);
    Widget copy(String value, String what) => IconButton(
      tooltip: 'Copy ${what.toLowerCase()}',
      visualDensity: VisualDensity.compact,
      onPressed: () => copyWithFeedback(context, value, what),
      icon: Icon(Icons.copy_rounded, size: 17, color: s.accent),
    );
    return _Section(
      title: 'About this network',
      child: Column(
        children: [
          _AboutRow(
            label: 'Your address',
            value: truncateAddress(address, left: 12, right: 6),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                copy(address, 'Address'),
                IconButton(
                  tooltip: 'Show the address as a QR code',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => Navigator.of(
                    context,
                  ).push(MaterialPageRoute(builder: (_) => ReceiveScreen(chainId: chain.chainId))),
                  icon: Icon(Icons.qr_code_rounded, size: 18, color: s.accent),
                ),
              ],
            ),
          ),
          _AboutRow(label: 'Chain ID', value: chain.chainId, trailing: copy(chain.chainId, 'Chain ID')),
          _AboutRow(label: 'Coin', value: '$ticker · ${chain.coinDecimals} decimals'),
          if (fee != ticker) _AboutRow(label: 'Fees paid in', value: fee),
          _AboutRow(label: 'Address prefix', value: chain.bech32Prefix),
          _AboutRow(label: 'Derivation path', value: "m/44'/${chain.coinType}'/0'/0"),
          _AboutRow(label: 'Network', value: chain.isTestnet ? 'Testnet' : 'Mainnet'),
          _AboutRow(label: 'Data from', value: host ?? 'Not listed', last: true),
        ],
      ),
    );
  }

  /// `api.example.com` from an endpoint URL, or the URL as given.
  static String? _hostOf(String? url) {
    if (url == null || url.isEmpty) return null;
    final uri = Uri.tryParse(url);
    return uri == null || uri.host.isEmpty ? url : uri.host;
  }
}

class _AboutRow extends StatelessWidget {
  const _AboutRow({required this.label, required this.value, this.trailing, this.last = false});

  final String label;
  final String value;
  final Widget? trailing;
  final bool last;

  @override
  Widget build(BuildContext context) {
    final s = ZuniaSemanticsExt.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        border: last ? null : Border(bottom: BorderSide(color: s.line)),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 44),
        child: Row(
          children: [
            Text(label, style: zuniaSans(fontSize: 13, color: s.fgMuted)),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                value,
                textAlign: TextAlign.end,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: zuniaMono(fontSize: 12, color: s.fg),
              ),
            ),
            ?trailing,
          ],
        ),
      ),
    );
  }
}
