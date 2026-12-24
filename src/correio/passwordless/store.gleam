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
//// - Keep every row at least until `expires_at`. While a row is kept, keep its
////   `status` and `failed_commands` whole: they hold the identities by which a
////   repeated command gets its first answer.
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

/// Why an answer was refused.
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
/// How a challenge ended is disclosed only with proof of its secret. The
/// verifier is compared in constant time before any state is examined.
///
/// A wrong verifier cannot tell a consumed row from an unused one. Until the row
/// expires, both record it and answer `WrongAnswer`. Once no attempt is left,
/// both answer `Exhausted` to every command that they have not recorded as
/// wrong. A recorded one gets `WrongAnswer` again. A consumed row counts because it still
/// returns its receipt to the command that spent it: without the count, that
/// receipt could be reached by guessing. A row that is withdrawn, timed out, or
/// past its expiry gives no receipt. It answers `WrongAnswer` and records
/// nothing.
///
/// A wrong verifier under the identity of the command that spent the row is not
/// recorded, so each presented answer needs its own identity.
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
          case row.status {
            Active | Spent(_, _) if now < row.expires_at ->
              judge(row, command, now, proven)
            Withdrawn if proven && now < row.retain_until -> #(
              row,
              Error(Revoked),
            )
            _ if proven -> #(Row(..row, status: TimedOut), Error(Expired))
            _ -> #(row, Error(WrongAnswer))
          }
      }
  }
}

/// Judges an answer to a consumed or unused row that has not expired.
fn judge(
  row: Row(a),
  command: Verify,
  now: Int,
  proven: Bool,
) -> #(Row(a), Result(Receipt(a), Refusal)) {
  case row.attempts <= 0, proven, row.status {
    True, _, _ -> #(row, Error(Exhausted))
    False, True, Spent(id, at) if id == command.command -> #(
      row,
      Ok(Receipt(row, at)),
    )
    False, True, Spent(_, _) -> #(row, Error(Consumed))
    False, True, _ -> {
      let next = Row(..row, status: Spent(command.command, now))
      #(next, Ok(Receipt(next, now)))
    }
    False, False, Spent(id, _) if id == command.command -> #(
      row,
      Error(WrongAnswer),
    )
    False, False, _ -> #(
      Row(..row, attempts: row.attempts - 1, failed_commands: [
        command.command,
        ..row.failed_commands
      ]),
      Error(WrongAnswer),
    )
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
