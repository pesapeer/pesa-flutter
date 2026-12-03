import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pesa_checkout/pesa_checkout.dart';

const intent = 'int_01TEST';
const secret = 'cs_secret_value';

Map<String, Object?> session({String state = 'open', Map<String, Object?>? attempt, bool needsEmail = false}) => {
      'intentId': intent,
      'state': state,
      'amount': '25.00',
      'currency': 'GBP',
      'description': 'Order 42',
      'merchant': {'displayName': 'Pesa Test Shop'},
      'methods': ['card'],
      'needsEmail': needsEmail,
      'returnUrl': 'https://shop.example/return',
      'attempt': ?attempt,
      'expiresAt': '2026-10-24T07:00:00Z',
    };

CardDetails card() => CardDetails(number: '4012888888881881', expiry: const CardExpiry(12, 2028), securityCode: '111', holderName: 'Jo Bloggs');

/// A fake edge that answers from a script of session states, one per poll.
class FakeEdge {
  FakeEdge(this.script);

  final List<Map<String, Object?>> script;
  final requests = <http.Request>[];
  int polls = 0;

  http.Client client() => MockClient((req) async {
        requests.add(req);
        if (req.method == 'POST' && req.url.path == '/c/$intent/card') {
          final body = jsonDecode(req.body) as Map;
          if (body['clientSecret'] != secret) {
            return http.Response(jsonEncode({'error': {'code': 'not_found', 'message': 'This payment link is not valid.'}}), 404);
          }
          return http.Response(jsonEncode(script.first), 202, headers: {'content-type': 'application/json'});
        }
        if (req.method == 'GET' && req.url.path == '/c/$intent/session') {
          if (req.headers['X-Client-Secret'] != secret) {
            return http.Response(jsonEncode({'error': {'code': 'not_found', 'message': 'nope'}}), 404);
          }
          polls++;
          final i = polls.clamp(0, script.length - 1);
          return http.Response(jsonEncode(script[i]), 200, headers: {'content-type': 'application/json'});
        }
        return http.Response('not found', 404);
      });
}

/// A presenter that records what it was asked to show and when it was
/// closed, and can cancel the challenge as a cardholder would.
class FakePresenter implements PesaChallengePresenter {
  FakePresenter({this.shows = true});

  final bool shows;
  final opened = <Uri>[];
  final shown = Completer<void>();
  var closed = 0;
  void Function()? _onCancelled;

  @override
  Future<bool> open(Uri url, {required void Function() onCancelled}) async {
    opened.add(url);
    _onCancelled = onCancelled;
    shown.complete();
    return shows;
  }

  @override
  Future<void> close() async => closed++;

  void cancel() => _onCancelled!();
}

PesaCheckout checkout(FakeEdge edge, {PesaChallengePresenter? challenge, int tries = 60}) => PesaCheckout(
      checkoutUrl: 'https://checkout.test',
      httpClient: edge.client(),
      challenge: challenge ?? FakePresenter(),
      pollInterval: Duration.zero,
      pollTries: tries,
      challengeCeiling: const Duration(seconds: 2),
    );

void main() {
  test('session reads with the secret header', () async {
    final edge = FakeEdge([session(needsEmail: true)]);
    final s = await checkout(edge).session(intent, secret);
    expect(s.intentId, intent);
    expect(s.needsEmail, isTrue);
    expect(s.merchant.displayName, 'Pesa Test Shop');
    expect(s.attempt, isNull);
    expect(edge.requests.single.headers['X-Client-Secret'], secret);
  });

  test('sale without 3DS: pending then captured settles the intent', () async {
    final edge = FakeEdge([
      session(attempt: {'state': 'pending'}),
      session(attempt: {'state': 'pending'}),
      session(state: 'settled', attempt: {'state': 'captured', 'card': {'brand': 'visa', 'last4': '1881'}}),
    ]);
    final r = await checkout(edge).payWithCard(intent, secret, card(), email: 'jo@example.com');
    expect(r.isSuccess, isTrue);
    expect(r.state, 'settled');
    expect(r.attempt?.last4, '1881');
    final post = edge.requests.first;
    final body = jsonDecode(post.body) as Map;
    expect(body['cardNumber'], '4012888888881881');
    expect(body['expiryMonth'], 12);
    expect(body['expiryYear'], 2028);
    expect(body['securityCode'], '111');
    expect(body['email'], 'jo@example.com');
    expect(body.containsKey('saveCard'), isFalse);
    expect(edge.polls, 2);
  });

  group('device ID', () {
    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(PesaSecureScreen.channel, (call) async => call.method == 'deviceId' ? 'install-1' : null);
    });
    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(PesaSecureScreen.channel, null);
    });

    PesaCheckout withSignals(FakeEdge edge, {required bool on}) => PesaCheckout(
          checkoutUrl: 'https://checkout.test',
          httpClient: edge.client(),
          challenge: FakePresenter(),
          pollInterval: Duration.zero,
          fraudSignals: on,
        );

    test('is sent with a card', () async {
      final edge = FakeEdge([session(state: 'settled', attempt: {'state': 'captured'})]);
      await withSignals(edge, on: true).payWithCard(intent, secret, card());
      expect((jsonDecode(edge.requests.first.body) as Map)['deviceId'], 'install-1');
    });

    test('is not sent when fraudSignals is false', () async {
      final edge = FakeEdge([session(state: 'settled', attempt: {'state': 'captured'})]);
      await withSignals(edge, on: false).payWithCard(intent, secret, card());
      expect((jsonDecode(edge.requests.first.body) as Map).containsKey('deviceId'), isFalse);
    });
  });

  test('saveCard is sent only when asked', () async {
    final edge = FakeEdge([session(state: 'settled', attempt: {'state': 'captured'})]);
    await checkout(edge).payWithCard(intent, secret, card(), saveCard: true);
    final body = jsonDecode(edge.requests.first.body) as Map;
    expect(body['saveCard'], isTrue);
    expect(body['cardNumber'], '4012888888881881');
  });

  test('session reads saved cards and the save offer', () async {
    final edge = FakeEdge([
      {
        ...session(),
        'canSaveCard': true,
        'savedCards': [
          {'token': 'tok_1', 'brand': 'visa', 'last4': '4242', 'expiry': '12/2028', 'holderName': 'A Payer'},
        ],
        'savedCardSecurityCode': 'required',
      },
    ]);
    final s = await checkout(edge).session(intent, secret);
    expect(s.canSaveCard, isTrue);
    expect(s.savedCards.single.token, 'tok_1');
    expect(s.savedCards.single.cardBrand, CardBrand.visa);
    expect(s.savedCardSecurityCode, SavedCardSecurityCode.required);
  });

  test('saved card: posts the token and code, no card number, and follows 3DS', () async {
    final presenter = FakePresenter();
    final edge = FakeEdge([
      session(attempt: {'state': 'pending'}),
      session(attempt: {'state': 'requires_3ds', 'challengeUrl': 'https://checkout.test/c/$intent/challenge?t=x'}),
      session(state: 'settled', attempt: {'state': 'captured', 'card': {'brand': 'visa', 'last4': '4242'}}),
    ]);
    final r = await checkout(edge, challenge: presenter).payWithSavedCard(intent, secret, 'tok_1', securityCode: '123');
    expect(r.isSuccess, isTrue);
    expect(r.attempt?.last4, '4242');
    expect(presenter.opened, hasLength(1));
    final body = jsonDecode(edge.requests.first.body) as Map;
    expect(body['clientSecret'], secret);
    expect(body['savedCard'], {'token': 'tok_1', 'securityCode': '123'});
    expect(body.containsKey('cardNumber'), isFalse);
    expect(body.containsKey('saveCard'), isFalse);
  });

  test('saved card without a code leaves securityCode out', () async {
    final edge = FakeEdge([session(state: 'settled', attempt: {'state': 'captured'})]);
    await checkout(edge).payWithSavedCard(intent, secret, 'tok_1', securityCode: '');
    final body = jsonDecode(edge.requests.first.body) as Map;
    expect(body['savedCard'], {'token': 'tok_1'});
  });

  test('a refused saved card becomes PesaCheckoutException', () async {
    final edge = FakeEdge([session()]);
    await expectLater(
      checkout(edge).payWithSavedCard(intent, 'wrong', 'tok_1'),
      throwsA(isA<PesaCheckoutException>().having((e) => e.code, 'code', 'not_found')),
    );
  });

  test('3DS: shows the challenge once, keeps polling, closes it, ends captured', () async {
    final presenter = FakePresenter();
    final edge = FakeEdge([
      session(attempt: {'state': 'pending'}),
      session(attempt: {'state': 'requires_3ds', 'challengeUrl': 'https://checkout.test/c/$intent/challenge?t=x'}),
      session(attempt: {'state': 'requires_3ds', 'challengeUrl': 'https://checkout.test/c/$intent/challenge?t=x'}),
      session(attempt: {'state': 'pending'}),
      session(state: 'settled', attempt: {'state': 'captured'}),
    ]);
    final r = await checkout(edge, challenge: presenter).payWithCard(intent, secret, card());
    expect(r.isSuccess, isTrue);
    expect(presenter.opened, [Uri.parse('https://checkout.test/c/$intent/challenge?t=x')]);
    expect(presenter.closed, 1);
  });

  test('3DS: a challenge the cardholder dismisses is challenge_cancelled', () async {
    final presenter = FakePresenter();
    final edge = FakeEdge([
      session(attempt: {'state': 'requires_3ds', 'challengeUrl': 'https://checkout.test/c/$intent/challenge?t=x'}),
    ]);
    final paying = checkout(edge, challenge: presenter).payWithCard(intent, secret, card());
    await presenter.shown.future;
    presenter.cancel();
    await expectLater(
      paying,
      throwsA(isA<PesaCheckoutException>().having((e) => e.code, 'code', 'challenge_cancelled')),
    );
    expect(presenter.closed, 1);
  });

  test('3DS: the challenge is closed when the poll times out', () async {
    final presenter = FakePresenter();
    final edge = FakeEdge([
      session(attempt: {'state': 'requires_3ds', 'challengeUrl': 'https://checkout.test/c/$intent/challenge?t=x'}),
    ]);
    await expectLater(
      checkout(edge, challenge: presenter).payWithCard(intent, secret, card()),
      throwsA(isA<PesaCheckoutException>().having((e) => e.code, 'code', 'timeout')),
    );
    expect(presenter.closed, 1);
  });

  test('surface: browser opens the challenge with openBrowser', () async {
    final opened = <Uri>[];
    final edge = FakeEdge([
      session(attempt: {'state': 'requires_3ds', 'challengeUrl': 'https://checkout.test/c/$intent/challenge?t=x'}),
      session(state: 'settled', attempt: {'state': 'captured'}),
    ]);
    final r = await PesaCheckout(
      checkoutUrl: 'https://checkout.test',
      httpClient: edge.client(),
      surface: PesaChallengeSurface.browser,
      openBrowser: (u) async {
        opened.add(u);
        return true;
      },
      pollInterval: Duration.zero,
    ).payWithCard(intent, secret, card());
    expect(r.isSuccess, isTrue);
    expect(opened, hasLength(1));
  });

  test('a decline leaves the intent open with the reason', () async {
    final edge = FakeEdge([
      session(attempt: {'state': 'pending'}),
      session(attempt: {'state': 'declined', 'declineCode': '051', 'failureReason': 'The card was declined.'}),
    ]);
    final r = await checkout(edge).payWithCard(intent, secret, card());
    expect(r.isSuccess, isFalse);
    expect(r.isDeclined, isTrue);
    expect(r.state, 'open');
    expect(r.failureReason, 'The card was declined.');
    expect(r.attempt?.declineCode, '051');
  });

  test('a refusal becomes PesaCheckoutException with the gateway code', () async {
    final edge = FakeEdge([session()]);
    await expectLater(
      checkout(edge).payWithCard(intent, 'wrong', card()),
      throwsA(isA<PesaCheckoutException>().having((e) => e.code, 'code', 'not_found').having((e) => e.status, 'status', 404)),
    );
  });

  test('transport failure becomes a transport exception', () async {
    final c = PesaCheckout(
      surface: PesaChallengeSurface.browser,
      httpClient: MockClient((_) async => throw http.ClientException('boom')),
    );
    await expectLater(c.session(intent, secret), throwsA(isA<PesaCheckoutException>().having((e) => e.code, 'code', 'transport')));
  });

  test('polling gives up with timeout', () async {
    final edge = FakeEdge([session(attempt: {'state': 'pending'})]);
    await expectLater(
      checkout(edge, tries: 3).payWithCard(intent, secret, card()),
      throwsA(isA<PesaCheckoutException>().having((e) => e.code, 'code', 'timeout')),
    );
  });

  test('surface: inApp without a navigator is refused at construction', () {
    expect(
      () => PesaCheckout(checkoutUrl: 'https://checkout.test', httpClient: FakeEdge([]).client()),
      throwsArgumentError,
    );
  });

  test('a challenge that cannot be opened is an error', () async {
    final edge = FakeEdge([
      session(attempt: {'state': 'requires_3ds', 'challengeUrl': 'https://checkout.test/c/$intent/challenge?t=x'}),
    ]);
    await expectLater(
      checkout(edge, challenge: FakePresenter(shows: false)).payWithCard(intent, secret, card()),
      throwsA(isA<PesaCheckoutException>().having((e) => e.code, 'code', 'challenge_unavailable')),
    );
  });

  group('wallets', () {
    const walletIntent = 'in_1';
    const walletToken = 'eyJ3YWxsZXQiOiJ0b2tlbi1zZWNyZXQifQ==';

    Map<String, Object?> walletSession({
      String state = 'open',
      Map<String, Object?>? attempt,
      List<String> methods = const ['card', 'apple_pay', 'google_pay'],
    }) =>
        {
          ...session(state: state, attempt: attempt),
          'intentId': walletIntent,
          'methods': methods,
          'wallets': {
            'applePay': {
              'countryCode': 'GB',
              'supportedNetworks': ['visa', 'masterCard'],
              'merchantCapabilities': ['supports3DS'],
            },
            'googlePay': {
              'environment': 'TEST',
              'countryCode': 'GB',
              'merchantName': 'Pesa',
              'gatewayId': 'tribe',
              'gatewayMerchantId': 'm-1',
              'allowedCardNetworks': ['VISA', 'MASTERCARD'],
            },
          },
        };

    WalletAuthorization authorization({String payerName = 'Jo Bloggs'}) => WalletAuthorization(
          token: walletToken,
          payerName: payerName,
          payerCountry: 'gb',
          cardBrand: 'visa',
          cardLast4: '1881',
        );

    /// A wallet edge: GET session answers [sessions] in turn, POST /wallet
    /// answers [walletAnswer] or the first session.
    ({List<http.Request> requests, http.Client client}) walletEdge(
      List<Map<String, Object?>> sessions, {
      http.Response? walletAnswer,
    }) {
      final requests = <http.Request>[];
      var gets = 0;
      final client = MockClient((req) async {
        requests.add(req);
        if (req.method == 'GET' && req.url.path == '/c/$walletIntent/session') {
          final i = gets.clamp(0, sessions.length - 1);
          gets++;
          return http.Response(jsonEncode(sessions[i]), 200);
        }
        if (req.method == 'POST' && req.url.path == '/c/$walletIntent/wallet') {
          return walletAnswer ?? http.Response(jsonEncode(sessions.last), 202);
        }
        return http.Response('not found', 404);
      });
      return (requests: requests, client: client);
    }

    PesaCheckout walletCheckout(http.Client client, PesaWalletSheet sheet) => PesaCheckout(
          checkoutUrl: 'https://checkout.test',
          httpClient: client,
          challenge: FakePresenter(),
          pollInterval: Duration.zero,
          applePayMerchantId: 'merchant.co.pesa.test',
          walletSheet: sheet,
          fraudSignals: false,
        );

    test('payWithWallet posts base64 token, payer and card to /wallet then follows', () async {
      final edge = walletEdge(
        [
          walletSession(),
          walletSession(attempt: {'state': 'pending'}),
          walletSession(state: 'settled', attempt: {'state': 'captured', 'card': {'brand': 'visa', 'last4': '1881'}}),
        ],
        walletAnswer: http.Response(jsonEncode(walletSession(attempt: {'state': 'pending'})), 202),
      );
      final sheet = FakeWalletSheet(answer: authorization());
      final r = await walletCheckout(edge.client, sheet)
          .payWithWallet(walletIntent, secret, WalletKind.applePay, email: ' jo@example.com ');
      expect(r.isSuccess, isTrue);
      expect(sheet.opened, [WalletKind.applePay]);
      expect(sheet.merchantIds, ['merchant.co.pesa.test']);
      final post = edge.requests.singleWhere((r) => r.method == 'POST');
      expect(post.url.path, '/c/in_1/wallet');
      final body = jsonDecode(post.body) as Map<String, dynamic>;
      expect(body.keys.toSet(), {'clientSecret', 'wallet', 'token', 'payer', 'card'});
      expect(body['clientSecret'], secret);
      expect(body['wallet'], 'apple_pay');
      expect(body['token'], walletToken);
      expect(body['payer'], {'name': 'Jo Bloggs', 'country': 'GB', 'email': 'jo@example.com'});
      expect(body['card'], {'brand': 'visa', 'last4': '1881'});
      // One read before the sheet, then polls until captured.
      expect(edge.requests.where((r) => r.method == 'GET').length, 3);
      expect(r.attempt?.last4, '1881');
    });

    test('payWithWallet sends the device ID as card payments do', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(PesaSecureScreen.channel, (call) async => call.method == 'deviceId' ? 'install-1' : null);
      addTearDown(() => messenger.setMockMethodCallHandler(PesaSecureScreen.channel, null));
      final edge = walletEdge([walletSession(), walletSession(state: 'settled', attempt: {'state': 'captured'})]);
      await PesaCheckout(
        checkoutUrl: 'https://checkout.test',
        httpClient: edge.client,
        challenge: FakePresenter(),
        pollInterval: Duration.zero,
        walletSheet: FakeWalletSheet(answer: authorization()),
      ).payWithWallet(walletIntent, secret, WalletKind.googlePay);
      final body = jsonDecode(edge.requests.singleWhere((r) => r.method == 'POST').body) as Map;
      expect(body['wallet'], 'google_pay');
      expect(body['deviceId'], 'install-1');
      expect((body['payer'] as Map).containsKey('email'), isFalse);
    });

    test('payWithWallet throws wallet_unavailable when the session does not offer it, sheet never opened', () async {
      final edge = walletEdge([walletSession(methods: ['card', 'google_pay'])]);
      final sheet = FakeWalletSheet(answer: authorization());
      await expectLater(
        walletCheckout(edge.client, sheet).payWithWallet(walletIntent, secret, WalletKind.applePay),
        throwsA(isA<PesaCheckoutException>().having((e) => e.code, 'code', 'wallet_unavailable')),
      );
      expect(sheet.opened, isEmpty);
      expect(edge.requests.where((r) => r.method == 'POST'), isEmpty);
    });

    test('payWithWallet throws wallet_cancelled when the sheet returns null, nothing posted', () async {
      final edge = walletEdge([walletSession()]);
      final sheet = FakeWalletSheet(answer: null);
      await expectLater(
        walletCheckout(edge.client, sheet).payWithWallet(walletIntent, secret, WalletKind.googlePay),
        throwsA(isA<PesaCheckoutException>().having((e) => e.code, 'code', 'wallet_cancelled')),
      );
      expect(sheet.opened, [WalletKind.googlePay]);
      expect(edge.requests.where((r) => r.method == 'POST'), isEmpty);
    });

    test('a sheet that fails on the platform is wallet_unavailable', () async {
      final edge = walletEdge([walletSession()]);
      final sheet = FakeWalletSheet(error: PlatformException(code: 'wallet_unavailable', message: 'No activity'));
      await expectLater(
        walletCheckout(edge.client, sheet).payWithWallet(walletIntent, secret, WalletKind.googlePay),
        throwsA(isA<PesaCheckoutException>().having((e) => e.code, 'code', 'wallet_unavailable')),
      );
      expect(edge.requests.where((r) => r.method == 'POST'), isEmpty);
    });

    test('any other sheet error is wallet_unavailable without detail, and the next call works', () async {
      final edge = walletEdge([walletSession(), walletSession(), walletSession(state: 'settled', attempt: {'state': 'captured'})]);
      final sheet = FakeWalletSheet(error: StateError('odd native map'));
      final c = walletCheckout(edge.client, sheet);
      await expectLater(
        c.payWithWallet(walletIntent, secret, WalletKind.applePay),
        throwsA(isA<PesaCheckoutException>()
            .having((e) => e.code, 'code', 'wallet_unavailable')
            .having((e) => e.detail, 'detail', isNull)),
      );
      expect(edge.requests.where((r) => r.method == 'POST'), isEmpty);
      // The busy flag was cleared: a later payment goes through.
      sheet.error = null;
      sheet.answer = authorization();
      expect((await c.payWithWallet(walletIntent, secret, WalletKind.applePay)).isSuccess, isTrue);
      expect(sheet.opened, hasLength(2));
    });

    test('a sheet error from isAvailable is wallet_unavailable', () async {
      final s = CheckoutSession.fromJson(walletSession());
      final sheet = FakeWalletSheet(availableError: StateError('odd native map'));
      await expectLater(
        walletCheckout(MockClient((_) async => http.Response('', 404)), sheet).canPayWithWallet(s, WalletKind.googlePay),
        throwsA(isA<PesaCheckoutException>().having((e) => e.code, 'code', 'wallet_unavailable')),
      );
    });

    test('payer name is collapsed and cut to 26', () async {
      final edge = walletEdge([walletSession(), walletSession(state: 'settled', attempt: {'state': 'captured'})]);
      await walletCheckout(edge.client, FakeWalletSheet(answer: authorization(payerName: ' Dr  Alexandria \n Montgomery-Featherstonehaugh ')))
          .payWithWallet(walletIntent, secret, WalletKind.applePay);
      final body = jsonDecode(edge.requests.singleWhere((r) => r.method == 'POST').body) as Map;
      final name = (body['payer'] as Map)['name'] as String;
      expect(name, 'Dr Alexandria Montgomery-F');
      expect(name.length, 26);
    });

    test('a short name surfaces the gateway payer.name error', () async {
      final edge = walletEdge(
        [walletSession()],
        walletAnswer: http.Response(
          jsonEncode({'error': {'code': 'invalid_request', 'field': 'payer.name', 'message': 'payer.name must be 3 to 26 characters.'}}),
          400,
        ),
      );
      await expectLater(
        walletCheckout(edge.client, FakeWalletSheet(answer: authorization(payerName: 'Jo')))
            .payWithWallet(walletIntent, secret, WalletKind.applePay),
        throwsA(isA<PesaCheckoutException>()
            .having((e) => e.field, 'field', 'payer.name')
            .having((e) => e.status, 'status', 400)),
      );
    });

    test('second payWithWallet while one runs opens no second sheet', () async {
      final edge = walletEdge([walletSession(), walletSession(state: 'settled', attempt: {'state': 'captured'})]);
      final gate = Completer<WalletAuthorization?>();
      final sheet = FakeWalletSheet(gate: gate);
      final c = walletCheckout(edge.client, sheet);
      final first = c.payWithWallet(walletIntent, secret, WalletKind.applePay);
      await sheet.reached.future;
      await expectLater(
        c.payWithWallet(walletIntent, secret, WalletKind.applePay),
        throwsA(isA<PesaCheckoutException>().having((e) => e.code, 'code', 'wallet_unavailable')),
      );
      expect(sheet.opened, hasLength(1));
      gate.complete(authorization());
      expect((await first).isSuccess, isTrue);
      // Once it is over, the payer may pay again.
      sheet.gate = null;
      sheet.answer = authorization();
      await c.payWithWallet(walletIntent, secret, WalletKind.applePay);
      expect(sheet.opened, hasLength(2));
    });

    test('token is not in exception text', () async {
      final edge = walletEdge(
        [walletSession()],
        walletAnswer: http.Response(jsonEncode({'error': {'code': 'wallet_declined', 'message': 'The wallet payment was refused.'}}), 402),
      );
      Object? caught;
      try {
        await walletCheckout(edge.client, FakeWalletSheet(answer: authorization()))
            .payWithWallet(walletIntent, secret, WalletKind.googlePay);
      } catch (e) {
        caught = e;
      }
      expect(caught, isA<PesaCheckoutException>());
      final e = caught! as PesaCheckoutException;
      for (final text in [e.toString(), e.message, e.detail ?? '']) {
        expect(text, isNot(contains(walletToken)));
        expect(text, isNot(contains(secret)));
      }
      expect(authorization().toString(), isNot(contains(walletToken)));
    });

    test('canPayWithWallet needs the session offer and the device', () async {
      final s = CheckoutSession.fromJson(walletSession(methods: ['card', 'google_pay']));
      final sheet = FakeWalletSheet(available: true);
      final c = walletCheckout(MockClient((_) async => http.Response('', 404)), sheet);
      expect(await c.canPayWithWallet(s, WalletKind.applePay), isFalse);
      expect(await c.canPayWithWallet(s, WalletKind.googlePay), isTrue);
      sheet.available = false;
      expect(await c.canPayWithWallet(s, WalletKind.googlePay), isFalse);
    });
  });
}

/// A wallet sheet that answers [answer], or waits on [gate], and records
/// what it was asked to open.
class FakeWalletSheet implements PesaWalletSheet {
  FakeWalletSheet({this.answer, this.gate, this.error, this.availableError, this.available = true});

  WalletAuthorization? answer;
  Completer<WalletAuthorization?>? gate;
  Object? error;
  final Object? availableError;
  bool available;
  final opened = <WalletKind>[];
  final merchantIds = <String?>[];
  final reached = Completer<void>();

  @override
  Future<bool> isAvailable(WalletKind wallet, CheckoutSession session, {String? applePayMerchantId}) async {
    if (availableError != null) throw availableError!;
    return available;
  }

  @override
  Future<WalletAuthorization?> authorize(WalletKind wallet, CheckoutSession session, {String? applePayMerchantId}) async {
    opened.add(wallet);
    merchantIds.add(applePayMerchantId);
    if (!reached.isCompleted) reached.complete();
    if (error != null) throw error!;
    return gate != null ? gate!.future : answer;
  }
}
