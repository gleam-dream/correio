import correio/challenge
import correio/passwordless as auth
import correio/passwordless/store
import correio/passwordless/store_contract
import correio_postgres as postgres
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import gleeunit
import gleeunit/should
import pog

type Account {
  Account(Int)
}

const key = <<"0123456789abcdef0123456789abcdef":utf8>>

const browser = "browser-one-0123456789"

const other_browser = "browser-two-0123456789"

const email = "person@example.com"

pub fn main() {
  gleeunit.main()
}

type Pool {
  Pool(pid: process.Pid, data: pog.Connection, name: process.Name(pog.Message))
}

fn connect() -> Pool {
  connect_to(database_url())
}

/// A pool connects after it starts, and waits a second or more after a failed
/// try. A test that needs a database gets a pool whose connection is open, so
/// its time limits measure the store and not the connection.
fn connect_to(url: String) -> Pool {
  connected(start_pool(url, 1))
}

fn connected(pool: Pool) -> Pool {
  wait_for_connection(pool.data, 100) |> should.be_true
  pool
}

fn wait_for_connection(db: pog.Connection, remaining: Int) -> Bool {
  case pog.query("select 1") |> pog.execute(db), remaining {
    Ok(_), _ -> True
    Error(_), 0 -> False
    Error(_), _ -> {
      process.sleep(100)
      wait_for_connection(db, remaining - 1)
    }
  }
}

fn start_pool(url: String, connections: Int) -> Pool {
  let name = process.new_name("correio_pg_test")
  let assert Ok(config) = pog.url_config(name, url)
  let assert Ok(started) = config |> pog.pool_size(connections) |> pog.start
  Pool(started.pid, started.data, name)
}

/// Holds the challenge's row lock in another process until `release` is sent.
/// `completed` receives once that transaction has ended.
type RowLock {
  RowLock(release: process.Subject(Nil), completed: process.Subject(Nil))
}

fn lock_row(locker: Pool, id: String) -> RowLock {
  let locked = process.new_subject()
  let completed = process.new_subject()
  let _ =
    process.spawn(fn() {
      let release = process.new_subject()
      let assert Ok(Nil) =
        pog.transaction(locker.data, fn(connection) {
          let assert Ok(_) =
            pog.query("select id from ecarta_challenges where id=$1 for update")
            |> pog.parameter(pog.text(id))
            |> pog.execute(connection)
          process.send(locked, release)
          let assert Ok(Nil) = process.receive(release, 10_000)
          Ok(Nil)
        })
      process.send(completed, Nil)
    })
  let assert Ok(release) = process.receive(locked, 5000)
  RowLock(release, completed)
}

fn codec() -> postgres.Codec(Account) {
  postgres.Codec(
    fn(account) {
      let Account(id) = account
      int.to_string(id)
    },
    fn(value) { int.parse(value) |> result.map(Account) },
  )
}

fn config() -> challenge.Config {
  let assert Ok(config) = challenge.new("test", "login", key)
  config
}

fn service(db: Pool) -> auth.Service(Account) {
  auth.new(postgres.new(db.name, codec()), config())
}

fn service_with_policy(
  db: Pool,
  ttl: Int,
  attempts: Int,
  retention: Int,
) -> auth.Service(Account) {
  let assert Ok(config) =
    challenge.with_policy(config(), ttl, attempts, retention)
  auth.new(postgres.new(db.name, codec()), config)
}

pub fn database_sequential_native_codec_binding_and_reuse_test() {
  let db = connect()
  postgres.migrate(db.data) |> should.equal(Ok(Nil))
  let service = service(db)
  let assert Ok(issued) =
    auth.issue(service, Account(7), email, auth.EmailCode(challenge.SixDigits))
  auth.verify(
    service,
    issued.id,
    "changed@example.com",
    issued.answer,
    challenge.random_token(),
  )
  |> should.equal(Error(auth.Refused(store.BindingMismatch)))
  let assert Ok(evidence) =
    auth.verify(
      service,
      issued.id,
      email,
      issued.answer,
      challenge.random_token(),
    )
  challenge.subject(evidence) |> should.equal(Account(7))
  auth.verify(
    service,
    issued.id,
    email,
    issued.answer,
    challenge.random_token(),
  )
  |> should.equal(Error(auth.Refused(store.Consumed)))
  stop_pool(db.pid)
}

pub fn database_twenty_four_real_connections_have_one_winner_test() {
  let admin = connect()
  postgres.migrate(admin.data) |> should.equal(Ok(Nil))
  let assert Ok(issued) =
    auth.issue(service(admin), Account(7), email, auth.MagicLink)
  let pools = list.repeat(Nil, 24) |> list.map(fn(_) { connect() })
  let backend_ids =
    list.map(pools, fn(pool) {
      let assert Ok(rows) =
        pog.query("select pg_backend_pid()")
        |> pog.returning(decode.at([0], decode.int))
        |> pog.execute(pool.data)
      let assert [id] = rows.rows
      id
    })
  backend_ids |> list.unique |> list.length |> should.equal(24)
  let replies =
    parallel(pools, fn(pool) {
      auth.verify(
        service(pool),
        issued.id,
        email,
        issued.answer,
        challenge.random_token(),
      )
    })
  replies
  |> list.filter(fn(reply) {
    case reply {
      Ok(_) -> True
      Error(_) -> False
    }
  })
  |> list.length
  |> should.equal(1)
  replies
  |> list.filter(fn(reply) { reply == Error(auth.Refused(store.Consumed)) })
  |> list.length
  |> should.equal(23)
  list.each(pools, fn(pool) { stop_pool(pool.pid) })
  stop_pool(admin.pid)
}

pub fn database_wrong_attempt_race_test() {
  let admin = connect()
  postgres.migrate(admin.data) |> should.equal(Ok(Nil))
  let svc = service_with_policy(admin, 10_000, 5, 20_000)
  let assert Ok(issued) = auth.issue(svc, Account(7), email, auth.MagicLink)
  let pools = list.repeat(Nil, 12) |> list.map(fn(_) { connect() })
  let replies =
    parallel(pools, fn(pool) {
      auth.verify(
        service(pool),
        issued.id,
        email,
        "incorrect",
        challenge.random_token(),
      )
    })
  replies
  |> list.filter(fn(reply) { reply == Error(auth.Refused(store.WrongAnswer)) })
  |> list.length
  |> should.equal(5)
  replies
  |> list.filter(fn(reply) { reply == Error(auth.Refused(store.Exhausted)) })
  |> list.length
  |> should.equal(7)
  auth.verify(svc, issued.id, email, issued.answer, challenge.random_token())
  |> should.equal(Error(auth.Refused(store.Exhausted)))
  list.each(pools, fn(pool) { stop_pool(pool.pid) })
  stop_pool(admin.pid)
}

pub fn database_expiry_is_sampled_after_actual_row_lock_wait_test() {
  let admin = connect()
  let locker = connect()
  let verifier = connect()
  postgres.migrate(admin.data) |> should.equal(Ok(Nil))
  let svc = service_with_policy(admin, 1000, 5, 20_000)
  let assert Ok(issued) = auth.issue(svc, Account(7), email, auth.MagicLink)
  let lock = lock_row(locker, issued.id)
  let reply = process.new_subject()
  let _ =
    process.spawn(fn() {
      process.send(
        reply,
        auth.verify(
          service(verifier),
          issued.id,
          email,
          issued.answer,
          challenge.random_token(),
        ),
      )
    })
  wait_for_lock(admin.data, 100) |> should.be_true
  wait_for_time(admin.data, issued.expires_at)
  process.send(lock.release, Nil)
  let assert Ok(outcome) = process.receive(reply, 5000)
  outcome |> should.equal(Error(auth.Refused(store.Expired)))
  process.receive(lock.completed, 5000) |> should.equal(Ok(Nil))
  stop_pool(verifier.pid)
  stop_pool(locker.pid)
  stop_pool(admin.pid)
}

/// The adapter saves the guesses at a used challenge and reads such a row back,
/// also with none left. In sequence and at once, never more are judged than the
/// limit, and the right answer gets no evidence afterwards.
pub fn database_guesses_at_a_used_challenge_are_limited_test() {
  let admin = connect()
  postgres.migrate(admin.data) |> should.equal(Ok(Nil))
  let svc = service(admin)
  let svc_store = postgres.new(admin.name, codec())
  let pools = list.repeat(Nil, 12) |> list.map(fn(_) { connect() })
  let guess = fn(id) {
    fn(pool) {
      let guess = challenge.random_token()
      auth.verify(service(pool), id, email, guess, browser)
    }
  }
  list.each([list.map, parallel], fn(ask) {
    let assert Ok(issued) =
      auth.issue(svc, Account(7), email, auth.EmailCode(challenge.SixDigits))
    lose(svc_store, issued.id, issued.answer)
    let replies = ask(pools, guess(issued.id))
    list.count(replies, fn(reply) {
      reply == Error(auth.Refused(store.WrongAnswer))
    })
    |> should.equal(5)
    list.count(replies, fn(reply) {
      reply == Error(auth.Refused(store.Exhausted))
    })
    |> should.equal(7)
    auth.verify(svc, issued.id, email, issued.answer, browser)
    |> should.equal(Error(auth.Refused(store.Exhausted)))
  })
  list.each(pools, fn(pool) { stop_pool(pool.pid) })
  stop_pool(admin.pid)
}

/// Waits until the database clock reaches `time`.
fn wait_for_time(db: pog.Connection, time: Int) -> Nil {
  let assert Ok(_) =
    pog.query(
      "select pg_sleep(greatest(0, ($1 - floor(extract(epoch from clock_timestamp()) * 1000)::bigint)::double precision / 1000) + 0.02)::text",
    )
    |> pog.parameter(pog.int(time))
    |> pog.execute(db)
  Nil
}

/// Runs a verification from `browser` whose reply is lost.
fn lose(backing: store.Store(Account), id: String, answer: String) -> Nil {
  let losing =
    store.Store(..backing, verify: fn(command) {
      let _ = backing.verify(command)
      Error(store.Unavailable)
    })
  auth.verify(auth.new(losing, config()), id, email, answer, browser)
  |> should.equal(Error(auth.VerifyUnanswered(store.Unavailable)))
}

/// Several replies are lost, and the store is away for a second click. The
/// typed answers from the same browser use one guess each, however often they
/// are sent, and only that browser gets the evidence.
pub fn database_lost_answer_is_recognised_by_the_browser_test() {
  let db = connect()
  postgres.migrate(db.data) |> should.equal(Ok(Nil))
  let backing = postgres.new(db.name, codec())
  let svc = service(db)
  let assert Ok(issued) =
    auth.issue(svc, Account(7), email, auth.EmailCode(challenge.SixDigits))
  list.each(["typo", issued.answer, "typo", "other typo"], lose(
    backing,
    issued.id,
    _,
  ))
  let away =
    store.Store(..backing, verify: fn(_) { Error(store.Unavailable) })
    |> auth.new(config())
  auth.verify(away, issued.id, email, issued.answer, browser)
  |> should.equal(Error(auth.VerifyUnanswered(store.Unavailable)))
  let ask = fn(answer, browser) {
    auth.verify(svc, issued.id, email, answer, browser)
  }
  // Three of the five guesses are used, and the repeated ones use no more.
  list.each(["typo", "typo", "other typo", "anything"], fn(typed) {
    ask(typed, browser) |> should.equal(Error(auth.Refused(store.WrongAnswer)))
  })
  ask(issued.answer, other_browser)
  |> should.equal(Error(auth.Refused(store.Consumed)))
  let assert Ok(evidence) = ask(issued.answer, browser)
  challenge.subject(evidence) |> should.equal(Account(7))
  ask("typo", other_browser)
  |> should.equal(Error(auth.Refused(store.WrongAnswer)))
  ask("typo", challenge.random_token())
  |> should.equal(Error(auth.Refused(store.WrongAnswer)))
  ask(issued.answer, browser)
  |> should.equal(Error(auth.Refused(store.Exhausted)))
  stop_pool(db.pid)
}

/// A weak value is refused before the store is asked, so it uses none of the
/// guesses. The saved row holds neither the value nor an answer.
pub fn database_row_holds_neither_the_browser_value_nor_the_answer_test() {
  let db = connect()
  postgres.migrate(db.data) |> should.equal(Ok(Nil))
  let svc = service_with_policy(db, 60_000, 2, 60_000)
  let assert Ok(issued) = auth.issue(svc, Account(7), email, auth.MagicLink)
  let ask = fn(answer, browser) {
    auth.verify(svc, issued.id, email, answer, browser)
  }
  list.each(["", "short", string.repeat("a", 21)], fn(weak) {
    ask("typed-wrong", weak)
    |> should.equal(Error(auth.Refused(store.Malformed)))
  })
  ask("typed-wrong", browser)
  |> should.equal(Error(auth.Refused(store.WrongAnswer)))
  let assert Ok(_) = ask(issued.answer, browser)
  let assert Ok(saved) =
    pog.query("select row::text from ecarta_challenges row where id = $1")
    |> pog.parameter(pog.text(issued.id))
    |> pog.returning(decode.at([0], decode.string))
    |> pog.execute(db.data)
  let assert [row] = saved.rows
  list.map([issued.id, browser, issued.answer, "typed-wrong"], fn(text) {
    string.contains(row, text)
  })
  |> should.equal([True, False, False, False])
  stop_pool(db.pid)
}

pub fn a_used_challenge_returns_its_evidence_until_it_expires_test() {
  let db = connect()
  postgres.migrate(db.data) |> should.equal(Ok(Nil))
  let svc = service_with_policy(db, 1000, 5, 20_000)
  let assert Ok(issued) = auth.issue(svc, Account(7), email, auth.MagicLink)
  let backing = postgres.new(db.name, codec())
  lose(backing, issued.id, issued.answer)
  let ask = fn() { auth.verify(svc, issued.id, email, issued.answer, browser) }
  wait_for_time(db.data, issued.expires_at - 200)
  let assert Ok(_) = ask()
  wait_for_time(db.data, issued.expires_at)
  ask()
  |> should.equal(Error(auth.Refused(store.Expired)))
  stop_pool(db.pid)
}

/// The configured timeout bounds a wait for a row lock inside a
/// transaction. The server cancels the waiting statement and rolls the
/// transaction back, so nothing was stored and storage is unavailable.
pub fn database_row_lock_wait_is_bounded_by_the_timeout_test() {
  let admin = connect()
  let locker = connect()
  let verifier = connect()
  postgres.migrate(admin.data) |> should.equal(Ok(Nil))
  let assert Ok(issued) =
    auth.issue(service(admin), Account(7), email, auth.MagicLink)
  let lock = lock_row(locker, issued.id)
  let assert Ok(bounded) = postgres.with_timeout(verifier.name, codec(), 200)
  let bounded = auth.new(bounded, config())
  let reply = process.new_subject()
  let _ =
    process.spawn(fn() {
      process.send(
        reply,
        auth.verify(
          bounded,
          issued.id,
          email,
          issued.answer,
          challenge.random_token(),
        ),
      )
    })
  // The lock is held for up to ten seconds; the reply must come well before.
  let outcome = process.receive(reply, 2000)
  process.send(lock.release, Nil)
  let assert Ok(result) = outcome
  result |> unanswered_verify(store.Unavailable)
  process.receive(lock.completed, 5000) |> should.equal(Ok(Nil))
  // The challenge was not consumed by the cancelled verification.
  let assert Ok(_) =
    auth.verify(
      service(admin),
      issued.id,
      email,
      issued.answer,
      challenge.random_token(),
    )
  stop_pool(verifier.pid)
  stop_pool(locker.pid)
  stop_pool(admin.pid)
}

fn wait_for_lock(db: pog.Connection, remaining: Int) -> Bool {
  let assert Ok(rows) =
    pog.query(
      "select exists(select 1 from pg_stat_activity where wait_event_type='Lock' and query like 'select id,subject,%ecarta_challenges%')",
    )
    |> pog.returning(decode.at([0], decode.bool))
    |> pog.execute(db)
  case rows.rows, remaining {
    [True], _ -> True
    _, 0 -> False
    _, _ -> {
      process.sleep(10)
      wait_for_lock(db, remaining - 1)
    }
  }
}

/// Empties the table and stores `past` rows whose retention has ended and
/// `retained` rows that end far in the future.
fn store_rows(db: Pool, past past: Int, retained retained: Int) -> Nil {
  postgres.migrate(db.data) |> should.equal(Ok(Nil))
  let assert Ok(_) =
    pog.query("delete from ecarta_challenges") |> pog.execute(db.data)
  let assert Ok(_) =
    pog.query(
      "insert into ecarta_challenges
      (id, subject, scope, purpose, destination, verifier, expires_at_ms, retain_until_ms, attempts, status)
      select lpad(n::text, 43, '0'), '1', 'test', 'login', 'a@example.com', repeat('0', 64),
        1, case when n <= $1::int then 2 else 9000000000000000 end, 5, 'active'
      from generate_series(1, $1::int + $2::int) n",
    )
    |> pog.parameter(pog.int(past))
    |> pog.parameter(pog.int(retained))
    |> pog.execute(db.data)
  let assert Ok(_) =
    pog.query("vacuum analyze ecarta_challenges") |> pog.execute(db.data)
  Nil
}

pub fn cleanup_removes_every_row_past_retention_test() {
  let db = connect()
  store_rows(db, past: 2001, retained: 1)
  postgres.cleanup(db.name, 5000) |> should.equal(Ok(2001))
  stored_rows(db) |> should.equal(1)
  postgres.cleanup(db.name, 5000) |> should.equal(Ok(0))
  stop_pool(db.pid)
}

fn stored_rows(db: Pool) -> Int {
  let assert Ok(pog.Returned(_, [count])) =
    pog.query("select count(*) from ecarta_challenges")
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(db.data)
  count
}

/// The first statement commits, and the second one fails on the last row.
pub fn cleanup_that_stops_says_what_it_removed_test() {
  let db = connect()
  store_rows(db, past: 1500, retained: 0)
  let run = fn(sql) {
    let assert Ok(_) = pog.query(sql) |> pog.execute(db.data)
    Nil
  }
  run(
    "update ecarta_challenges set retain_until_ms = 3 where id = lpad('1500', 43, '0')",
  )
  run(
    "create function refuse_delete() returns trigger language plpgsql as
    $$ begin raise exception 'refused' using errcode = '53000'; end $$",
  )
  run(
    "create trigger refuse_delete before delete on ecarta_challenges
    for each row when (old.retain_until_ms = 3) execute function refuse_delete()",
  )
  postgres.cleanup(db.name, 5000)
  |> should.equal(Error(postgres.CleanupStopped(1000, store.Unavailable)))
  stored_rows(db) |> should.equal(500)
  run("drop function refuse_delete cascade")
  postgres.cleanup(db.name, 5000) |> should.equal(Ok(500))
  stop_pool(db.pid)
}

pub fn cleanup_refuses_a_timeout_outside_its_range_test() {
  let db = unreachable()
  list.each([0, 60_001], fn(timeout) {
    postgres.cleanup(db.name, timeout)
    |> should.equal(Error(postgres.CleanupNotStarted(postgres.InvalidTimeout)))
  })
  stop_pool(db.pid)
}

/// Its cost follows the rows it removes
/// and never the rows the table retains.
pub fn cleanup_reads_no_retained_rows_test() {
  let db = connect()
  store_rows(db, past: 5, retained: 5000)
  let before = retention_entries_read(db)
  postgres.cleanup(db.name, 5000) |> should.equal(Ok(5))
  let read = retention_entries_read(db) - before
  { read >= 5 && read < 100 } |> should.be_true
  stop_pool(db.pid)
}

/// The entries PostgreSQL has read from the retention index. The pool holds
/// one connection, so the flush covers every statement the test has run.
fn retention_entries_read(db: Pool) -> Int {
  let assert Ok(_) =
    pog.query("select pg_stat_force_next_flush()::text")
    |> pog.execute(db.data)
  let assert Ok(pog.Returned(_, [read])) =
    pog.query(
      "select idx_tup_read from pg_stat_user_indexes
      where indexrelname = 'ecarta_challenges_retention'",
    )
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(db.data)
  read
}

pub fn concurrent_cleanups_never_wait_or_count_a_row_twice_test() {
  let db = connect()
  let other = connect()
  store_rows(db, past: 1501, retained: 0)
  // A row that another transaction holds is left for a later call.
  let lock = lock_row(other, string.repeat("0", 42) <> "1")
  postgres.cleanup(db.name, 5000) |> should.equal(Ok(1500))
  process.send(lock.release, Nil)
  process.receive(lock.completed, 5000) |> should.equal(Ok(Nil))
  postgres.cleanup(db.name, 5000) |> should.equal(Ok(1))
  store_rows(db, past: 2500, retained: 0)
  parallel([db, other], fn(pool) {
    let assert Ok(removed) = postgres.cleanup(pool.name, 5000)
    removed
  })
  |> int.sum
  |> should.equal(2500)
  stop_pool(other.pid)
  stop_pool(db.pid)
}

pub fn database_codec_mismatch_and_cleanup_test() {
  let db = connect()
  postgres.migrate(db.data) |> should.equal(Ok(Nil))
  let assert Ok(issued) =
    auth.issue(service(db), Account(7), email, auth.MagicLink)
  let incompatible =
    postgres.new(db.name, postgres.Codec(fn(v) { v }, fn(_) { Error(Nil) }))
  let other = auth.new(incompatible, config())
  auth.verify(other, issued.id, email, issued.answer, challenge.random_token())
  |> unanswered_verify(store.IncompatibleData)
  let assert Ok(_) =
    pog.query(
      "update ecarta_challenges set expires_at_ms=1, retain_until_ms=2 where id=$1",
    )
    |> pog.parameter(pog.text(issued.id))
    |> pog.execute(db.data)
  postgres.cleanup(db.name, 5000) |> should.equal(Ok(1))
  stop_pool(db.pid)
}

@external(erlang, "correio_postgres_test_ffi", "database_url")
fn database_url() -> String

@external(erlang, "correio_postgres_test_ffi", "stop_pool")
fn stop_pool(pid: process.Pid) -> Nil

@external(erlang, "correio_postgres_test_ffi", "parallel")
fn parallel(inputs: List(a), function: fn(a) -> b) -> List(b)

pub fn committed_verification_recovers_after_wire_acknowledgement_loss_test() {
  let proxy = proxy_start()
  let db = connect_to(proxy_url(proxy))
  postgres.migrate(db.data) |> should.equal(Ok(Nil))
  let svc = service(db)
  let assert Ok(issued) = auth.issue(svc, Account(7), email, auth.MagicLink)
  // One earlier transaction prepares the commit statement. Without it the peer
  // would withhold the reply to its preparation, and nothing would commit.
  let assert Error(auth.RevokeRefused(store.NoSuchChallenge)) =
    auth.revoke(svc, absent)
  proxy_arm(proxy)
  let ask = fn() { auth.verify(svc, issued.id, email, issued.answer, browser) }
  let assert Error(auth.VerifyUnanswered(_)) = ask()
  proxy_confirmed(proxy) |> should.be_true
  // The peer stays alive and permits the pool's replacement connection.
  let evidence = recover_after_reconnect(ask, 5)
  challenge.subject(evidence) |> should.equal(Account(7))
  let again = recover_after_reconnect(ask, 5)
  challenge.authenticated_at(again)
  |> should.equal(challenge.authenticated_at(evidence))
  let independent = connect()
  auth.verify(
    service(independent),
    issued.id,
    email,
    issued.answer,
    challenge.random_token(),
  )
  |> should.equal(Error(auth.Refused(store.Consumed)))
  stop_pool(independent.pid)
  stop_pool(db.pid)
  proxy_stop(proxy)
}

pub fn committed_issue_recovers_after_wire_acknowledgement_loss_test() {
  let proxy = proxy_start()
  let db = connect_to(proxy_url(proxy))
  postgres.migrate(db.data) |> should.equal(Ok(Nil))
  let svc = service(db)
  // The first issue prepares the insert.
  let assert Ok(_) = auth.issue(svc, Account(7), email, auth.MagicLink)
  proxy_arm(proxy)
  let assert Error(auth.IssueUnanswered(_)) =
    auth.issue(svc, Account(7), email, auth.MagicLink)
  proxy_confirmed(proxy) |> should.be_true
  let issued =
    recover_after_reconnect(
      fn() { auth.issue(svc, Account(7), email, auth.MagicLink) },
      5,
    )
  let independent = connect()
  let assert Ok(evidence) =
    auth.verify(
      service(independent),
      issued.id,
      email,
      issued.answer,
      challenge.random_token(),
    )
  challenge.subject(evidence) |> should.equal(Account(7))
  stop_pool(independent.pid)
  stop_pool(db.pid)
  proxy_stop(proxy)
}

/// Repeats a call until the pool has replaced its lost connection. The driver
/// drops the dead one only after two idle checks, one second apart, without a
/// call between them, so each wait is longer than two seconds.
fn recover_after_reconnect(
  recover: fn() -> Result(value, error),
  attempts: Int,
) -> value {
  case recover(), attempts {
    Ok(value), _ -> value
    Error(_), n if n > 0 -> {
      process.sleep(2500)
      recover_after_reconnect(recover, n - 1)
    }
    Error(_), _ -> panic as "the recovery never succeeded"
  }
}

pub type Proxy

@external(erlang, "correio_postgres_test_ffi", "proxy_start")
fn proxy_start() -> Proxy

@external(erlang, "correio_postgres_test_ffi", "proxy_url")
fn proxy_url(proxy: Proxy) -> String

@external(erlang, "correio_postgres_test_ffi", "proxy_arm")
fn proxy_arm(proxy: Proxy) -> Nil

@external(erlang, "correio_postgres_test_ffi", "proxy_confirmed")
fn proxy_confirmed(proxy: Proxy) -> Bool

@external(erlang, "correio_postgres_test_ffi", "proxy_stop")
fn proxy_stop(proxy: Proxy) -> Nil

pub fn challenge_survives_pool_restart_and_stopped_pool_is_typed_test() {
  let first = connect()
  postgres.migrate(first.data) |> should.equal(Ok(Nil))
  let assert Ok(issued) =
    auth.issue(service(first), Account(9), email, auth.MagicLink)
  let backing = postgres.new(first.name, codec())
  stop_pool(first.pid)
  backing.now() |> should.equal(Error(store.Unavailable))
  postgres.cleanup(first.name, 5000)
  |> should.equal(Error(postgres.CleanupStopped(0, store.Unavailable)))
  postgres.migrate(first.data) |> should.be_error
  let restarted = connect()
  let assert Ok(evidence) =
    auth.verify(
      service(restarted),
      issued.id,
      email,
      issued.answer,
      challenge.random_token(),
    )
  challenge.subject(evidence) |> should.equal(Account(9))
  stop_pool(restarted.pid)
}

const absent = "0000000000000000000000000000000000000000000"

fn unreachable() -> Pool {
  // Nothing listens on port 1, so the pool never holds a connection.
  start_pool("postgres://app@127.0.0.1:1/app", 1)
}

fn unmigrated() -> Pool {
  let admin = connect()
  let assert Ok(_) =
    pog.query("drop database if exists correio_unmigrated")
    |> pog.execute(admin.data)
  let assert Ok(_) =
    pog.query("create database correio_unmigrated") |> pog.execute(admin.data)
  stop_pool(admin.pid)
  // The disposable cluster's URL ends in its database name, "app".
  connect_to(string.drop_end(database_url(), 3) <> "correio_unmigrated")
}

pub fn pool_without_a_connection_is_unavailable_not_unknown_test() {
  let db = unreachable()
  let backing = postgres.new(db.name, codec())
  backing.verify(store.Verify(absent, absent, "test", "login", email, absent))
  |> should.equal(Error(store.Unavailable))
  backing.revoke(store.Revoke(absent, "test", "login"))
  |> should.equal(Error(store.Unavailable))
  backing.issue(store.Terms(
    absent,
    Account(1),
    "test",
    "login",
    email,
    absent,
    2,
    3,
    5,
  ))
  |> should.equal(Error(store.Unavailable))
  postgres.cleanup(db.name, 5000)
  |> should.equal(Error(postgres.CleanupStopped(0, store.Unavailable)))
  auth.revoke(service(db), absent)
  |> unanswered_revoke(store.Unavailable)
  stop_pool(db.pid)
}

pub fn missing_schema_is_a_definite_fault_test() {
  let db = unmigrated()
  let assert Error(auth.IssueUnanswered(store.IncompatibleData)) =
    auth.issue(service(db), Account(1), email, auth.MagicLink)
  auth.revoke(service(db), absent)
  |> unanswered_revoke(store.IncompatibleData)
  postgres.cleanup(db.name, 5000)
  |> should.equal(Error(postgres.CleanupStopped(0, store.IncompatibleData)))
  // The rolled-back transaction left the connection usable.
  postgres.migrate(db.data) |> should.equal(Ok(Nil))
  let assert Ok(_) = auth.issue(service(db), Account(1), email, auth.MagicLink)
  stop_pool(db.pid)
}

fn unanswered_verify(
  result: Result(a, auth.VerifyError),
  expected: store.Fault,
) -> Nil {
  let assert Error(auth.VerifyUnanswered(fault)) = result
  fault |> should.equal(expected)
}

fn unanswered_revoke(
  result: Result(a, auth.RevokeError),
  expected: store.Fault,
) -> Nil {
  let assert Error(auth.RevokeUnanswered(fault)) = result
  fault |> should.equal(expected)
}

/// The `attempts` column holds the tries that remain. A row holds the limit and
/// the failed commands instead. These two tests fix the conversion each way.
pub fn a_saved_row_stores_the_tries_that_remain_test() {
  let db = connect()
  postgres.migrate(db.data) |> should.equal(Ok(Nil))
  let service = service(db)
  let assert Ok(issued) = auth.issue(service, Account(1), email, auth.MagicLink)
  let column = fn() {
    let assert Ok(pog.Returned(_, [found])) =
      pog.query(
        "select attempts, cardinality(failed_commands) from ecarta_challenges where id = $1",
      )
      |> pog.parameter(pog.text(issued.id))
      |> pog.returning({
        use attempts <- decode.field(0, decode.int)
        use failed <- decode.field(1, decode.int)
        decode.success(#(attempts, failed))
      })
      |> pog.execute(db.data)
    found
  }
  let #(limit, failed) = column()
  failed |> should.equal(0)
  auth.verify(service, issued.id, email, "wrong", browser)
  |> should.equal(Error(auth.Refused(store.WrongAnswer)))
  column() |> should.equal(#(limit - 1, 1))
  stop_pool(db.pid)
}

pub fn a_loaded_row_allows_the_tries_that_remain_test() {
  let db = connect()
  postgres.migrate(db.data) |> should.equal(Ok(Nil))
  let service = service(db)
  let assert Ok(issued) = auth.issue(service, Account(1), email, auth.MagicLink)
  let assert Ok(_) =
    pog.query(
      "update ecarta_challenges set attempts = 1, failed_commands = array['a','b'] where id = $1",
    )
    |> pog.parameter(pog.text(issued.id))
    |> pog.execute(db.data)
  let wrong = fn() {
    let guess = challenge.random_token()
    auth.verify(service, issued.id, email, guess, browser)
  }
  wrong() |> should.equal(Error(auth.Refused(store.WrongAnswer)))
  wrong() |> should.equal(Error(auth.Refused(store.Exhausted)))
  stop_pool(db.pid)
}

/// Replacing a stored identifier would make a used challenge active again.
pub fn a_stored_identifier_is_never_replaced_test() {
  let db = connect()
  postgres.migrate(db.data) |> should.equal(Ok(Nil))
  let sent = process.new_subject()
  let backing = postgres.new(db.name, codec())
  let observed =
    store.Store(..backing, issue: fn(command) {
      process.send(sent, command)
      backing.issue(command)
    })
  let service = auth.new(observed, config())
  let assert Ok(issued) = auth.issue(service, Account(1), email, auth.MagicLink)
  let ask = fn() {
    auth.verify(
      service,
      issued.id,
      email,
      issued.answer,
      challenge.random_token(),
    )
  }
  let assert Ok(_) = ask()
  let assert Ok(command) = process.receive(sent, 0)
  backing.issue(command) |> should.equal(Error(store.IncompatibleData))
  ask()
  |> should.equal(Error(auth.Refused(store.Consumed)))
  stop_pool(db.pid)
}

pub fn a_subject_the_codec_changes_is_not_stored_test() {
  let db = connect()
  postgres.migrate(db.data) |> should.equal(Ok(Nil))
  let lossy = postgres.Codec(string.lowercase, Ok)
  auth.new(postgres.new(db.name, lossy), config())
  |> auth.issue("Person", email, auth.MagicLink)
  |> should.equal(Error(auth.IssueUnanswered(store.IncompatibleData)))
  stop_pool(db.pid)
}

pub fn the_store_keeps_every_rule_test() {
  // One connection would put the commands in sequence without the row lock.
  let db = connected(start_pool(database_url(), 8))
  postgres.migrate(db.data) |> should.equal(Ok(Nil))
  store_contract.broken_rules(postgres.new(db.name, codec()), Account(7))
  |> should.equal([])
  stop_pool(db.pid)
  store_contract.answers_without_storage(
    postgres.new(db.name, codec()),
    Account(7),
  )
  |> should.equal([])
}
