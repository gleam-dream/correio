//// Independent passwordless evidence. Applications own delivery and sessions.
////
//// The service is a layer over `correio/challenge`. It is built from a
//// `challenge.Config`, issues through `challenge.issue`, and returns
//// `challenge.Challenge` and `challenge.Verified` values. What it adds is the
//// effects: it generates identifiers and answers, and an injected store holds
//// each challenge's stored form, serializes its operations, reads the clock,
//// and applies the same transitions. An application whose runtime already owns
//// storage, the clock, and identifiers uses `correio/challenge` directly.

import correio/challenge
import correio/passwordless/store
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

/// An issued challenge with what the application needs to deliver it.
pub type Issued(a) {
  Issued(
    challenge: challenge.Challenge(a),
    /// The secret answer, for explicit delivery only. Do not log it.
    answer: String,
    /// The store's time when the challenge was issued, in milliseconds since
    /// the Unix epoch. A recovered issue keeps the time of the original
    /// attempt. Use it, with the challenge identifier, as the time and
    /// identity of the mail that delivers the challenge, so a resent mail is
    /// the same message.
    issued_at: Int,
  )
}

pub opaque type IssueRecovery(a) {
  IssueRecovery(
    service: Service(a),
    command: store.Issue(a),
    answer: String,
    issued_at: Int,
  )
}

pub opaque type VerifyRecovery(a) {
  VerifyRecovery(service: Service(a), command: store.Verify)
}

pub opaque type RevokeRecovery(a) {
  RevokeRecovery(service: Service(a), command: store.Revoke)
}

pub type IssueError(a) {
  /// The method asks for a code length outside 6 through 10 digits.
  InvalidMethod(challenge.ConfigError)
  /// `challenge.issue` refused the input.
  InvalidIssue(challenge.IssueError)
  IssueFailed(store.Fault)
  IssueUnknown(IssueRecovery(a))
}

pub type VerifyError(a) {
  Refused(store.Refusal)
  VerifyFailed(store.Fault)
  VerifyUnknown(VerifyRecovery(a))
}

pub type RevokeError(a) {
  RevokeRefused(store.Refusal)
  RevokeFailed(store.Fault)
  RevokeUnknown(RevokeRecovery(a))
}

/// Keep the configuration's key stable across service instances that share a
/// store and its retained rows.
pub fn new(store: store.Store(a), config: challenge.Config) -> Service(a) {
  Service(store, config)
}

/// Generates the identifier and answer, reads the store's time, applies
/// `challenge.issue`, and inserts the resulting row.
pub fn issue(
  service: Service(a),
  subject: a,
  destination: String,
  method: Method,
) -> Result(Issued(a), IssueError(a)) {
  use answer <- result.try(case method {
    MagicLink -> Ok(challenge.random_token())
    EmailCode(digits) ->
      challenge.random_code(digits) |> result.map_error(InvalidMethod)
  })
  use instant <- result.try(
    service.store.now() |> result.map_error(IssueFailed),
  )
  use issued <- result.try(
    challenge.issue(
      service.config,
      id: challenge.random_id(),
      subject:,
      destination:,
      answer:,
      now: instant.milliseconds,
    )
    |> result.map_error(InvalidIssue),
  )
  let row = challenge.to_stored(issued)
  let command =
    store.Issue(
      id: row.id,
      subject: row.subject,
      scope: row.scope,
      purpose: row.purpose,
      destination: row.destination,
      verifier: row.verifier,
      expires_at: row.expires_at,
      retain_until: row.retain_until,
      attempts: row.attempts,
      incarnation: instant.incarnation,
    )
  recover_issue(IssueRecovery(service, command, answer, instant.milliseconds))
}

pub fn recover_issue(
  recovery: IssueRecovery(a),
) -> Result(Issued(a), IssueError(a)) {
  case recovery.service.store.issue(recovery.command) {
    Ok(row) ->
      case challenge.from_stored(recovery.service.config, row) {
        Ok(issued) -> Ok(Issued(issued, recovery.answer, recovery.issued_at))
        Error(_) -> Error(IssueFailed(store.IncompatibleData))
      }
    Error(store.Unknown) -> Error(IssueUnknown(recovery))
    Error(error) -> Error(IssueFailed(error))
  }
}

/// Applies `challenge.verify` to the stored challenge `id` under the store's
/// serialization. Destination must be the current trusted
/// application-selected value. Exact comparison is intentional; this module
/// does not normalize email addresses.
pub fn verify(
  service: Service(a),
  id: String,
  destination: String,
  answer: String,
) -> Result(challenge.Verified(a), VerifyError(a)) {
  use <- refuse_malformed(id, Refused)
  case
    challenge.verify_command(
      service.config,
      id,
      challenge.random_id(),
      destination,
      answer,
    )
  {
    Error(refusal) -> Error(Refused(refusal))
    Ok(command) -> recover_verify(VerifyRecovery(service, command))
  }
}

pub fn recover_verify(
  recovery: VerifyRecovery(a),
) -> Result(challenge.Verified(a), VerifyError(a)) {
  case recovery.service.store.verify(recovery.command) {
    Ok(Ok(receipt)) -> Ok(challenge.verified(receipt))
    Ok(Error(reason)) -> Error(Refused(reason))
    Error(store.Unknown) -> Error(VerifyUnknown(recovery))
    Error(error) -> Error(VerifyFailed(error))
  }
}

/// Applies `challenge.revoke` to the stored challenge `id` under the store's
/// serialization.
pub fn revoke(service: Service(a), id: String) -> Result(Nil, RevokeError(a)) {
  use <- refuse_malformed(id, RevokeRefused)
  recover_revoke(RevokeRecovery(
    service,
    challenge.revoke_command(service.config, id),
  ))
}

pub fn recover_revoke(
  recovery: RevokeRecovery(a),
) -> Result(Nil, RevokeError(a)) {
  case recovery.service.store.revoke(recovery.command) {
    Ok(result) -> result |> result.map_error(RevokeRefused)
    Error(store.Unknown) -> Error(RevokeUnknown(recovery))
    Error(error) -> Error(RevokeFailed(error))
  }
}

/// The service only issues identifiers of `challenge.random_id`'s form, so
/// any other identifier is refused before the store is reached.
fn refuse_malformed(
  id: String,
  refused: fn(store.Refusal) -> e,
  next: fn() -> Result(t, e),
) -> Result(t, e) {
  case valid_id(id) {
    True -> next()
    False -> Error(refused(store.Malformed))
  }
}

/// Use these descriptions for ordinary logs. Runtime inspection of opaque values
/// can reveal answers, subjects, destinations, and recovery commands.
pub fn describe_issue_error(error: IssueError(a)) -> String {
  case error {
    InvalidMethod(_) | InvalidIssue(_) -> "invalid challenge configuration"
    IssueFailed(reason) -> describe_fault(reason)
    IssueUnknown(_) ->
      "challenge issuance outcome unknown; retain recovery handle"
  }
}

pub fn describe_verify_error(error: VerifyError(a)) -> String {
  case error {
    Refused(reason) -> describe_refusal(reason)
    VerifyFailed(reason) -> describe_fault(reason)
    VerifyUnknown(_) -> "verification outcome unknown; retain recovery handle"
  }
}

pub fn describe_revoke_error(error: RevokeError(a)) -> String {
  case error {
    RevokeRefused(reason) -> describe_refusal(reason)
    RevokeFailed(reason) -> describe_fault(reason)
    RevokeUnknown(_) -> "revocation outcome unknown; retain recovery handle"
  }
}

fn describe_fault(fault: store.Fault) -> String {
  case fault {
    store.Unavailable -> "challenge storage unavailable"
    store.Unknown -> "challenge storage outcome unknown"
    store.Capacity -> "challenge storage capacity reached"
    store.IncompatibleData -> "incompatible challenge storage data"
    store.IssueExpired -> "challenge issuance expired"
    store.IdentityCollision -> "challenge identity collision"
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
