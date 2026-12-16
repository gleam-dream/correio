<a id="adr-0015"></a>

# ADR-0015: Challenge rules are pure functions that the service applies

Status: accepted

## Decision

`correio/challenge` offers the passwordless challenge rules as pure
functions over a challenge value: `issue`, `verify`, and `revoke`. The
caller supplies the challenge identifier, subject, destination, answer,
command identifier, and time; the functions read no clock, generate
nothing, and touch no store. Generation is separate and explicitly impure
(`random_id`, `random_token`, `random_code`), so a caller can derive or
generate identifiers and answers.

The store-backed `correio/passwordless` service is unchanged for its users
and applies the same rules. Input and policy bounds, the keyed verifier with
its stable domain, and the construction of store commands live once, in an
internal module; the state transitions stay in `store.verify_row` and
`store.revoke_row`, which adapters already apply and which the pure
functions call.

`challenge.Challenge` and `challenge.Verified` are opaque. A challenge
comes only from `issue` or from a checked stored form, and changes only
through `verify` and `revoke`. It wraps the store protocol's
`Row` rather than replacing it.

A challenge is kept as plain data, and that data is the store protocol's
`Row`: `challenge.to_stored` returns it, and `challenge.from_stored(config,
row)` is the checked way back. `from_stored` refuses a row issued for another
scope or purpose, a malformed identifier, destination, or verifier, expiry not
before retention or retention longer than 30 days, attempt accounting outside
the policy range or with malformed or repeated wrong commands, and a
consumption that is malformed, at or after expiry, or by a command recorded as
wrong. The stored form contains the keyed verifier of the answer, never the
answer, so it is as sensitive as a store's rows.

One successful verification holds only if the caller serializes the
operations on one challenge and stores the challenge each operation returns
atomically with acting on its result. The module documentation and the
design state this obligation.

## Rationale

- An application composing Correio inside a runtime that owns storage, the
  clock, and identifiers, such as a durable workflow engine, could not use
  the rules: the verifier, generation, and issuance were private or needed a
  store, and issuance read the store's clock and generated the identifier.
  It had to re-implement the keyed verifier, the constant-time check,
  lockout, and expiry.
- The transitions were already pure (`store.verify_row`); only their inputs
  were out of reach. Exposing them through an opaque value keeps the rules in
  one place instead of asking each caller to rebuild them.
- ADR-0001 rejects a generic compare-and-set store port because it would
  leave expiry sampling and attempt accounting to each caller. The store port
  is unchanged, and the pure functions do that accounting themselves; what
  moves to the caller is serialization and the atomic write, which its
  runtime already owns.
- `store.Row` stays a transparent type because adapters build it from stored
  columns. Making the opaque challenge and the row one type would break the
  PostgreSQL adapter or let any caller build a challenge with any verifier,
  so the challenge wraps the row instead.
- A runtime that owns storage keeps its state through codecs, JSON or
  columns, not Erlang terms, so an opaque challenge alone could not be kept.
  `Row` is already a plain record of exactly the fields the rules need, which
  adapters encode today, so it is the stored form; a second record would be a
  second representation of the same data. `from_stored` keeps the opaque
  challenge's guarantees at the point where data re-enters from storage.

## Consequences

- Existing users of `correio/passwordless` and adapters of the store port
  see no change in API or behaviour.
- A caller-supplied identifier follows the binding bounds (nonempty, at most
  320 bytes, no null or line breaks), so it need not have the service's
  generated form. A caller-supplied answer is 1 through 128 bytes; its
  randomness is the caller's responsibility.
- Any storage can keep a challenge through its own codec for `store.Row`,
  without a codec dependency in Correio. A change to `Row` changes the stored
  form of both adapters and pure callers.
- `from_stored` checks attempts against the policy range, not the current
  policy, so changing the policy does not strand outstanding challenges.
  It cannot check the subject or that the verifier belongs to the key; a
  verifier made with another key simply never verifies.
- A test drives the service and the pure functions with the same inputs and
  compares their answers.
