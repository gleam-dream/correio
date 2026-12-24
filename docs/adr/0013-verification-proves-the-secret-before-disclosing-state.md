<a id="adr-0013"></a>

# ADR-0013: Verification proves the secret before it discloses a challenge's state

Status: accepted
Date: 2026-11-29

[ADR 0017](0017-a-store-answers-or-gives-no-answer.md) supersedes two rules
below for a consumed challenge: that it returns its receipt until retention
ends, and that a wrong answer to it records nothing. What a wrong answer
discloses stays as decided here, with one gain: it no longer tells a consumed
challenge from an unused one.

## Decision

`store.verify_row` compares the presented keyed verifier with the stored one
in constant time before it examines the challenge's state. A challenge that can
no longer be spent (consumed by another command, withdrawn, timed out, or past
its expiry or retention) answers a wrong verifier with `WrongAnswer`. That
answer spends no attempt and records nothing.

The right verifier learns the real refusal (`Consumed`, `Revoked`, or
`Expired`). When it retries the command that consumed the challenge before the
challenge's retention ends, it receives that command's original receipt. At or
after the end of retention every proven caller receives `Expired`.

A wrong answer is recorded only while the challenge is live. A command whose
wrong answer was recorded keeps its `WrongAnswer`, whatever it presents later
and whatever state the challenge has reached since, because command
identifiers are idempotency keys and a retry repeats a recorded outcome. A
wrong answer on a settled challenge records nothing, so the same command with
the right verifier later learns the real refusal, or, when that command
consumed the challenge and retention has not ended, receives its original
receipt.

A live challenge keeps its rules: a wrong answer spends an attempt, a right
answer consumes the challenge, and an exhausted challenge refuses as
`Exhausted`.

## Rationale

- A challenge identifier travels in links and form fields and is not
  authentication authority. Before this rule, anyone holding an identifier
  could learn whether its challenge had been used, revoked, or had expired,
  and so learn when someone signed in.
- The state of a settled challenge only helps the person who holds its
  secret. That person can still tell an expired link from a used one.
- Comparing first, for every row, sends every wrong verifier on a settled
  row down the same path, which writes nothing. That caller cannot tell the
  settled states apart by the work they cause. A right verifier learns the
  state anyway, and its reply may persist a timed-out status, so its timing is
  not state-independent.
- A wrong answer on a settled challenge has no authentication opportunity to
  spend, so recording it would only add writes an attacker can trigger.

## Consequences

- An application that showed "this link was already used" for any request now
  shows it only to a caller with the right answer. A wrong answer reads as a
  wrong answer.
- A same-command retry with a wrong verifier was refused as
  `BindingMismatch` and is now `WrongAnswer`.
- A wrong answer after expiry no longer persists the timed-out status. A right
  answer still persists it for an active challenge past its expiry and for any
  challenge past its retention. A revocation persists it for an active
  challenge past its expiry and for a withdrawn challenge past its retention.
  Other settled challenges keep their state. The memory store's clock never
  moves backward.
- Custom stores that call `verify_row` get the rule without changes.
