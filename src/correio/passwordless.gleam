//// Independent passwordless evidence. Applications own delivery and sessions.
////
//// The service is a layer over `correio/challenge`. It is built from a
//// `challenge.Config`, applies the rules of `challenge.issue`, and returns
//// `challenge.Verified` values. What it adds is the effects: it generates
//// identifiers and answers, and an injected store holds each challenge's stored
//// form, serializes its operations, reads the clock, and applies the same
//// transitions. An application whose runtime already owns storage, the clock,
//// and identifiers uses `correio/challenge` directly.

import correio/challenge
import correio/passwordless/store
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// A challenge configuration over the store that holds its challenges.
pub opaque type Service(a) {
  Service(store: store.Store(a), config: challenge.Config)
}

/// How the service generates the answer.
pub type Method {
  MagicLink
  EmailCode(digits: Int)
}

/// What the application needs to deliver an issued challenge.
pub type Issued {
  Issued(
    id: String,
    /// The secret answer, for explicit delivery only. Do not log it.
    answer: String,
    /// The store's time when the challenge was issued, in milliseconds since
    /// the Unix epoch. Use it, with the identifier, as the time and identity of
    /// the mail that delivers the challenge, so a resent mail is the same
    /// message.
    issued_at: Int,
    expires_at: Int,
  )
}

/// The answers that `verify` asked the store about and got no answer for. Pass
/// it to the next `verify`, which then recognises an answer typed again and asks
/// the same question instead of a new one. It gives no evidence by itself: only
/// a person who types the right answer gets it.
///
/// It holds keyed verifiers, never an answer or the key, so printing one cannot
/// reveal a login code.
pub opaque type Unanswered {
  /// The keyed verifier of each answer with the identity of its command, the
  /// last one asked first. The verifier covers the challenge, destination, scope
  /// and purpose, so no other question matches it.
  Unanswered(commands: List(#(String, String)))
}

pub type IssueError {
  /// The method asks for a code length outside 6 through 10 digits.
  InvalidMethod(challenge.ConfigError)
  InvalidDestination
  StoreFull
  /// The store gave no answer. After `Unavailable`, issue again: nobody
  /// received this answer. `IncompatibleData` needs an operator.
  IssueUnanswered(store.Fault)
}

pub type VerifyError {
  Refused(store.Refusal)
  /// The store gave no answer, so the challenge may be consumed. After
  /// `Unavailable`, keep the value and pass it when the person answers again.
  /// `IncompatibleData` needs an operator, and asking again does not help.
  VerifyUnanswered(Unanswered, store.Fault)
}

pub type RevokeError {
  RevokeRefused(store.RevokeRefusal)
  /// The store gave no answer. After `Unavailable`, revoke again.
  /// `IncompatibleData` needs an operator.
  RevokeUnanswered(store.Fault)
}

/// Keep the configuration's key stable across service instances that share a
/// store and its retained rows.
pub fn new(store: store.Store(a), config: challenge.Config) -> Service(a) {
  Service(store, config)
}

/// Generates the identifier and answer, reads the store's time, and stores the
/// challenge.
pub fn issue(
  service: Service(a),
  subject: a,
  destination: String,
  method: Method,
) -> Result(Issued, IssueError) {
  use answer <- result.try(case method {
    MagicLink -> Ok(challenge.random_token())
    EmailCode(digits) ->
      challenge.random_code(digits) |> result.map_error(InvalidMethod)
  })
  let id = challenge.random_id()
  use now <- result.try(
    service.store.now() |> result.map_error(IssueUnanswered),
  )
  use command <- result.try(
    challenge.issue_command(
      service.config,
      id,
      subject,
      destination,
      answer,
      now,
    )
    |> result.replace_error(InvalidDestination),
  )
  case service.store.issue(command) {
    Ok(Ok(Nil)) -> Ok(Issued(id, answer, now, command.expires_at))
    Ok(Error(store.Full)) -> Error(StoreFull)
    Error(fault) -> Error(IssueUnanswered(fault))
  }
}

/// Judges `answer` to challenge `id`, by the rules of `challenge.verify`.
/// Destination must be the current trusted application-selected value. Exact
/// comparison is intentional; this module does not normalize email addresses.
///
/// `unanswered` is the value of the last `VerifyUnanswered` for this sign-in.
/// Replace it only when `verify` gives a new one, and keep it after every other
/// result, `WrongAnswer` too. Keep it with the pending sign-in of the browser:
/// another browser that types the right answer with it gets this evidence too.
///
/// The same answer with the kept value returns the same evidence again until the
/// challenge expires. Start one session for each `challenge.verification_id`,
/// and record that identity until then, also after the session ended.
///
/// The kept value holds one answer more than the wrong ones the configuration
/// allows, and drops the one asked longest ago. The right answer is then refused
/// as `Consumed` when it was used, and the person requests a new code.
pub fn verify(
  service: Service(a),
  id: String,
  destination: String,
  answer: String,
  unanswered: Option(Unanswered),
) -> Result(challenge.Verified(a), VerifyError) {
  use <- bool.guard(!valid_id(id), Error(Refused(store.Malformed)))
  use asked <- result.try(
    challenge.verify_command(
      service.config,
      id,
      challenge.random_id(),
      destination,
      answer,
    )
    |> result.map_error(Refused),
  )
  let kept = case unanswered {
    Some(Unanswered(commands)) -> commands
    None -> []
  }
  let command =
    list.key_find(kept, asked.verifier) |> result.unwrap(asked.command)
  case service.store.verify(store.Verify(..asked, command:)) {
    Ok(Ok(receipt)) -> Ok(challenge.verified(receipt))
    Ok(Error(refusal)) -> Error(Refused(refusal))
    Error(fault) -> {
      let others = list.filter(kept, fn(kept) { kept.0 != asked.verifier })
      [#(asked.verifier, command), ..others]
      |> list.take(challenge.max_attempts(service.config) + 1)
      |> Unanswered
      |> VerifyUnanswered(fault)
      |> Error
    }
  }
}

/// Applies `challenge.revoke` to the stored challenge `id` under the store's
/// serialization. The service issues no malformed identifier, so none is
/// stored.
pub fn revoke(service: Service(a), id: String) -> Result(Nil, RevokeError) {
  use <- bool.guard(!valid_id(id), Error(RevokeRefused(store.NoSuchChallenge)))
  case service.store.revoke(challenge.revoke_command(service.config, id)) {
    Ok(result) -> result |> result.map_error(RevokeRefused)
    Error(fault) -> Error(RevokeUnanswered(fault))
  }
}

/// Use these descriptions for ordinary logs. Runtime inspection of opaque values
/// can reveal subjects and destinations.
pub fn describe_issue_error(error: IssueError) -> String {
  case error {
    InvalidMethod(_) -> "invalid challenge configuration"
    InvalidDestination -> "invalid challenge destination"
    StoreFull -> "challenge storage capacity reached"
    IssueUnanswered(fault) -> describe_fault(fault)
  }
}

pub fn describe_verify_error(error: VerifyError) -> String {
  case error {
    Refused(reason) -> describe_refusal(reason)
    VerifyUnanswered(_, fault) -> describe_fault(fault)
  }
}

pub fn describe_revoke_error(error: RevokeError) -> String {
  case error {
    RevokeRefused(store.NoSuchChallenge) -> "challenge missing"
    RevokeRefused(store.OtherBinding) -> "challenge binding mismatch"
    RevokeRefused(store.AlreadyConsumed) -> "challenge already consumed"
    RevokeRefused(store.AlreadyExpired) -> "challenge expired"
    RevokeUnanswered(fault) -> describe_fault(fault)
  }
}

fn describe_fault(fault: store.Fault) -> String {
  case fault {
    store.Unavailable -> "challenge storage unavailable"
    store.IncompatibleData -> "incompatible challenge storage data"
  }
}

fn describe_refusal(refusal: store.Refusal) -> String {
  case refusal {
    store.Missing -> "challenge missing"
    store.Expired -> "challenge expired"
    store.Revoked -> "challenge revoked"
    store.Exhausted -> "challenge attempts exhausted"
    store.Consumed -> "challenge already consumed"
    store.WrongAnswer -> "challenge answer incorrect"
    store.BindingMismatch -> "challenge binding mismatch"
    store.Malformed -> "challenge input malformed"
  }
}

@external(erlang, "correio_auth_ffi", "valid_id")
fn valid_id(value: String) -> Bool
