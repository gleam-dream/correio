import correio/challenge
import correio/passwordless as auth
import correio/passwordless/memory
import correio/passwordless/store
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/otp/static_supervisor as supervisor
import gleam/string
import gleeunit/should

type Account {
  Account(id: Int)
}

const key = <<"0123456789abcdef0123456789abcdef":utf8>>

const email = "person@example.com"

const id = "challenge-1"

const answer = "482913"

/// Ten milliseconds of validity, two wrong answers, one hundred milliseconds
/// of retention beyond validity.
fn config() -> challenge.Config {
  let assert Ok(config) = challenge.new("my-app", "login", key)
  let assert Ok(config) = challenge.with_policy(config, 10, 2, 100)
  config
}

fn issued() -> challenge.Challenge(Account) {
  let assert Ok(issued) =
    challenge.issue(
      config(),
      id: id,
      subject: Account(7),
      destination: email,
      answer: answer,
      now: 1000,
    )
  issued
}

fn verify(
  issued: challenge.Challenge(Account),
  command: String,
  answer: String,
  now: Int,
) -> #(
  challenge.Challenge(Account),
  Result(challenge.Verified(Account), store.Refusal),
) {
  challenge.verify(
    config(),
    issued,
    command: command,
    destination: email,
    answer: answer,
    now: now,
  )
}

fn refusal(
  result: Result(challenge.Verified(Account), store.Refusal),
) -> Result(Nil, store.Refusal) {
  case result {
    Ok(_) -> Ok(Nil)
    Error(reason) -> Error(reason)
  }
}

pub fn issue_binds_the_caller_supplied_identity_and_time_test() {
  let issued = issued()
  challenge.id(issued) |> should.equal(id)
  challenge.expires_at(issued) |> should.equal(1010)
  challenge.retain_until(issued) |> should.equal(1110)
}

pub fn the_right_answer_yields_evidence_once_test() {
  let #(spent, result) = verify(issued(), "first", answer, 1005)
  let assert Ok(evidence) = result
  challenge.subject(evidence) |> should.equal(Account(7))
  challenge.destination(evidence) |> should.equal(email)
  challenge.scope(evidence) |> should.equal("my-app")
  challenge.purpose(evidence) |> should.equal("login")
  challenge.authenticated_at(evidence) |> should.equal(1005)
  challenge.verification_id(evidence) |> should.equal(id)
  // Another command cannot consume it again.
  verify(spent, "second", answer, 1006).1
  |> refusal
  |> should.equal(Error(store.Consumed))
}

pub fn a_retry_of_the_spending_command_returns_the_original_receipt_test() {
  let #(spent, _) = verify(issued(), "first", answer, 1005)
  // Until the challenge expires.
  let #(unchanged, result) = verify(spent, "first", answer, 1009)
  unchanged |> should.equal(spent)
  let assert Ok(evidence) = result
  challenge.authenticated_at(evidence) |> should.equal(1005)
}

/// Once expired, a used challenge replies and changes as an unused one, to the
/// right answer and to a wrong one.
pub fn an_expired_challenge_does_not_show_that_it_was_used_test() {
  let unused = issued()
  let #(used, _) = verify(unused, "first", answer, 1005)
  use now <- list.each([1010, 1109, 1110])
  use #(command, given, reply) <- list.each([
    #("first", answer, store.Expired),
    #("other", answer, store.Expired),
    #("other", "000000", store.WrongAnswer),
  ])
  let #(used_after, used_reply) = verify(used, command, given, now)
  let #(unused_after, unused_reply) = verify(unused, command, given, now)
  used_reply |> should.equal(Error(reply))
  unused_reply |> should.equal(Error(reply))
  { used_after == used } |> should.equal(unused_after == unused)
}

pub fn wrong_answers_count_to_lockout_test() {
  let #(once, first) = verify(issued(), "a", "000000", 1001)
  first |> refusal |> should.equal(Error(store.WrongAnswer))
  let #(twice, second) = verify(once, "b", "000001", 1002)
  second |> refusal |> should.equal(Error(store.WrongAnswer))
  // The budget is spent: even the right answer is refused.
  let #(locked, third) = verify(twice, "c", answer, 1003)
  third |> refusal |> should.equal(Error(store.Exhausted))
  locked |> should.equal(twice)
}

pub fn a_recorded_wrong_answer_keeps_its_outcome_test() {
  let #(once, _) = verify(issued(), "a", "000000", 1001)
  // Retrying the same command spends no further attempt.
  let #(again, retry) = verify(once, "a", "000000", 1002)
  retry |> refusal |> should.equal(Error(store.WrongAnswer))
  again |> should.equal(once)
  // A recorded command stays refused even with the right answer.
  verify(again, "a", answer, 1003).1
  |> refusal
  |> should.equal(Error(store.WrongAnswer))
  // One attempt is left for a new command.
  verify(again, "b", answer, 1003).1 |> refusal |> should.equal(Ok(Nil))
}

pub fn expiry_refuses_the_right_answer_and_hides_it_from_a_wrong_one_test() {
  let issued = issued()
  verify(issued, "a", "000000", 1010).1
  |> refusal
  |> should.equal(Error(store.WrongAnswer))
  verify(issued, "a", answer, 1010).1
  |> refusal
  |> should.equal(Error(store.Expired))
}

/// The person's own wrong answers count together with those of anyone who
/// guesses after the challenge was used.
pub fn guesses_at_a_used_challenge_are_limited_test() {
  let #(once, _) = verify(issued(), "a", "000000", 1001)
  let #(used, _) = verify(once, "first", answer, 1002)
  // One attempt is left, so the consuming command still gets its evidence.
  verify(used, "first", answer, 1003).1 |> refusal |> should.equal(Ok(Nil))
  // Its identity stays that of the right answer.
  verify(used, "first", "000000", 1003)
  |> should.equal(#(used, Error(store.WrongAnswer)))
  let #(guessed, reply) = verify(used, "b", "000001", 1004)
  reply |> refusal |> should.equal(Error(store.WrongAnswer))
  // A repeated command is counted once.
  verify(guessed, "b", "000001", 1004).0 |> should.equal(guessed)
  use command <- list.each(["first", "other"])
  verify(guessed, command, answer, 1005)
  |> should.equal(#(guessed, Error(store.Exhausted)))
}

/// Nobody without the right answer can tell a used challenge from an unused
/// one: guess by guess both give the same reply, and both record the same,
/// before and across expiry.
pub fn a_used_challenge_answers_guesses_as_an_unused_one_test() {
  use limit <- list.each([1, 2, 5])
  let assert Ok(rules) = challenge.with_policy(config(), 10, limit, 100)
  let ask = fn(challenge, command, answer, now) {
    challenge.verify(
      rules,
      challenge,
      command:,
      destination: email,
      answer:,
      now:,
    )
  }
  use typos <- list.each(list.filter([0, 1, 4], fn(typos) { typos < limit }))
  let assert Ok(issued) =
    challenge.issue(
      rules,
      id:,
      subject: Account(7),
      destination: email,
      answer:,
      now: 1000,
    )
  let unused =
    int.range(0, typos, issued, fn(challenge, n) {
      ask(challenge, "typo" <> int.to_string(n), "wrong", 1001).0
    })
  let #(used, consumed) = ask(unused, "first", answer, 1002)
  consumed |> should.be_ok
  // The number of guesses before expiry.
  use before <- list.each([0, 1, 3, 6, 12])
  let #(used, unused) =
    int.range(0, 12, #(used, unused), fn(pair, n) {
      let now = case n < before {
        True -> 1009
        False -> 1010
      }
      let command = "guess" <> int.to_string(n)
      let #(used, used_reply) = ask(pair.0, command, "wrong", now)
      let #(unused, unused_reply) = ask(pair.1, command, "wrong", now)
      used_reply |> should.equal(unused_reply)
      let unused_row = challenge.to_stored(unused)
      store.Row(..challenge.to_stored(used), status: unused_row.status)
      |> should.equal(unused_row)
      #(used, unused)
    })
  // The right answer cannot tell them apart either, once guesses ran out.
  use now <- list.each(case before + typos >= limit {
    True -> [1009, 1010]
    False -> [1010]
  })
  use command <- list.each(["first", "other"])
  let reply = ask(used, command, answer, now).1
  reply |> should.be_error
  reply |> should.equal(ask(unused, command, answer, now).1)
}

pub fn revoke_withdraws_the_challenge_test() {
  let #(withdrawn, result) = challenge.revoke(config(), issued(), now: 1001)
  result |> should.equal(Ok(Nil))
  verify(withdrawn, "a", answer, 1002).1
  |> refusal
  |> should.equal(Error(store.Revoked))
  // Revoking again is harmless; revoking a consumed challenge is refused.
  challenge.revoke(config(), withdrawn, now: 1003).1 |> should.equal(Ok(Nil))
  let #(spent, _) = verify(issued(), "first", answer, 1005)
  challenge.revoke(config(), spent, now: 1006).1
  |> should.equal(Error(store.AlreadyConsumed))
}

pub fn bindings_are_checked_test() {
  let issued = issued()
  challenge.verify(
    config(),
    issued,
    command: "a",
    destination: "other@example.com",
    answer: answer,
    now: 1001,
  ).1
  |> refusal
  |> should.equal(Error(store.BindingMismatch))
  let assert Ok(other) = challenge.new("my-app", "invite", key)
  challenge.verify(
    other,
    issued,
    command: "a",
    destination: email,
    answer: answer,
    now: 1001,
  ).1
  |> refusal
  |> should.equal(Error(store.BindingMismatch))
  challenge.revoke(other, issued, now: 1001).1
  |> should.equal(Error(store.OtherBinding))
}

pub fn a_different_key_cannot_verify_test() {
  let assert Ok(other) =
    challenge.new("my-app", "login", <<"fedcba9876543210fedcba9876543210":utf8>>)
  let assert Ok(other) = challenge.with_policy(other, 10, 2, 100)
  challenge.verify(
    other,
    issued(),
    command: "a",
    destination: email,
    answer: answer,
    now: 1001,
  ).1
  |> refusal
  |> should.equal(Error(store.WrongAnswer))
}

pub fn malformed_input_changes_nothing_test() {
  let issued = issued()
  let long = string.repeat("x", 129)
  list.each(
    [#("a", email, long), #("", email, answer), #("a", "", answer)],
    fn(input) {
      let #(command, destination, answer) = input
      challenge.verify(
        config(),
        issued,
        command: command,
        destination: destination,
        answer: answer,
        now: 1001,
      )
      |> should.equal(#(issued, Error(store.Malformed)))
    },
  )
}

pub fn invalid_issue_input_is_refused_test() {
  let issue = fn(id, destination, answer) {
    challenge.issue(
      config(),
      id: id,
      subject: Account(7),
      destination: destination,
      answer: answer,
      now: 1000,
    )
  }
  issue("", email, answer) |> should.equal(Error(challenge.InvalidId))
  issue("a\nb", email, answer) |> should.equal(Error(challenge.InvalidId))
  issue(id, "a\r\nb", answer)
  |> should.equal(Error(challenge.InvalidDestination))
  issue(id, email, "") |> should.equal(Error(challenge.InvalidAnswer))
  issue(id, email, string.repeat("x", 129))
  |> should.equal(Error(challenge.InvalidAnswer))
}

pub fn invalid_configuration_is_refused_test() {
  challenge.new("", "login", key)
  |> should.equal(Error(challenge.InvalidBinding))
  challenge.new("my-app", "login", <<1, 2, 3>>)
  |> should.equal(Error(challenge.WeakKey))
  challenge.new("my-app", "login", <<key:bits, 1:1>>)
  |> should.equal(Error(challenge.WeakKey))
  let assert Ok(config) = challenge.new("my-app", "login", key)
  challenge.with_policy(config, 0, 2, 100)
  |> should.equal(Error(challenge.InvalidPolicy))
}

pub fn randomness_is_a_separate_helper_test() {
  [
    challenge.SixDigits,
    challenge.SevenDigits,
    challenge.EightDigits,
    challenge.NineDigits,
    challenge.TenDigits,
  ]
  |> list.map(fn(length) { string.length(challenge.random_code(length)) })
  |> should.equal([6, 7, 8, 9, 10])
  string.length(challenge.random_token()) |> should.equal(43)
  string.length(challenge.random_id()) |> should.equal(43)
  { challenge.random_id() != challenge.random_id() } |> should.be_true
}

/// The store-backed service and the pure core give the same answers to the
/// same inputs: the same key, binding, policy, identifier, answer and time.
pub fn the_service_and_the_pure_core_agree_test() {
  // Each step is the time, destination and answer of a fresh command.
  let scenarios = [
    // Wrong answer, other destination, consumption, then replay.
    [
      #(1001, email, "000000"),
      #(1002, "other@example.com", "right"),
      #(1003, email, "right"),
      #(1004, email, "right"),
      #(1005, email, "000000"),
      #(1006, email, "right"),
      #(1010, email, "000000"),
      #(1010, email, "right"),
    ],
    // Lockout.
    [
      #(1001, email, "000000"),
      #(1002, email, "000001"),
      #(1003, email, "right"),
    ],
    // Expiry seen by a wrong and by a right answer.
    [#(1010, email, "000000"), #(1010, email, "right"), #(1020, email, "right")],
    // Past retention.
    [#(1110, email, "right")],
  ]
  list.each(scenarios, fn(steps) {
    let clock = clock_new(1000)
    let name = process.new_name("challenge_agreement")
    let assert Ok(memory_config) = memory.new(name, 10)
    let memory_config =
      memory.with_clock(memory_config, fn() { clock_get(clock) })
    let assert Ok(running) =
      supervisor.new(supervisor.OneForOne)
      |> supervisor.add(memory.supervised(memory_config))
      |> supervisor.start
    let service = auth.new(memory.store(name), config())
    let assert Ok(served) =
      auth.issue(
        service,
        Account(7),
        email,
        auth.EmailCode(challenge.SixDigits),
      )
    let served_id = served.id
    let right = served.answer
    let assert Ok(pure) =
      challenge.issue(
        config(),
        id: served_id,
        subject: Account(7),
        destination: email,
        answer: right,
        now: 1000,
      )
    challenge.expires_at(pure)
    |> should.equal(served.expires_at)
    list.fold(steps, pure, fn(pure, step) {
      // Between steps the caller keeps only the stored form.
      let assert Ok(pure) =
        challenge.from_stored(config(), challenge.to_stored(pure))
      let #(now, destination, given) = step
      let given = case given {
        "right" -> right
        wrong -> wrong
      }
      clock_set(clock, now)
      let from_service = case
        auth.verify(
          service,
          served_id,
          destination,
          given,
          challenge.random_token(),
        )
      {
        Ok(evidence) ->
          Ok(#(
            challenge.subject(evidence),
            challenge.destination(evidence),
            challenge.scope(evidence),
            challenge.purpose(evidence),
            challenge.authenticated_at(evidence),
            challenge.verification_id(evidence),
          ))
        Error(auth.Refused(reason)) -> Error(reason)
        Error(_) -> panic as "storage failed"
      }
      let #(pure, result) =
        challenge.verify(
          config(),
          pure,
          command: challenge.random_id(),
          destination: destination,
          answer: given,
          now: now,
        )
      let from_core = case result {
        Ok(evidence) ->
          Ok(#(
            challenge.subject(evidence),
            challenge.destination(evidence),
            challenge.scope(evidence),
            challenge.purpose(evidence),
            challenge.authenticated_at(evidence),
            challenge.verification_id(evidence),
          ))
        Error(reason) -> Error(reason)
      }
      from_core |> should.equal(from_service)
      pure
    })
    stop_supervisor(running.pid)
  })
}

/// Revocation agrees as well.
pub fn the_service_and_the_pure_core_agree_on_revocation_test() {
  let clock = clock_new(1000)
  let name = process.new_name("challenge_revocation_agreement")
  let assert Ok(memory_config) = memory.new(name, 10)
  let memory_config =
    memory.with_clock(memory_config, fn() { clock_get(clock) })
  let assert Ok(running) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(memory.supervised(memory_config))
    |> supervisor.start
  let service = auth.new(memory.store(name), config())
  let assert Ok(served) = auth.issue(service, Account(7), email, auth.MagicLink)
  let served_id = served.id
  let right = served.answer
  let assert Ok(pure) =
    challenge.issue(
      config(),
      id: served_id,
      subject: Account(7),
      destination: email,
      answer: right,
      now: 1000,
    )
  clock_set(clock, 1001)
  let #(pure, revoked) = challenge.revoke(config(), pure, now: 1001)
  case auth.revoke(service, served_id), revoked {
    Ok(Nil), Ok(Nil) -> Nil
    _, _ -> panic as "revocation disagrees"
  }
  let assert Error(auth.Refused(reason)) =
    auth.verify(service, served_id, email, right, challenge.random_token())
  challenge.verify(
    config(),
    pure,
    command: challenge.random_id(),
    destination: email,
    answer: right,
    now: 1001,
  ).1
  |> refusal
  |> should.equal(Error(reason))
  stop_supervisor(running.pid)
}

type Clock

@external(erlang, "correio_auth_test_ffi", "clock_new")
fn clock_new(now: Int) -> Clock

@external(erlang, "correio_auth_test_ffi", "clock_get")
fn clock_get(clock: Clock) -> Int

@external(erlang, "correio_auth_test_ffi", "clock_set")
fn clock_set(clock: Clock, now: Int) -> Nil

@external(erlang, "correio_auth_test_ffi", "stop_supervisor")
fn stop_supervisor(supervisor: process.Pid) -> Nil

/// The stored form is plain data that any storage can keep, and reading it
/// back gives a challenge that behaves exactly like the original.
pub fn the_stored_form_round_trips_test() {
  let #(once, _) = verify(issued(), "a", "000000", 1001)
  let #(spent, _) = verify(once, "first", answer, 1005)
  let #(withdrawn, _) = challenge.revoke(config(), issued(), now: 1001)
  let #(exhausted, _) = verify(once, "b", "000000", 1002)
  let #(guessed, _) = verify(spent, "b", "000000", 1006)
  let originals = [issued(), once, spent, withdrawn, exhausted, guessed]
  list.each(originals, fn(original) {
    let stored = challenge.to_stored(original)
    let assert Ok(restored) = challenge.from_stored(config(), stored)
    challenge.to_stored(restored) |> should.equal(stored)
    list.each(
      [
        #("first", answer, 1006),
        #("b", answer, 1006),
        #("c", "000000", 1006),
        #("a", answer, 1006),
        #("d", answer, 1010),
        #("first", answer, 1110),
      ],
      fn(step) {
        let #(command, given, now) = step
        let #(left, left_result) = verify(original, command, given, now)
        let #(right, right_result) = verify(restored, command, given, now)
        challenge.to_stored(right) |> should.equal(challenge.to_stored(left))
        right_result |> should.equal(left_result)
      },
    )
  })
}

pub fn the_stored_form_carries_the_keyed_verifier_not_the_answer_test() {
  let stored = challenge.to_stored(issued())
  stored.terms.id |> should.equal(id)
  stored.terms.subject |> should.equal(Account(7))
  stored.terms.scope |> should.equal("my-app")
  stored.terms.purpose |> should.equal("login")
  stored.terms.destination |> should.equal(email)
  stored.terms.expires_at |> should.equal(1010)
  stored.terms.retain_until |> should.equal(1110)
  stored.terms.max_attempts |> should.equal(2)
  stored.status |> should.equal(store.Active)
  stored.failed_commands |> should.equal([])
  string.length(stored.terms.verifier) |> should.equal(64)
  string.contains(stored.terms.verifier, answer) |> should.be_false
}

/// The verifier of these inputs, computed outside Correio: HMAC-SHA256 over the
/// length-prefixed fields. A different value here would refuse every answer to
/// a challenge that is already stored.
pub fn the_verifier_format_is_stable_test() {
  challenge.to_stored(issued()).terms.verifier
  |> should.equal(
    "F8F869450BB1BEAD04EE20D939E75DDD51485101FC845586DAABBD99B84C201E",
  )
}

pub fn a_stored_form_under_another_binding_is_refused_test() {
  let stored = challenge.to_stored(issued())
  let assert Ok(invite) = challenge.new("my-app", "invite", key)
  challenge.from_stored(invite, stored)
  |> should.equal(Error(challenge.ForeignBinding))
  let assert Ok(other_app) = challenge.new("other-app", "login", key)
  challenge.from_stored(other_app, stored)
  |> should.equal(Error(challenge.ForeignBinding))
}

pub fn a_malformed_stored_form_is_refused_test() {
  let stored = challenge.to_stored(issued())
  let #(once, _) = verify(issued(), "a", "000000", 1001)
  let once = challenge.to_stored(once)
  let refused = [
    #(
      store.Row(..stored, terms: store.Terms(..stored.terms, id: "")),
      challenge.MalformedId,
    ),
    #(
      store.Row(..stored, terms: store.Terms(..stored.terms, id: "a\nb")),
      challenge.MalformedId,
    ),
    #(
      store.Row(..stored, terms: store.Terms(..stored.terms, destination: "")),
      challenge.MalformedDestination,
    ),
    #(
      store.Row(..stored, terms: store.Terms(..stored.terms, verifier: "")),
      challenge.MalformedVerifier,
    ),
    #(
      store.Row(
        ..stored,
        terms: store.Terms(..stored.terms, verifier: "right-verifier"),
      ),
      challenge.MalformedVerifier,
    ),
    #(
      store.Row(
        ..stored,
        terms: store.Terms(
          ..stored.terms,
          verifier: string.lowercase(stored.terms.verifier),
        ),
      ),
      challenge.MalformedVerifier,
    ),
    #(
      store.Row(
        ..stored,
        terms: store.Terms(..stored.terms, retain_until: 1010),
      ),
      challenge.InconsistentTimes,
    ),
    #(
      store.Row(..stored, terms: store.Terms(..stored.terms, retain_until: 900)),
      challenge.InconsistentTimes,
    ),
    #(
      store.Row(
        ..stored,
        terms: store.Terms(..stored.terms, retain_until: 1010 + 2_592_000_001),
      ),
      challenge.InconsistentTimes,
    ),
    #(
      store.Row(..stored, terms: store.Terms(..stored.terms, max_attempts: -1)),
      challenge.InconsistentAttempts,
    ),
    #(
      store.Row(..stored, terms: store.Terms(..stored.terms, max_attempts: 101)),
      challenge.InconsistentAttempts,
    ),
    #(
      store.Row(..once, terms: store.Terms(..once.terms, max_attempts: 0)),
      challenge.InconsistentAttempts,
    ),
    #(
      store.Row(..once, failed_commands: ["a", "a"]),
      challenge.InconsistentAttempts,
    ),
    #(store.Row(..once, failed_commands: [""]), challenge.InconsistentAttempts),
    #(
      store.Row(..stored, terms: store.Terms(..stored.terms, max_attempts: 0)),
      challenge.InconsistentAttempts,
    ),
    #(
      store.Row(..stored, status: store.Spent("first", 1010)),
      challenge.InconsistentStatus,
    ),
    #(
      store.Row(..stored, status: store.Spent("", 1005)),
      challenge.InconsistentStatus,
    ),
    #(
      store.Row(..once, status: store.Spent("a", 1005)),
      challenge.InconsistentStatus,
    ),
  ]
  list.each(refused, fn(case_) {
    let #(stored, reason) = case_
    challenge.from_stored(config(), stored) |> should.equal(Error(reason))
  })
}
