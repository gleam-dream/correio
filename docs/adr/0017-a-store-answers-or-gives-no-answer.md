<a id="adr-0017"></a>

# ADR-0017: A store answers, or gives no answer

Status: accepted
Date: 2026-12-23

This supersedes the incarnation and the outcomes `Unknown` and `IssueExpired`
in [ADR 0012](0012-memory-store-runs-under-the-application-supervisor.md), the
recovery handles in
[ADR 0008](0008-adapters-never-retry-and-keep-outcomes-distinct.md) and
[ADR 0015](0015-challenge-rules-are-pure-functions-the-service-applies.md), and
in ADR 0015 also that an issue reads the stored row back. In
[ADR 0013](0013-verification-proves-the-secret-before-disclosing-state.md) it
supersedes how long a consumed challenge returns its receipt, and that a wrong
answer to it records nothing.

## Decision

- A store command returns its own answers inside, and one kind of "no answer"
  outside: `Result(Result(value, refusal), store.Fault)`. A `Fault` never says
  whether the command was written.
- Each operation has its own refusals. `issue` can be refused only as `Full`,
  and `revoke` only with a `RevokeRefusal`.
- The caller makes a `passwordless.Attempt` for each submitted form and passes
  it to `verify`. After no answer it passes the same attempt again.
  `VerifyUnanswered` carries it.
- An attempt holds the keyed verifier of the answer, never the answer. It keeps
  the refusal of malformed input, which therefore never reaches the store and
  spends no attempt.
- `issue` and `revoke` have no handle. After no answer the caller calls them
  again.
- A store never replaces a stored identifier. It answers a fault.
- A used challenge returns its evidence again only until it expires. From then
  on it answers and changes as an unused one: the right answer is refused as
  `Expired`, and a full memory store may discard it.
- Until it expires, a used challenge counts wrong answers together with those
  given before it was used. Once none is left, every answer is refused as
  `Exhausted`, also the one that consumed it.

## Rationale

- `verify` could consume a challenge and lose the reply. When the store was
  unavailable during recovery, `recover_verify` answered `VerifyFailed`, which
  read as "nothing was written". A new `verify` then answered `Consumed`, and
  the person was refused after a successful proof. "Nothing was written" was
  true of the last call and false of the request, so the claim is gone.
- Asking again is safe when it is the same request or when a second request
  does no harm. Revoking again is the same request. Issuing again leaves one
  challenge that nobody can answer, because its secret never left the service.
  Verifying again is a different request: the same link opened twice must be
  refused. Only the caller knows that two requests are one attempt, and it
  knows that before the first one.
- The issue handle needed a replay rule and a store incarnation to keep the
  replay from inserting a used challenge again. Without the handle neither is
  needed. The rule about stored identifiers followed from the replay and is now
  stated.
- Evidence that lasted until retention ended, one day later by default, kept a
  used challenge different from an unused one after both had expired. Recovery
  after a lost reply takes seconds or minutes, and the challenge still lasts
  then. Retention now decides only how long the right answer hears `Expired` or
  `Revoked`, and not `Missing`.
- A used challenge has something to protect while it still returns evidence. ADR
  0013 recorded nothing on it, because a settled challenge had no authentication
  opportunity to spend. Counting in the same way as on an unused challenge also
  hides which of the two it is: without the right answer, both give the same
  replies and record the same.
- An issue handle held the login code in plain text, so an error in a log
  showed a code that recovery could still make valid.

## Consequences

- Breaking for every caller of `verify`, for callers that handle unknown
  outcomes, and for custom stores. The migration guide has the steps.
- A wrong code typed during an outage can use up a guess. An application asks
  the unanswered attempt first and judges the newly typed code only when that
  attempt was wrong.
- An attempt is a credential: once it consumed the challenge, whoever asks it
  gets the evidence. An application keeps it only for the browser that submitted
  it.
- A lost issue reply can leave a stored challenge until it expires, or in
  PostgreSQL until cleanup. The application's rate limit bounds how many.
- A successful attempt returns its evidence each time it is asked, until
  the challenge expires. The application starts one session for each
  `challenge.verification_id`, and records that identity until then.
- After expiry nobody learns that a challenge was used, also not with the right
  answer. The first right answer after expiry replaces the stored consumption
  with the status of an expired challenge.
- A person whose reply was lost just before expiry requests a new code.
- Anyone who knows the identifier can use up the guesses of a used challenge, as
  of an unused one. A person whose reply was lost then requests a new code. The
  same happens when the person's own wrong answers, before and after the right
  one, reach the limit. With a limit of one, a single wrong answer after the
  lost reply is enough.
- A stored challenge can be used and have no attempt left. `from_stored` in
  release 0.4 refuses such a row.
- The PostgreSQL table does not change.

## Verification

- `test/correio_passwordless_test.gleam` loses a reply, then makes the
  store unavailable, and asks the same attempt until it answers. It submits an answer
  over 128 bytes to a challenge with one try left. It searches a printed error,
  and the whole term, for the answer.
- `adapters/correio_postgres/test` drops the connection after PostgreSQL
  committed, and asks again through a new one.
- `apps/passwordless_demo/test` posts from a second browser while the first
  browser's attempt has no answer. The second browser is refused.
- No test shows that another application keeps the attempt it got back, keeps it
  for one browser, or starts one session for each verification.

## Alternatives considered

- Keeping "nothing was written" and returning the handle for every fault inside
  recovery. The type would still offer the definite failure to recovery.
- Letting the caller choose the attempt's identity. A constant would let one
  link sign in twice.
- Keeping the answer in the attempt behind a function. Printing would hide it,
  but `erlang:fun_info` and `term_to_binary` would still give it back.
