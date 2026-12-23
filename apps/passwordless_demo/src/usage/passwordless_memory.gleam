//// Verify an application-native subject with the in-memory store: supervision,
//// issue, verify, refusals, revocation and recovery of an unknown outcome.

import correio/challenge
import correio/passwordless
import correio/passwordless/memory
import correio/passwordless/store
import gleam/erlang/process
import gleam/otp/static_supervisor as supervisor

/// Correio is generic over the application's subject type.
pub type AccountId {
  AccountId(Int)
}

/// Demonstration only. A deployed application supplies 32 to 4096 random bytes
/// from its own secret store and keeps them stable across restarts.
const demo_key = <<"0123456789abcdef0123456789abcdef":utf8>>

/// Model a lost acknowledgement: the transition commits, but the first
/// verification reports `Uncertain` to the caller.
fn losing_first_acknowledgement(
  inner: store.Store(a),
  lost: process.Subject(Nil),
) -> store.Store(a) {
  store.Store(..inner, verify: fn(command) {
    let committed = inner.verify(command)
    case process.receive(lost, 0) {
      Ok(Nil) -> Error(store.Uncertain)
      Error(Nil) -> committed
    }
  })
}

pub fn run() -> Nil {
  // snips-start: passwordless-service
  // The store runs under the application's supervisor and is reached through
  // a name created once at start-up. A restarted store is empty.
  let challenges = process.new_name("example_app_challenges")
  let assert Ok(store_config) = memory.new(challenges, 1000)
  let assert Ok(_) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(memory.supervised(store_config))
    |> supervisor.start
  // The challenge rules are configured once, in `correio/challenge`; the
  // service applies them through the store.
  let assert Ok(config) = challenge.new("example-app", "login", demo_key)
  let assert Ok(config) = challenge.with_policy(config, 60_000, 3, 3_600_000)
  let auth = passwordless.new(memory.store(challenges), config)
  // snips-end: passwordless-service

  // Issuing does not send email. The application delivers the answer itself.
  let assert Ok(issued) =
    passwordless.issue(
      auth,
      AccountId(42),
      "alice@example.com",
      passwordless.EmailCode(challenge.EightDigits),
    )
  let id = challenge.id(issued.challenge)
  let answer = issued.answer

  // A wrong answer or a changed destination is refused with a typed reason.
  assert_refused(
    passwordless.verify(auth, id, "alice@example.com", "00000000"),
    store.WrongAnswer,
  )
  assert_refused(
    passwordless.verify(auth, id, "mallory@example.com", answer),
    store.BindingMismatch,
  )

  // Confirmed consumption yields opaque evidence. The application checks its
  // own account policy and publishes its own session.
  let assert Ok(evidence) =
    passwordless.verify(auth, id, "alice@example.com", answer)
  assert challenge.subject(evidence) == AccountId(42)
  assert challenge.destination(evidence) == "alice@example.com"
  assert challenge.scope(evidence) == "example-app"
  assert challenge.purpose(evidence) == "login"
  // Use the verification id as the idempotency identity if publishing a
  // session fails and must be retried with the retained evidence.
  assert challenge.verification_id(evidence) != ""

  // A challenge is single use.
  assert_refused(
    passwordless.verify(auth, id, "alice@example.com", answer),
    store.Consumed,
  )
  // Only the right answer learns that: a wrong one reveals nothing about the
  // challenge's state.
  assert_refused(
    passwordless.verify(auth, id, "alice@example.com", "00000000"),
    store.WrongAnswer,
  )

  // A magic link can be revoked before it is used.
  let assert Ok(link) =
    passwordless.issue(
      auth,
      AccountId(7),
      "bob@example.com",
      passwordless.MagicLink,
    )
  let link_id = challenge.id(link.challenge)
  let assert Ok(Nil) = passwordless.revoke(auth, link_id)
  assert_refused(
    passwordless.verify(auth, link_id, "bob@example.com", link.answer),
    store.Revoked,
  )

  // Configuration errors are typed: a short key is never accepted.
  assert challenge.new("example-app", "login", <<1, 2, 3>>)
    == Error(challenge.WeakKey)

  // An unknown outcome carries a recovery handle. Resolve the original
  // operation through the same authority; never repeat it blindly.
  let lost = process.new_subject()
  let recovering =
    passwordless.new(
      losing_first_acknowledgement(memory.store(challenges), lost),
      config,
    )
  let assert Ok(pending) =
    passwordless.issue(
      recovering,
      AccountId(9),
      "carol@example.com",
      passwordless.MagicLink,
    )
  process.send(lost, Nil)
  let assert Error(passwordless.VerifyUnknown(recovery)) =
    passwordless.verify(
      recovering,
      challenge.id(pending.challenge),
      "carol@example.com",
      pending.answer,
    )
  let assert Ok(recovered) = passwordless.recover_verify(recovery)
  assert challenge.subject(recovered) == AccountId(9)
  Nil
}

fn assert_refused(
  result: Result(
    challenge.Verified(AccountId),
    passwordless.VerifyError(AccountId),
  ),
  reason: store.Refusal,
) -> Nil {
  case result {
    Error(passwordless.Refused(actual)) -> {
      assert actual == reason
      Nil
    }
    _ -> panic as "expected a refusal"
  }
}
