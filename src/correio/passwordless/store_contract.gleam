//// Checks that a store keeps the rules a `Service` rests on. Run it from the
//// tests of a custom store, against real storage:
////
//// ```gleam
//// assert store_contract.broken_rules(my_store, a_subject) == []
//// assert store_contract.answers_without_storage(my_stopped_store, a_subject) == []
//// ```
////
//// It writes challenges with new identifiers and needs room for sixteen. It
//// takes about a second, because one rule holds after a challenge expires. Give
//// a store that uses a connection pool several connections: a pool of one puts
//// the commands in sequence and hides a missing lock.
////
//// It cannot see three rules: that the store samples its time after it
//// acquires serialization, that a save which fails is reported when the read
//// before it worked, and that every row is kept until it expires, also in a full
//// store. Test those with the storage itself.

import correio/challenge
import correio/passwordless/store.{type Store}
import gleam/erlang/process
import gleam/list
import gleam/result

pub type Rule {
  /// A consumption, a wrong answer, or a withdrawal is stored before the store
  /// answers, so the next command sees it.
  SavesBeforeItAnswers
  /// Of many right and wrong answers at once on one challenge, one consumes
  /// it, and it stays consumed. Of many right answers and withdrawals at once,
  /// either one answer consumes it or it is withdrawn.
  SerializesCommands
  /// Of many wrong answers at once on one challenge, only as many are judged as
  /// the challenge allows, also when it was used before: a used challenge can
  /// return its evidence again. This limit is what protects a short code.
  LimitsGuessesAtOnce
  /// A challenge, used or not, is refused, and cannot be withdrawn, once `now`
  /// has reached its expiry: `now`, `verify` and `revoke` read one clock, in
  /// milliseconds. The store saves that it expired, or no longer has it.
  RefusesAfterExpiry
  /// An `issue` with a stored identifier answers a fault and changes nothing,
  /// also when the challenge is unused or withdrawn.
  NeverReplacesAnIdentifier
  /// A repeated command gets its first answer until the challenge expires, and
  /// a repeated wrong one uses no other guess.
  KeepsCommandIdentities
  /// A receipt holds the terms of the challenge that the command names, and the
  /// time at which it was consumed.
  ReturnsTheRightReceipt
}

pub type Command {
  Now
  Issue
  Verify
  Revoke
}

const key = <<"store contract test key, 32 bytes":utf8>>

const destination = "person@example.com"

const answer = "right"

/// Challenges that expire while the other rules are checked: one that
/// `consuming` consumed, and two unused ones.
type Expiring(a) {
  Expiring(
    used: store.Terms(a),
    consuming: store.Verify,
    unused: store.Terms(a),
    unasked: store.Terms(a),
  )
}

/// The rules that `store` broke, or did not show because it answered a fault or
/// was too slow.
pub fn broken_rules(store: Store(a), subject: a) -> List(Rule) {
  let expiring = {
    use used <- result.try(issued(store, rules(1000), subject))
    let consuming = asking(rules(1000), used, answer)
    // A refusal here, for example because the challenge expired before it was
    // consumed, leaves nothing that could show the rule.
    use consumed <- result.try(store.verify(consuming))
    use _ <- result.try(result.replace_error(consumed, store.Unavailable))
    use unused <- result.try(issued(store, rules(1000), subject))
    use unasked <- result.map(issued(store, rules(1000), subject))
    Expiring(used:, consuming:, unused:, unasked:)
  }
  [
    #(SavesBeforeItAnswers, saves_before_it_answers),
    #(SerializesCommands, serializes_commands),
    #(LimitsGuessesAtOnce, limits_guesses_at_once),
    #(NeverReplacesAnIdentifier, never_replaces_an_identifier),
    #(KeepsCommandIdentities, keeps_command_identities),
    #(ReturnsTheRightReceipt, returns_the_right_receipt),
    #(RefusesAfterExpiry, fn(store, _) {
      result.try(expiring, refuses_after_expiry(store, _))
    }),
  ]
  |> list.filter_map(fn(rule) {
    case { rule.1 }(store, subject) {
      Ok(True) -> Error(Nil)
      Ok(False) | Error(_) -> Ok(rule.0)
    }
  })
}

/// The commands that `store` answered although its storage cannot be reached.
/// Each must report a fault: `Missing` would present no answer as an answer.
pub fn answers_without_storage(store: Store(a), subject: a) -> List(Command) {
  let rules = rules(60_000)
  let assert Ok(terms) =
    challenge.terms(
      rules,
      challenge.random_id(),
      subject,
      destination,
      answer,
      0,
    )
  [
    #(Now, result.is_ok(store.now())),
    #(Issue, result.is_ok(store.issue(terms))),
    #(Verify, result.is_ok(store.verify(asking(rules, terms, answer)))),
    #(
      Revoke,
      result.is_ok(store.revoke(challenge.revoke_command(rules, terms.id))),
    ),
  ]
  |> list.filter_map(fn(command) {
    case command.1 {
      True -> Ok(command.0)
      False -> Error(Nil)
    }
  })
}

fn saves_before_it_answers(
  store: Store(a),
  subject: a,
) -> Result(Bool, store.Fault) {
  let rules = rules(60_000)
  use used <- result.try(issued(store, rules, subject))
  use first <- result.try(store.verify(asking(rules, used, answer)))
  use second <- result.try(store.verify(asking(rules, used, answer)))
  use guessed <- result.try(issued(store, rules, subject))
  use _ <- result.try(store.verify(asking(rules, guessed, "wrong")))
  use _ <- result.try(store.verify(asking(rules, guessed, "wrong")))
  use spent <- result.try(store.verify(asking(rules, guessed, answer)))
  use withdrawn <- result.try(issued(store, rules, subject))
  use revoked <- result.try(
    store.revoke(challenge.revoke_command(rules, withdrawn.id)),
  )
  use after <- result.map(store.verify(asking(rules, withdrawn, answer)))
  result.is_ok(first)
  && second == Error(store.Consumed)
  && spent == Error(store.Exhausted)
  && revoked == Ok(Nil)
  && after == Error(store.Revoked)
}

fn serializes_commands(
  store: Store(a),
  subject: a,
) -> Result(Bool, store.Fault) {
  let rules = rules_with(60_000, 24)
  use terms <- result.try(issued(store, rules, subject))
  // A wrong answer goes first, so that it can read the row before a right one
  // consumes the challenge, and save it after.
  let answers =
    list.interleave([list.repeat("wrong", 12), list.repeat(answer, 12)])
  use replies <- result.try(ask_at_once(store, rules, terms, answers))
  use after <- result.try(store.verify(asking(rules, terms, answer)))
  use terms <- result.try(issued(store, rules, subject))
  let revoke = fn() {
    store.revoke(challenge.revoke_command(rules, terms.id))
    |> result.map(fn(reply) { #(Revoke, result.is_ok(reply)) })
  }
  let verify = fn() {
    store.verify(asking(rules, terms, answer))
    |> result.map(fn(reply) { #(Verify, result.is_ok(reply)) })
  }
  // Alternating, so that both kinds are among the first to get a connection.
  use won <- result.map(
    at_once(list.interleave([list.repeat(revoke, 12), list.repeat(verify, 12)])),
  )
  let won = list.filter(won, fn(reply) { reply.1 })
  { won == [#(Verify, True)] || won == list.repeat(#(Revoke, True), 12) }
  && list.count(replies, result.is_ok) == 1
  && count(replies, store.Consumed) == 11
  && count(replies, store.WrongAnswer) == 12
  && after == Error(store.Consumed)
}

fn limits_guesses_at_once(
  store: Store(a),
  subject: a,
) -> Result(Bool, store.Fault) {
  let rules = rules(60_000)
  let limited = fn(terms: store.Terms(a)) {
    let answers = list.repeat("wrong", 24)
    use replies <- result.map(ask_at_once(store, rules, terms, answers))
    count(replies, store.WrongAnswer) == terms.max_attempts
    && count(replies, store.Exhausted) == 24 - terms.max_attempts
  }
  use unused <- result.try(issued(store, rules, subject))
  use unused_limited <- result.try(limited(unused))
  use used <- result.try(issued(store, rules, subject))
  let right = asking(rules, used, answer)
  use _ <- result.try(store.verify(right))
  use used_limited <- result.try(limited(used))
  use after <- result.map(store.verify(right))
  unused_limited && used_limited && after == Error(store.Exhausted)
}

fn count(
  replies: List(Result(store.Receipt(a), store.Refusal)),
  refusal: store.Refusal,
) -> Int {
  list.count(replies, fn(reply) { reply == Error(refusal) })
}

/// The replies to one command for each answer, sent together.
fn ask_at_once(
  store: Store(a),
  rules: challenge.Config,
  terms: store.Terms(a),
  answers: List(String),
) -> Result(List(Result(store.Receipt(a), store.Refusal)), store.Fault) {
  list.map(answers, fn(answer) {
    fn() { store.verify(asking(rules, terms, answer)) }
  })
  |> at_once
}

/// The replies to commands that as many processes send together.
fn at_once(
  commands: List(fn() -> Result(reply, store.Fault)),
) -> Result(List(reply), store.Fault) {
  let replies = process.new_subject()
  list.each(commands, fn(command) {
    process.spawn(fn() { process.send(replies, command()) })
  })
  list.try_map(commands, fn(_) {
    process.receive(replies, 10_000)
    |> result.unwrap(Error(store.Unavailable))
  })
}

fn refuses_after_expiry(
  store: Store(a),
  expiring: Expiring(a),
) -> Result(Bool, store.Fault) {
  let Expiring(used:, consuming:, unused:, unasked:) = expiring
  let rules = rules(1000)
  use _ <- result.try(wait_until(store, unasked.expires_at, 120))
  // The consuming command comes first: the next one can change the row.
  use asked <- result.try(list.try_map(
    [consuming, asking(rules, used, answer), asking(rules, unused, answer)],
    store.verify,
  ))
  use revoked <- result.map(
    list.try_map([used, unasked], fn(terms) {
      store.revoke(challenge.revoke_command(rules, terms.id))
    }),
  )
  // A store may drop a row once it has expired.
  list.all(asked, fn(reply) {
    reply == Error(store.Expired) || reply == Error(store.Missing)
  })
  && list.all(revoked, fn(reply) {
    reply == Error(store.AlreadyExpired)
    || reply == Error(store.NoSuchChallenge)
  })
}

/// Waits for the store's own time, for `tries` times 10 ms. A store whose clock
/// stands still, or is not in milliseconds, does not reach it: that shows
/// nothing about the rule, so it is a fault.
fn wait_until(
  store: Store(a),
  time: Int,
  tries: Int,
) -> Result(Nil, store.Fault) {
  use now <- result.try(store.now())
  case now >= time {
    True -> Ok(Nil)
    False if tries <= 0 -> Error(store.Unavailable)
    False -> {
      process.sleep(10)
      wait_until(store, time, tries - 1)
    }
  }
}

fn never_replaces_an_identifier(
  store: Store(a),
  subject: a,
) -> Result(Bool, store.Fault) {
  let rules = rules(60_000)
  use used <- result.try(issued(store, rules, subject))
  use _ <- result.try(store.verify(asking(rules, used, answer)))
  let used_again = store.issue(used)
  use after_use <- result.try(store.verify(asking(rules, used, answer)))
  use guessed <- result.try(issued(store, rules, subject))
  use _ <- result.try(store.verify(asking(rules, guessed, "wrong")))
  let guessed_again = store.issue(guessed)
  // Two guesses are allowed, so this one is the last when the first counts.
  use _ <- result.try(store.verify(asking(rules, guessed, "wrong")))
  use after_guesses <- result.try(store.verify(asking(rules, guessed, answer)))
  use withdrawn <- result.try(issued(store, rules, subject))
  use _ <- result.try(
    store.revoke(challenge.revoke_command(rules, withdrawn.id)),
  )
  let withdrawn_again = store.issue(withdrawn)
  use after_revoke <- result.map(store.verify(asking(rules, withdrawn, answer)))
  result.is_error(withdrawn_again)
  && after_revoke == Error(store.Revoked)
  && result.is_error(used_again)
  && after_use == Error(store.Consumed)
  && result.is_error(guessed_again)
  && after_guesses == Error(store.Exhausted)
}

fn keeps_command_identities(
  store: Store(a),
  subject: a,
) -> Result(Bool, store.Fault) {
  let rules = rules_with(60_000, 3)
  use terms <- result.try(issued(store, rules, subject))
  let wrong = asking(rules, terms, "wrong")
  let right = asking(rules, terms, answer)
  use wrong_first <- result.try(store.verify(wrong))
  use _ <- result.try(store.verify(asking(rules, terms, "wrong")))
  // Three guesses are allowed, so a repeat that cost one would exhaust them.
  use wrong_again <- result.try(store.verify(wrong))
  use first <- result.try(store.verify(right))
  // At a later time, so a repeat that is dated again differs.
  use now <- result.try(store.now())
  use _ <- result.try(wait_until(store, now + 1, 120))
  use again <- result.try(store.verify(right))
  use wrong_late <- result.map(store.verify(wrong))
  let refused = Error(store.WrongAnswer)
  result.is_ok(first)
  && again == first
  && wrong_first == refused
  && wrong_again == refused
  && wrong_late == refused
}

fn returns_the_right_receipt(
  store: Store(a),
  subject: a,
) -> Result(Bool, store.Fault) {
  let rules = rules(60_000)
  use one <- result.try(issued(store, rules, subject))
  use other <- result.try(issued(store, rules, subject))
  use before <- result.try(store.now())
  use first <- result.try(store.verify(asking(rules, one, answer)))
  use second <- result.try(store.verify(asking(rules, other, answer)))
  use after <- result.map(store.now())
  let names = fn(reply, expected) {
    case reply {
      Ok(store.Receipt(terms:, authenticated_at:)) ->
        before <= authenticated_at
        && authenticated_at <= after
        && terms == expected
      Error(_) -> False
    }
  }
  names(first, one) && names(second, other)
}

fn rules(ttl_ms: Int) -> challenge.Config {
  rules_with(ttl_ms, 2)
}

fn rules_with(ttl_ms: Int, attempts: Int) -> challenge.Config {
  let assert Ok(rules) = challenge.new("store-contract", "check", key)
  let assert Ok(rules) = challenge.with_policy(rules, ttl_ms, attempts, 60_000)
  rules
}

/// Stores a new challenge. A full store counts as a fault here.
fn issued(
  store: Store(a),
  rules: challenge.Config,
  subject: a,
) -> Result(store.Terms(a), store.Fault) {
  use now <- result.try(store.now())
  let assert Ok(terms) =
    challenge.terms(
      rules,
      challenge.random_id(),
      subject,
      destination,
      answer,
      now,
    )
  case store.issue(terms) {
    Ok(Ok(Nil)) -> Ok(terms)
    Ok(Error(store.Full)) -> Error(store.Unavailable)
    Error(fault) -> Error(fault)
  }
}

/// A new command on the challenge, with its own identity.
fn asking(
  rules: challenge.Config,
  terms: store.Terms(a),
  answer: String,
) -> store.Verify {
  let assert Ok(command) =
    challenge.verify_command(
      rules,
      terms.id,
      challenge.random_id(),
      destination,
      answer,
    )
  command
}
