//// The ecarta_challenges table name is retained for stored challenge compatibility.
//// Durable semantic store. The caller owns the pool and application subject codec.
//// Times are Unix milliseconds. SQL identifiers are fixed; values are parameters.

import correio/passwordless/store
import gleam/bool
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import pog

/// How the application's subject is written to a row and read back.
///
/// `decode` answers `Error(Nil)` for a text it cannot read, and the store then
/// answers `IncompatibleData`. Neither function may panic: a panic looks like
/// a database that does not answer, `Unavailable`.
pub type Codec(a) {
  Codec(encode: fn(a) -> String, decode: fn(String) -> Result(a, Nil))
}

pub type ConfigError {
  InvalidTimeout
}

pub fn new(pool: process.Name(pog.Message), codec: Codec(a)) -> store.Store(a) {
  configured(pog.named_connection(pool), codec, 5000)
}

/// Query deadlines bound lock waits and exchanges. A statement that times out
/// is `Unavailable`.
pub fn with_timeout(
  pool: process.Name(pog.Message),
  codec: Codec(a),
  timeout_ms: Int,
) -> Result(store.Store(a), ConfigError) {
  use timeout <- result.map(valid_timeout(timeout_ms))
  configured(pog.named_connection(pool), codec, timeout)
}

fn valid_timeout(timeout_ms: Int) -> Result(Int, ConfigError) {
  case timeout_ms > 0 && timeout_ms <= 60_000 {
    True -> Ok(timeout_ms)
    False -> Error(InvalidTimeout)
  }
}

fn configured(
  db: pog.Connection,
  codec: Codec(a),
  timeout: Int,
) -> store.Store(a) {
  store.Store(
    now: fn() { protect(fn() { now(db, timeout) }) },
    issue: fn(terms) { protect(fn() { issue(db, codec, timeout, terms) }) },
    verify: fn(command) {
      transition(
        db,
        codec,
        timeout,
        command.id,
        store.verify_row,
        command,
        store.Missing,
      )
    },
    revoke: fn(command) {
      transition(
        db,
        codec,
        timeout,
        command.id,
        store.revoke_row,
        command,
        store.NoSuchChallenge,
      )
    },
  )
}

/// Why `cleanup` did not remove every row.
pub type CleanupError {
  /// Nothing was removed.
  CleanupNotStarted(ConfigError)
  /// A statement gave no answer. The statements before it removed `removed`
  /// rows. The last one may have removed up to 1000 more.
  CleanupStopped(removed: Int, fault: store.Fault)
}

/// Removes every row whose retention ended before the call, and returns how
/// many. Run it on a schedule: a row that stays is already refused, but it still
/// holds an email address.
///
/// It removes at most 1000 rows in each statement, and each statement commits
/// by itself, so requests run in between. `timeout_ms` bounds each statement,
/// from 1 to 60000. After `CleanupStopped` with `Unavailable`, call it again. A
/// row that another command holds is left for the next call.
pub fn cleanup(
  pool: process.Name(pog.Message),
  timeout_ms: Int,
) -> Result(Int, CleanupError) {
  use timeout <- result.try(
    valid_timeout(timeout_ms) |> result.map_error(CleanupNotStarted),
  )
  let db = pog.named_connection(pool)
  // One end for all batches, so rows that end meanwhile cannot prolong the call.
  use end <- result.try(
    protect(fn() { now(db, timeout) })
    |> result.map_error(CleanupStopped(0, _)),
  )
  remove_batches(db, timeout, end, 0)
}

const cleanup_batch = 1000

fn remove_batches(
  db: pog.Connection,
  timeout: Int,
  end: Int,
  removed: Int,
) -> Result(Int, CleanupError) {
  case protect(fn() { remove_batch(db, timeout, end) }) {
    Error(fault) -> Error(CleanupStopped(removed, fault))
    Ok(count) if count < cleanup_batch -> Ok(removed + count)
    Ok(count) -> remove_batches(db, timeout, end, removed + count)
  }
}

fn remove_batch(
  db: pog.Connection,
  timeout: Int,
  end: Int,
) -> Result(Int, store.Fault) {
  pog.query(
    "with expired as (select id from ecarta_challenges
      where retain_until_ms <= $1
      order by retain_until_ms limit $2 for update skip locked)
      delete from ecarta_challenges c using expired e where c.id = e.id",
  )
  |> pog.timeout(timeout)
  |> pog.parameter(pog.int(end))
  |> pog.parameter(pog.int(cleanup_batch))
  |> pog.execute(db)
  |> result.map(fn(rows) { rows.count })
  |> result.map_error(fault)
}

/// Applies a row transition to the locked challenge `id` in one transaction.
fn transition(
  db: pog.Connection,
  codec: Codec(a),
  timeout: Int,
  id: String,
  apply: fn(store.Row(a), command, Int) ->
    #(store.Row(a), Result(reply, refusal)),
  command: command,
  missing: refusal,
) -> Result(Result(reply, refusal), store.Fault) {
  use connection <- transaction(db, timeout)
  use found <- result.try(find_locked(connection, codec, id))
  case found {
    None -> Ok(Error(missing))
    Some(row) -> {
      use time <- result.try(now(connection, timeout))
      let #(next, reply) = apply(row, command, time)
      use _ <- result.try(save_transition(connection, row, next))
      Ok(reply)
    }
  }
}

/// Idempotent initial schema. Run explicitly during deployment, never per request.
pub fn migrate(db: pog.Connection) -> Result(Nil, store.Fault) {
  protect(fn() { migrate_schema(db) })
}

fn migrate_schema(db: pog.Connection) -> Result(Nil, store.Fault) {
  use _ <- result.try(
    pog.query(
      "create table if not exists ecarta_challenges (
    id text primary key check (length(id) = 43),
    subject text not null,
    scope text not null check (octet_length(scope) between 1 and 320),
    purpose text not null check (octet_length(purpose) between 1 and 320),
    destination text not null check (octet_length(destination) between 1 and 320),
    verifier text not null check (length(verifier) = 64),
    expires_at_ms bigint not null,
    retain_until_ms bigint not null check (retain_until_ms > expires_at_ms),
    attempts integer not null check (attempts between 0 and 100),
    status text not null check (status in ('active', 'spent', 'withdrawn', 'expired')),
    consumed_command text,
    authenticated_at_ms bigint,
    failed_commands text[] not null default '{}',
    check (cardinality(failed_commands) + attempts between 1 and 100),
    check ((status = 'spent' and consumed_command is not null and length(consumed_command) = 43 and authenticated_at_ms is not null and authenticated_at_ms < expires_at_ms)
      or (status <> 'spent' and consumed_command is null and authenticated_at_ms is null))
  )",
    )
    |> pog.execute(db)
    |> result.map_error(fault),
  )
  pog.query(
    "create index if not exists ecarta_challenges_retention on ecarta_challenges (retain_until_ms)",
  )
  |> pog.execute(db)
  |> result.map(fn(_) { Nil })
  |> result.map_error(fault)
}

/// The server clock in Unix milliseconds.
const clock_ms = "floor(extract(epoch from clock_timestamp()) * 1000)::bigint"

fn now(db: pog.Connection, timeout: Int) -> Result(Int, store.Fault) {
  use rows <- result.try(
    pog.query("select " <> clock_ms)
    |> pog.timeout(timeout)
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(db)
    |> result.map_error(fault),
  )
  case rows.rows {
    [time] -> Ok(time)
    _ -> Error(store.IncompatibleData)
  }
}

/// The primary key refuses an identifier that is stored already.
fn issue(
  db: pog.Connection,
  codec: Codec(a),
  timeout: Int,
  terms: store.Terms(a),
) -> Result(Result(Nil, store.Full), store.Fault) {
  let subject = codec.encode(terms.subject)
  use <- bool.guard(
    codec.decode(subject) != Ok(terms.subject),
    Error(store.IncompatibleData),
  )
  pog.query(
    "insert into ecarta_challenges
    (id, subject, scope, purpose, destination, verifier, expires_at_ms, retain_until_ms, attempts, status)
    values ($1,$2,$3,$4,$5,$6,$7,$8,$9,'active')",
  )
  |> pog.timeout(timeout)
  |> pog.parameter(pog.text(terms.id))
  |> pog.parameter(pog.text(subject))
  |> pog.parameter(pog.text(terms.scope))
  |> pog.parameter(pog.text(terms.purpose))
  |> pog.parameter(pog.text(terms.destination))
  |> pog.parameter(pog.text(terms.verifier))
  |> pog.parameter(pog.int(terms.expires_at))
  |> pog.parameter(pog.int(terms.retain_until))
  |> pog.parameter(pog.int(terms.max_attempts))
  |> pog.execute(db)
  |> result.replace(Ok(Nil))
  |> result.map_error(fault)
}

fn find_locked(
  db: pog.Connection,
  codec: Codec(a),
  id: String,
) -> Result(option.Option(store.Row(a)), store.Fault) {
  use rows <- result.try(
    pog.query(
      "select id,subject,scope,purpose,destination,verifier,expires_at_ms,retain_until_ms,attempts,status,consumed_command,authenticated_at_ms,failed_commands
    from ecarta_challenges where id=$1 for update",
    )
    |> pog.parameter(pog.text(id))
    |> pog.returning(row_decoder(codec))
    |> pog.execute(db)
    |> result.map_error(fault),
  )
  case rows.rows {
    [] -> Ok(None)
    [Ok(row)] -> Ok(Some(row))
    _ -> Error(store.IncompatibleData)
  }
}

fn row_decoder(codec: Codec(a)) -> decode.Decoder(Result(store.Row(a), Nil)) {
  use id <- decode.field(0, decode.string)
  use encoded <- decode.field(1, decode.string)
  use scope <- decode.field(2, decode.string)
  use purpose <- decode.field(3, decode.string)
  use destination <- decode.field(4, decode.string)
  use verifier <- decode.field(5, decode.string)
  use expires <- decode.field(6, decode.int)
  use retention <- decode.field(7, decode.int)
  use attempts <- decode.field(8, decode.int)
  use status <- decode.field(9, decode.string)
  use consumed <- decode.field(10, decode.optional(decode.string))
  use authenticated <- decode.field(11, decode.optional(decode.int))
  use failed <- decode.field(12, decode.list(decode.string))
  let state = case status, consumed, authenticated {
    "active", None, None -> Ok(store.Active)
    "withdrawn", None, None -> Ok(store.Withdrawn)
    "expired", None, None -> Ok(store.TimedOut)
    "spent", Some(command), Some(time) if time < expires ->
      Ok(store.Spent(command, time))
    _, _, _ -> Error(Nil)
  }
  case
    codec.decode(encoded),
    state,
    attempts >= 0
    && attempts + list.length(failed) <= 100
    && retention > expires
  {
    Ok(subject), Ok(status), True ->
      decode.success(
        Ok(store.Row(
          store.Terms(
            id,
            subject,
            scope,
            purpose,
            destination,
            verifier,
            expires,
            retention,
            // The column holds the attempts that remain.
            attempts + list.length(failed),
          ),
          status,
          failed,
        )),
      )
    _, _, _ -> decode.success(Error(Nil))
  }
}

fn save_transition(
  db: pog.Connection,
  previous: store.Row(a),
  row: store.Row(a),
) -> Result(Nil, store.Fault) {
  case previous == row {
    True -> Ok(Nil)
    False -> {
      let #(status, command, time) = case row.status {
        store.Active -> #("active", None, None)
        store.Withdrawn -> #("withdrawn", None, None)
        store.TimedOut -> #("expired", None, None)
        store.Spent(command, time) -> #("spent", Some(command), Some(time))
      }
      pog.query(
        "update ecarta_challenges set attempts=$2, status=$3, consumed_command=$4, authenticated_at_ms=$5, failed_commands=$6 where id=$1",
      )
      |> pog.parameter(pog.text(row.terms.id))
      |> pog.parameter(pog.int(store.remaining_attempts(row)))
      |> pog.parameter(pog.text(status))
      |> pog.parameter(pog.nullable(pog.text, command))
      |> pog.parameter(pog.nullable(pog.int, time))
      |> pog.parameter(pog.array(pog.text, row.failed_commands))
      |> pog.execute(db)
      |> result.map(fn(_) { Nil })
      |> result.map_error(fault)
    }
  }
}

/// Pog applies no deadline to statements on a transaction's connection, so the
/// transaction first sets a transaction-local `statement_timeout`. The server
/// then cancels a statement, including a row-lock wait, that outlasts the
/// timeout and rolls the transaction back.
fn transaction(
  db: pog.Connection,
  timeout: Int,
  function: fn(pog.Connection) -> Result(a, store.Fault),
) -> Result(a, store.Fault) {
  protect(fn() {
    case
      pog.transaction(db, fn(connection) {
        use _ <- result.try(
          pog.query("select set_config('statement_timeout', $1, true)")
          |> pog.parameter(pog.text(int.to_string(timeout)))
          |> pog.execute(connection)
          |> result.map_error(fault),
        )
        function(connection)
      })
    {
      Ok(value) -> Ok(value)
      Error(pog.TransactionRolledBack(reason)) -> Error(reason)
      Error(pog.TransactionQueryError(error)) -> Error(fault(error))
    }
  })
}

/// Why a statement gave no answer. A lost reply and a connection that was never
/// free are alike: neither says what is stored.
fn fault(error: pog.QueryError) -> store.Fault {
  case error {
    pog.ConnectionUnavailable | pog.QueryTimeout -> store.Unavailable
    pog.UnexpectedArgumentCount(_, _)
    | pog.UnexpectedArgumentType(_, _)
    | pog.UnexpectedResultType(_)
    | pog.ConstraintViolated(_, _, _) -> store.IncompatibleData
    // SQLSTATE classes 22 (data exception), 23 (integrity constraint
    // violation), and 42 (syntax error or access rule violation, which
    // includes a missing table) mean the schema or stored data does not match
    // this adapter. Other classes, such as lock, resource, and cancellation
    // errors, can pass on a later attempt.
    pog.PostgresqlError(code, _, _) ->
      case string.slice(code, 0, 2) {
        "22" | "23" | "42" -> store.IncompatibleData
        _ -> store.Unavailable
      }
  }
}

@external(erlang, "correio_postgres_ffi", "protect")
fn protect(function: fn() -> Result(a, store.Fault)) -> Result(a, store.Fault)
