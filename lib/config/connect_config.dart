/// Secure connect / dApp session configuration.
///
/// Values mirror [config/connect.yaml]. Deep-link registration lives in
/// [DeepLinkHandler]; WalletConnect uses [WalletConnectService]; first-party
/// pairing uses [NativeConnectService].
library;

import 'package:flutter/foundation.dart';
import 'package:zunia_mobile/connect/pairing_uri.dart';

/// WalletConnect project id: the wallet project "Zunia" on
/// dashboard.walletconnect.com, the one its WalletGuide listing belongs to,
/// so connections and signatures count toward that listing. Only the Android
/// and iOS app ids are allowed to use it. Public by design; override with
/// `--dart-define=WALLETCONNECT_PROJECT_ID=...`.
const String kWalletConnectProjectId = String.fromEnvironment(
  'WALLETCONNECT_PROJECT_ID',
  defaultValue: '47e7120a941551587e9e7139f2bdea48',
);

const String kWalletConnectRelayUrl = 'wss://relay.walletconnect.com';

const String kWalletName = 'Zunia';
const String kWalletDescription = 'Multi-chain Cosmos wallet';
const String kWalletUrl = 'https://zunialab.com';
const String kWalletIconUrl =
    'https://raw.githubusercontent.com/Zunia-Lab/zunia-brand/main/png/icons/app/zunia-icon-512.png';

const String kAndroidApplicationId = 'com.zunialab.wallet';
const String kIosBundleId = 'com.zuniawallet.zuniaMobile';

/// Custom URL schemes registered in AndroidManifest / Info.plist.
const List<String> kCustomUrlSchemes = ['zunia', 'zuniamobile'];

/// HTTPS paths claimed via Universal Links / App Links.
const List<String> kUniversalLinkHosts = [
  'zunialab.com',
  'link.zunialab.com',
];

/// The app claims exactly these (see `connect_links.dart` for what each does).
const List<String> kUniversalLinkPaths = ['/wc', '/connect', '/connect/wake'];

/// Cosmos WalletConnect methods the wallet intends to support.
const List<String> kCosmosWcMethods = [
  'cosmos_getAccounts',
  'cosmos_signAmino',
  'cosmos_signDirect',
  'cosmos_signArbitrary',
];

const List<String> kCosmosWcEvents = [
  'accountsChanged',
  'chainChanged',
];

const bool kRequireUserApproval = true;
const bool kRequireTxPreview = true;
const bool kStrictNamespace = true;
const bool kCleartextTrafficAllowed = false;

/// The relay the Zunia SDK pairs through by default.
const String kDefaultConnectRelay = 'wss://api.zunialab.com';

/// A self-hosted relay, e.g. for development:
/// `--dart-define=CONNECT_WS_PUBLIC_URL=ws://192.168.1.10:8788`.
const String kConnectWsPublicUrl = String.fromEnvironment('CONNECT_WS_PUBLIC_URL');

/// More relays to trust, comma separated:
/// `--dart-define=ZUNIA_CONNECT_TRUSTED_RELAYS=wss://relay.example.com`.
const String kExtraTrustedRelays =
    String.fromEnvironment('ZUNIA_CONNECT_TRUSTED_RELAYS');

/// Zunia's backend over HTTP(S): the Connect relay's host, which also takes
/// push registrations (`/v1/devices/...`). `wss://api.zunialab.com` gives
/// `https://api.zunialab.com`; a development relay set with
/// CONNECT_WS_PUBLIC_URL gives its own host.
Uri zuniaBackendBase() {
  final custom = kConnectWsPublicUrl.trim();
  final relay = Uri.parse(custom.isNotEmpty ? custom : kDefaultConnectRelay);
  return Uri(
    scheme: relay.scheme == 'ws' ? 'http' : 'https',
    host: relay.host,
    port: relay.hasPort ? relay.port : null,
  );
}

/// Relays the wallet pairs through. A relay tells the wallet which site
/// created a session, so an untrusted relay could lie about it: codes that
/// name any other relay are refused.
List<String> trustedConnectRelays() => [
      kDefaultConnectRelay,
      for (final relay in kExtraTrustedRelays.split(','))
        if (relay.trim().isNotEmpty) relay.trim(),
      if (kConnectWsPublicUrl.trim().isNotEmpty) kConnectWsPublicUrl.trim(),
    ];

/// Debug builds also accept relays on this machine or the local network.
RelayPolicy connectRelayPolicy() =>
    RelayPolicy(trusted: trustedConnectRelays(), allowLocal: kDebugMode);
