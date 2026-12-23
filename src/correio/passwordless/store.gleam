//// Trusted adapter protocol. Applications normally use passwordless.Service.
//// Implementations must serialize each command, sample milliseconds since Unix
//// epoch after acquiring serialization, and return Uncertain for a write that
//// may have happened without being acknowledged.
////
//// An incarnation names one lifetime of a store's rows. A store whose rows do
//// not survive a restart starts each lifetime with a new, unguessable
//// incarnation, and refuses an `Issue` stamped with another incarnation as
//// `IssueExpired`. A recovered issue therefore never inserts a challenge into a
//// store that lost the row it may have written.

import gleam/list

/// A definite failure: the store wrote nothing.
pub type Fault {
  Unavailable
  Capacity
  IncompatibleData
  IssueExpired
  IdentityCollision
}

/// Why a command that writes failed. Only a write can be uncertain, so a read
/// returns a `Fault`.
pub type WriteFault {
  /// The command wrote nothing.
  Failed(Fault)
  /// The command may have written, but its acknowledgement was lost.
  Uncertain
}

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

/// A store's current time and incarnation, read together.
pub type Instant {
  Instant(milliseconds: Int, incarnation: String)
}

/// The row to insert, active and with its full attempt budget, and the
/// incarnation of the store whose clock dated it.
pub type Issue(a) {
  Issue(row: Row(a), incarnation: String)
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
    now: fn() -> Result(Instant, Fault),
    issue: fn(Issue(a)) -> Result(Row(a), WriteFault),
    verify: fn(Verify) -> Result(Result(Receipt(a), Refusal), WriteFault),
    revoke: fn(Revoke) -> Result(Result(Nil, Refusal), WriteFault),
    /// Removes one batch of rows past retention, at most 1000, and returns how
    /// many it removed. Repeat until it returns 0 to remove them all.
    cleanup: fn() -> Result(Int, WriteFault),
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
) -> #(Row(a), Result(Nil, Refusal)) {
  case row.scope == command.scope && row.purpose == command.purpose {
    False -> #(row, Error(BindingMismatch))
    True ->
      case row.status {
        Spent(_, _) -> #(row, Error(Consumed))
        TimedOut -> #(row, Error(Expired))
        Withdrawn ->
          case now >= row.retain_until {
            True -> #(Row(..row, status: TimedOut), Error(Expired))
            False -> #(row, Ok(Nil))
          }
        Active ->
          case now >= row.expires_at {
            True -> #(Row(..row, status: TimedOut), Error(Expired))
            False -> #(Row(..row, status: Withdrawn), Ok(Nil))
          }
      }
  }
}

@external(erlang, "correio_auth_ffi", "constant_equal")
fn constant_equal(a: String, b: String) -> Bool

/// The answer to an issue command whose row the store already holds. Read `now`
/// while holding row authority. The command recovers its own row, whatever
/// attempts or settlement the row has recorded since, until retention ends.
pub fn replay_issue(
  row: Row(a),
  command: Issue(a),
  now: Int,
) -> Result(Row(a), Fault) {
  case same_issue(row, command), now < row.retain_until {
    False, _ -> Error(IdentityCollision)
    True, False -> Error(IssueExpired)
    True, True -> Ok(row)
  }
}

/// The stored row without what verification and revocation recorded on it is
/// the row that was issued, including its native subject.
fn same_issue(row: Row(a), command: Issue(a)) -> Bool {
  let attempts = row.attempts + list.length(row.failed_commands)
  Row(..row, attempts:, status: Active, failed_commands: []) == command.row
}
