# Pesa Checkout for Flutter (pesa_checkout)

[![CI](https://github.com/pesapeer/pesa-flutter/actions/workflows/ci.yml/badge.svg)](https://github.com/pesapeer/pesa-flutter/actions/workflows/ci.yml)
[![pub package](https://img.shields.io/pub/v/pesa_checkout.svg)](https://pub.dev/packages/pesa_checkout)

Card payments on a Pesa intent for Flutter apps.

- Native card fields. The card never touches a web view.
- The card number goes from the field to `checkout.pesa.co` over pinned
  TLS. Your app code never holds a PAN.
- 3-D Secure runs in a full-screen page inside the app. The customer does not leave.

Other platforms: [pesa-ios](https://github.com/pesapeer/pesa-ios),
[pesa-kotlin](https://github.com/pesapeer/pesa-kotlin),
[pesa-js](https://github.com/pesapeer/pesa-js).

## How a payment works

1. Your server creates an intent: `POST /v1/intents` on the Pesa API.
   Set `returnUrl` to an https app link of your app.
2. Your server gives the app `id` and `clientSecret`. Never the API key.
   Keep `clientSecret` out of logs.
3. The app shows `PesaCardForm` inside `PesaSecureScreen`. Then it calls
   `PesaCheckout.payWithCard`.
4. The SDK posts the card, polls the result, and shows the 3-D Secure
   challenge when the issuer asks. It returns a `CheckoutResult` when the
   attempt is no longer pending.

   `surface` picks where. `PesaChallengeSurface.inApp`, the default, is a
   full-screen page inside the app: give `PesaCheckout` your app's
   `navigatorKey`, and the SDK pushes the page when the issuer asks and
   pops it when the issuer sends the customer back or the attempt settles.
   The customer never leaves the app. The page has a close button and no
   title; for a title, pass
   `challenge: PesaWebViewChallenge(navigatorKey: …, title: '…')`. Closing
   asks "Cancel this payment?" first; a customer who confirms gets
   `PesaCheckoutException('challenge_cancelled', …)`.

   `PesaChallengeSurface.browser` is the system's in-app browser, or the
   auth session your `openBrowser` launches; the checkout's return page
   then sends the browser to your `returnUrl`. Pass `challenge:` with your
   own `PesaChallengePresenter` to show it anywhere else; `PesaChallengePage`
   is the page itself, for apps that push it on their own navigator.
5. **Your server trusts only the gateway.** It fulfils the order on
   `intent.state_changed` with `state: settled` (or `authorized` for
   manual capture), or on `GET /v1/intents/{reference}`. The result the
   SDK returns is for the screen only.

## Install

```
flutter pub add pesa_checkout
```

Requirements: Android minSdk 24. iOS 15.0.

The challenge opens through `url_launcher`. On Android 11 and later, add
this to `AndroidManifest.xml`:

```xml
<queries>
  <intent><action android:name="android.intent.action.VIEW"/><data android:scheme="https"/></intent>
</queries>
```

## Example

```dart
final checkout = PesaCheckout(
  pins: const ['<pin 1>', '<pin 2>'],   // SPKI pins of checkout.pesa.co. Required in release builds.
);

final form = PesaCardFormController();

// Payment screen:
PesaSecureScreen(
  child: Column(children: [
    PesaCardForm(controller: form, needsEmail: session.needsEmail),
    PesaPayButton(controller: form, amount: session.amount, currency: session.currency, busy: busy, onPressed: pay),
  ]),
)

Future<void> pay() async {
  final card = form.details();
  if (card == null) return;
  try {
    final r = await checkout.payWithCard(intentId, clientSecret, card, email: form.emailText);
    if (r.isSuccess) {
      // Show "paid". Your server confirms on the event.
    } else if (r.isDeclined) {
      // Show r.failureReason. The intent is still open. The customer can try another card.
    }
  } on PesaCheckoutException catch (e) {
    // e.code: see "Error codes" below
  } finally {
    form.clear();
  }
}
```

`checkout.session(intentId, clientSecret)` returns the amount, currency,
merchant name, `needsEmail`, and the latest attempt. Use it to draw the
screen before the form.

## Saved cards

The checkout can keep a card for the next payment. The acquirer keeps
the card. The app gets a token, the brand, the last four digits and the
expiry. It never gets the number.

Saved cards need a customer. Your server sets `customerReference` on
the intent. Without it, the session has no saved cards and
`canSaveCard` is false.

1. Read the session. Give it to the form controller:

   ```dart
   final session = await checkout.session(intentId, clientSecret);
   form.useSession(session);
   ```

2. `PesaCardForm` shows one list in a single rounded box, with hairlines
   between rows: a row per saved card (brand mark, `•••• last4`, expiry,
   radio), then "Use another card". It selects the first card that has
   not expired. Expired cards stay listed, greyed, with "Expired", and
   cannot be picked. "Use another card" opens the card fields under it,
   in the same box.
3. "Save this card for next time" is the last line of those fields. It
   shows only when `session.canSaveCard` is true. Draw it with your own
   switch through `PesaCardTheme.saveCardSwitch`, or pass
   `showSaveCardSwitch: false` and place `PesaSaveCardSwitch` (or a switch
   bound to `form.saveCard`) yourself.
4. Name the card on the pay button while one is selected, for instance
   "Pay £25.00 with •••• 4242" from `form.savedCard?.last4`.
5. On pay, check `form.savedCard`:

   ```dart
   final saved = form.savedCard;
   final r = saved != null
       ? await checkout.payWithSavedCard(intentId, clientSecret, saved.token,
           securityCode: form.savedCardCvv, email: form.emailText)
       : await checkout.payWithCard(intentId, clientSecret, form.details()!,
           email: form.emailText, saveCard: form.saveCard);
   ```

   Call `form.clear()` in `finally`, as for a typed card. The selection
   stays.

`session.savedCardSecurityCode` controls the security code field:

| Value | Field |
|---|---|
| `required` | Shown on the selected card's row. The pay button stays off until the code is valid. |
| `optional` | Shown on the selected card's row. The code is sent when the payer types one. |
| `never` | Not shown. No code is sent. The default when the session has no value. |

The checkout keeps the card only when the payer turns on the switch and
the charge succeeds. A decline keeps nothing.

Rules:

- The token is opaque. Do not log it. `SavedCard.toString()` leaves it
  out.
- The SDK reads the security code once and does not keep it.
- `SavedCard.brand` is read in any case and spelling (`VISA`,
  `MasterCard`, `MC`, `american_express`). An unknown brand shows a plain
  card outline.
- The checkout refuses a token that is not on file for the intent's
  customer. The `PesaCheckoutException` has status 400 and `field`
  `savedCard.token`. Show the card fields.

## Apple Pay and Google Pay

The checkout offers a wallet when the intent allows it. The session then
lists `apple_pay` or `google_pay` in `methods` and carries its set-up in
`wallets`. `session.offers(WalletKind.applePay)` checks both. The SDK
shows the platform's own sheet, sends the wallet's token to the
checkout, and follows the attempt as `payWithCard` does, 3-D Secure
included.

Set up Apple Pay (iOS):

1. Create an Apple Pay merchant ID (`merchant.…`) in your Apple
   developer account.
2. In Xcode, add the Apple Pay capability to the Runner target and tick
   the merchant ID. This adds the `com.apple.developer.in-app-payments`
   entitlement.
3. Pass the merchant ID: `PesaCheckout(pins: pins, applePayMerchantId: 'merchant.com.example')`.
   Without it, Apple Pay is never offered.
4. You need no new Apple certificate for in-app Apple Pay when the
   gateway already holds the Payment Processing key for this merchant ID.

Set up Google Pay (Android):

1. The plugin adds `com.google.android.gms:play-services-wallet` and the
   `com.google.android.gms.wallet.api.enabled` manifest entry. You add
   nothing.
2. Sessions in `TEST` use Google's test environment. Before you go live,
   ask Google for production access in the
   [Google Pay & Wallet Console](https://pay.google.com/business/console)
   for your app. Production sessions carry your Google merchant ID in
   `wallets.googlePay.merchantId`.

Show the button and pay:

```dart
final session = await checkout.session(intentId, clientSecret);
final wallet = Platform.isIOS ? WalletKind.applePay : WalletKind.googlePay;
final showWallet = await checkout.canPayWithWallet(session, wallet);

Column(children: [
  if (showWallet) PesaWalletButton(wallet: wallet, onPressed: busy ? null : payWithWallet),
  // ... the card form
]);

Future<void> payWithWallet() async {
  try {
    final r = await checkout.payWithWallet(intentId, clientSecret, wallet, email: emailText);
    // Same as payWithCard: r.isSuccess, r.isDeclined, r.failureReason.
  } on PesaCheckoutException catch (e) {
    if (e.code == 'wallet_cancelled') return; // The customer closed the sheet. Show nothing.
    // wallet_unavailable: hide the button and offer the card form.
  }
}
```

- `PesaWalletButton` draws `PKPaymentButton` on iOS and Google's
  `PayButton` on Android. It draws nothing on the other platform. `dark:
  false` gives the white button. A null `onPressed` dims it.
- `canPayWithWallet` is true only when the session offers the wallet and
  the device can pay with it.
- Pass `email` when `session.needsEmail` is true. It goes as the payer's
  email.
- The SDK sends the billing name and country from the wallet. The name
  goes with spaces collapsed and cut to 26 characters. A name shorter
  than 3 characters is refused with `field` `payer.name`.
- The SDK never logs or keeps the wallet token.
  `WalletAuthorization.toString()` leaves it out.
- In tests, pass your own `PesaWalletSheet` as `PesaCheckout(walletSheet: …)`.
- Android apps that embed Flutter in their own activity (add-to-app,
  `FlutterFragment`) must forward `onActivityResult` to Flutter. Without
  it, Google Pay's answer never reaches the SDK.
- If Android destroys the activity while the Google Pay sheet is open,
  the payment is not made and `payWithWallet` throws
  `wallet_unavailable`.

## Language

The SDK shows its text in English, French, Canadian French and
Simplified Chinese. The tags are `en`, `fr`, `fr-CA` and `zh-Hans`.

The SDK uses the first language it supports from this list:

1. The `locale` you pass to the widget or the controller.
2. The `locale` of the session. The merchant sets it on the intent.
   Call `form.useSession(session)` to use it.
3. The app's locale, then the device locale.
4. English.

The SDK maps close tags. `fr-BE` gives `fr`. `zh`, `zh-CN` and
`zh-Hant` give `zh-Hans`. Other languages give English.

```dart
final form = PesaCardFormController(locale: const Locale('fr', 'CA'));
PesaCardForm(controller: form)                                   // or: locale: on the widget
PesaPayButton(controller: form, amount: '25.00', currency: 'GBP', onPressed: pay)
```

- `fr-CA` uses the `fr` text. It changes only the Québec words, such as
  "Courriel".
- The pay button writes the amount for the language: `£25.00` in `en`
  and `zh-Hans`, `25,00 £` in `fr` and `fr-CA`. Pass `label` to set your
  own text.
- `PesaCheckout(locale: …)` sets the language of
  `PesaCheckoutException.message`. Without it, the client uses the
  session's `locale`, then the device locale. `code` does not change
  with the language. Switch on `code`. `detail` has the gateway's
  English text for your logs.
- `CardValidation` takes `strings:`, for instance
  `CardValidation.number(text, strings: PesaCheckoutStrings.fr)`.
- To use your own error screen in the payer's language, call
  `PesaCheckoutStrings.of(context).errorMessage(e.code)`.
- Optional: add `PesaCheckoutLocalizations.delegate` to
  `localizationsDelegates`. The widgets work without it.

## Field style

The fields are filled, 54 pt high, with the label as a placeholder and an
icon at the start. The focused field turns white with a ring. A field in
error turns red and shows its message on a line kept free under it, so the
fields below never move. The number field shows the brand mark from the
first digit.

Theme them with `PesaCardTheme`:

```dart
final cardTheme = PesaCardTheme(
  primaryColor: Colors.black,          // focus ring and pay button
  fillColor: const Color(0xFFF2F2F6),
  focusFillColor: Colors.white,
  borderColor: null,                   // no border at rest
  hintColor: const Color(0xFF9C9BA6),
  errorColor: const Color(0xFFD92D20),
  fieldIcon: (field) => switch (field) {
    PesaCardField.number => const Icon(Icons.credit_card_outlined),
    _ => null,                          // null: no icon
  },
);

PesaCardForm(controller: form, theme: cardTheme)
PesaPayButton(controller: form, amount: '25.00', currency: 'GBP', onPressed: pay, theme: cardTheme)
```

| Field | Default |
|---|---|
| `primaryColor` | The theme's `onSurface` |
| `borderRadius` | 12 |
| `fieldSpacing` | 10, the gap between Expiry and CVV |
| `fillColor`, `focusFillColor` | `#F2F2F6`, white |
| `borderColor` | None |
| `hintColor`, `errorColor` | `#9C9BA6`, `#D92D20` |
| `fieldIcon` | Material outlined icons. Icons take their colour from the field state. |
| `listRadius` | `borderRadius`. The corners of the saved-card list. |
| `saveCardSwitch` | An adaptive Material switch. |

The saved-card list takes `focusFillColor` as its surface and
`borderColor` for its outline and the hairlines between rows. Brand marks
sit on a small white chip so they read on a dark surface too.

## Error codes

`PesaCheckoutException.code` is one of:

| Code | Meaning |
|---|---|
| `invalid_request` | The checkout service refused the request. `field` names the bad field when known. |
| `not_found` | Unknown intent or wrong client secret. |
| `card_state` | The card attempt is in a state that does not allow this call. |
| `intent_closed` | The intent is settled, cancelled or expired. |
| `rate_limited` | Too many requests. Wait and retry. |
| `transport` | Network error. |
| `pin_mismatch` | The server key did not match a pin. The SDK sent no request. |
| `timeout` | No final state before the poll limit. |
| `challenge_unavailable` | The 3-D Secure page could not be shown (no navigator, or the presenter returned `false`). |
| `challenge_cancelled` | The customer closed the 3-D Secure page before it finished. |
| `wallet_cancelled` | The customer closed the Apple Pay or Google Pay sheet without paying. Nothing was sent. |
| `wallet_unavailable` | The checkout does not offer that wallet for this intent, the device cannot show it, or another wallet payment is still running. |

## Certificate pins

A pin is the base64 SHA-256 of the SubjectPublicKeyInfo of the
`checkout.pesa.co` certificate. Android's network security config uses
the same format. Get the current pin:

```
openssl s_client -connect checkout.pesa.co:443 -servername checkout.pesa.co </dev/null 2>/dev/null \
  | openssl x509 -pubkey -noout | openssl pkey -pubin -outform der \
  | openssl dgst -sha256 -binary | base64
```

Rules:

- Ship two pins: current and backup. Then a certificate rotation never
  locks the app out. Pesa publishes the pins with each release.
- An empty list turns pinning off. Use that only for development against
  a local checkout service.
- The SDK checks the pin on the TLS socket, after normal chain
  validation, before it sends any request byte.

## How the SDK keeps card data safe

- `PesaSecureScreen` hides the card screen in the app switcher on both
  platforms and, on Android, in screenshots and recordings (`FLAG_SECURE`).
  iOS has no supported way to block screenshots, so it does not try.
- The number field has no copy or cut menu and no selection handles. The
  security code is obscured and has no context menu. Suggestions and
  autocorrect are off.
- The fields sit in an autofill group that never asks the platform to
  save the card.
- The SDK logs nothing. `PesaCardFormController.clear()` overwrites and
  empties the fields. Call it after every attempt.
- The SDK posts the card once, over pinned TLS, to the checkout service
  only. It never caches the card. A saved card goes as its token, with
  the security code when one was typed.

## Fraud signals

- The SDK sends a device ID with each card payment. Pesa's fraud checks use
  it to count the cards tried from one device.
- The ID is a random UUID. The plugin makes it once and keeps it in the
  app's storage: `SharedPreferences` on Android, `UserDefaults` on iOS.
- The ID names this install of the app. It is not a hardware ID or the
  advertising ID. It is not used to track the customer across apps.
  Removing the app removes it.
- To send no device ID, set `PesaCheckout(pins: pins, fraudSignals: false)`.
  Pesa then has less data to stop card testing in your app.
- The plugin's iOS privacy manifest declares the `UserDefaults` reason
  `CA92.1` and the Device ID data type. Google Play: declare "Device or
  other IDs", collected for fraud prevention, in the Data safety form.
  Check both against the stores' current rules.

## For AI agents

Read [AGENTS.md](AGENTS.md). It has the integration steps in order and the
rules an agent must follow. A skill is in `skills/pesa-checkout-flutter/`.

## Security

Read [SECURITY.md](SECURITY.md). Report vulnerabilities to
security@pesa.co. Do not open a public issue.

## Releasing

1. Set the version in `pubspec.yaml`. Move the Unreleased notes in
   `CHANGELOG.md`.
2. Tag with an SSH key listed in `.github/allowed_signers`:
   `git tag -s vX.Y.Z -m "vX.Y.Z"`. Push the tag.
3. `release.yml` verifies the tag signature, runs the tests, publishes
   `pesa_checkout` to pub.dev through automated publishing (OIDC), and
   creates a GitHub release.

Repository setup: pub.dev automated publishing for `pesa_checkout` from
`pesapeer/pesa-flutter`, workflow `release.yml`, tag pattern
`v{{version}}`. No token secret. `.github/allowed_signers`.

## Develop

```
flutter analyze
make test          # generates the TLS test fixtures on first run, then runs flutter test
cd example && flutter run
```

`make test` needs `openssl`. The fixtures are a self-signed `localhost`
key and certificate in `test/fixtures/`. They are not committed.

The example app takes a checkout URL, an intent id and a client secret.
It runs the full flow. Use the Pesa sandbox test cards:
`4111 1111 1111 1111` (no 3-D Secure) and `4012 8888 8888 1881`
(3-D Secure), expiry 12/28.

## License

MIT. See [LICENSE](LICENSE).
