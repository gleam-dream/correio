# Migrating from Correio 0.3 to 0.4

Correio 0.4 is a breaking release of the core package. A message carries its own identity and time, which the application supplies, and rendering became a pure function of the message. Every application that builds a message changes. The passwordless service became a layer over the new pure `correio/challenge` module, so every application that uses it changes too.

Upgrading from 0.1 or 0.2? Follow the [guides kept at the v0.4.0 tag](https://github.com/gleam-dream/correio/blob/v0.4.0/docs/MIGRATION.md) first, then this one.

## 1. A message takes its identity and time

Affects every application that calls `message.new`.

**What changed.** `message.new` takes two more arguments: `id`, a `message.MessageId`, and `at`, a `gleam/time/timestamp.Timestamp`. `message.id(local)` builds the identifier from the left-hand side of the `Message-ID`; the right-hand side is the From address's domain, as before. The renderer no longer generates a `Message-ID`, reads the clock for `Date`, or picks random multipart boundaries, so the same message always renders to the same bytes.

**Why.** Correio took the message's identity and time from nowhere: two sends of the same message after an `OutcomeUnknown` carried different `Message-ID`s, and a bounce matched only one copy. See [ADR 0016](https://github.com/gleam-dream/correio/blob/main/docs/adr/0016-a-message-takes-its-identity-and-time-from-the-caller.md).

**Before.**

```gleam
let assert Ok(mail) =
  message.new(from, to, "Your order", message.Text("Your order is ready."))
```

**After.**

```gleam
import gleam/time/timestamp

let assert Ok(id) = message.id("order-42")
let assert Ok(mail) =
  message.new(
    from:,
    to:,
    subject: "Your order",
    body: message.Text("Your order is ready."),
    id:,
    at: order.placed_at,
  )
// message.message_id(mail) == "<order-42@example.com>"
```

Steps:

1. Add `gleam_time` to your dependencies if you do not have it: `gleam add gleam_time`.
2. Name each message after what it is about, such as the record, the challenge, or the workflow step that sends it. Use the same identifier and time when you send that message again. Two different messages from one sender need two identifiers.
3. Pass a time you keep with that record, or `timestamp.system_time()` where a resend is never built again. The `Date` keeps whole seconds in UTC.
4. `message.id` accepts RFC 5322 dot-atom text of 1 through 512 bytes: letters, digits, ``!#$%&'*+-/=?^_`{|}~`` and single dots between them. Anything else, including `@`, spaces, and angle brackets, returns `Error(message.InvalidMessageId)`. A random identifier such as `challenge.random_id()` qualifies.
5. A time outside the years 1900 through 9999 returns `Error(message.InvalidDate)`.
6. Code that matches every `message.MessageError` adds `InvalidMessageId` and `InvalidDate`. Code that builds or matches `message.View` adds its new first fields, `message_id` and `at`.

Code that asserted a `Message-ID` changes between two renders, or compared raw bytes after removing the `Date`, `Message-ID`, and boundaries, can now compare the bytes whole.

## 2. Every receipt echoes the message's Message-ID

Affects code that reads `receipt.message_id` or builds a `delivery.Receipt`, such as test fakes and custom senders, and applications that use `correio_postmark`.

**What changed.** `delivery.Receipt.message_id` is a `String`, no longer an `Option(String)`. It is the message's own `Message-ID`, angle brackets included, from every transport. The Postmark adapter now passes the message's `Message-ID` to Postmark, which keeps it, so its receipts carry it too instead of `None`. Postmark's own identifier stays in `provider_id`, and Postmark still writes the `Date`.

**Before.**

```gleam
let assert option.Some(id) = receipt.message_id
delivery.Accepted(delivery.Receipt(
  message_id: None,
  provider_id: Some("provider-id"),
  recipients: recipients,
))
```

**After.**

```gleam
let id = receipt.message_id
delivery.Accepted(delivery.Receipt(
  message_id: message.message_id(mail),
  provider_id: Some("provider-id"),
  recipients: recipients,
))
```

A custom sender passes `message.message_id(mail)` and never invents an identifier.

## 3. The passwordless service is a layer over `correio/challenge`

Affects every application that uses `correio/passwordless`.

**What changed.** `correio/challenge`, new in 0.4, holds the challenge rules as pure functions. The store-backed service is now a layer over it and keeps no second name for what it defines: configuration, the challenge, the evidence, and their errors come from `correio/challenge`. Behaviour, stored rows, and the keyed verifier are unchanged, so challenges issued before the upgrade still verify.

| 0.3                                                                                              | 0.4                                                                                              |
| ------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------ |
| `passwordless.new(store, scope, purpose, key)` returning a `Result`                              | `challenge.new(scope, purpose, key)`, then `passwordless.new(store, config)`                     |
| `passwordless.with_policy(service, ttl, attempts, retention)`                                    | `challenge.with_policy(config, ttl, attempts, retention)` before `passwordless.new`              |
| `passwordless.ConfigError` and its variants                                                      | `challenge.ConfigError`, with the same variants                                                  |
| `passwordless.Challenge(a)`, returned by `issue` and `recover_issue`                             | `passwordless.Issued(a)`: fields `challenge` (a `challenge.Challenge(a)`), `answer`, `issued_at` |
| `passwordless.challenge_id(c)`                                                                   | `challenge.id(issued.challenge)`                                                                 |
| `passwordless.challenge_expires_at(c)`                                                           | `challenge.expires_at(issued.challenge)`                                                         |
| `passwordless.challenge_answer(c)`                                                               | `issued.answer`                                                                                  |
| `passwordless.Verified(a)`, returned by `verify` and `recover_verify`                            | `challenge.Verified(a)`                                                                          |
| `passwordless.subject`, `destination`, `scope`, `purpose`, `authenticated_at`, `verification_id` | the functions of the same name in `correio/challenge`                                            |
| `InvalidIssue(InvalidCodeLength)` for a code length outside 6 through 10                         | `InvalidMethod(challenge.InvalidCodeLength)`                                                     |
| `InvalidIssue(InvalidBinding)` for a malformed destination                                       | `InvalidIssue(challenge.InvalidDestination)`                                                     |

An invalid destination is now refused after the store's clock is read, not before; nothing is written either way.

**Why.** Two public vocabularies for one set of rules could drift and made every concept two types. See [ADR 0015](https://github.com/gleam-dream/correio/blob/main/docs/adr/0015-challenge-rules-are-pure-functions-the-service-applies.md).

**Before.**

```gleam
let assert Ok(auth) =
  passwordless.new(memory.store(challenges), "my-app", "login", key)
let assert Ok(auth) = passwordless.with_policy(auth, 60_000, 3, 3_600_000)
let assert Ok(challenge) =
  passwordless.issue(auth, account, email, passwordless.MagicLink)
let id = passwordless.challenge_id(challenge)
let answer = passwordless.challenge_answer(challenge)
let assert Ok(evidence) = passwordless.verify(auth, id, email, answer)
let account = passwordless.subject(evidence)
```

**After.**

```gleam
import correio/challenge

let assert Ok(config) = challenge.new("my-app", "login", key)
let assert Ok(config) = challenge.with_policy(config, 60_000, 3, 3_600_000)
let auth = passwordless.new(memory.store(challenges), config)
let assert Ok(issued) =
  passwordless.issue(auth, account, email, passwordless.MagicLink)
let id = challenge.id(issued.challenge)
let assert Ok(evidence) = passwordless.verify(auth, id, email, issued.answer)
let account = challenge.subject(evidence)
```

`issued.issued_at` is the store time, in Unix milliseconds, at which the challenge was issued; a recovered issue keeps the original time. Use it with the challenge identifier to name and date the mail that delivers the challenge, so a mail resent for the same challenge is the same message:

```gleam
let assert Ok(id) = message.id(challenge.id(issued.challenge))
let at =
  timestamp.from_unix_seconds_and_nanoseconds(0, issued.issued_at * 1_000_000)
```

## 4. The adapters

Every adapter at 0.2.1 requires `correio >= 0.2.0 and < 0.4.0`, so an application that installs one cannot resolve Correio 0.4 beside it. Raise each installed adapter's `ref` to its release for Correio 0.4 in the same change as the `correio` range:

| Adapter            | Release for Correio 0.4 | Requires                                                        |
| ------------------ | ----------------------- | --------------------------------------------------------------- |
| `correio_postmark` | 0.3.0                   | `correio >= 0.4.0 and < 0.5.0`, `http_gun >= 0.4.0 and < 0.6.0` |
| `correio_mailbox`  | 0.3.0                   | `correio >= 0.4.0 and < 0.5.0`                                  |
| `correio_postgres` | 0.2.2                   | `correio >= 0.2.0 and < 0.5.0`                                  |

```toml
correio_postmark = { git = "https://github.com/gleam-dream/correio.git", ref = "correio_postmark-v0.3.0", path = "adapters/correio_postmark" }
```

Name each installed adapter in the update command, as in `gleam deps update correio correio_postgres`.

- `correio_postmark` and `correio_mailbox` build against Correio 0.4 and move with it. `correio_postmark` 0.3.0 passes the message's `Message-ID` to Postmark, and its receipts echo it (section 2). It also admits HTTP Gun 0.5, whose only breaking change is in `http_gun/testing`.
- `correio_postgres` uses only the store protocol, which did not change. Version 0.2.2 changes only its range, to `correio >= 0.2.0 and < 0.5.0`; the schema, stored rows, and its own API are the same, so a database migrated by 0.2.1 needs no migration.

## Checklist for 0.4

- [ ] Pass `id:` and `at:` to every `message.new`, and keep them with what the message is about (section 1).
- [ ] Read `receipt.message_id` as a `String`, and build receipts with the message's own identifier (section 2).
- [ ] Build the passwordless service from a `challenge.Config`, and read issued challenges and evidence through `correio/challenge` (section 3).
- [ ] Name and date challenge mail with `challenge.id(issued.challenge)` and `issued.issued_at` (section 3).
- [ ] Raise `correio` to `>= 0.4.0 and < 0.5.0`, and raise every adapter you install to its tag from section 4 in the same change (section 4).
