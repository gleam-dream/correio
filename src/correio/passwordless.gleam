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

/// One submission by a person. Asking `verify` again with the same attempt is
/// the same question, and gets the same answer while the challenge is retained:
/// **a successful attempt returns the evidence again each time.** Make one
/// attempt for each submission, in the request that judges it. Give a session
/// the identity `challenge.verification_id`, so that evidence asked for twice
/// starts one session. Record that identity until retention ends, one day after
/// expiry by default, because the evidence can be asked for until then, also
/// after the session ended.
///
/// **An attempt is a credential.** Once it consumed the challenge, whoever asks
/// it gets the evidence, whatever they typed. Keep it only where the browser
/// that submitted it can reach it, such as behind that browser's random cookie,
/// and never by challenge identifier or address.
///
/// An attempt does not hold the answer, only its keyed verifier, so printing one
/// cannot reveal a login code. It never holds the service or its key. It does
/// hold the destination.
pub opaque type Attempt {
  /// Malformed input keeps its refusal here, because the verifier would hide it
  /// and the store would then count a wrong answer.
  Attempt(command: Result(store.Verify, store.Refusal))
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
  /// The store gave no answer, so the challenge may be consumed. It carries
  /// the attempt that was asked: after `Unavailable`, verify that one again
  /// before you judge a new answer. `IncompatibleData` needs an operator, and
  /// asking again does not help.
  VerifyUnanswered(Attempt, store.Fault)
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

/// An attempt to answer challenge `id`. Destination must be the current trusted
/// application-selected value. Exact comparison is intentional; this module
/// does not normalize email addresses. Impure: each attempt has a new identity.
/// Verify it with the same service: another scope or purpose refuses it. It
/// keeps the verifier it was made with, so a service with another key judges it
/// as this one would.
pub fn attempt(
  service: Service(a),
  id: String,
  destination: String,
  answer: String,
) -> Attempt {
  use <- bool.guard(!valid_id(id), Attempt(Error(store.Malformed)))
  Attempt(challenge.verify_command(
    service.config,
    id,
    challenge.random_id(),
    destination,
    answer,
  ))
}

/// Applies `challenge.verify` to the stored challenge under the store's
/// serialization.
pub fn verify(
  service: Service(a),
  attempt: Attempt,
) -> Result(challenge.Verified(a), VerifyError) {
  use command <- result.try(attempt.command |> result.map_error(Refused))
  case service.store.verify(challenge.bind(service.config, command)) {
    Ok(Ok(receipt)) -> Ok(challenge.verified(receipt))
    Ok(Error(refusal)) -> Error(Refused(refusal))
    Error(fault) -> Error(VerifyUnanswered(attempt, fault))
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
