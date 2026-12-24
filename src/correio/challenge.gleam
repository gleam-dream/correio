//// Passwordless challenge rules as pure functions over a value.
////
//// Use this module when the application's runtime already owns storage, the
//// clock, and identifiers, such as a durable workflow engine. It performs no
//// I/O: the caller supplies the challenge identifier, the answer, the subject,
//// and the current time, and keeps the returned challenge wherever it keeps
//// its own state. `correio/passwordless` is a layer over these functions: it
//// generates identifiers and answers, reads the time from an injected store,
//// and lets the store hold and serialize the challenge.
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
////   a new identifier. Never present another answer under the identifier that
////   consumed the challenge: a wrong one is not counted, so guessing would have
////   no limit.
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

import correio/passwordless/store
import gleam/bit_array
import gleam/bool
import gleam/list
import gleam/result
import gleam/string

/// A validated scope, purpose, signing key, and policy.
///
/// Printing a configuration, or a value that holds one, does not show the key.
/// Code that inspects a function's captured values can still read it.
pub opaque type Config {
  Config(
    scope: String,
    purpose: String,
    /// Signs with the key. A field with the key itself would be printed by
    /// every log line and crash report that shows a value holding this one.
    sign: fn(List(String)) -> String,
    ttl_ms: Int,
    attempts: Int,
    retention_ms: Int,
  )
}

pub type ConfigError {
  InvalidBinding
  WeakKey
  InvalidPolicy
}

/// The length of an email code.
pub type CodeLength {
  SixDigits
  SevenDigits
  EightDigits
  NineDigits
  TenDigits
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
  /// repeated, or together account for no attempt at all.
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

const most_attempts = 100

/// 30 days.
const max_retention_ms = 2_592_000_000

/// The key must contain 32 through 4096 cryptographically random bytes. Scope
/// and purpose are nonempty, at most 320 bytes, and exclude null and line
/// breaks. The default policy is ten minutes of validity, five wrong answers,
/// and one day of retention beyond validity.
pub fn new(
  scope: String,
  purpose: String,
  key: BitArray,
) -> Result(Config, ConfigError) {
  case
    valid_binding(scope) && valid_binding(purpose),
    bit_array.byte_size(key) >= 32
    && bit_array.byte_size(key) <= 4096
    && bit_array.bit_size(key) % 8 == 0
  {
    False, _ -> Error(InvalidBinding)
    _, False -> Error(WeakKey)
    True, True ->
      Ok(Config(
        scope:,
        purpose:,
        sign: keyed_verifier(key, _),
        ttl_ms: 600_000,
        attempts: 5,
        retention_ms: 86_400_000,
      ))
  }
}

/// Milliseconds. TTL is bounded at 24h, attempts at 100, retention at 30 days.
pub fn with_policy(
  config: Config,
  ttl_ms: Int,
  max_attempts: Int,
  retention_ms: Int,
) -> Result(Config, ConfigError) {
  case
    ttl_ms > 0
    && ttl_ms <= 86_400_000
    && max_attempts > 0
    && max_attempts <= most_attempts
    && retention_ms > 0
    && retention_ms <= max_retention_ms
  {
    True -> Ok(Config(..config, ttl_ms:, attempts: max_attempts, retention_ms:))
    False -> Error(InvalidPolicy)
  }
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
  // Checked before signing, so an oversized value is not hashed.
  case
    valid_binding(id),
    valid_binding(destination),
    answer != "" && valid_answer(answer)
  {
    False, _, _ -> Error(InvalidId)
    _, False, _ -> Error(InvalidDestination)
    _, _, False -> Error(InvalidAnswer)
    True, True, True ->
      terms(config, id, subject, destination, answer, now)
      |> result.map(fn(terms) { Challenge(store.issued(terms)) })
      |> result.replace_error(InvalidDestination)
  }
}

/// The terms of a new challenge, or an error for an invalid destination.
@internal
pub fn terms(
  config: Config,
  id: String,
  subject: a,
  destination: String,
  answer: String,
  now: Int,
) -> Result(store.Terms(a), Nil) {
  case valid_binding(destination) {
    False -> Error(Nil)
    True ->
      Ok(store.Terms(
        id:,
        subject:,
        scope: config.scope,
        purpose: config.purpose,
        destination:,
        verifier: verifier(config, id, destination, answer),
        expires_at: now + config.ttl_ms,
        retain_until: now + config.ttl_ms + config.retention_ms,
        max_attempts: config.attempts,
      ))
  }
}

/// Checks an answer against the trusted current destination. The answer is
/// compared in constant time before the state is examined: a wrong answer to
/// a revoked or expired challenge is refused as `WrongAnswer` and changes
/// nothing. Until a challenge expires, consumed or not, a wrong answer spends
/// one attempt. Once none is left, every new command is refused as `Exhausted`,
/// also with the right answer. A command that was refused as `WrongAnswer` gets
/// that refusal again and spends nothing. A right answer consumes an active
/// challenge, and a retry of the consuming command returns the original receipt.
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
    verify_command(config, challenge.row.terms.id, command, destination, answer)
  {
    Error(refusal) -> #(challenge, Error(refusal))
    Ok(request) -> {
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
) -> #(Challenge(a), Result(Nil, store.RevokeRefusal)) {
  let #(row, result) =
    store.revoke_row(
      challenge.row,
      revoke_command(config, challenge.row.terms.id),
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
  let terms = stored.terms
  let attempts_ok =
    terms.max_attempts >= 1
    && terms.max_attempts <= most_attempts
    && store.remaining_attempts(stored) >= 0
    && list.all(stored.failed_commands, valid_binding)
    && list.length(list.unique(stored.failed_commands))
    == list.length(stored.failed_commands)
  let status_ok = case stored.status {
    store.Spent(command, at) ->
      valid_binding(command)
      && at < terms.expires_at
      && !list.contains(stored.failed_commands, command)
    store.Active | store.Withdrawn | store.TimedOut -> True
  }
  case terms.scope == config.scope && terms.purpose == config.purpose {
    False -> Error(ForeignBinding)
    True ->
      case
        valid_binding(terms.id),
        valid_binding(terms.destination),
        valid_verifier(terms.verifier),
        terms.expires_at < terms.retain_until
        && terms.retain_until - terms.expires_at <= max_retention_ms,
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
  challenge.row.terms.id
}

pub fn expires_at(challenge: Challenge(a)) -> Int {
  challenge.row.terms.expires_at
}

/// After this time the challenge only refuses, so the caller may discard it.
pub fn retain_until(challenge: Challenge(a)) -> Int {
  challenge.row.terms.retain_until
}

pub fn subject(evidence: Verified(a)) -> a {
  evidence.receipt.terms.subject
}

pub fn destination(evidence: Verified(a)) -> String {
  evidence.receipt.terms.destination
}

pub fn scope(evidence: Verified(a)) -> String {
  evidence.receipt.terms.scope
}

pub fn purpose(evidence: Verified(a)) -> String {
  evidence.receipt.terms.purpose
}

pub fn authenticated_at(evidence: Verified(a)) -> Int {
  evidence.receipt.authenticated_at
}

/// The challenge identifier; use it as the idempotency identity of the
/// application's session publication.
pub fn verification_id(evidence: Verified(a)) -> String {
  evidence.receipt.terms.id
}

/// Impure: 256 bits of cryptographic randomness, URL-safe.
pub fn random_id() -> String {
  random_bytes_token()
}

/// Impure: a magic-link answer of 256 bits of cryptographic randomness.
pub fn random_token() -> String {
  random_bytes_token()
}

/// Impure: an unbiased email code.
pub fn random_code(length: CodeLength) -> String {
  random_digits(case length {
    SixDigits -> 6
    SevenDigits -> 7
    EightDigits -> 8
    NineDigits -> 9
    TenDigits -> 10
  })
}

// Below the public surface: what `correio/passwordless` needs to apply these
// rules through a store that holds and serializes the challenge. The store
// applies `store.verify_row` and `store.revoke_row` to its locked row, the
// same transitions `verify` and `revoke` apply to a value.

/// The store command for one verification attempt on challenge `id`, or
/// `Malformed` for input `verify` would refuse.
@internal
pub fn verify_command(
  config: Config,
  id: String,
  command: String,
  destination: String,
  answer: String,
) -> Result(store.Verify, store.Refusal) {
  case
    valid_binding(command) && valid_binding(destination) && valid_answer(answer)
  {
    False -> Error(store.Malformed)
    True ->
      Ok(store.Verify(
        id:,
        command:,
        scope: config.scope,
        purpose: config.purpose,
        destination:,
        verifier: verifier(config, id, destination, answer),
      ))
  }
}

/// The command of one browser with one answer. Its identity is derived from
/// `browser` and the keyed verifier, so asking again is the same command. The
/// verifier covers the challenge, destination, scope and purpose.
@internal
pub fn browser_command(
  config: Config,
  id: String,
  destination: String,
  answer: String,
  browser: String,
) -> Result(store.Verify, store.Refusal) {
  let size = bit_array.byte_size(bit_array.from_string(browser))
  // Checked before signing, so an oversized value is not hashed.
  use <- bool.guard(
    size < 22
      || !valid_binding(browser)
      || !valid_binding(destination)
      || !valid_answer(answer),
    Error(store.Malformed),
  )
  // The PostgreSQL table holds identities of 43 characters, here 172 bits.
  let command =
    ["correio-command-v1", browser, verifier(config, id, destination, answer)]
    |> config.sign
    |> string.slice(0, 43)
  verify_command(config, id, command, destination, answer)
}

/// The store command that revokes challenge `id`.
@internal
pub fn revoke_command(config: Config, id: String) -> store.Revoke {
  store.Revoke(id:, scope: config.scope, purpose: config.purpose)
}

/// Evidence from a consumption the store confirmed.
@internal
pub fn verified(receipt: store.Receipt(a)) -> Verified(a) {
  Verified(receipt)
}

/// Nonempty, at most 320 bytes, and free of line breaks and null characters.
fn valid_binding(value: String) -> Bool {
  let size = bit_array.byte_size(bit_array.from_string(value))
  size > 0
  && size <= 320
  && !string.contains(value, "\r")
  && !string.contains(value, "\n")
  && !string.contains(value, "\u{0000}")
}

/// A presented answer longer than 128 bytes is malformed.
fn valid_answer(value: String) -> Bool {
  bit_array.byte_size(bit_array.from_string(value)) <= 128
}

/// The shape `keyed_verifier` produces: 64 uppercase hexadecimal characters.
fn valid_verifier(value: String) -> Bool {
  string.length(value) == 64
  && string.to_utf_codepoints(value)
  |> list.all(fn(point) {
    let code = string.utf_codepoint_to_int(point)
    { code >= 48 && code <= 57 } || { code >= 65 && code <= 70 }
  })
}

fn verifier(
  config: Config,
  id: String,
  destination: String,
  answer: String,
) -> String {
  // Stable verifier domain: package renaming must preserve outstanding answers.
  config.sign([
    "ecarta-passwordless-v1",
    config.scope,
    config.purpose,
    id,
    destination,
    answer,
  ])
}

@external(erlang, "correio_auth_ffi", "random_token")
fn random_bytes_token() -> String

@external(erlang, "correio_auth_ffi", "random_code")
fn random_digits(digits: Int) -> String

@external(erlang, "correio_auth_ffi", "keyed_verifier")
fn keyed_verifier(key: BitArray, fields: List(String)) -> String
