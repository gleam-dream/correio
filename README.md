# Correio

> **Version 0.5.0 is a breaking release.** Read the [migration guide](https://github.com/gleam-dream/correio/blob/main/docs/MIGRATION.md) before upgrading from 0.4.
>
> - `passwordless.verify` takes the browser's own value, and `recover_issue`, `recover_verify` and `recover_revoke` are removed.
> - An SMTP configuration carries its transport in its type.
> - A stored row holds the issued terms apart from the progress, and the length of an email code is a closed type.
> - `store.Store` has no `cleanup`. `correio_postgres.cleanup` removes the old rows in one call.
> - The earlier adapter releases require Correio below 0.5. The ones for Correio 0.5 are `correio_postmark-v0.3.1`, `correio_mailbox-v0.3.1`, and `correio_postgres-v0.3.0`. Their tags are created after this version is on Hex, because each adapter requires it. An application that installs one raises its `ref` to that tag in the same change.

[![CI](https://github.com/gleam-dream/correio/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/gleam-dream/correio/actions/workflows/ci.yml)
[![correio on Hex](https://img.shields.io/hexpm/v/correio?label=Hex%3A%20correio)](https://hex.pm/packages/correio)
[![Gleam](https://img.shields.io/badge/Gleam-FFAFF3?logo=gleam&logoColor=000000)](https://gleam.run/)

Correio provides transactional email and independent passwordless challenge verification for Gleam applications on Erlang. Applications own templates, accounts, permission decisions, browser policy, and sessions. Delivery and challenge verification remain separate; the application connects them explicitly. It requires Gleam 1.18 or later.

## When to use it

- Send transactional email through an injected sender, with SMTP or the optional Postmark adapter.
- Add magic-link or email-code verification to an existing application while keeping its account and session model.
- Test the application's real email flow without a provider, or inspect captured mail in a development-only inbox.

Correio does not provide an outbox, delivery scheduler, bounce processing, inbound mail, account management, or an authentication server.

## Capabilities

- Typed address and message values with text or HTML bodies, attachments, recipient roles, headers, and a separate delivery envelope.
- MIME rendering and message admission before sending.
- Bounded SMTP submission with STARTTLS or implicit TLS, and an optional Postmark adapter.
- A common `delivery.Sender` function and distinct `Accepted`, `NotSent`, `Rejected`, and `OutcomeUnknown` results.
- Bounded capture with checkpoints and timed matching helpers for testing application email flows.
- An optional read-only HTTP handler for inspecting a capture in a development environment.
- Magic-link and email-code challenges bound to an application subject, purpose, scope, and destination.
- Opaque verification evidence, and a right answer that still gets it in the same browser when the store's first reply was lost.
- The same challenge rules as pure functions, for a runtime that owns storage, the clock, and identifiers.
- In-memory challenge storage or an optional PostgreSQL adapter over a caller-owned pool.

## Install

Add Correio from Hex:

```sh
gleam add correio
```

Commit `gleam.toml` and `manifest.toml` so builds use the same resolved versions.
The optional [mailbox](adapters/correio_mailbox/README.md),
[PostgreSQL](adapters/correio_postgres/README.md), and
[Postmark](adapters/correio_postmark/README.md) adapters install from Git subdirectories.

## How it fits

`Message`, injected `delivery.Sender`, and `passwordless.Service(a)` over a `Store(a)` are the main contracts. Capture runs in an explicitly owned, bounded OTP process, and the in-memory store runs as a bounded child of the application's supervisor; PostgreSQL borrows the application's named pool. The application chooses when to send a challenge and what to do after verification.

```mermaid
flowchart LR
  app[Application]
  app -->|compose email| message[Validated message]
  message --> sender{delivery.Sender}
  sender --> smtp[SMTP]
  sender --> postmark[Postmark]
  sender --> capture[Capture for tests]
  app -->|issue and verify| auth[Passwordless service]
  auth --> store[Memory or PostgreSQL store]
  auth -->|challenge or verified evidence| app
```

`Message` construction does not send mail. A message carries its own identity and time, which the application supplies: `message.id` checks the left-hand side of the `Message-ID`, whose right-hand side is the From domain, and `at` becomes the `Date`. Rendering reads no clock and generates nothing, so the same message always renders to the same bytes. This excerpt makes a text and HTML alternative. The [complete example](apps/passwordless_demo/src/usage/compose_message.gleam) adds Cc/Bcc, an inline attachment, a custom header, and an envelope sender, with imports from `correio/address`, `correio/message`, `gleam/result` and `gleam/time/timestamp`.

The repository gate runs both example modules below.

<!-- prettier-ignore-start -->

<!-- snips: apps/passwordless_demo/src/usage/compose_message.gleam#compose-message -->
```gleam
// Parse addresses with ordinary `Result` handling. A display name is optional.
let assert Ok(from) =
  address.parse("hello@example.com")
  |> result.try(address.named(_, "Correio Store"))
let assert Ok(to) = address.parse("reader@example.com")
let assert Ok(copy) = address.parse("copy@example.com")
let assert Ok(audit) = address.parse("audit@example.com")
let assert Ok(support) = address.parse("support@example.com")
let assert Ok(bounce) = address.parse("bounces@example.com")

// The application names the message and fixes its time, usually from the
// record it is about. Keep both: a resend after an uncertain outcome is
// then the same message, with the same Message-ID and Date.
let assert Ok(id) = message.id("order-42")
let placed_at = timestamp.from_unix_seconds(1_767_323_045)

let assert Ok(mail) =
  message.new(
    from:,
    to:,
    subject: "Your order",
    body: message.Alternative(
      "Your order is ready.",
      "<p>Your order is ready.</p><img src=\"cid:logo\">",
    ),
    id:,
    at: placed_at,
  )
assert message.message_id(mail) == "<order-42@example.com>"
```

<!-- prettier-ignore-end -->

An injected sender keeps application code independent of its transport. The
[capture example](apps/passwordless_demo/src/usage/capture_flow.gleam) imports
`capture`, `delivery` and `testing` to inspect mail from the same application flow.

<!-- prettier-ignore-start -->

<!-- snips: apps/passwordless_demo/src/usage/capture_flow.gleam#capture-flow -->
```gleam
let assert Ok(recipient) = address.parse("reader@example.com")
let assert Ok(other) = address.parse("someone-else@example.com")

// Give each test its own capture so parallel tests cannot see each other.
let assert Ok(outbox) = capture.start(100)
let sender = capture.sender(outbox)

// Mail sent before the checkpoint can never satisfy the helper.
let assert delivery.Accepted(_) = welcome(sender, 7, other)
let assert Ok(checkpoint) = capture.checkpoint(outbox)

let assert delivery.Accepted(_) = welcome(sender, 42, recipient)
let assert Ok(mail) =
  testing.await(checkpoint, matching: testing.to(recipient), timeout_ms: 1000)
assert message.view(mail).subject == "Welcome"
assert message.view(mail).body
  == message.Text("Open https://app.example.test/start to begin.")

// Awaiting mail that never arrives is a bounded, typed failure.
assert testing.await(checkpoint, matching: testing.to(other), timeout_ms: 50)
  == Error(testing.TimedOut)
assert testing.await(checkpoint, matching: testing.to(other), timeout_ms: -1)
  == Error(testing.InvalidTimeout)

// Inspection never consumes: since() returns the post-checkpoint messages.
let assert Ok(after) = capture.since(checkpoint)
assert after != []
let assert Ok(Nil) = capture.stop(outbox)
```

<!-- prettier-ignore-end -->

The `welcome` function in the [runnable example](apps/passwordless_demo/src/usage/capture_flow.gleam) is application code that accepts a `delivery.Sender` and constructs its message.

## Passwordless verification

The application supplies a stable secret of 32–4096 cryptographically random bytes across restarts and a store for its native subject type. The service is a layer over `correio/challenge`: it is built from a `challenge.Config`, and its evidence is that module's value. `passwordless.issue` returns the challenge's identifier, answer, issue time, and expiry; it does not send email. The application delivers the answer, passes each submitted answer to `passwordless.verify` with the current trusted destination and the random value of the browser's sign-in cookie, applies its own account policy, and publishes its own session. See the [memory example](apps/passwordless_demo/src/usage/passwordless_memory.gleam) for issue, verify, refusal, revocation, and a verification without an answer, or the [PostgreSQL example](apps/passwordless_demo/src/usage/passwordless_postgres.gleam) for explicit migration and cleanup.

### Without a Correio store

When the application's runtime already owns storage, the clock, and identifiers, such as a durable workflow engine, `correio/challenge` applies the same rules as pure functions over a challenge value. The caller supplies the identifier, answer, and time, and keeps each returned challenge itself as plain data: `challenge.to_stored` gives a `store.Row` that any storage can encode, and `challenge.from_stored` reads it back, refusing a malformed value or one issued for another scope or purpose. The stored form holds the keyed verifier of the answer, never the answer; protect it like a challenge store's rows. A challenge is single use only if the caller serializes the operations on one challenge and stores the returned challenge atomically with acting on the verdict. The [pure example](apps/passwordless_demo/src/usage/passwordless_pure.gleam) also shows a retry, revocation, and refusals.

<!-- prettier-ignore-start -->

<!-- snips: apps/passwordless_demo/src/usage/passwordless_pure.gleam#passwordless-pure -->
```gleam
let assert Ok(config) = challenge.new("example-app", "login", demo_key)
let assert Ok(config) = challenge.with_policy(config, 60_000, 3, 3_600_000)

// The runtime names the challenge; the answer is generated here, but it may
// be derived as long as it carries enough randomness.
let code = challenge.random_code(challenge.EightDigits)
let assert Ok(issued) =
  challenge.issue(
    config,
    id: "workflow-17/login",
    subject: AccountId(42),
    destination: "alice@example.com",
    answer: code,
    now: 1_000_000,
  )
// Keep the plain stored form. It holds the keyed verifier of the answer,
// never the answer, but protect it like any challenge store's rows.
let state =
  dict.from_list([#(challenge.id(issued), challenge.to_stored(issued))])
// ...the application delivers `code` itself.

// Each attempt has its own command identifier. Store the returned challenge
// atomically with acting on the verdict: that is what makes the challenge
// single use.
let #(state, verdict) =
  attempt(state, config, "workflow-17/attempt-1", code, now: 1_030_000)
let assert Ok(evidence) = verdict
assert challenge.subject(evidence) == AccountId(42)
```

The step reads the stored form back, applies the rules, and stores the result:

<!-- snips: apps/passwordless_demo/src/usage/passwordless_pure.gleam#passwordless-pure-step -->
```gleam
/// One verification inside the runtime's serialized step: read the stored
/// challenge back, apply the rules, and keep the new stored form with the
/// verdict.
fn attempt(
  state: Dict(String, store.Row(AccountId)),
  config: challenge.Config,
  command: String,
  answer: String,
  now now: Int,
) -> #(
  Dict(String, store.Row(AccountId)),
  Result(challenge.Verified(AccountId), store.Refusal),
) {
  let assert Ok(stored) = dict.get(state, "workflow-17/login")
  // A stored value that is malformed, or was issued for another scope or
  // purpose, is refused rather than trusted.
  let assert Ok(current) = challenge.from_stored(config, stored)
  let #(next, verdict) =
    challenge.verify(
      config,
      current,
      command:,
      destination: "alice@example.com",
      answer:,
      now:,
    )
  #(dict.insert(state, challenge.id(next), challenge.to_stored(next)), verdict)
}
```

<!-- prettier-ignore-end -->

## Packages and examples

- [`correio_postmark`](adapters/correio_postmark) submits through Postmark. Its [usage test](adapters/correio_postmark/test/usage_test.gleam) uses a local scripted peer and dummy token.
- [`correio_postgres`](adapters/correio_postgres) provides durable challenge storage through a caller-owned named Pog pool.
- [`correio_mailbox`](adapters/correio_mailbox) reads captured messages; the application owns the HTTP server and access control.
- [`passwordless_demo`](apps/passwordless_demo) is a local browser example, not a production authentication application.
- [Runnable usage examples](apps/passwordless_demo/src/usage) cover delivery outcomes, capture, the development mailbox, and passwordless verification.

For Postmark, add token redaction before starting the caller-owned HTTP client. Recordings also retain message bodies and addresses unless you enable body redaction; see the [adapter README](adapters/correio_postmark/README.md) for details.

## Outcomes as done, failed or uncertain

A durable runtime, or any caller that records attempts at an outside effect, needs to know whether each send is done (performed, with a result), failed (certainly not performed, so trying again cannot duplicate the message) or uncertain (not known whether it was performed). Correio keeps its own `delivery.Outcome`; it maps to these three:

| Delivery outcome                             | Effect outcome | Why                                                                                   |
| -------------------------------------------- | -------------- | ------------------------------------------------------------------------------------- |
| `Accepted(receipt)`                          | done           | The provider accepted the submission; inbox delivery is unconfirmed.                  |
| `NotSent(failure)`                           | failed         | Submission did not occur.                                                             |
| `Rejected(Temporary)`, `Rejected(Permanent)` | failed         | The provider refused it; the rejection class says whether trying again is worthwhile. |
| `OutcomeUnknown`                             | uncertain      | Submission may have occurred; Correio never retries it.                               |

Correio takes no idempotency key. Neither SMTP nor the provider adapters offer deduplication to hand one to, and a `Message-ID` does not deduplicate a send, so a key would change nothing. The caller names each message, though, so a message sent again carries the same `Message-ID` and `Date`, and a bounce matches every copy. Sending a message at most once belongs to the caller's own record of the attempt: record the attempt's identity before sending, and treat `OutcomeUnknown` as uncertain instead of sending again. When a send may be repeated and must carry the same content, such as a code mailed to a person, derive that content from the caller's identity of the attempt with a secret key rather than generating it for each send.

## Important behavior

- `Accepted` means the provider accepted the submission; it does not confirm inbox delivery. Every receipt carries the message's own `Message-ID` header value (`receipt.message_id`), the identity the application gave it, for matching later bounces and replies; it does not deduplicate sends. `OutcomeUnknown` means submission may have occurred, so do not retry it automatically.
- Captured messages can contain login links, codes, addresses, and blind recipients. Mount the mailbox only in development and put it behind application access control.
- Memory storage is bounded, runs only as a child of the application's supervisor (`memory.supervised`), and is reached by the name it was registered under (`memory.store`). A restart empties it. A full memory store discards expired challenges to admit new ones and removes rows past retention on its own timer; rate-limit issuance in the application. The PostgreSQL adapter requires explicit migration and cleanup; the application owns the pool.
- A custom store must keep rules that the types cannot check. Run `correio/passwordless/store_contract` in its tests, against its real storage: it finds, for example, a wrong clock and parallel guesses over the limit.
- `verify` recognises a browser by the random value that the application keeps in its sign-in cookie. Make it before the first answer, for example with `challenge.random_token`, and keep it while the challenge lasts. Never use one value for several people, such as a constant: one link could then sign in twice, and the library cannot detect it.
- When `verify` returns `VerifyUnanswered`, the challenge may be consumed. The person types the answer again in the same browser and gets the evidence. The right answer from that browser returns the same evidence each time, so start one session for each `challenge.verification_id`, and record that identity until the challenge expires, also after the session ended. When a recorded identity comes back after its session ended, refuse it, and let the person request a new code. After an unanswered `issue` or `revoke`, call it again.

## Development

Run the repository gate with a local scripted SMTP/HTTP peer and disposable PostgreSQL:

```sh
nix develop -c scripts/check
```

The [design](docs/design/design-layer.pdf) defines contracts and ownership. [Benchmarks](docs/BENCHMARKS.md) are historical single-host observations without performance thresholds.

Code is licensed under [Apache 2.0](LICENSE).
