import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter/widgets.dart' show GlobalKey, NavigatorState;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'card.dart';
import 'challenge.dart';
import 'device_id.dart';
import 'l10n/pesa_checkout_strings.dart';
import 'models.dart';
import 'pinning.dart';
import 'wallet.dart';

/// Talks to the checkout edge for one app. Create one and keep it.
class PesaCheckout {
  /// [pins] are the SPKI pins of checkout.pesa.co. Production builds must
  /// set both current pins; an empty list turns pinning off and is for
  /// development against a local edge only. [httpClient] replaces the
  /// transport entirely (tests); pins are then not applied.
  ///
  /// [locale] sets the language of [PesaCheckoutException.message]. When
  /// null, the SDK takes the session's `locale`, then the device's.
  ///
  /// [surface] is where the 3-D Secure challenge shows:
  /// [PesaChallengeSurface.inApp] (the default) is a full-screen page inside
  /// the app pushed on [navigatorKey]'s navigator, which is then required;
  /// [PesaChallengeSurface.browser] is the system's in-app browser, or the
  /// auth session [openBrowser] launches. [challenge] replaces both with a
  /// [PesaChallengePresenter] of your own.
  ///
  /// [fraudSignals] sends the install's random device ID with each payment,
  /// so that Pesa's fraud checks can count the cards tried from one device.
  /// Set it to false to send none. See "Fraud signals" in README.md.
  ///
  /// [applePayMerchantId] is the app's Apple Pay merchant ID
  /// (`merchant.…`); Apple Pay is not offered without it. [walletSheet]
  /// replaces the platform's wallet sheet (tests).
  PesaCheckout({
    String checkoutUrl = 'https://checkout.pesa.co',
    List<String> pins = const [],
    http.Client? httpClient,
    PesaChallengeSurface surface = PesaChallengeSurface.inApp,
    GlobalKey<NavigatorState>? navigatorKey,
    Future<bool> Function(Uri url)? openBrowser,
    PesaChallengePresenter? challenge,
    Duration pollInterval = const Duration(milliseconds: 1500),
    int pollTries = 60,
    Duration challengeCeiling = const Duration(minutes: 5),
    Locale? locale,
    bool fraudSignals = true,
    String? applePayMerchantId,
    PesaWalletSheet? walletSheet,
  })  : _base = Uri.parse(checkoutUrl),
        _fraudSignals = fraudSignals,
        _applePayMerchantId = applePayMerchantId,
        _walletSheet = walletSheet ?? const PesaNativeWalletSheet(),
        _pollInterval = pollInterval,
        _pollTries = pollTries,
        _challengeCeiling = challengeCeiling,
        _locale = locale,
        _challenge = challenge ??
            PesaChallengePresenter.of(surface, navigatorKey: navigatorKey, launch: openBrowser, locale: locale),
        _http = httpClient ??
            IOClient(pinnedHttpClient(host: Uri.parse(checkoutUrl).host, pins: pins));

  final Uri _base;
  final http.Client _http;
  final Duration _pollInterval;
  final int _pollTries;
  final Duration _challengeCeiling;
  final PesaChallengePresenter _challenge;
  final Locale? _locale;
  final bool _fraudSignals;
  final String? _applePayMerchantId;
  final PesaWalletSheet _walletSheet;
  bool _walletBusy = false;
  Future<String?>? _deviceId;
  String? _sessionLocale;

  PesaCheckoutStrings get _strings => PesaCheckoutStrings.pick(locale: _locale, sessionLocale: _sessionLocale);

  /// An exception whose message is in the SDK's language. [detail] keeps
  /// the original text for logs.
  PesaCheckoutException _fail(String code, {String? detail, int? status, String? field, String? fallback}) =>
      PesaCheckoutException(code, _strings.errorMessage(code, fallback: fallback),
          status: status, field: field, detail: detail);

  CheckoutSession _readSession(http.Response res) {
    final s = CheckoutSession.fromJson(_json(res));
    _sessionLocale = s.locale ?? _sessionLocale;
    return s;
  }

  Uri _url(String intentId, [String suffix = '']) =>
      _base.replace(path: '${_base.path}/c/$intentId$suffix');

  /// Reads the intent as the checkout sees it.
  Future<CheckoutSession> session(String intentId, String clientSecret) async {
    final res = await _send(() => _http.get(_url(intentId, '/session'), headers: {
          'Accept': 'application/json',
          'X-Client-Secret': clientSecret,
        }));
    return _readSession(res);
  }

  /// Charges [card] against the intent and follows it to an outcome: polls
  /// the session, shows the 3-D Secure challenge when the issuer asks, and
  /// returns when the attempt is no longer pending.
  ///
  /// [card] is cleared from this call's own copies once sent; clear the
  /// form's controllers yourself.
  ///
  /// [saveCard] is the payer's consent to keep the card for next time. The
  /// checkout honours it when the session says `canSaveCard`, and keeps the
  /// card once the charge succeeds.
  Future<CheckoutResult> payWithCard(
    String intentId,
    String clientSecret,
    CardDetails card, {
    String? email,
    bool saveCard = false,
  }) =>
      _payCard(intentId, clientSecret, {
        'cardNumber': card.number,
        'expiryMonth': card.expiry.month,
        'expiryYear': card.expiry.year,
        'securityCode': card.securityCode,
        'holderName': card.holderName,
        if (saveCard) 'saveCard': true,
      }, email);

  /// Charges a card from the session's `savedCards` and follows it to an
  /// outcome exactly as [payWithCard] does, 3-D Secure included.
  ///
  /// [token] is the saved card's token. Send [securityCode] when the
  /// session's `savedCardSecurityCode` is `required`, or when the payer
  /// typed one.
  Future<CheckoutResult> payWithSavedCard(
    String intentId,
    String clientSecret,
    String token, {
    String? securityCode,
    String? email,
  }) =>
      _payCard(intentId, clientSecret, {
        'savedCard': {
          'token': token,
          if (securityCode != null && securityCode.isNotEmpty) 'securityCode': securityCode.trim(),
        },
      }, email);

  Future<CheckoutResult> _payCard(
    String intentId,
    String clientSecret,
    Map<String, Object?> card,
    String? email,
  ) async {
    final body = <String, Object?>{
      'clientSecret': clientSecret,
      ...card,
      if (email != null && email.isNotEmpty) 'email': email.trim(),
    };
    final http.Response res;
    try {
      final deviceId = _fraudSignals ? await (_deviceId ??= loadDeviceId()) : null;
      if (deviceId != null) body['deviceId'] = deviceId;
      res = await _send(() => _http.post(_url(intentId, '/card'),
          headers: {'Content-Type': 'application/json', 'Accept': 'application/json'},
          body: jsonEncode(body)));
    } finally {
      (card['savedCard'] as Map?)?.clear();
      card.clear();
      body.clear();
    }
    final first = _readSession(res);
    return _follow(intentId, clientSecret, first);
  }

  /// Whether to show [wallet]'s button: the checkout offers it for
  /// [session] and this device can pay with it. Apple Pay also needs
  /// `applePayMerchantId`.
  ///
  /// Throws [PesaCheckoutException] `wallet_unavailable` when the sheet
  /// fails with anything other than a [PesaCheckoutException].
  Future<bool> canPayWithWallet(CheckoutSession session, WalletKind wallet) async {
    if (!session.offers(wallet)) return false;
    try {
      return await _walletSheet.isAvailable(wallet, session, applePayMerchantId: _applePayMerchantId);
    } on PesaCheckoutException {
      rethrow;
    } catch (_) {
      throw _fail('wallet_unavailable');
    }
  }

  /// Pays with Apple Pay or Google Pay: shows the wallet's sheet, sends the
  /// wallet's token to the checkout and follows the attempt to an outcome
  /// as [payWithCard] does.
  ///
  /// Throws [PesaCheckoutException] `wallet_unavailable` when the checkout
  /// does not offer [wallet], the platform cannot show it, or another
  /// wallet payment is still running; `wallet_cancelled` when the payer
  /// closed the sheet. [email] goes as the payer's email; ask for it when
  /// the session `needsEmail`.
  Future<CheckoutResult> payWithWallet(
    String intentId,
    String clientSecret,
    WalletKind wallet, {
    String? email,
  }) async {
    if (_walletBusy) throw _fail('wallet_unavailable');
    _walletBusy = true;
    try {
      final s = await session(intentId, clientSecret);
      if (!s.offers(wallet)) throw _fail('wallet_unavailable');
      final WalletAuthorization? auth;
      try {
        auth = await _walletSheet.authorize(wallet, s, applePayMerchantId: _applePayMerchantId);
      } on PesaCheckoutException {
        rethrow;
      } on PlatformException catch (e) {
        throw _fail('wallet_unavailable', detail: e.code);
      } catch (_) {
        // MissingPluginException, or anything odd from the native side: no
        // detail, as it could carry what the sheet returned.
        throw _fail('wallet_unavailable');
      }
      if (auth == null) throw _fail('wallet_cancelled');
      final body = <String, Object?>{
        'clientSecret': clientSecret,
        'wallet': wallet.method,
        'token': auth.token,
        'payer': {
          'name': _payerName(auth.payerName),
          'country': auth.payerCountry.trim().toUpperCase(),
          if (email != null && email.trim().isNotEmpty) 'email': email.trim(),
        },
        if (auth.cardBrand.isNotEmpty && auth.cardLast4.isNotEmpty)
          'card': {'brand': auth.cardBrand, 'last4': auth.cardLast4},
      };
      final http.Response res;
      try {
        final deviceId = _fraudSignals ? await (_deviceId ??= loadDeviceId()) : null;
        if (deviceId != null) body['deviceId'] = deviceId;
        res = await _send(() => _http.post(_url(intentId, '/wallet'),
            headers: {'Content-Type': 'application/json', 'Accept': 'application/json'},
            body: jsonEncode(body)));
      } finally {
        body.clear();
      }
      final first = _readSession(res);
      return await _follow(intentId, clientSecret, first);
    } finally {
      _walletBusy = false;
    }
  }

  /// The gateway takes 3 to 26 characters: whitespace collapsed, then cut.
  static String _payerName(String name) {
    final collapsed = name.trim().replaceAll(RegExp(r'\s+'), ' ');
    return String.fromCharCodes(collapsed.runes.take(26)).trimRight();
  }

  Future<CheckoutResult> _follow(String intentId, String clientSecret, CheckoutSession first) async {
    var s = first;
    var tries = 0;
    var challengeOpened = false;
    var challengeCancelled = false;
    DateTime? challengeStarted;
    try {
      while (true) {
        final a = s.attempt;
        if (a == null || (!a.isPending && !a.requires3ds) || s.isClosed) {
          return CheckoutResult(intentId: intentId, state: s.state, attempt: a);
        }
        if (challengeCancelled) throw _fail('challenge_cancelled');
        if (a.requires3ds && a.challengeUrl != null && !challengeOpened) {
          challengeOpened = true;
          challengeStarted = DateTime.now();
          final shown = await _challenge.open(
            Uri.parse(a.challengeUrl!),
            onCancelled: () => challengeCancelled = true,
          );
          if (!shown) throw _fail('challenge_unavailable');
        }
        tries++;
        final overCeiling = challengeStarted == null
            ? tries >= _pollTries
            : DateTime.now().difference(challengeStarted) > _challengeCeiling;
        if (overCeiling) throw _fail('timeout');
        await Future<void>.delayed(_pollInterval);
        s = await session(intentId, clientSecret);
      }
    } finally {
      if (challengeOpened) await _challenge.close();
    }
  }

  Future<http.Response> _send(Future<http.Response> Function() call) async {
    final http.Response res;
    try {
      res = await call().timeout(const Duration(seconds: 30));
    } on HandshakeException catch (e) {
      throw _fail('pin_mismatch', detail: e.message);
    } on SocketException catch (e) {
      throw _fail('transport', detail: e.message);
    } on HttpException catch (e) {
      throw _fail('transport', detail: e.message);
    } on http.ClientException catch (e) {
      throw _fail('transport', detail: e.message);
    } on FormatException catch (e) {
      throw _fail('transport', detail: e.message);
    }
    if (res.statusCode >= 200 && res.statusCode < 300) return res;
    throw _error(res);
  }

  Map<String, dynamic> _json(http.Response res) {
    const unexpected = 'Unexpected answer from the checkout.';
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(res.bodyBytes));
    } on FormatException {
      throw _fail('transport', detail: unexpected);
    }
    if (decoded is! Map<String, dynamic>) throw _fail('transport', detail: unexpected);
    return decoded;
  }

  /// Known codes get the SDK's own text; the gateway's English sentence
  /// is shown only for a code the SDK does not know.
  PesaCheckoutException _error(http.Response res) {
    try {
      final j = jsonDecode(utf8.decode(res.bodyBytes));
      final e = (j is Map && j['error'] is Map) ? j['error'] as Map : (j is Map ? j : const {});
      final code = e['code'] as String? ?? 'http_${res.statusCode}';
      final message = e['message'] as String?;
      return _fail(code, detail: message, fallback: message, status: res.statusCode, field: e['field'] as String?);
    } catch (_) {
      return _fail('http_${res.statusCode}', status: res.statusCode);
    }
  }
}
