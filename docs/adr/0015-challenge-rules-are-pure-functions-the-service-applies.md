<a id="adr-0015"></a>

# ADR-0015: Challenge rules are pure functions that the service applies

Status: accepted

[ADR 0017](0017-a-store-answers-or-gives-no-answer.md) supersedes the recovery
handles below, the row read back by an issue, and the challenge inside
`passwordless.Issued`.

[ADR 0018](0018-a-row-computes-the-attempts-that-remain.md) splits `store.Row`
into the issued terms and the progress since.

## Decision

`correio/challenge` offers the passwordless challenge rules as pure
functions over a challenge value: `issue`, `verify`, and `revoke`. The
caller supplies the challenge identifier, subject, destination, answer,
command identifier, and time; the functions read no clock, generate
nothing, and touch no store. Generation is separate and explicitly impure
(`random_id`, `random_token`, `random_code`), so a caller can derive or
generate identifiers and answers.

There is one path through the rules. The store-backed `correio/passwordless`
service is a layer over `correio/challenge` and has no vocabulary of its own
for what the pure module names:

- A service is built from a store and a `challenge.Config`; configuration and
  its errors are `challenge.new`, `challenge.with_policy`, and
  `challenge.ConfigError`.
- `passwordless.issue` generates the identifier and answer with
  `challenge.random_id`, `challenge.random_token`, and `challenge.random_code`,
  reads the store's time, applies `challenge.issue`, and inserts the row
  `challenge.to_stored` gives. The row the store returns comes back through
  `challenge.from_stored`. It returns `passwordless.Issued`: the
  `challenge.Challenge`, its answer, and its issue time, the three things the
  application needs to deliver it.
- `passwordless.verify` and `passwordless.revoke` build their store commands
  from the configuration with the same functions `challenge.verify` and
  `challenge.revoke` use, and a confirmed consumption is a
  `challenge.Verified`. The store applies `store.verify_row` and
  `store.revoke_row` to its locked row, the transitions the pure functions
  apply to a value.

The service keeps only what the pure module cannot have: the store, the
answer generation method, infrastructure faults, unknown outcomes, and their
recovery handles. The pieces the service needs and the public surface does
not offer, the store commands for one configuration and evidence from a
store's receipt, are `@internal` functions of `correio/challenge`: hidden
from the documentation and not for applications. No internal module remains.

`challenge.Challenge` and `challenge.Verified` are opaque. A challenge
comes only from `issue` or from a checked stored form, and changes only
through `verify` and `revoke`. It wraps the store protocol's
`Row` rather than replacing it.

A challenge is kept as plain data, and that data is the store protocol's
`Row`: `challenge.to_stored` returns it, and `challenge.from_stored(config,
row)` is the checked way back. `from_stored` refuses a row bound to another
scope or purpose and any row the rules could not have produced, so a restored
challenge keeps every invariant an issued one has; the API documentation
lists the checks. The stored form contains the keyed verifier of the answer,
never the answer, so it is as sensitive as a store's rows.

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

- Adapters of the store port see no change. Users of `correio/passwordless`
  see no change in behaviour, stored rows, or the verifier domain; they build
  the service from a `challenge.Config` and read issued challenges and
  evidence through `correio/challenge`. `docs/MIGRATION.md` lists each
  renamed function and type.
- A store that returns a row `challenge.from_stored` refuses fails issuance
  as incompatible data.
- A caller-supplied identifier follows the bounds of a binding, so it need
  not have the service's generated form. A caller-supplied answer is checked
  only for its bounds; its randomness is the caller's responsibility.
- Any storage can keep a challenge through its own codec for `store.Row`,
  without a codec dependency in Correio. A change to `Row` changes the stored
  form of both adapters and pure callers.
- `from_stored` checks attempts against the policy range, not the current
  policy, so changing the policy does not strand outstanding challenges.
  It cannot check the subject or that the verifier belongs to the key; a
  verifier made with another key simply never verifies.
- A test drives the service and the pure functions with the same inputs and
  compares their answers.

## Alternatives considered

- Keeping a parallel `Challenge`, `Verified`, `ConfigError`, `new`, and
  `with_policy` in `correio/passwordless` over a hidden shared core. It kept
  the service's API unchanged but gave every concept two public names and two
  definitions that could drift. Rejected: the runtime is a layer over the
  pure functions.
- Making the store run `challenge.verify` itself. It would change the store
  port, which adapters released against earlier versions implement, for no
  change in behaviour: the port already applies the same transitions.
- Public constructors for store commands and for evidence from a receipt.
  They would let any caller mint `challenge.Verified` from a receipt it built,
  and widen the pure module for the service's sake alone.
