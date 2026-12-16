//// Independent passwordless evidence. Applications own delivery and sessions.
////
//// The service applies the rules of `correio/challenge` through an injected
//// store, which serializes each challenge and reads the clock. An application
//// whose runtime already owns storage, the clock, and identifiers can apply
//// the same rules directly with `correio/challenge`.

import correio/internal/challenge_core as core
import correio/passwordless/store
import gleam/result

pub opaque type Service(a) {
  Service(store: store.Store(a), config: core.Config)
}

pub type ConfigError {
  InvalidBinding
  WeakKey
  InvalidPolicy
  InvalidCodeLength
}

pub type Method {
  MagicLink
  EmailCode(digits: Int)
}

pub opaque type Challenge(a) {
  Challenge(row: store.Row(a), answer: String, issued_at: Int)
}

pub opaque type Verified(a) {
  Verified(receipt: store.Receipt(a))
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
  InvalidIssue(ConfigError)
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

/// The key must contain at least 32 cryptographically random bytes. Keep it
/// stable across service instances that share a store and its retained rows.
pub fn new(
  store: store.Store(a),
  scope: String,
  purpose: String,
  key: BitArray,
) -> Result(Service(a), ConfigError) {
  core.new(scope, purpose, key)
  |> result.map(Service(store, _))
  |> result.map_error(config_error)
}

/// Milliseconds. TTL is bounded at 24h, attempts at 100, retention at 30 days.
pub fn with_policy(
  service: Service(a),
  ttl_ms: Int,
  max_attempts: Int,
  retention_ms: Int,
) -> Result(Service(a), ConfigError) {
  core.with_policy(service.config, ttl_ms, max_attempts, retention_ms)
  |> result.map(fn(config) { Service(..service, config:) })
  |> result.map_error(config_error)
}

pub fn issue(
  service: Service(a),
  subject: a,
  destination: String,
  method: Method,
) -> Result(Challenge(a), IssueError(a)) {
  use _ <- result.try(case core.valid_binding(destination) {
    True -> Ok(Nil)
    False -> Error(InvalidIssue(InvalidBinding))
  })
  use answer <- result.try(case method {
    MagicLink -> Ok(core.random_token())
    EmailCode(digits) ->
      case core.valid_code_length(digits) {
        True -> Ok(core.random_code(digits))
        False -> Error(InvalidIssue(InvalidCodeLength))
      }
  })
  use instant <- result.try(
    service.store.now() |> result.map_error(IssueFailed),
  )
  let command =
    core.issue_command(
      service.config,
      core.random_token(),
      subject,
      destination,
      answer,
      instant.milliseconds,
      instant.incarnation,
    )
  recover_issue(IssueRecovery(service, command, answer, instant.milliseconds))
}

pub fn recover_issue(
  recovery: IssueRecovery(a),
) -> Result(Challenge(a), IssueError(a)) {
  case recovery.service.store.issue(recovery.command) {
    Ok(row) -> Ok(Challenge(row, recovery.answer, recovery.issued_at))
    Error(store.Unknown) -> Error(IssueUnknown(recovery))
    Error(error) -> Error(IssueFailed(error))
  }
}

/// Destination must be the current trusted application-selected value. Exact
/// comparison is intentional; this module does not normalize email addresses.
pub fn verify(
  service: Service(a),
  id: String,
  destination: String,
  answer: String,
) -> Result(Verified(a), VerifyError(a)) {
  case
    core.valid_id(id)
    && core.valid_binding(destination)
    && core.valid_answer(answer)
  {
    False -> Error(Refused(store.Malformed))
    True ->
      recover_verify(VerifyRecovery(
        service,
        core.verify_command(
          service.config,
          id,
          core.random_token(),
          destination,
          answer,
        ),
      ))
  }
}

pub fn recover_verify(
  recovery: VerifyRecovery(a),
) -> Result(Verified(a), VerifyError(a)) {
  case recovery.service.store.verify(recovery.command) {
    Ok(Ok(receipt)) -> Ok(Verified(receipt))
    Ok(Error(reason)) -> Error(Refused(reason))
    Error(store.Unknown) -> Error(VerifyUnknown(recovery))
    Error(error) -> Error(VerifyFailed(error))
  }
}

pub fn revoke(service: Service(a), id: String) -> Result(Nil, RevokeError(a)) {
  case core.valid_id(id) {
    False -> Error(RevokeRefused(store.Malformed))
    True ->
      recover_revoke(RevokeRecovery(
        service,
        core.revoke_command(service.config, id),
      ))
  }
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

pub fn challenge_id(challenge: Challenge(a)) -> String {
  challenge.row.id
}

/// Secret projection for explicit delivery only. Do not log this value.
pub fn challenge_answer(challenge: Challenge(a)) -> String {
  challenge.answer
}

pub fn challenge_expires_at(challenge: Challenge(a)) -> Int {
  challenge.row.expires_at
}

/// The store's time when the challenge was issued, in milliseconds since the
/// Unix epoch. A recovered issue keeps the time of the original attempt. Use
/// it, with the challenge identifier, as the time and identity of the mail
/// that delivers the challenge, so a resent mail is the same message.
pub fn challenge_issued_at(challenge: Challenge(a)) -> Int {
  challenge.issued_at
}

pub fn subject(evidence: Verified(a)) -> a {
  evidence.receipt.row.subject
}

pub fn destination(evidence: Verified(a)) -> String {
  evidence.receipt.row.destination
}

pub fn scope(evidence: Verified(a)) -> String {
  evidence.receipt.row.scope
}

pub fn purpose(evidence: Verified(a)) -> String {
  evidence.receipt.row.purpose
}

pub fn authenticated_at(evidence: Verified(a)) -> Int {
  evidence.receipt.authenticated_at
}

pub fn verification_id(evidence: Verified(a)) -> String {
  evidence.receipt.row.id
}

fn config_error(invalid: core.Invalid) -> ConfigError {
  case invalid {
    core.Binding -> InvalidBinding
    core.Key -> WeakKey
    core.Policy -> InvalidPolicy
  }
}

/// Use these descriptions for ordinary logs. Runtime inspection of opaque values
/// can reveal keys, answers, subjects, and recovery commands.
pub fn describe_issue_error(error: IssueError(a)) -> String {
  case error {
    InvalidIssue(_) -> "invalid challenge configuration"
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
