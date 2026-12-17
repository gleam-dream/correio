# Migrating from Correio 0.3 to 0.4

Correio 0.4 is a breaking release of the core package. A message carries its own identity and time, which the application supplies, and rendering became a pure function of the message. Every application that builds a message changes. The passwordless service became a layer over the new pure `correio/challenge` module, so every application that uses it changes too.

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

# Migrating from Correio 0.2 to 0.3

Correio 0.3.0 is a breaking release of the core package. It changes SMTP configuration, the generated `Message-ID`, and what a wrong answer to a settled challenge returns. Upgrading from 0.1? Apply the [0.1 to 0.2 guide](#migrating-from-correio-01-to-02) below first, then this one.

An application that installs an adapter reads section 4 before it raises the range: the adapters at 0.2.0 do not resolve with Correio 0.3, and each one moves to 0.2.1 with it.

## 1. SMTP requires a client name

Affects every application that uses `correio/smtp`.

**What changed.** `smtp.starttls`, `smtp.implicit_tls`, and `smtp.local_test` take a third argument, the client name sent in the EHLO greeting. There is no default. Before, every exchange greeted as `localhost`. A name that is not a domain or a bracketed address literal returns `Error(smtp.InvalidClientName)` when the configuration is built.

**Why.** RFC 5321 section 4.1.1.1 asks for the client's fully qualified domain name, or an address literal when it has none. Receiving servers judge a sender by this greeting. See [ADR 0014](https://github.com/gleam-dream/correio/blob/main/docs/adr/0014-smtp-configuration-names-its-client.md).

**Before.**

```gleam
let assert Ok(transport) = smtp.starttls("smtp.example.com", 587)
```

**After.**

```gleam
let assert Ok(transport) =
  smtp.starttls("smtp.example.com", 587, "app.example.com")
```

- Pass the public domain name of the host that sends, usually the one its outbound address resolves back to. A host without one passes an address literal such as `"[192.0.2.1]"` or `"[IPv6:2001:db8::1]"`. A bare `"192.0.2.1"` is refused.
- Tests against a local SMTP peer can pass `"localhost"`.
- Code that matches every `smtp.ConfigError` adds `InvalidClientName`.

## 2. The generated Message-ID names the sender's domain

Affects code that parses the `Message-ID` of a sent message or matches its right-hand side, and tests that assert it.

**What changed.** The `Message-ID` that the renderer writes ends in the From address's domain instead of `correio.invalid`. The left-hand side stays random. The value in `delivery.Receipt.message_id` and `mime.Rendered.message_id` changes with the header, because it is the same string.

**Why.** RFC 5322 section 3.6.4 recommends a right-hand side that names a domain belonging to the generator. `correio.invalid` belongs to no sender.

**Before.** A message from `login@example.com` carried an identifier of this shape:

```text
<random@correio.invalid>
```

**After.**

```text
<random@example.com>
```

**What to do.** Match the sender's domain where you matched the `@correio.invalid` suffix. Code that stores the identifier and compares it whole needs no change.

## 3. A wrong answer never reveals a challenge's state

Affects applications that use `passwordless.verify` and show a different page for a used, revoked, or expired challenge.

**What changed.** Verification checks the answer before it looks at the challenge. A wrong answer to a challenge that is consumed, revoked, expired, or past retention returns `Refused(WrongAnswer)` and changes nothing. Before, it returned `Consumed`, `Revoked`, or `Expired`, and a wrong answer that retried the consuming command returned `BindingMismatch`. The right answer still gets the real refusal, and a retry of the consuming command still gets its receipt until retention ends; after that it gets `Expired`. One exception keeps a recorded outcome stable: a command whose wrong answer was recorded while the challenge was live returns `WrongAnswer` again when it is retried, even with the right answer. These answers hold while the store keeps the row: once retention ends a store may remove it, as the memory store's cleanup does, and every verification of it then returns `Missing`.

**Why.** A challenge identifier is not a secret. Anyone holding one could learn whether, and so roughly when, someone signed in with it. See [ADR 0013](https://github.com/gleam-dream/correio/blob/main/docs/adr/0013-verification-proves-the-secret-before-disclosing-state.md).

**What to do.** Keep the "link already used" and "link expired" pages for `Consumed` and `Expired`; only a caller with the right answer reaches them now. Expect `WrongAnswer` in tests that verify a settled challenge with a wrong answer. A custom store that calls `store.verify_row` needs no change. A custom store that decides verification itself must follow the same rule, or it keeps disclosing state after the upgrade: compare the verifier in constant time before examining the row, and answer a wrong verifier on a row that can no longer be spent as `WrongAnswer` without recording anything.

## 4. The dependency range and the adapters

Affects every application.

**What changed.** The core package is 0.3.0, so a range of `>= 0.2.0 and < 0.3.0` no longer selects it.

**Before.**

```toml
correio = ">= 0.2.0 and < 0.3.0"
```

**After.**

```toml
correio = ">= 0.3.0 and < 0.4.0"
```

Change the range in your `gleam.toml`, run `gleam deps update correio`, and commit `manifest.toml`.

`correio_postgres`, `correio_postmark`, and `correio_mailbox` at 0.2.0 require `correio >= 0.2.0 and < 0.3.0`. An application that installs one of them cannot resolve Correio 0.3 beside it. Version 0.2.1 of each adapter requires `correio >= 0.2.0 and < 0.4.0` and has no other change to its dependencies. Raise the adapter's `ref` to its 0.2.1 tag in the same change:

```toml
correio_postmark = { git = "https://github.com/gleam-dream/correio.git", ref = "correio_postmark-v0.2.1", path = "adapters/correio_postmark" }
```

Name each installed adapter in the update command, as in `gleam deps update correio correio_postmark`.

`correio_postmark` 0.2.1 also changes one outcome. HTTP 503 with `ErrorCode` 100, Postmark's documented reply while its API is offline for maintenance, returns `Rejected(Temporary)` instead of `OutcomeUnknown`. Any other 503 stays `OutcomeUnknown`, because it may come from an intermediary after Postmark accepted the message. Nothing was accepted in the maintenance case, so retrying it under your usual `Rejected(Temporary)` policy sends no duplicate.

## Checklist for 0.3

- [ ] Pass a client name to every SMTP constructor (section 1).
- [ ] Match the sender's domain wherever code or a test matched `@correio.invalid` (section 2).
- [ ] Expect `WrongAnswer` for a wrong answer to a settled challenge (section 3).
- [ ] Raise `correio` to `>= 0.3.0 and < 0.4.0`, and raise every adapter you install to its 0.2.1 tag in the same change (section 4).

# Migrating from Correio 0.1 to 0.2

Correio 0.2.0 is a breaking release. The adapters `correio_postgres`, `correio_postmark`, and `correio_mailbox` at 0.2.0 build on this core version, so their migration is part of this guide.

This guide lists the changes in the order of how many applications they affect. If you only use `smtp`, `capture`, and `passwordless` with the PostgreSQL store, read sections 2, 3, and 5.

## 1. The memory store runs only under your supervisor

Affects every application that uses `correio/passwordless/memory`.

**What changed.** `memory.start`, `memory.start_with_clock`, `memory.start_with_cleanup_interval`, `memory.stop`, `memory.Runtime`, and `memory.StartError` are removed. The store is now a child of your supervisor, registered under a `process.Name` that you create once.

**Why.** A store started by an ordinary process stopped with that process, and a store that failed left every caller holding a handle to a dead process. A name lets one store port survive restarts.

**Before.**

```gleam
let assert Ok(runtime) = memory.start(1000)
let assert Ok(auth) =
  passwordless.new(memory.store(runtime), "my-app", "login", key)
// ...
let assert Ok(Nil) = memory.stop(runtime)
```

**After.**

```gleam
import gleam/erlang/process
import gleam/otp/static_supervisor as supervisor

let challenges = process.new_name("my_app_challenges")
let assert Ok(config) = memory.new(challenges, 1000)
let assert Ok(_) =
  supervisor.new(supervisor.OneForOne)
  |> supervisor.add(memory.supervised(config))
  |> supervisor.start
let assert Ok(auth) =
  passwordless.new(memory.store(challenges), "my-app", "login", key)
```

Steps:

1. Create the name once at application start, never from request input. Pass it to both `memory.supervised` and `memory.store`.
2. Replace `memory.start(capacity)` with `memory.new(name, capacity)`. It returns `Error(InvalidCapacity)` for a capacity outside 1 to 1,000,000, before any process starts. Chain `memory.with_clock(config, clock)` or `memory.with_cleanup_interval(config, milliseconds)` where you used the old variants.
3. Add `memory.supervised(config)` to the supervisor you already run, or start a small one as above.
4. Build the store with `memory.store(name)`. It takes the name, not a runtime value.
5. Delete the `memory.stop` call and the field that held the runtime. Stop the store by stopping its supervisor.

The core package now depends on `gleam_otp` and `gleam_erlang` (each `>= 1.0.0 and < 2.0.0`). Run `gleam deps update correio` after raising the Correio version, naming each installed adapter as well (section 2).

Behavior to know:

- A store that fails restarts empty under the same name, and every store port built with `memory.store` reaches the replacement. A command sent while no process holds the name returns `Unavailable`. A command in progress when the store fails returns `Unknown`.
- A full store now admits a new challenge by discarding a row past retention or, failing that, the longest-expired challenge that was never consumed. Before, a store full of expired challenges could refuse issuance indefinitely. A consumption receipt keeps its slot for its whole retention, so rate-limit issuance in your application.
- The store removes rows past retention on its own timer, once a minute by default.
- The store's time never goes below the latest value it has sampled, including with an injected `with_clock` function. A clock that moves backward can no longer revive a challenge the store discarded.

## 2. Adapter dependency ranges

Affects every application that installs an adapter.

**What changed.** The adapters build on Correio 0.2. A dependency range of `>= 0.1.0 and < 0.2.0` no longer resolves with the new adapters.

**Before.**

```toml
correio = ">= 0.1.0 and < 0.2.0"
```

**After.**

```toml
correio = ">= 0.2.0 and < 0.3.0"
```

Change the range in your `gleam.toml`, then run `gleam deps update correio correio_postmark` (a project that installs the Postmark adapter) and commit `manifest.toml`. Add each adapter your project installs to that command instead, using the dependency name from its install line: a locked adapter at its 0.1 revision requires Correio 0.1 and blocks the update unless it is unlocked too. Adapters install from Git subdirectories until they are on Hex; the install lines in each adapter README show the current form.

`correio_postmark` 0.2.0 requires HTTP Gun 0.4. Version 0.1 required `http_gun >= 0.1.0 and < 0.2.0`, so it could not resolve in an application that uses any other gleam-dream library on HTTP Gun 0.4. Its configuration takes an `http_gun.Client` and an `http_gun/redaction.Redaction`, so the application's own HTTP Gun client moves to 0.4 with it:

```toml
http_gun = ">= 0.4.0 and < 0.5.0"
correio_postmark = { git = "https://github.com/gleam-dream/correio.git", ref = "correio_postmark-v0.2.0", path = "adapters/correio_postmark" }
```

Run `gleam deps update http_gun correio_postmark`, then follow the [HTTP Gun migration guide](https://github.com/gleam-dream/http_gun/blob/main/docs/MIGRATION.md) for the code that starts and configures the client. The adapter's own calls keep their behavior: `postmark.deadline` still bounds each submission, a submission that passes that deadline after its request may have been written returns `OutcomeUnknown`, and every status keeps its mapping.

## 3. Receipts carry the Message-ID

Affects code that matches or builds a `delivery.Receipt`, such as test fakes and custom senders.

**What changed.** `delivery.Receipt` has a new first field, `message_id: Option(String)`.

**Why.** The renderer writes a random `Message-ID` into every message and used to discard it. A bounce or reply carries that identifier, so an application can now match it to the send.

**Before.**

```gleam
delivery.Accepted(delivery.Receipt(Some("provider-id"), recipients))
```

**After.**

```gleam
delivery.Accepted(delivery.Receipt(
  message_id: None,
  provider_id: Some("provider-id"),
  recipients: recipients,
))
```

- Code that only reads `receipt.provider_id` or `receipt.recipients` needs no change.
- Code that builds or matches a receipt by position adds the first field. Use labels, as above.
- SMTP and capture receipts set `message_id` to the header value written into the message, angle brackets included. A Postmark receipt has `message_id: None`, because Postmark writes its own header. Its identifier stays in `provider_id`.
- The `Message-ID` identifies a send for matching. It does not deduplicate.

## 4. Postmark: a refused token is an authentication failure

Affects applications that use `correio_postmark` and branch on `Rejected(Permanent)`.

**What changed.** HTTP 401 and 403 from Postmark return `NotSent(AuthenticationFailed)` instead of `Rejected(Permanent)`, whatever the size of the response body. Every other status keeps its mapping.

**Why.** Postmark refuses a missing or wrong server token before it processes the message, so nothing was submitted and no recipient was judged. A rotated token looked like an undeliverable address.

**Before.**

```gleam
case send(message) {
  delivery.Rejected(delivery.Permanent) -> suppress_recipients(message)
  // ...
}
```

**After.** Handle the credential failure as a configuration fault. `Rejected(Permanent)` carries no detail on which recipient was refused, so do not suppress recipients on every `Rejected(Permanent)`. Record the outcome and decide by your own policy.

```gleam
case send(message) {
  delivery.NotSent(delivery.AuthenticationFailed) -> alert_operator()
  delivery.Rejected(delivery.Permanent) -> record_permanent_rejection(message)
  // ...
}
```

Correct the token before retrying, as with any `NotSent` outcome.

## 5. PostgreSQL: definite failures are faults

Affects applications that use `correio_postgres`.

**What changed.** The store used to return `Unknown` (with a recovery handle) for failures that stored nothing. It now reports them as definite faults:

| Situation                                                                                                                                                  | Before        | After              |
| ---------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------- | ------------------ |
| Pool has no available connection                                                                                                                           | `Unknown`     | `Unavailable`      |
| Server refused a statement inside a transaction and rolled back: data, constraint, or schema error (SQLSTATE class 22, 23, or 42, such as a missing table) | `Unknown`     | `IncompatibleData` |
| Same, for lock, resource, and cancellation errors                                                                                                          | `Unknown`     | `Unavailable`      |
| Missing table on `verify` and `revoke`                                                                                                                     | `Unavailable` | `IncompatibleData` |

**Why.** `Unknown` tells the application that a mutation may have been stored and that it must keep a handle and recover. For these failures the answer is that nothing happened.

**Steps.**

1. Do not expect a recovery handle for these failures. `IssueFailed`, `VerifyFailed`, and `RevokeFailed` carry the fault, and a retry is a new operation.
2. Treat `IncompatibleData` as a deployment fault: run `migrate`, or fix the schema or stored data.
3. Keep your handling of `IssueUnknown`, `VerifyUnknown`, and `RevokeUnknown`. They remain for a failed begin, commit, or rollback, a lost reply to `cleanup` or `migrate`, and a driver exception.

## 6. Recovery handles are bound to a store incarnation

Affects applications that keep an `IssueUnknown` handle across a memory store restart.

**What changed.** Each memory store process starts with a new unguessable incarnation, and every issue command carries the incarnation it was stamped with. A recovery handle from before a restart now ends in `IssueFailed(IssueExpired)`. Verify and revoke handles find no row and are refused as `Missing`.

**Why.** A restarted store lost every row, including consumption receipts. Recovering an old issue handle would have inserted the challenge as active again, and the same link could sign a user in twice.

**What to do.** Treat `IssueExpired` from `recover_issue` as the end of that operation and issue a new challenge if the user still needs one. The PostgreSQL store keeps its rows across restarts and has one incarnation, so its handles remain recoverable.

## 7. Rendering and text encoding

Affects code that calls `correio/mime` directly, and anything that compares raw message bytes.

**What changed.**

- `mime.render` and `mime.render_with_limits` return `Result(mime.Rendered, MessageError)` instead of `Result(BitArray, MessageError)`.
- Printable ASCII subjects, display names, and text bodies are emitted readable instead of base64. A text part uses `7bit` when its lines are printable ASCII within 998 bytes, quoted-printable or base64 otherwise. Non-ASCII content and attachments keep their previous encoding.
- Text line breaks are emitted as CRLF. A body written with LF decodes with CRLF. Attachment bytes are never altered.

**Why.** A plain sign-in mail went out with a base64 subject, From name, and body, a pattern that content filters score. Raw messages were also unreadable in logs.

**Before.**

```gleam
let assert Ok(bytes) = mime.render(message)
```

**After.**

```gleam
let assert Ok(rendered) = mime.render(message)
let bytes = rendered.bytes
let message_id = rendered.message_id
```

Applications that only send through `smtp`, `capture`, or an adapter need no change. Update tests that assert the exact bytes or the base64 form of an ASCII message.

## 8. Custom store authors

Affects code that implements `correio/passwordless/store.Store`. Applications that only use `passwordless` are unaffected.

**What changed.**

- `Store.now` returns `store.Instant(milliseconds: Int, incarnation: String)` instead of an `Int`.
- `store.Issue` has a new last field, `incarnation: String`.

**What to do.**

1. Return the store's incarnation together with its time from `now`.
2. Refuse an `Issue` whose incarnation differs from the store's current one, with `IssueExpired`.
3. A store whose rows survive restarts uses one constant incarnation. A store that loses rows on restart creates a new unguessable incarnation each time it starts.

The reasons are in [ADR 0012](https://github.com/gleam-dream/correio/blob/main/docs/adr/0012-memory-store-runs-under-the-application-supervisor.md).

## Checklist for 0.2

- [ ] Raise `correio` to `>= 0.2.0 and < 0.3.0`, and run `gleam deps update correio` with the names of your installed adapters.
- [ ] Move the memory store under your supervisor (section 1).
- [ ] With `correio_postmark` 0.2, raise `http_gun` to `>= 0.4.0 and < 0.5.0` (section 2).
- [ ] Add `message_id:` to every `delivery.Receipt` you build or match (section 3).
- [ ] Handle `NotSent(AuthenticationFailed)` from Postmark (section 4).
- [ ] Stop expecting recovery handles for definite PostgreSQL failures (section 5).
- [ ] Treat `IssueExpired` from `recover_issue` as final (section 6).
- [ ] Update `mime.render` callers and byte-exact test assertions (section 7).
