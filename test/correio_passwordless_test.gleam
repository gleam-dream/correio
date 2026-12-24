import correio/challenge
import correio/passwordless as auth
import correio/passwordless/memory
import correio/passwordless/store
import gleam/bit_array
import gleam/erlang/process.{type Name, type Pid}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/string
import gleeunit/should

type Account {
  Account(id: Int)
}

const key = <<"0123456789abcdef0123456789abcdef":utf8>>

const email = "person@example.com"

pub fn twenty_four_independent_commands_have_one_winner_test() {
  let assert Ok(runtime) = start(20)
  let assert Ok(rules) = challenge.new("my-app", "login", key)
  let service = auth.new(runtime.store, rules)
  let assert Ok(issued) = auth.issue(service, Account(7), email, auth.MagicLink)
  let replies =
    parallel(24, fn() {
      auth.verify(
        service,
        auth.attempt(service, issued.id, email, issued.answer),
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
  stop(runtime)
}

/// An application may log any of these values, or crash while it holds one.
pub fn no_printed_value_shows_the_signing_key_test() {
  let assert Ok(runtime) = start(2)
  let assert Ok(rules) = challenge.new("my-app", "login", key)
  let silent =
    store.Store(..runtime.store, verify: fn(_) { Error(store.Unavailable) })
  let service = auth.new(silent, rules)
  let attempt = auth.attempt(service, absent_id, email, "answer")
  let assert Error(auth.VerifyUnanswered(_, _)) as verify =
    auth.verify(service, attempt)
  shows_key(rules) |> should.be_false
  shows_key(service) |> should.be_false
  shows_key(attempt) |> should.be_false
  shows_key(verify) |> should.be_false
  // The search finds a key that is there.
  shows_key(#(key)) |> should.be_true
  stop(runtime)
}

fn shows_key(value: a) -> Bool {
  let assert Ok(text) = bit_array.to_string(key)
  string.contains(string.inspect(value), text)
  || string.contains(erlang_format(value), text)
}

/// The value as crash reports and Erlang's logger print it.
@external(erlang, "correio_auth_test_ffi", "erlang_format")
fn erlang_format(value: a) -> String

/// An application may log any error, or crash while it holds one.
pub fn no_error_shows_the_login_code_test() {
  let assert Ok(runtime) = start(2)
  let sent = process.new_subject()
  let silent =
    store.Store(..runtime.store, issue: fn(command: store.Issue(Account)) {
      process.send(sent, #(command.id, command.verifier))
      Error(store.Unavailable)
    })
  let assert Ok(rules) = challenge.new("my-app", "login", key)
  let result =
    auth.issue(auth.new(silent, rules), Account(7), email, auth.EmailCode(6))
  let assert Ok(#(id, verifier)) = process.receive(sent, 0)
  prints_answer(result, id, verifier) |> should.be_false
  // The same search finds an answer that is there.
  let assert Ok(issued) =
    auth.issue(
      auth.new(runtime.store, rules),
      Account(7),
      email,
      auth.EmailCode(6),
    )
  let assert Ok(command) =
    challenge.verify_command(rules, issued.id, "c", email, issued.answer)
  prints_answer(issued, issued.id, command.verifier) |> should.be_true
  stop(runtime)
}

/// Whether a run of six digits in the printed value is the answer that the
/// verifier was made from.
fn prints_answer(value: a, id: String, verifier: String) -> Bool {
  let assert Ok(rules) = challenge.new("my-app", "login", key)
  let text = string.inspect(value) <> erlang_format(value)
  string.to_graphemes(text)
  |> list.window(6)
  |> list.map(string.concat)
  |> list.unique
  |> list.any(fn(candidate) {
    case challenge.verify_command(rules, id, "command", email, candidate) {
      Ok(command) -> command.verifier == verifier
      Error(_) -> False
    }
  })
}

/// Runs every command, and loses the acknowledgement of the first one.
fn lose_first(
  run: fn(command) -> Result(reply, store.Fault),
) -> fn(command) -> Result(reply, store.Fault) {
  let calls = clock_new(0)
  fn(command) {
    let reply = run(command)
    case increment(calls) == 1 {
      True -> Error(store.Unavailable)
      False -> reply
    }
  }
}

pub fn unknown_acknowledgement_recovers_original_receipt_until_expiry_test() {
  let clock = clock_new(1000)
  let assert Ok(runtime) = start_with_clock(20, fn() { clock_get(clock) })
  let backing = runtime.store
  let unreliable = store.Store(..backing, verify: lose_first(backing.verify))
  let assert Ok(rules) = challenge.new("my-app", "login", key)
  let assert Ok(rules) = challenge.with_policy(rules, 10, 2, 100)
  let service = auth.new(unreliable, rules)
  let assert Ok(issued) = auth.issue(service, Account(7), email, auth.MagicLink)
  let recovery = auth.attempt(service, issued.id, email, issued.answer)
  let assert Error(auth.VerifyUnanswered(_, _)) = auth.verify(service, recovery)
  clock_set(clock, 1009)
  let assert Ok(evidence) = auth.verify(service, recovery)
  challenge.authenticated_at(evidence) |> should.equal(1000)
  let assert Ok(again) = auth.verify(service, recovery)
  challenge.authenticated_at(again) |> should.equal(1000)
  clock_set(clock, 1010)
  auth.verify(service, recovery)
  |> should.equal(Error(auth.Refused(store.Expired)))
  stop(runtime)
}

pub fn wrong_answer_recovery_does_not_spend_twice_test() {
  let assert Ok(runtime) = start(20)
  let backing = runtime.store
  let unreliable = store.Store(..backing, verify: lose_first(backing.verify))
  let assert Ok(rules) = challenge.new("my-app", "login", key)
  let assert Ok(rules) = challenge.with_policy(rules, 1000, 2, 100)
  let service = auth.new(unreliable, rules)
  let assert Ok(issued) = auth.issue(service, Account(7), email, auth.MagicLink)
  let recovery = auth.attempt(service, issued.id, email, "wrong")
  let assert Error(auth.VerifyUnanswered(_, _)) = auth.verify(service, recovery)
  auth.verify(service, recovery)
  |> should.equal(Error(auth.Refused(store.WrongAnswer)))
  auth.verify(service, recovery)
  |> should.equal(Error(auth.Refused(store.WrongAnswer)))
  let assert Ok(_) =
    auth.verify(service, auth.attempt(service, issued.id, email, issued.answer))
  stop(runtime)
}

pub fn a_recovery_the_store_does_not_answer_keeps_its_handle_test() {
  let assert Ok(runtime) = start(20)
  let backing = runtime.store
  let calls = clock_new(0)
  let unreliable =
    store.Store(..backing, verify: fn(command) {
      case increment(calls) {
        // The first call consumes the challenge, and its reply is lost.
        1 -> {
          let _ = backing.verify(command)
          Error(store.Unavailable)
        }
        2 -> Error(store.Unavailable)
        _ -> backing.verify(command)
      }
    })
  let assert Ok(rules) = challenge.new("my-app", "login", key)
  let service = auth.new(unreliable, rules)
  let assert Ok(issued) = auth.issue(service, Account(7), email, auth.MagicLink)
  let id = issued.id
  let recovery = auth.attempt(service, id, email, issued.answer)
  let assert Error(auth.VerifyUnanswered(_, _)) = auth.verify(service, recovery)
  let assert Error(auth.VerifyUnanswered(_, _)) = auth.verify(service, recovery)
  let assert Ok(evidence) = auth.verify(service, recovery)
  challenge.subject(evidence) |> should.equal(Account(7))
  stop(runtime)
}

/// Replacing a stored identifier would make a used challenge active again.
pub fn a_stored_identifier_is_never_replaced_test() {
  let assert Ok(runtime) = start(20)
  let sent = process.new_subject()
  let backing = runtime.store
  let observed =
    store.Store(..backing, issue: fn(command) {
      process.send(sent, command)
      backing.issue(command)
    })
  let assert Ok(rules) = challenge.new("app", "login", key)
  let service = auth.new(observed, rules)
  let assert Ok(issued) = auth.issue(service, Account(1), email, auth.MagicLink)
  let attempt = fn() { auth.attempt(service, issued.id, email, issued.answer) }
  let assert Ok(_) = auth.verify(service, attempt())
  let assert Ok(command) = process.receive(sent, 0)
  backing.issue(command) |> should.equal(Error(store.IncompatibleData))
  auth.verify(service, attempt())
  |> should.equal(Error(auth.Refused(store.Consumed)))
  stop(runtime)
}

pub fn revoke_and_new_issue_are_independent_test() {
  let assert Ok(runtime) = start(20)
  let assert Ok(rules) = challenge.new("app", "login", key)
  let service = auth.new(runtime.store, rules)
  let assert Ok(first) = auth.issue(service, Account(1), email, auth.MagicLink)
  let assert Ok(second) = auth.issue(service, Account(1), email, auth.MagicLink)
  auth.revoke(service, first.id) |> should.equal(Ok(Nil))
  auth.verify(service, auth.attempt(service, first.id, email, first.answer))
  |> should.equal(Error(auth.Refused(store.Revoked)))
  let assert Ok(_) =
    auth.verify(service, auth.attempt(service, second.id, email, second.answer))
  stop(runtime)
}

pub fn another_purpose_cannot_verify_test() {
  let assert Ok(runtime) = start(1)
  let assert Ok(login) = challenge.new("app", "login", key)
  let assert Ok(reset) = challenge.new("app", "reset", key)
  let assert Ok(issued) =
    auth.issue(auth.new(runtime.store, login), 1, email, auth.MagicLink)
  let login = auth.new(runtime.store, login)
  let reset = auth.new(runtime.store, reset)
  auth.verify(reset, auth.attempt(reset, issued.id, email, issued.answer))
  |> should.equal(Error(auth.Refused(store.BindingMismatch)))
  // An attempt made for one purpose and judged for another gives no evidence.
  auth.verify(reset, auth.attempt(login, issued.id, email, issued.answer))
  |> should.equal(Error(auth.Refused(store.BindingMismatch)))
  auth.verify(login, auth.attempt(reset, issued.id, email, issued.answer))
  |> should.equal(Error(auth.Refused(store.WrongAnswer)))
  stop(runtime)
}

/// The verifier is made with the attempt, so the key that made it decides.
pub fn an_attempt_keeps_the_key_it_was_made_with_test() {
  let assert Ok(runtime) = start(1)
  let assert Ok(rules) = challenge.new("app", "login", key)
  let assert Ok(rotated) =
    challenge.new("app", "login", <<"another key of at least 32 bytes":utf8>>)
  let service = auth.new(runtime.store, rules)
  let rotated = auth.new(runtime.store, rotated)
  let assert Ok(issued) = auth.issue(service, 1, email, auth.MagicLink)
  let attempt = auth.attempt(_, issued.id, email, issued.answer)
  auth.verify(rotated, attempt(rotated))
  |> should.equal(Error(auth.Refused(store.WrongAnswer)))
  let assert Ok(_) = auth.verify(rotated, attempt(service))
  stop(runtime)
}

/// The error carries the attempt, and an application may print either. Neither
/// the printed form nor the whole term contains the answer.
pub fn an_unanswered_attempt_does_not_hold_the_answer_test() {
  let assert Ok(runtime) = start(1)
  let silent =
    store.Store(..runtime.store, verify: fn(_) { Error(store.Unavailable) })
  let assert Ok(rules) = challenge.new("app", "login", key)
  let service = auth.new(silent, rules)
  let answer = "secret-answer"
  let result =
    auth.verify(service, auth.attempt(service, absent_id, email, answer))
  let assert Error(auth.VerifyUnanswered(_, _)) = result
  string.contains(string.inspect(result), answer) |> should.be_false
  term_holds(result, answer) |> should.be_false
  // The same check finds an answer that is there.
  term_holds(Ok(answer), answer) |> should.be_true
  stop(runtime)
}

const absent_id = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

@external(erlang, "correio_auth_test_ffi", "term_holds")
fn term_holds(term: a, text: String) -> Bool

pub fn invalid_code_length_stores_nothing_test() {
  let assert Ok(runtime) = start(1)
  let assert Ok(rules) = challenge.new("app", "login", key)
  let service = auth.new(runtime.store, rules)
  auth.issue(service, 1, email, auth.EmailCode(5))
  |> should.equal(Error(auth.InvalidMethod(challenge.InvalidCodeLength)))
  let assert Ok(_) = auth.issue(service, 1, email, auth.EmailCode(6))
  stop(runtime)
}

pub fn lost_revocation_recovers_test() {
  let assert Ok(runtime) = start(1)
  let backing = runtime.store
  let unreliable = store.Store(..backing, revoke: lose_first(backing.revoke))
  let assert Ok(rules) = challenge.new("app", "login", key)
  let service = auth.new(unreliable, rules)
  let assert Ok(issued) = auth.issue(service, 1, email, auth.MagicLink)
  let id = issued.id
  let assert Error(auth.RevokeUnanswered(_)) = auth.revoke(service, id)
  auth.revoke(service, id) |> should.equal(Ok(Nil))
  auth.verify(service, auth.attempt(service, id, email, issued.answer))
  |> should.equal(Error(auth.Refused(store.Revoked)))
  stop(runtime)
}

pub type Clock

@external(erlang, "correio_auth_test_ffi", "clock_new")
fn clock_new(now: Int) -> Clock

@external(erlang, "correio_auth_test_ffi", "clock_get")
fn clock_get(clock: Clock) -> Int

@external(erlang, "correio_auth_test_ffi", "clock_set")
fn clock_set(clock: Clock, now: Int) -> Nil

@external(erlang, "correio_auth_test_ffi", "increment")
fn increment(clock: Clock) -> Int

@external(erlang, "correio_auth_test_ffi", "parallel")
fn parallel(count: Int, function: fn() -> a) -> List(a)

pub fn cleanup_removes_one_bounded_batch_until_none_is_left_test() {
  let clock = clock_new(1000)
  let assert Ok(runtime) = start_with_clock(1001, fn() { clock_get(clock) })
  let assert Ok(rules) = challenge.new("my-app", "login", key)
  let assert Ok(rules) = challenge.with_policy(rules, 10, 2, 20)
  let service = auth.new(runtime.store, rules)
  list.repeat(Nil, 1001)
  |> list.each(fn(_) {
    let assert Ok(_) = auth.issue(service, Account(1), email, auth.MagicLink)
  })
  clock_set(clock, 1030)
  runtime.store.cleanup() |> should.equal(Ok(1000))
  runtime.store.cleanup() |> should.equal(Ok(1))
  runtime.store.cleanup() |> should.equal(Ok(0))
  stop(runtime)
}

pub fn cleanup_removes_a_row_when_its_retention_ends_test() {
  let clock = clock_new(1000)
  let assert Ok(runtime) = start_with_clock(1, fn() { clock_get(clock) })
  let assert Ok(rules) = challenge.new("my-app", "login", key)
  let assert Ok(rules) = challenge.with_policy(rules, 10, 2, 20)
  let service = auth.new(runtime.store, rules)
  let assert Ok(_) = auth.issue(service, Account(7), email, auth.MagicLink)
  clock_set(clock, 1029)
  runtime.store.cleanup() |> should.equal(Ok(0))
  clock_set(clock, 1030)
  runtime.store.cleanup() |> should.equal(Ok(1))
  stop(runtime)
}

pub fn observed_expiry_cannot_be_reversed_by_clock_rollback_test() {
  let clock = clock_new(1000)
  let assert Ok(runtime) = start_with_clock(10, fn() { clock_get(clock) })
  let assert Ok(rules) = challenge.new("app", "login", key)
  let assert Ok(rules) = challenge.with_policy(rules, 10, 5, 20)
  let service = auth.new(runtime.store, rules)
  let assert Ok(issued) = auth.issue(service, 1, email, auth.MagicLink)
  clock_set(clock, 1010)
  auth.verify(service, auth.attempt(service, issued.id, email, issued.answer))
  |> should.equal(Error(auth.Refused(store.Expired)))
  clock_set(clock, 1000)
  auth.verify(service, auth.attempt(service, issued.id, email, issued.answer))
  |> should.equal(Error(auth.Refused(store.Expired)))
  stop(runtime)
}

/// The store saw a later time in a command about another challenge. A clock that
/// then goes back must not make this one valid again, nor stop new ones.
pub fn observed_time_expires_every_challenge_after_clock_rollback_test() {
  let clock = clock_new(1000)
  let assert Ok(runtime) = start_with_clock(10, fn() { clock_get(clock) })
  let assert Ok(rules) = challenge.new("app", "login", key)
  let assert Ok(rules) = challenge.with_policy(rules, 10, 5, 20)
  let service = auth.new(runtime.store, rules)
  let assert Ok(unasked) = auth.issue(service, 1, email, auth.MagicLink)
  let assert Ok(asked) = auth.issue(service, 2, email, auth.MagicLink)
  clock_set(clock, 1015)
  auth.verify(service, auth.attempt(service, asked.id, email, asked.answer))
  |> should.equal(Error(auth.Refused(store.Expired)))
  clock_set(clock, 1005)
  auth.verify(service, auth.attempt(service, unasked.id, email, unasked.answer))
  |> should.equal(Error(auth.Refused(store.Expired)))
  let assert Ok(new) = auth.issue(service, 3, email, auth.MagicLink)
  let assert Ok(_) =
    auth.verify(service, auth.attempt(service, new.id, email, new.answer))
  stop(runtime)
}

pub fn a_malformed_attempt_is_refused_and_costs_no_guess_test() {
  let assert Ok(runtime) = start(1)
  let assert Ok(rules) = challenge.new("app", "login", key)
  let assert Ok(rules) = challenge.with_policy(rules, 1000, 1, 1000)
  let service = auth.new(runtime.store, rules)
  let assert Ok(issued) = auth.issue(service, 1, email, auth.MagicLink)
  let malformed = Error(auth.Refused(store.Malformed))
  let long = string.repeat("a", 129)
  auth.verify(service, auth.attempt(service, issued.id, email, long))
  |> should.equal(malformed)
  auth.verify(service, auth.attempt(service, issued.id, "", issued.answer))
  |> should.equal(malformed)
  auth.verify(service, auth.attempt(service, "short", email, issued.answer))
  |> should.equal(malformed)
  // One guess is allowed, so any that counted would refuse this.
  let assert Ok(_) =
    auth.verify(service, auth.attempt(service, issued.id, email, issued.answer))
  stop(runtime)
}

/// How an application judges a submission while an earlier one has no answer:
/// it asks the earlier attempt first, and judges the new answer only when the
/// earlier one was wrong.
fn submit(
  service: auth.Service(a),
  unanswered: Option(auth.Attempt),
  new: auth.Attempt,
) -> Result(challenge.Verified(a), auth.VerifyError) {
  case unanswered {
    None -> auth.verify(service, new)
    Some(earlier) ->
      case auth.verify(service, earlier) {
        Error(auth.Refused(store.WrongAnswer)) -> auth.verify(service, new)
        settled -> settled
      }
  }
}

pub fn a_mistyped_code_in_an_outage_does_not_refuse_the_next_one_test() {
  let assert Ok(runtime) = start(2)
  let assert Ok(rules) = challenge.new("app", "login", key)
  let backing = runtime.store
  let outage =
    store.Store(..backing, verify: fn(_) { Error(store.Unavailable) })
  let service = auth.new(backing, rules)
  let assert Ok(issued) = auth.issue(service, 1, email, auth.MagicLink)
  let typed = auth.attempt(service, issued.id, email, _)
  let assert Error(auth.VerifyUnanswered(mistyped, store.Unavailable)) =
    submit(auth.new(outage, rules), None, typed("mistyped"))
  let assert Ok(_) = submit(service, Some(mistyped), typed(issued.answer))
  // When the unanswered one was right, its evidence answers the next too.
  let assert Ok(issued) = auth.issue(service, 2, email, auth.MagicLink)
  let typed = auth.attempt(service, issued.id, email, _)
  let lossy = store.Store(..backing, verify: lose_first(backing.verify))
  let assert Error(auth.VerifyUnanswered(right, store.Unavailable)) =
    submit(auth.new(lossy, rules), None, typed(issued.answer))
  let assert Ok(evidence) = submit(service, Some(right), typed(issued.answer))
  challenge.subject(evidence) |> should.equal(2)
  stop(runtime)
}

/// After a lost reply the evidence can be asked for again, so the limit must
/// hold for a used challenge too. The memory store saves each count.
pub fn guesses_at_a_used_challenge_are_limited_test() {
  let assert Ok(runtime) = start(1)
  let assert Ok(rules) = challenge.new("app", "login", key)
  let service = auth.new(runtime.store, rules)
  let assert Ok(issued) = auth.issue(service, 1, email, auth.MagicLink)
  let right = auth.attempt(service, issued.id, email, issued.answer)
  let assert Ok(_) = auth.verify(service, right)
  parallel(24, fn() {
    auth.verify(service, auth.attempt(service, issued.id, email, "wrong"))
  })
  |> list.count(fn(reply) { reply == Error(auth.Refused(store.WrongAnswer)) })
  |> should.equal(5)
  auth.verify(service, right)
  |> should.equal(Error(auth.Refused(store.Exhausted)))
  stop(runtime)
}

pub fn wrong_attempt_receipt_survives_later_consumption_test() {
  let assert Ok(runtime) = start(10)
  let backing = runtime.store
  let unreliable = store.Store(..backing, verify: lose_first(backing.verify))
  let assert Ok(rules) = challenge.new("app", "login", key)
  let service = auth.new(unreliable, rules)
  let assert Ok(issued) = auth.issue(service, 1, email, auth.MagicLink)
  let recovery = auth.attempt(service, issued.id, email, "wrong")
  let assert Error(auth.VerifyUnanswered(_, _)) = auth.verify(service, recovery)
  let assert Ok(_) =
    auth.verify(service, auth.attempt(service, issued.id, email, issued.answer))
  auth.verify(service, recovery)
  |> should.equal(Error(auth.Refused(store.WrongAnswer)))
  stop(runtime)
}

pub fn full_store_evicts_expired_unconsumed_challenges_test() {
  let clock = clock_new(1000)
  let assert Ok(runtime) = start_with_clock(2, fn() { clock_get(clock) })
  let assert Ok(rules) = challenge.new("app", "login", key)
  let assert Ok(rules) = challenge.with_policy(rules, 10, 2, 86_400_000)
  let service = auth.new(runtime.store, rules)
  let assert Ok(_) = auth.issue(service, Account(1), email, auth.MagicLink)
  let assert Ok(_) = auth.issue(service, Account(2), email, auth.MagicLink)
  auth.issue(service, Account(3), email, auth.MagicLink)
  |> should.equal(Error(auth.StoreFull))
  // Both challenges have expired, and are far inside their retention.
  clock_set(clock, 1010)
  let assert Ok(_) = auth.issue(service, Account(3), email, auth.MagicLink)
  let assert Ok(_) = auth.issue(service, Account(4), email, auth.MagicLink)
  auth.issue(service, Account(5), email, auth.MagicLink)
  |> should.equal(Error(auth.StoreFull))
  stop(runtime)
}

pub fn full_store_keeps_a_used_challenge_until_it_expires_test() {
  let clock = clock_new(1000)
  let assert Ok(runtime) = start_with_clock(1, fn() { clock_get(clock) })
  let backing = runtime.store
  let unreliable = store.Store(..backing, verify: lose_first(backing.verify))
  let assert Ok(rules) = challenge.new("app", "login", key)
  let assert Ok(rules) = challenge.with_policy(rules, 10, 2, 20)
  let service = auth.new(unreliable, rules)
  let assert Ok(issued) = auth.issue(service, Account(1), email, auth.MagicLink)
  let recovery = auth.attempt(service, issued.id, email, issued.answer)
  let assert Error(auth.VerifyUnanswered(_, _)) = auth.verify(service, recovery)
  clock_set(clock, 1009)
  auth.issue(service, Account(2), email, auth.MagicLink)
  |> should.equal(Error(auth.StoreFull))
  let assert Ok(verified) = auth.verify(service, recovery)
  challenge.subject(verified) |> should.equal(Account(1))
  // It gives no evidence once expired, so it no longer holds its slot.
  clock_set(clock, 1010)
  let assert Ok(_) = auth.issue(service, Account(2), email, auth.MagicLink)
  stop(runtime)
}

/// After retention the right answer hears `Expired` while its row is stored
/// and `Missing` once the row is gone, so `Missing` proves the removal. Only
/// the store's timer removes rows here: a command never removes one unless the
/// store is full.
pub fn the_store_removes_rows_past_retention_by_itself_test() {
  let clock = clock_new(1000)
  let assert Ok(runtime) =
    start_with_cleanup_interval(10, fn() { clock_sample(clock) }, 1)
  let assert Ok(rules) = challenge.new("app", "login", key)
  let assert Ok(rules) = challenge.with_policy(rules, 10, 2, 20)
  let service = auth.new(runtime.store, rules)
  let assert Ok(issued) = auth.issue(service, Account(1), email, auth.MagicLink)
  let attempt = auth.attempt(service, issued.id, email, issued.answer)
  let assert Ok(_) = auth.verify(service, attempt)
  clock_set(clock, 1030)
  // No command runs here, so this sample opens the store's own removal, and
  // the next command waits for its end.
  await_sample(1030) |> should.equal(Ok(Nil))
  auth.verify(service, attempt)
  |> should.equal(Error(auth.Refused(store.Missing)))
  stop(runtime)
}

/// One pass removes at most 1000 rows. The next pass follows at once and not
/// after the interval, so the last of 1001 rows goes too.
pub fn the_store_removes_batches_until_none_is_left_test() {
  let clock = clock_new(1000)
  let assert Ok(runtime) =
    start_with_cleanup_interval(1001, fn() { clock_get(clock) }, 1500)
  let assert Ok(rules) = challenge.new("app", "login", key)
  let assert Ok(rules) = challenge.with_policy(rules, 10, 2, 20)
  let service = auth.new(runtime.store, rules)
  let attempts =
    list.repeat(Nil, 1001)
    |> list.map(fn(_) {
      let assert Ok(issued) =
        auth.issue(service, Account(1), email, auth.MagicLink)
      auth.attempt(service, issued.id, email, issued.answer)
    })
  let gone = fn() {
    list.count(attempts, fn(attempt) {
      auth.verify(service, attempt) == Error(auth.Refused(store.Missing))
    })
  }
  clock_set(clock, 1030)
  wait_until(300, fn() { gone() > 0 }) |> should.be_true
  // Well inside the interval, so no later pass can explain it.
  wait_until(50, fn() { gone() == 1001 }) |> should.be_true
  stop(runtime)
}

fn wait_until(tries: Int, holds: fn() -> Bool) -> Bool {
  case holds(), tries {
    True, _ -> True
    False, 0 -> False
    False, _ -> {
      process.sleep(10)
      wait_until(tries - 1, holds)
    }
  }
}

pub fn an_attempt_repeated_after_expiry_is_refused_and_revives_nothing_test() {
  let clock = clock_new(1000)
  let assert Ok(runtime) = start_with_clock(1, fn() { clock_get(clock) })
  let assert Ok(rules) = challenge.new("app", "login", key)
  let assert Ok(rules) = challenge.with_policy(rules, 10, 2, 20)
  let service = auth.new(runtime.store, rules)
  let assert Ok(issued) = auth.issue(service, Account(1), email, auth.MagicLink)
  let attempt = auth.attempt(service, issued.id, email, issued.answer)
  let assert Ok(_) = auth.verify(service, attempt)
  clock_set(clock, 1010)
  auth.verify(service, attempt)
  |> should.equal(Error(auth.Refused(store.Expired)))
  // The full store drops the row to admit another challenge.
  let assert Ok(_) = auth.issue(service, Account(2), email, auth.MagicLink)
  auth.verify(service, attempt)
  |> should.equal(Error(auth.Refused(store.Missing)))
  // Also when its clock moves back.
  clock_set(clock, 1005)
  auth.verify(service, attempt)
  |> should.equal(Error(auth.Refused(store.Missing)))
  stop(runtime)
}

/// The attempt is made inside the call and kept nowhere, so only the result
/// can give it back.
pub fn an_unanswered_verify_returns_its_attempt_test() {
  let assert Ok(runtime) = start(10)
  let backing = runtime.store
  let unreliable = store.Store(..backing, verify: lose_first(backing.verify))
  let assert Ok(rules) = challenge.new("app", "login", key)
  let service = auth.new(unreliable, rules)
  let assert Ok(issued) = auth.issue(service, Account(7), email, auth.MagicLink)
  let assert Error(auth.VerifyUnanswered(asked, store.Unavailable)) =
    auth.verify(service, auth.attempt(service, issued.id, email, issued.answer))
  // The challenge is consumed, so a new attempt is too late.
  auth.verify(service, auth.attempt(service, issued.id, email, issued.answer))
  |> should.equal(Error(auth.Refused(store.Consumed)))
  let assert Ok(evidence) = auth.verify(service, asked)
  challenge.subject(evidence) |> should.equal(Account(7))
  stop(runtime)
}

/// Evidence asked for twice names one consumption, on which an application
/// builds one session.
pub fn repeated_evidence_has_one_verification_id_test() {
  let assert Ok(runtime) = start(10)
  let assert Ok(rules) = challenge.new("app", "login", key)
  let service = auth.new(runtime.store, rules)
  let assert Ok(issued) = auth.issue(service, Account(7), email, auth.MagicLink)
  let attempt = auth.attempt(service, issued.id, email, issued.answer)
  let assert Ok(first) = auth.verify(service, attempt)
  let assert Ok(again) = auth.verify(service, attempt)
  challenge.verification_id(again)
  |> should.equal(challenge.verification_id(first))
  stop(runtime)
}

@external(erlang, "correio_auth_test_ffi", "clock_sample")
fn clock_sample(clock: Clock) -> Int

@external(erlang, "correio_auth_test_ffi", "await_sample")
fn await_sample(value: Int) -> Result(Nil, Nil)

pub fn invalid_capacity_is_refused_before_a_process_starts_test() {
  let name = process.new_name("correio_test_store")
  memory.new(name, 0) |> should.equal(Error(memory.InvalidCapacity))
  memory.new(name, 1_000_001) |> should.equal(Error(memory.InvalidCapacity))
  process.named(name) |> should.equal(Error(Nil))
}

pub fn failed_store_restarts_empty_under_its_name_test() {
  let assert Ok(runtime) = start(10)
  let assert Ok(rules) = challenge.new("app", "login", key)
  let service = auth.new(runtime.store, rules)
  let assert Ok(issued) = auth.issue(service, Account(1), email, auth.MagicLink)
  let assert Ok(failed) = process.named(runtime.name)
  process.kill(failed)
  let assert Ok(restarted) = await_restart(runtime.name, failed)
  { restarted != failed } |> should.be_true
  // The same store value reaches the replacement, which holds no rows.
  auth.verify(service, auth.attempt(service, issued.id, email, issued.answer))
  |> should.equal(Error(auth.Refused(store.Missing)))
  let assert Ok(_) = auth.issue(service, Account(2), email, auth.MagicLink)
  stop(runtime)
}

pub fn store_failure_leaves_its_callers_running_test() {
  let assert Ok(runtime) =
    start_configured(10, fn(config) {
      memory.with_clock(config, fn() { panic })
    })
  // The command fails inside the store, and this process keeps running.
  runtime.store.now() |> should.equal(Error(store.Unavailable))
  stop(runtime)
}

/// The first clock read of an issue belongs to `now` and the second to the
/// insertion, so this store fails while it writes.
pub fn a_store_that_fails_while_it_writes_gives_no_answer_test() {
  let reads = clock_new(0)
  let assert Ok(runtime) =
    start_configured(10, fn(config) {
      memory.with_clock(config, fn() {
        assert increment(reads) != 2
        1000
      })
    })
  let assert Ok(rules) = challenge.new("app", "login", key)
  let assert Error(auth.IssueUnanswered(_)) =
    auth.issue(
      auth.new(runtime.store, rules),
      Account(1),
      email,
      auth.MagicLink,
    )
  stop(runtime)
}

pub fn a_failed_clock_read_leaves_an_issue_unanswered_test() {
  let assert Ok(runtime) =
    start_configured(10, fn(config) {
      memory.with_clock(config, fn() { panic })
    })
  let assert Ok(rules) = challenge.new("app", "login", key)
  auth.issue(auth.new(runtime.store, rules), Account(1), email, auth.MagicLink)
  |> should.equal(Error(auth.IssueUnanswered(store.Unavailable)))
  stop(runtime)
}

pub fn store_stops_with_its_supervisor_test() {
  let assert Ok(runtime) = start(10)
  runtime.store.now() |> should.be_ok
  stop(runtime)
  runtime.store.now() |> should.equal(Error(store.Unavailable))
}

/// A memory store under its own static supervisor, as an application starts it.
pub type Running(a) {
  Running(supervisor: Pid, name: Name(memory.Message(a)), store: store.Store(a))
}

fn start_configured(
  capacity: Int,
  configure: fn(memory.Config(a)) -> memory.Config(a),
) -> Result(Running(a), Nil) {
  let name = process.new_name("correio_test_store")
  use config <- result.try(
    memory.new(name, capacity) |> result.replace_error(Nil),
  )
  use started <- result.try(
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(memory.supervised(configure(config)))
    |> supervisor.start
    |> result.replace_error(Nil),
  )
  Ok(Running(started.pid, name, memory.store(name)))
}

fn start(capacity: Int) -> Result(Running(a), Nil) {
  start_configured(capacity, fn(config) { config })
}

fn start_with_clock(
  capacity: Int,
  clock: fn() -> Int,
) -> Result(Running(a), Nil) {
  start_configured(capacity, memory.with_clock(_, clock))
}

fn start_with_cleanup_interval(
  capacity: Int,
  clock: fn() -> Int,
  interval_ms: Int,
) -> Result(Running(a), Nil) {
  start_configured(capacity, fn(config) {
    config
    |> memory.with_clock(clock)
    |> memory.with_cleanup_interval(interval_ms)
  })
}

fn stop(running: Running(a)) -> Nil {
  stop_supervisor(running.supervisor)
}

@external(erlang, "correio_auth_test_ffi", "stop_supervisor")
fn stop_supervisor(supervisor: Pid) -> Nil

@external(erlang, "correio_auth_test_ffi", "await_restart")
fn await_restart(name: Name(message), failed: Pid) -> Result(Pid, Nil)

fn settled_row(status: store.Status, expires_at: Int) -> store.Row(Int) {
  store.Row(
    id: "challenge",
    subject: 1,
    scope: "app",
    purpose: "login",
    destination: email,
    verifier: "right-verifier",
    expires_at:,
    retain_until: 2000,
    attempts: 3,
    status:,
    failed_commands: [],
  )
}

fn verify_command(command: String, verifier: String) -> store.Verify {
  store.Verify("challenge", command, "app", "login", email, verifier)
}

/// How a settled challenge ended is disclosed only with proof: every settled
/// row answers a wrong verifier as a wrong answer and records nothing.
pub fn settled_challenge_hides_its_state_from_a_wrong_answer_test() {
  let rows = [
    #(settled_row(store.Withdrawn, 1010), 1009),
    #(settled_row(store.Spent("first", 1001), 1010), 1500),
    #(settled_row(store.Spent("first", 1001), 1010), 2000),
    #(settled_row(store.TimedOut, 1010), 1500),
    #(settled_row(store.Withdrawn, 1010), 1500),
    #(settled_row(store.Active, 1010), 1500),
    #(settled_row(store.Active, 1010), 2000),
  ]
  list.each(rows, fn(case_) {
    let #(row, now) = case_
    list.each(["first", "second"], fn(command) {
      store.verify_row(row, verify_command(command, "wrong-verifier"), now)
      |> should.equal(#(row, Error(store.WrongAnswer)))
    })
  })
}

pub fn settled_challenge_discloses_its_state_to_the_right_answer_test() {
  let spent = settled_row(store.Spent("first", 1001), 1010)
  let right = fn(command) { verify_command(command, "right-verifier") }
  store.verify_row(spent, right("first"), 1009)
  |> should.equal(#(spent, Ok(store.Receipt(spent, 1001))))
  store.verify_row(spent, right("second"), 1009)
  |> should.equal(#(spent, Error(store.Consumed)))
  store.verify_row(spent, right("first"), 1010)
  |> should.equal(#(
    store.Row(..spent, status: store.TimedOut),
    Error(store.Expired),
  ))
  let timed_out = settled_row(store.TimedOut, 1010)
  store.verify_row(timed_out, right("first"), 1500)
  |> should.equal(#(timed_out, Error(store.Expired)))
  let withdrawn = settled_row(store.Withdrawn, 1010)
  store.verify_row(withdrawn, right("first"), 1500)
  |> should.equal(#(withdrawn, Error(store.Revoked)))
  let lapsed = settled_row(store.Active, 1010)
  store.verify_row(lapsed, right("first"), 1500)
  |> should.equal(#(
    store.Row(..lapsed, status: store.TimedOut),
    Error(store.Expired),
  ))
}

pub fn issue_works_again_after_a_lost_reply_test() {
  let assert Ok(runtime) = start(10)
  let backing = runtime.store
  let unreliable = store.Store(..backing, issue: lose_first(backing.issue))
  let assert Ok(rules) = challenge.new("app", "login", key)
  let service = auth.new(unreliable, rules)
  auth.issue(service, 1, email, auth.MagicLink)
  |> should.equal(Error(auth.IssueUnanswered(store.Unavailable)))
  let assert Ok(issued) = auth.issue(service, 1, email, auth.MagicLink)
  let assert Ok(_) =
    auth.verify(service, auth.attempt(service, issued.id, email, issued.answer))
  stop(runtime)
}
