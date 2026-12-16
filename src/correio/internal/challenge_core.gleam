//// The challenge rules shared by `correio/challenge` and
//// `correio/passwordless`: input bounds, policy bounds, the keyed verifier,
//// and the construction of store commands. Not public API.
////
//// The state transitions themselves are `store.verify_row` and
//// `store.revoke_row`, which store adapters also apply.

import correio/passwordless/store
import gleam/bit_array
import gleam/list
import gleam/string

/// A validated binding, key and policy.
pub type Config {
  Config(
    scope: String,
    purpose: String,
    key: BitArray,
    ttl_ms: Int,
    attempts: Int,
    retention_ms: Int,
  )
}

pub type Invalid {
  Binding
  Key
  Policy
}

pub fn new(
  scope: String,
  purpose: String,
  key: BitArray,
) -> Result(Config, Invalid) {
  case
    valid_binding(scope) && valid_binding(purpose),
    bit_size(key) >= 256 && bit_size(key) <= 32_768 && bit_size(key) % 8 == 0
  {
    False, _ -> Error(Binding)
    _, False -> Error(Key)
    True, True -> Ok(Config(scope, purpose, key, 600_000, 5, 86_400_000))
  }
}

pub fn with_policy(
  config: Config,
  ttl_ms: Int,
  max_attempts: Int,
  retention_ms: Int,
) -> Result(Config, Invalid) {
  case
    ttl_ms > 0
    && ttl_ms <= 86_400_000
    && max_attempts > 0
    && max_attempts <= 100
    && retention_ms > 0
    && retention_ms <= 2_592_000_000
  {
    True -> Ok(Config(..config, ttl_ms:, attempts: max_attempts, retention_ms:))
    False -> Error(Policy)
  }
}

/// Nonempty, at most 320 bytes, and free of line breaks and null characters.
pub fn valid_binding(value: String) -> Bool {
  bit_array.byte_size(bit_array.from_string(value)) > 0
  && bit_array.byte_size(bit_array.from_string(value)) <= 320
  && !string.contains(value, "\r")
  && !string.contains(value, "\n")
  && !string.contains(value, "\u{0000}")
}

/// A presented answer longer than 128 bytes is malformed.
pub fn valid_answer(value: String) -> Bool {
  bit_array.byte_size(bit_array.from_string(value)) <= 128
}

/// The shape `keyed_verifier` produces: 64 uppercase hexadecimal characters.
pub fn valid_verifier(value: String) -> Bool {
  string.length(value) == 64
  && string.to_utf_codepoints(value)
  |> list.all(fn(point) {
    let code = string.utf_codepoint_to_int(point)
    { code >= 48 && code <= 57 } || { code >= 65 && code <= 70 }
  })
}

pub fn valid_code_length(digits: Int) -> Bool {
  digits >= 6 && digits <= 10
}

/// The issue command for a challenge whose identifier, answer, and time the
/// caller supplies.
pub fn issue_command(
  config: Config,
  id: String,
  subject: a,
  destination: String,
  answer: String,
  now: Int,
  incarnation: String,
) -> store.Issue(a) {
  store.Issue(
    id,
    subject,
    config.scope,
    config.purpose,
    destination,
    verifier(config, id, destination, answer),
    now + config.ttl_ms,
    now + config.ttl_ms + config.retention_ms,
    config.attempts,
    incarnation,
  )
}

pub fn verify_command(
  config: Config,
  id: String,
  command: String,
  destination: String,
  answer: String,
) -> store.Verify {
  store.Verify(
    id,
    command,
    config.scope,
    config.purpose,
    destination,
    verifier(config, id, destination, answer),
  )
}

pub fn revoke_command(config: Config, id: String) -> store.Revoke {
  store.Revoke(id, config.scope, config.purpose)
}

fn verifier(
  config: Config,
  id: String,
  destination: String,
  answer: String,
) -> String {
  // Stable verifier domain: package renaming must preserve outstanding answers.
  keyed_verifier(config.key, [
    "ecarta-passwordless-v1",
    config.scope,
    config.purpose,
    id,
    destination,
    answer,
  ])
}

@external(erlang, "correio_auth_ffi", "valid_id")
pub fn valid_id(value: String) -> Bool

@external(erlang, "correio_auth_ffi", "random_token")
pub fn random_token() -> String

@external(erlang, "correio_auth_ffi", "random_code")
pub fn random_code(digits: Int) -> String

@external(erlang, "correio_auth_ffi", "keyed_verifier")
fn keyed_verifier(key: BitArray, fields: List(String)) -> String

@external(erlang, "erlang", "bit_size")
fn bit_size(value: BitArray) -> Int
