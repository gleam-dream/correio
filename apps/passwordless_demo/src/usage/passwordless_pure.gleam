//// Apply the challenge rules without a Correio store: the application's own
//// runtime keeps the challenge, reads the clock, and names identifiers. Here a
//// dictionary of stored challenges stands in for that runtime's state, and
//// plain integers for its clock. The stored form is plain data, so a runtime
//// that keeps its state through JSON or table columns can encode it.

import correio/challenge
import correio/passwordless/store
import gleam/dict.{type Dict}

pub type AccountId {
  AccountId(Int)
}

/// Demonstration only. A deployed application supplies 32 to 4096 random bytes
/// from its own secret store and keeps them stable across restarts.
const demo_key = <<"0123456789abcdef0123456789abcdef":utf8>>

pub fn run() -> Nil {
  // snips-start: passwordless-pure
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
  // snips-end: passwordless-pure

  // A retry of the same attempt, after a crash before the runtime recorded
  // its outcome, returns the original receipt.
  let #(state, retry) =
    attempt(state, config, "workflow-17/attempt-1", code, now: 1_040_000)
  let assert Ok(again) = retry
  assert challenge.authenticated_at(again) == 1_030_000

  // A new attempt cannot consume it twice, and a wrong answer learns nothing.
  let #(state, second) =
    attempt(state, config, "workflow-17/attempt-2", code, now: 1_040_000)
  assert second == Error(store.Consumed)
  let #(_, wrong) =
    attempt(state, config, "workflow-17/attempt-3", "00000000", now: 1_040_000)
  assert wrong == Error(store.WrongAnswer)

  // Revocation and expiry are pure transitions too.
  let assert Ok(link) =
    challenge.issue(
      config,
      id: challenge.random_id(),
      subject: AccountId(7),
      destination: "bob@example.com",
      answer: challenge.random_token(),
      now: 1_000_000,
    )
  let #(_, revoked) = challenge.revoke(config, link, now: 1_000_001)
  assert revoked == Ok(Nil)
  let #(_, late) =
    challenge.verify(
      config,
      link,
      command: challenge.random_id(),
      destination: "bob@example.com",
      answer: "not the link",
      now: challenge.expires_at(link),
    )
  assert late == Error(store.WrongAnswer)

  // A stored challenge read under another purpose is refused, not trusted.
  let assert Ok(invite) = challenge.new("example-app", "invite", demo_key)
  assert challenge.from_stored(invite, challenge.to_stored(link))
    == Error(challenge.ForeignBinding)
  Nil
}

// snips-start: passwordless-pure-step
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
// snips-end: passwordless-pure-step
