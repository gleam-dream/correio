//// Passwordless challenge rules as pure functions over a value.
////
//// Use this module when the application's runtime already owns storage, the
//// clock, and identifiers, such as a durable workflow engine. It performs no
//// I/O: the caller supplies the challenge identifier, the answer, the subject,
//// and the current time, and keeps the returned challenge wherever it keeps
//// its own state. `correio/passwordless` applies the same rules through an
//// injected store.
////
//// ```gleam
//// let assert Ok(config) = challenge.new("my-app", "login", key)
//// let assert Ok(issued) =
////   challenge.issue(config, id:, subject:, destination:, answer:, now:)
//// // ...deliver the answer; later, with the stored challenge:
//// let #(next, verdict) =
////   challenge.verify(config, issued, command:, destination:, answer:, now:)
//// // Store `next` atomically with acting on `verdict`.
//// ```
////
//// ## The caller's obligations
////
//// - One successful verification holds only if the caller serializes the
////   operations on one challenge and stores the returned challenge atomically
////   with acting on the verdict. Two verifications applied to the same stored
////   value, or a verdict acted on without storing its challenge, can each
////   succeed.
//// - `now` is milliseconds since the Unix epoch, read after the caller holds
////   the challenge's serialization. A time read earlier can authorize an
////   expired challenge.
//// - A command identifier names one verification attempt. A retry of the same
////   attempt reuses it, and receives the original outcome; a new attempt uses
////   a new identifier.
//// - Challenge identifiers and answers can be derived or generated. An answer
////   must carry enough randomness for its purpose: `random_token` and
////   `random_code` generate the same answers as the store-backed service.
//// - Keep the key secret and stable for the lifetime of outstanding
////   challenges.
////
//// ## Keeping a challenge
////
//// `to_stored` gives a challenge as a plain `store.Row`: strings, integers,
//// the subject, and a small status type, which any storage can encode.
//// `from_stored` reads one back and refuses a value that is malformed or was
//// issued for another scope or purpose. The stored form holds the keyed
//// verifier of the answer, never the answer; together with the key it decides
//// verification, so keep it as protected as a challenge store's rows.

import correio/internal/challenge_core as core
import correio/passwordless/store
import gleam/list
import gleam/result

/// A validated scope, purpose, signing key, and policy.
pub opaque type Config {
  Config(core: core.Config)
}

pub type ConfigError {
  InvalidBinding
  WeakKey
  InvalidPolicy
  InvalidCodeLength
}

/// Why a stored challenge was refused.
pub type StoredError {
  /// Issued for another scope or purpose than the configuration's.
  ForeignBinding
  MalformedId
  MalformedDestination
  /// Not a keyed verifier: 64 uppercase hexadecimal characters.
  MalformedVerifier
  /// Expiry is not before retention, or retention lasts more than 30 days.
  InconsistentTimes
  /// Attempts or recorded wrong commands are out of bounds, malformed, or
  /// repeated.
  InconsistentAttempts
  /// A consumption that is malformed, at or after expiry, or by a command
  /// recorded as wrong.
  InconsistentStatus
}

pub type IssueError {
  InvalidId
  InvalidDestination
  InvalidAnswer
}

/// One challenge and its state. Only `issue` and a checked `from_stored`
/// create one, and only `verify` and `revoke` change it. It holds the keyed
/// verifier of its answer, never the answer.
pub opaque type Challenge(a) {
  Challenge(row: store.Row(a))
}

/// Evidence of one confirmed consumption.
pub opaque type Verified(a) {
  Verified(receipt: store.Receipt(a))
}

/// The key must contain 32 through 4096 cryptographically random bytes. Scope
/// and purpose are nonempty, at most 320 bytes, and exclude null and line
/// breaks. The default policy is ten minutes of validity, five wrong answers,
/// and one day of retention beyond validity.
pub fn new(
  scope: String,
  purpose: String,
  key: BitArray,
) -> Result(Config, ConfigError) {
  core.new(scope, purpose, key)
  |> result.map(Config)
  |> result.map_error(config_error)
}

/// Milliseconds. TTL is bounded at 24h, attempts at 100, retention at 30 days.
pub fn with_policy(
  config: Config,
  ttl_ms: Int,
  max_attempts: Int,
  retention_ms: Int,
) -> Result(Config, ConfigError) {
  core.with_policy(config.core, ttl_ms, max_attempts, retention_ms)
  |> result.map(Config)
  |> result.map_error(config_error)
}

/// A new active challenge. Nothing is read from the clock or generated: the
/// identifier, answer, and time come from the caller. The identifier is
/// nonempty, at most 320 bytes, and free of null and line breaks; the answer
/// is 1 through 128 bytes.
pub fn issue(
  config: Config,
  id id: String,
  subject subject: a,
  destination destination: String,
  answer answer: String,
  now now: Int,
) -> Result(Challenge(a), IssueError) {
  case
    core.valid_binding(id),
    core.valid_binding(destination),
    answer != "" && core.valid_answer(answer)
  {
    False, _, _ -> Error(InvalidId)
    _, False, _ -> Error(InvalidDestination)
    _, _, False -> Error(InvalidAnswer)
    True, True, True ->
      core.issue_command(config.core, id, subject, destination, answer, now, "")
      |> store.issued
      |> Challenge
      |> Ok
  }
}

/// Checks an answer against the trusted current destination. The secret is
/// proven in constant time before any state is disclosed: a wrong answer to
/// a consumed, revoked, or expired challenge is refused as `WrongAnswer` and
/// changes nothing. A wrong answer on an active challenge spends one attempt;
/// a right one consumes it. A retry of the consuming command returns the
/// original receipt while retention lasts.
///
/// Store the returned challenge atomically with acting on the result.
pub fn verify(
  config: Config,
  challenge: Challenge(a),
  command command: String,
  destination destination: String,
  answer answer: String,
  now now: Int,
) -> #(Challenge(a), Result(Verified(a), store.Refusal)) {
  case
    core.valid_binding(command)
    && core.valid_binding(destination)
    && core.valid_answer(answer)
  {
    False -> #(challenge, Error(store.Malformed))
    True -> {
      let request =
        core.verify_command(
          config.core,
          challenge.row.id,
          command,
          destination,
          answer,
        )
      let #(row, result) = store.verify_row(challenge.row, request, now)
      #(Challenge(row), result.map(result, Verified))
    }
  }
}

/// Withdraws an active challenge. Revoking a withdrawn challenge again is
/// accepted; a consumed or expired one is refused.
///
/// Store the returned challenge atomically with acting on the result.
pub fn revoke(
  config: Config,
  challenge: Challenge(a),
  now now: Int,
) -> #(Challenge(a), Result(Nil, store.Refusal)) {
  let #(row, result) =
    store.revoke_row(
      challenge.row,
      core.revoke_command(config.core, challenge.row.id),
      now,
    )
  #(Challenge(row), result)
}

/// The challenge as plain data, for the caller's storage. It contains the
/// keyed verifier of the answer, never the answer.
pub fn to_stored(challenge: Challenge(a)) -> store.Row(a) {
  challenge.row
}

/// A stored challenge read back, after checking everything that can be
/// checked without the answer: its binding to this configuration's scope and
/// purpose, the shape of its identifier, destination, and verifier, the order
/// of expiry and retention, its attempt accounting, and its status. Attempts
/// are checked against the policy's range (at most 100), not the current
/// policy, so a policy change does not strand outstanding challenges.
pub fn from_stored(
  config: Config,
  stored: store.Row(a),
) -> Result(Challenge(a), StoredError) {
  let attempts_ok =
    stored.attempts >= 0
    && stored.attempts + list.length(stored.failed_commands) <= 100
    && list.all(stored.failed_commands, core.valid_binding)
    && list.length(list.unique(stored.failed_commands))
    == list.length(stored.failed_commands)
  let status_ok = case stored.status {
    store.Spent(command, at) ->
      core.valid_binding(command)
      && at < stored.expires_at
      && !list.contains(stored.failed_commands, command)
    store.Active | store.Withdrawn | store.TimedOut -> True
  }
  case
    stored.scope == config.core.scope && stored.purpose == config.core.purpose
  {
    False -> Error(ForeignBinding)
    True ->
      case
        core.valid_binding(stored.id),
        core.valid_binding(stored.destination),
        core.valid_verifier(stored.verifier),
        stored.expires_at < stored.retain_until
        && stored.retain_until - stored.expires_at <= 2_592_000_000,
        attempts_ok,
        status_ok
      {
        False, _, _, _, _, _ -> Error(MalformedId)
        _, False, _, _, _, _ -> Error(MalformedDestination)
        _, _, False, _, _, _ -> Error(MalformedVerifier)
        _, _, _, False, _, _ -> Error(InconsistentTimes)
        _, _, _, _, False, _ -> Error(InconsistentAttempts)
        _, _, _, _, _, False -> Error(InconsistentStatus)
        True, True, True, True, True, True -> Ok(Challenge(stored))
      }
  }
}

pub fn id(challenge: Challenge(a)) -> String {
  challenge.row.id
}

pub fn expires_at(challenge: Challenge(a)) -> Int {
  challenge.row.expires_at
}

/// After this time the challenge only refuses, so the caller may discard it.
pub fn retain_until(challenge: Challenge(a)) -> Int {
  challenge.row.retain_until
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

/// The challenge identifier; use it as the idempotency identity of the
/// application's session publication.
pub fn verification_id(evidence: Verified(a)) -> String {
  evidence.receipt.row.id
}

/// Impure: 256 bits of cryptographic randomness, URL-safe.
pub fn random_id() -> String {
  core.random_token()
}

/// Impure: a magic-link answer of 256 bits of cryptographic randomness.
pub fn random_token() -> String {
  core.random_token()
}

/// Impure: an unbiased email code of 6 through 10 digits.
pub fn random_code(digits: Int) -> Result(String, ConfigError) {
  case core.valid_code_length(digits) {
    True -> Ok(core.random_code(digits))
    False -> Error(InvalidCodeLength)
  }
}

fn config_error(invalid: core.Invalid) -> ConfigError {
  case invalid {
    core.Binding -> InvalidBinding
    core.Key -> WeakKey
    core.Policy -> InvalidPolicy
  }
}
