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
comes only from `issue` and changes only through `verify` and `revoke`; its
keyed verifier is never exposed. It wraps the store protocol's `Row` rather
than replacing it.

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

## Consequences

- Existing users of `correio/passwordless` and adapters of the store port
  see no change in API or behaviour.
- A caller-supplied identifier follows the binding bounds (nonempty, at most
  320 bytes, no null or line breaks), so it need not have the service's
  generated form. A caller-supplied answer is 1 through 128 bytes; its
  randomness is the caller's responsibility.
- The opaque challenge has no stable encoding. A runtime that persists Erlang
  terms can keep it as it is; storage that needs columns has no public way to
  rebuild one.
- A test drives the service and the pure functions with the same inputs and
  compares their answers.
