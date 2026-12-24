<a id="adr-0016"></a>

# ADR-0016: A message takes its identity and time from the caller

Status: accepted

[ADR 0017](0017-a-store-answers-or-gives-no-answer.md) supersedes issue
recovery, so an issue time belongs to one issue.

## Decision

`message.new` requires the message's identity and time:
`message.new(from:, to:, subject:, body:, id:, at:)`, where `id` is a
`message.MessageId` and `at` a `gleam/time/timestamp.Timestamp`. A message
without them cannot be built.

- `message.id(local)` is the checked constructor of a `MessageId`. It accepts
  RFC 5322 `id-left` as dot-atom text: atoms of letters, digits, and
  ``!#$%&'*+-/=?^_`{|}~``, joined by single dots, 1 through 512 bytes. Anything
  else is `InvalidMessageId`. The right-hand side of the `Message-ID` is the
  From address's domain, so the header is `<local@from-domain>`.
- `at` becomes the `Date`, to the second, in UTC. A time outside the years
  1900 through 9999 is `InvalidDate` at construction.
- `message-id` and `date` stay reserved: `message.header` cannot set them.
- Rendering is a pure function of the message. The renderer reads no clock and
  generates nothing. Each multipart boundary is a digest of the subtype and the
  parts it separates.
- `delivery.Receipt.message_id` is a `String`, the message's own `Message-ID`.
  No adapter invents one. The Postmark adapter passes it in the request's
  `Headers`, which Postmark keeps.
- An issued challenge (`passwordless.Issued`, field `issued_at`) carries the
  store time at which it was issued, kept across issue recovery, so the challenge mail can
  take the challenge identifier as its identity and the issue time as its
  date.

## Rationale

- A library takes identifiers and the clock from its caller and invents
  neither. The renderer generated a random `Message-ID` and read the system
  clock for `Date`, so two sends of the same message after an `OutcomeUnknown`
  carried different identities, and a bounce matched only one copy.
- The caller already names what the message is about, such as an order, a
  challenge, or a workflow step, so it can name the message after it without
  new randomness. A durable runtime that replays a step then sends the same
  message.
- A checked type makes an invalid `Message-ID` unrepresentable. Taking only the
  left-hand side keeps the common case short and keeps the right-hand side on
  a domain that belongs to the sender, as RFC 5322 section 3.6.4 recommends and
  as the renderer already did.
- A random boundary was the last nondeterminism in rendering. A digest of the
  parts is stable for the same message, and content cannot contain the
  delimiter without containing its own digest.
- With every transport carrying the caller's identifier, an optional receipt
  field only describes a state no adapter may produce.

## Consequences

- Every caller of `message.new` passes an identifier and a time. Two different
  messages from one sender need two identifiers; reusing one is the caller's
  mistake and makes bounces ambiguous.
- `message.View` gains `message_id` and `at`; `MessageError` gains
  `InvalidMessageId` and `InvalidDate`. Code that builds a `delivery.Receipt`
  passes a `String` message identifier.
- Sub-second precision of `at` is not rendered.
- Postmark writes its own `Date`; the request does not carry `at`.
- The core package depends on `gleam_time`.
- The adapters that use the message API build against the repository's core
  by path until the core is released.
