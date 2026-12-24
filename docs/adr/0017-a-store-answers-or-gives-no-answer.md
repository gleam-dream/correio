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
- `verify` takes the typed answer and `browser`, the random value that the
  application keeps in the browser's sign-in cookie. The identity of the store
  command is derived from both: a keyed hash of `browser` and the keyed verifier
  of the answer. The verifier covers the challenge, destination, scope and
  purpose.
- So the same browser with the same answer to the same challenge asks the same
  question. Any other browser, answer or challenge asks another one.
- A `browser` value shorter than 22 bytes, the length of 128 random bits in
  base64url, is refused as `Malformed`.
- Malformed input never reaches the store and uses no guess.
- `issue` and `revoke` have no handle. After no answer the caller calls them
  again.
- A store never replaces a stored identifier. It answers a fault.
- A used challenge returns its evidence again only until it expires. From then
  on it answers and changes as an unused one: the right answer is refused as
  `Expired`, and a full memory store may discard it.
- Until it expires, a used challenge counts wrong answers together with those
  given before it was used. Once none is left, every command is refused as
  `Exhausted`, also the one that consumed it. The exception is a wrong answer
  that the same browser repeats: it is the same command, so it gets
  `WrongAnswer` again.

## Rationale

- `verify` could consume a challenge and lose the reply. When the store was
  unavailable during recovery, `recover_verify` answered `VerifyFailed`, which
  read as "nothing was written". A new `verify` then answered `Consumed`, and
  the person was refused after a successful proof. "Nothing was written" was
  true of the last call and false of the request, so the claim is gone.
- Asking again is safe when it is the same request or when a second request
  does no harm. Revoking again is the same request. Issuing again leaves one
  challenge that nobody can answer, because its secret never left the service.
  Verifying again can be either: a person who heard nothing types the code
  again, or somebody else opens the same link. The browser tells the two apart.
- The application already has such a value, because a pending sign-in must belong
  to one browser. So it has nothing to save when the store gives no answer, and
  nothing is lost when a second click also gets none.
- Choosing the command identity freely was rejected, because a constant would
  let one link sign in twice. The browser value is accepted for three reasons.
  It names something the application already has, so there is no identity to
  invent. The answer is always part of the identity, so no value gives evidence
  without the right answer. A short or empty value is refused.
- The risk that stays: a long value that several people share still lets one link
  sign in twice. The library cannot tell such a value from a random one, so the
  documentation says it at the parameter.
- The person who types a wrong code during an outage and the right one after it
  must be judged on the right one. Each answer has its own identity, so the
  caller has no order to follow, and any number of answers can be typed while
  the store is away.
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
- A wrong code typed during an outage can use up a guess. The same code typed
  again in the same browser uses no other one.
- The application keeps the value stable while the challenge lasts. A person whose
  reply was lost, and whose browser then has another value, is refused as
  `Consumed` and requests a new code.
- The value is a secret of the browser. Whoever has both it and the right answer
  gets the evidence. The store holds only the keyed hash, which shows neither.
- A lost issue reply can leave a stored challenge until it expires, or in
  PostgreSQL until cleanup. The application's rate limit bounds how many.
- The right answer from the same browser returns the evidence each time, until the
  challenge expires, also when no reply was lost. The application starts one
  session for each `challenge.verification_id`, and records that identity until
  then, also after the session ended. When a recorded identity comes back after
  its session ended, the application refuses it, and the person requests a new
  code.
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

- `test/correio_passwordless_test.gleam` loses replies to right and wrong
  answers, takes the store away for more answers than the limit, and then types
  right and wrong ones from the same browser and from another. It gives short and
  empty values, and searches the store command for the value and the answer.
- `test/correio_challenge_test.gleam` gives a used and an unused challenge the
  same guesses, before and after expiry, and compares each reply and each stored
  change.
- `adapters/correio_postgres/test` does the main cases on PostgreSQL, guesses in
  sequence and at once, and drops the connection after PostgreSQL committed. It
  searches the saved row for the browser value and for the answers.
- `apps/passwordless_demo/test` posts from a second browser while the first
  browser's code has no answer. The second browser is refused, and the first one
  signs in by typing the code again. Two tests give a planted cookie and a
  signed-in browser no session without the code, and one sends the code again
  after its session ended.
- No test shows that another application uses a random value for each browser,
  keeps it stable, or starts one session for each verification.

## Alternatives considered

- Keeping "nothing was written" and returning the handle for every fault inside
  recovery. The type would still offer the definite failure to recovery.
- Letting the caller choose the whole command identity. A constant would let one
  link sign in twice, and the caller would need a rule that gives each answer
  its own identity.
- An opaque value that `verify` returns after no answer, and that the caller
  passes with the next one. It needs no trust in the caller's value. But the
  application must save it during an outage, when saving is most likely to fail.
  A double click while the store is away can replace the value that knew the
  right answer. It also needs a rule for when to replace it and a bound on the
  answers it holds.
- Asking the unanswered question again whatever was typed. Once it had consumed
  the challenge, any answer would sign in.
- Not counting wrong answers on a used challenge. The browser that used it could
  then guess the code any number of times.
