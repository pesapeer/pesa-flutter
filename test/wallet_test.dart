import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pesa_checkout/pesa_checkout.dart';

/// A session that offers both wallets, as the checkout edge sends it.
Map<String, Object?> walletSession({List<String> methods = const ['card', 'apple_pay', 'google_pay']}) => {
      'intentId': 'in_1',
      'state': 'open',
      'amount': '25.00',
      'currency': 'GBP',
      'merchant': {'displayName': 'Pesa Test Shop'},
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
          'merchantId': 'BCR2DN4T000000',
          'merchantName': 'Pesa',
          'gatewayId': 'tribe',
          'gatewayMerchantId': 'm-1',
          'allowedCardNetworks': ['VISA', 'MASTERCARD'],
        },
      },
    };

void main() {
  test('session reads wallets and offers()', () {
    final s = CheckoutSession.fromJson(walletSession());
    expect(s.wallets.applePay?.countryCode, 'GB');
    expect(s.wallets.applePay?.supportedNetworks, ['visa', 'masterCard']);
    expect(s.wallets.applePay?.merchantCapabilities, ['supports3DS']);
    final g = s.wallets.googlePay!;
    expect(g.environment, 'TEST');
    expect(g.countryCode, 'GB');
    expect(g.merchantId, 'BCR2DN4T000000');
    expect(g.merchantName, 'Pesa');
    expect(g.gatewayId, 'tribe');
    expect(g.gatewayMerchantId, 'm-1');
    expect(g.allowedCardNetworks, ['VISA', 'MASTERCARD']);
    expect(s.offers(WalletKind.applePay), isTrue);
    expect(s.offers(WalletKind.googlePay), isTrue);
    expect(WalletKind.applePay.method, 'apple_pay');
    expect(WalletKind.googlePay.method, 'google_pay');

    final noApple = CheckoutSession.fromJson(walletSession(methods: ['card', 'google_pay']));
    expect(noApple.offers(WalletKind.applePay), isFalse);
    expect(noApple.offers(WalletKind.googlePay), isTrue);

    final noConfig = CheckoutSession.fromJson({...walletSession(), 'wallets': null});
    expect(noConfig.wallets.applePay, isNull);
    expect(noConfig.offers(WalletKind.applePay), isFalse);
    expect(noConfig.offers(WalletKind.googlePay), isFalse);
  });

  test('googlePayRequestJson carries gateway ids, amount, networks', () {
    final s = CheckoutSession.fromJson(walletSession());
    final j = jsonDecode(googlePayRequestJson(s)) as Map<String, dynamic>;
    expect(j['apiVersion'], 2);
    expect(j['apiVersionMinor'], 0);
    final methods = j['allowedPaymentMethods'] as List;
    expect(methods, hasLength(1));
    expect(methods.single, {
      'type': 'CARD',
      'parameters': {
        'allowedAuthMethods': ['PAN_ONLY', 'CRYPTOGRAM_3DS'],
        'allowedCardNetworks': ['VISA', 'MASTERCARD'],
        'billingAddressRequired': true,
        'billingAddressParameters': {'format': 'MIN'},
      },
      'tokenizationSpecification': {
        'type': 'PAYMENT_GATEWAY',
        'parameters': {'gateway': 'tribe', 'gatewayMerchantId': 'm-1'},
      },
    });
    expect(j['merchantInfo'], {'merchantName': 'Pesa', 'merchantId': 'BCR2DN4T000000'});
    expect(j['transactionInfo'], {
      'totalPriceStatus': 'FINAL',
      'totalPrice': '25.00',
      'currencyCode': 'GBP',
      'countryCode': 'GB',
    });

    final google = (walletSession()['wallets'] as Map)['googlePay'] as Map;
    final withoutId = CheckoutSession.fromJson({
      ...walletSession(),
      'wallets': {'googlePay': Map<String, dynamic>.from(google)..remove('merchantId')},
    });
    final j2 = jsonDecode(googlePayRequestJson(withoutId)) as Map<String, dynamic>;
    expect(j2['merchantInfo'], {'merchantName': 'Pesa'});
  });

  testWidgets('PesaWalletButton draws nothing on the wrong platform', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await tester.pumpWidget(Center(child: PesaWalletButton(wallet: WalletKind.applePay, onPressed: () {})));
    expect(find.byType(UiKitView), findsNothing);
    expect(find.byType(AndroidView), findsNothing);
    expect(tester.getSize(find.byType(PesaWalletButton)), Size.zero);

    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await tester.pumpWidget(Center(child: PesaWalletButton(wallet: WalletKind.googlePay, onPressed: () {})));
    expect(find.byType(UiKitView), findsNothing);
    expect(find.byType(AndroidView), findsNothing);
    debugDefaultTargetPlatformOverride = null;
  });
}
