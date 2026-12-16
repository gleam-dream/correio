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

import correio/internal/challenge_core as core
import correio/passwordless/store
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

pub type IssueError {
  InvalidId
  InvalidDestination
  InvalidAnswer
}

/// One challenge and its state. Only `issue` creates one, and only `verify`
/// and `revoke` change it. It holds the keyed verifier of its answer, never
/// the answer.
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
