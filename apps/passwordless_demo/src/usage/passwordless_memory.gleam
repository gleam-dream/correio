//// Verify an application-native subject with the in-memory store: supervision,
//// issue, verify, refusals, revocation and a verification without an answer.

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

/// Model a lost reply: the transition commits, but the caller hears nothing
/// about it.
fn losing_a_reply(
  inner: store.Store(a),
  lost: process.Subject(Nil),
) -> store.Store(a) {
  store.Store(..inner, verify: fn(command) {
    let committed = inner.verify(command)
    case process.receive(lost, 0) {
      Ok(Nil) -> Error(store.Unavailable)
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
  let answer = issued.answer
  // The application makes one random value for each browser and keeps it in the
  // sign-in cookie. Never use one value for several people.
  let browser = challenge.random_token()
  let verify = fn(destination, answer) {
    passwordless.verify(auth, issued.id, destination, answer, browser)
  }

  // A wrong answer or a changed destination is refused with a typed reason.
  assert_refused(verify("alice@example.com", "00000000"), store.WrongAnswer)
  assert_refused(verify("mallory@example.com", answer), store.BindingMismatch)

  // Confirmed consumption yields opaque evidence. The application checks its
  // own account policy and publishes its own session.
  let assert Ok(evidence) = verify("alice@example.com", answer)
  assert challenge.subject(evidence) == AccountId(42)
  assert challenge.destination(evidence) == "alice@example.com"
  assert challenge.scope(evidence) == "example-app"
  assert challenge.purpose(evidence) == "login"
  // Use the verification id as the idempotency identity if publishing a
  // session fails and must be retried with the retained evidence.
  assert challenge.verification_id(evidence) != ""

  // A challenge is single use: another browser gets nothing. The same browser
  // gets the same evidence, with the same verification id, until it expires.
  assert_refused(
    passwordless.verify(
      auth,
      issued.id,
      "alice@example.com",
      answer,
      challenge.random_token(),
    ),
    store.Consumed,
  )
  let assert Ok(again) = verify("alice@example.com", answer)
  assert challenge.verification_id(again) == challenge.verification_id(evidence)
  // Only the right answer learns that: a wrong one reveals nothing about the
  // challenge's state.
  assert_refused(verify("alice@example.com", "00000000"), store.WrongAnswer)

  // A magic link can be revoked before it is used.
  let assert Ok(link) =
    passwordless.issue(
      auth,
      AccountId(7),
      "bob@example.com",
      passwordless.MagicLink,
    )
  let link_id = link.id
  let assert Ok(Nil) = passwordless.revoke(auth, link_id)
  assert_refused(
    passwordless.verify(auth, link_id, "bob@example.com", link.answer, browser),
    store.Revoked,
  )

  // Configuration errors are typed: a short key is never accepted.
  assert challenge.new("example-app", "login", <<1, 2, 3>>)
    == Error(challenge.WeakKey)

  // A store that gives no answer may still have consumed the challenge. The
  // person types the code again in the same browser, and gets the evidence.
  let lost = process.new_subject()
  let unreliable =
    passwordless.new(losing_a_reply(memory.store(challenges), lost), config)
  let assert Ok(pending) =
    passwordless.issue(
      unreliable,
      AccountId(9),
      "carol@example.com",
      passwordless.EmailCode(challenge.EightDigits),
    )
  let verify = fn(typed) {
    passwordless.verify(
      unreliable,
      pending.id,
      "carol@example.com",
      typed,
      browser,
    )
  }
  process.send(lost, Nil)
  assert verify(pending.answer)
    == Error(passwordless.VerifyUnanswered(store.Unavailable))
  // A wrong answer in between gives nothing and loses nothing.
  assert_refused(verify("00000000"), store.WrongAnswer)
  let assert Ok(evidence) = verify(pending.answer)
  assert challenge.subject(evidence) == AccountId(9)
}

fn assert_refused(
  result: Result(challenge.Verified(AccountId), passwordless.VerifyError),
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
