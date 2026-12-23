//// Trusted adapter protocol. Applications normally use passwordless.Service.
////
//// That a challenge works once rests on these rules, and the types check none
//// of them. Run `correio/passwordless/store_contract` in the tests of a custom
//// store.
////
//// - Serialize the commands on one challenge, and sample the time after
////   acquiring serialization.
//// - Read one clock, in milliseconds since the Unix epoch, for `now`, `verify`
////   and `revoke`. With any other time a challenge may never expire.
//// - Save the row that `verify_row` or `revoke_row` returns before answering.
//// - Report a failed read or save as a `Fault`, never as a refusal such as
////   `Missing`, and never as a success.
//// - Keep a consumed row until `retain_until`, and any other row at least
////   until `expires_at`. While a row is kept, keep its `status` and
////   `failed_commands` whole: they hold the identities by which a repeated
////   command gets its first answer.
//// - Answer with the receipt `verify_row` returned for the challenge that the
////   command names.
//// - Never replace a stored identifier: an `issue` whose identifier is stored
////   already changes nothing and answers a fault. Replacing it would make a
////   used challenge active again.
////
//// The service sends each `Issue` once. Code that wraps a store must not send it
//// again: once a row is gone, the store cannot know it was used.

import gleam/list

/// Why a store gave no answer. It never says whether the command was written.
pub type Fault {
  Unavailable
  IncompatibleData
}

/// The store holds as many challenges as it may.
pub type Full {
  Full
}

/// Why a challenge was not withdrawn.
pub type RevokeRefusal {
  NoSuchChallenge
  OtherBinding
  AlreadyConsumed
  AlreadyExpired
}

/// Why an attempt was refused.
pub type Refusal {
  Missing
  Expired
  Revoked
  Exhausted
  Consumed
  WrongAnswer
  BindingMismatch
  Malformed
}

pub type Status {
  Active
  Spent(command: String, authenticated_at: Int)
  Withdrawn
  TimedOut
}

pub type Row(a) {
  Row(
    id: String,
    subject: a,
    scope: String,
    purpose: String,
    destination: String,
    verifier: String,
    expires_at: Int,
    retain_until: Int,
    attempts: Int,
    status: Status,
    failed_commands: List(String),
  )
}

pub type Issue(a) {
  Issue(
    id: String,
    subject: a,
    scope: String,
    purpose: String,
    destination: String,
    verifier: String,
    expires_at: Int,
    retain_until: Int,
    attempts: Int,
  )
}

pub type Verify {
  Verify(
    id: String,
    command: String,
    scope: String,
    purpose: String,
    destination: String,
    verifier: String,
  )
}

pub type Revoke {
  Revoke(id: String, scope: String, purpose: String)
}

pub type Receipt(a) {
  Receipt(row: Row(a), authenticated_at: Int)
}

pub type Store(a) {
  Store(
    now: fn() -> Result(Int, Fault),
    issue: fn(Issue(a)) -> Result(Result(Nil, Full), Fault),
    verify: fn(Verify) -> Result(Result(Receipt(a), Refusal), Fault),
    revoke: fn(Revoke) -> Result(Result(Nil, RevokeRefusal), Fault),
    /// Removes one batch of rows past retention, at most 1000, and returns how
    /// many it removed. Repeat until it returns 0 to remove them all.
    cleanup: fn() -> Result(Int, Fault),
  )
}

pub fn issued(command: Issue(a)) -> Row(a) {
  Row(
    command.id,
    command.subject,
    command.scope,
    command.purpose,
    command.destination,
    command.verifier,
    command.expires_at,
    command.retain_until,
    command.attempts,
    Active,
    [],
  )
}

/// Apply only while holding row authority. Time must be read after the lock.
///
/// How a settled challenge ended is disclosed only with proof of its secret.
/// The verifier is compared in constant time before any state is examined. A
/// row that can no longer be spent (consumed, withdrawn, timed out, or past its
/// expiry or retention) answers a wrong verifier as `WrongAnswer` and records
/// nothing. Only the right verifier learns the real refusal, or receives the
/// original receipt when it retries the command that spent the row. Without
/// that proof a caller can still learn that the binding does not match, or that
/// a live challenge has no attempt left.
pub fn verify_row(
  row: Row(a),
  command: Verify,
  now: Int,
) -> #(Row(a), Result(Receipt(a), Refusal)) {
  let proven = constant_equal(row.verifier, command.verifier)
  case
    row.scope == command.scope
    && row.purpose == command.purpose
    && row.destination == command.destination
  {
    False -> #(row, Error(BindingMismatch))
    True ->
      case list.contains(row.failed_commands, command.command) {
        True -> #(row, Error(WrongAnswer))
        False ->
          case row.status == Active && now < row.expires_at, proven {
            True, _ -> verify_live(row, command, now, proven)
            False, False -> #(row, Error(WrongAnswer))
            False, True -> settled(row, command, now)
          }
      }
  }
}

fn verify_live(
  row: Row(a),
  command: Verify,
  now: Int,
  proven: Bool,
) -> #(Row(a), Result(Receipt(a), Refusal)) {
  case row.attempts <= 0, proven {
    True, _ -> #(row, Error(Exhausted))
    False, True -> {
      let next = Row(..row, status: Spent(command.command, now))
      #(next, Ok(Receipt(next, now)))
    }
    False, False -> #(
      Row(..row, attempts: row.attempts - 1, failed_commands: [
        command.command,
        ..row.failed_commands
      ]),
      Error(WrongAnswer),
    )
  }
}

/// The real state of a row that can no longer be spent, for a proven caller.
fn settled(
  row: Row(a),
  command: Verify,
  now: Int,
) -> #(Row(a), Result(Receipt(a), Refusal)) {
  case now >= row.retain_until, row.status {
    True, _ | False, Active -> #(Row(..row, status: TimedOut), Error(Expired))
    False, Spent(id, at) if id == command.command -> #(row, Ok(Receipt(row, at)))
    False, Spent(_, _) -> #(row, Error(Consumed))
    False, TimedOut -> #(row, Error(Expired))
    False, Withdrawn -> #(row, Error(Revoked))
  }
}

pub fn revoke_row(
  row: Row(a),
  command: Revoke,
  now: Int,
) -> #(Row(a), Result(Nil, RevokeRefusal)) {
  case row.scope == command.scope && row.purpose == command.purpose {
    False -> #(row, Error(OtherBinding))
    True ->
      case row.status {
        Spent(_, _) -> #(row, Error(AlreadyConsumed))
        TimedOut -> #(row, Error(AlreadyExpired))
        Withdrawn ->
          case now >= row.retain_until {
            True -> #(Row(..row, status: TimedOut), Error(AlreadyExpired))
            False -> #(row, Ok(Nil))
          }
        Active ->
          case now >= row.expires_at {
            True -> #(Row(..row, status: TimedOut), Error(AlreadyExpired))
            False -> #(Row(..row, status: Withdrawn), Ok(Nil))
          }
      }
  }
}

@external(erlang, "correio_auth_ffi", "constant_equal")
fn constant_equal(a: String, b: String) -> Bool
