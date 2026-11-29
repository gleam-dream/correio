<a id="adr-0013"></a>

# ADR-0013: Verification proves the secret before it discloses a challenge's state

Status: accepted
Date: 2026-11-29

## Decision

`store.verify_row` compares the presented keyed verifier with the stored one
in constant time before it examines the challenge's state. A challenge that can
no longer be spent (consumed by another command, withdrawn, timed out, or past
its expiry or retention) answers a wrong verifier with `WrongAnswer`. That
answer spends no attempt and records nothing.

The right verifier learns the real refusal (`Consumed`, `Revoked`, or
`Expired`). When it retries the command that consumed the challenge, it
receives that command's original receipt.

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
- Comparing first, for every row, means the reply time does not depend on
  which settled state the row is in.
- A wrong answer on a settled challenge has no authentication opportunity to
  spend, so recording it would only add writes an attacker can trigger.

## Consequences

- An application that showed "this link was already used" for any request now
  shows it only to a caller with the right answer. A wrong answer reads as a
  wrong answer.
- A same-command retry with a wrong verifier was refused as
  `BindingMismatch` and is now `WrongAnswer`.
- A wrong answer after expiry no longer persists the timed-out status. A right
  answer or a revocation still does, and the memory store's clock never moves
  backward.
- Custom stores that call `verify_row` get the rule without changes.
