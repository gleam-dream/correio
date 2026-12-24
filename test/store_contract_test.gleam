import correio/passwordless/memory
import correio/passwordless/store
import correio/passwordless/store_contract as contract
import gleam/dict.{type Dict}
import gleam/erlang/process
import gleam/list
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import gleam/result

pub fn the_memory_store_keeps_every_rule_test() {
  let name = process.new_name("contract")
  assert contract.answers_without_storage(memory.store(name), "7") == []
  let assert Ok(config) = memory.new(name, 16)
  let assert Ok(_) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(memory.supervised(config))
    |> supervisor.start
  assert contract.broken_rules(memory.store(name), "7") == []
}

type Flaw {
  Sound
  AnswersBeforeSaving
  ReadsAndSavesApart
  Overwrites
  ForgetsCommands
  ReturnsAnotherReceipt
  OverwritesUnlessUsed
  RestoresTheStatus
  LosesGuesses
  JudgesInSeconds
  JudgesWithoutTime
  RevokesInSeconds
  SavesOnlyUntilUsed
  RevokesWithoutTheLock
  MisdatesReceipts
  RedatesRepeats
  RepeatsAfterExpiry
  StopsItsClock
  OverwritesWithdrawn
  KeepsTheLastWrongCommand
  HidesThatItExpired
  DropsAtExpiry
}

pub fn the_check_finds_each_broken_rule_test() {
  assert contract.broken_rules(custom(Sound), "7") == []
  assert contract.broken_rules(custom(DropsAtExpiry), "7") == []
  use #(flaw, rule) <- list.each([
    #(AnswersBeforeSaving, contract.SavesBeforeItAnswers),
    #(ReadsAndSavesApart, contract.SerializesCommands),
    #(Overwrites, contract.NeverReplacesAnIdentifier),
    #(ForgetsCommands, contract.KeepsCommandIdentities),
    #(ReturnsAnotherReceipt, contract.ReturnsTheRightReceipt),
    #(LosesGuesses, contract.LimitsGuessesAtOnce),
    #(SavesOnlyUntilUsed, contract.LimitsGuessesAtOnce),
    #(JudgesInSeconds, contract.RefusesAfterExpiry),
    #(JudgesWithoutTime, contract.RefusesAfterExpiry),
    #(KeepsTheLastWrongCommand, contract.KeepsCommandIdentities),
    #(StopsItsClock, contract.KeepsCommandIdentities),
    #(StopsItsClock, contract.RefusesAfterExpiry),
  ])
  assert list.contains(contract.broken_rules(custom(flaw), "7"), rule)
}

/// Each of these keeps every other rule, so only its own rule finds it.
pub fn the_check_finds_a_flaw_that_only_one_rule_shows_test() {
  use #(flaw, rule) <- list.each([
    #(OverwritesUnlessUsed, contract.NeverReplacesAnIdentifier),
    #(RestoresTheStatus, contract.SerializesCommands),
    #(RevokesWithoutTheLock, contract.SerializesCommands),
    #(MisdatesReceipts, contract.ReturnsTheRightReceipt),
    #(RedatesRepeats, contract.KeepsCommandIdentities),
    #(RepeatsAfterExpiry, contract.RefusesAfterExpiry),
    #(OverwritesWithdrawn, contract.NeverReplacesAnIdentifier),
    #(HidesThatItExpired, contract.RefusesAfterExpiry),
    #(RevokesInSeconds, contract.RefusesAfterExpiry),
  ])
  assert contract.broken_rules(custom(flaw), "7") == [rule]
}

/// The challenge expires before the check consumes it, so the flaw, which only a
/// consumed challenge has, does not show.
pub fn a_rule_that_a_slow_store_does_not_show_is_reported_test() {
  let flawed = custom(RepeatsAfterExpiry)
  let slow =
    store.Store(..flawed, issue: fn(terms) {
      let issued = flawed.issue(terms)
      case terms.expires_at - now() <= 1000 {
        True -> process.sleep(1100)
        False -> Nil
      }
      issued
    })
  assert contract.broken_rules(slow, "7") == [contract.RefusesAfterExpiry]
}

pub fn the_check_finds_a_hidden_fault_test() {
  let hiding =
    store.Store(
      now: fn() { Error(store.Unavailable) },
      issue: fn(_) { Error(store.Unavailable) },
      verify: fn(_) { Ok(Error(store.Missing)) },
      revoke: fn(_) { Ok(Error(store.NoSuchChallenge)) },
    )
  assert contract.answers_without_storage(hiding, "7")
    == [contract.Verify, contract.Revoke]
}

type Rows =
  Dict(String, store.Row(String))

/// A small custom store, sound or with one flaw.
fn custom(flaw: Flaw) -> store.Store(String) {
  let assert Ok(started) =
    actor.new(dict.new())
    |> actor.on_message(fn(rows, run: fn(Rows) -> Rows) {
      actor.continue(run(rows))
    })
    |> actor.start
  let run = fn(change: fn(Rows) -> #(Rows, reply)) -> reply {
    process.call(started.data, 5000, fn(reply) {
      fn(rows) {
        let #(rows, answer) = change(rows)
        process.send(reply, answer)
        rows
      }
    })
  }
  let judge = fn(command: store.Verify, row: store.Row(String)) {
    let time = case flaw {
      JudgesInSeconds -> now() / 1000
      JudgesWithoutTime -> 0
      _ -> now()
    }
    let #(next, reply) = store.verify_row(row, command, time)
    case flaw {
      RepeatsAfterExpiry ->
        case row.status, list.length(row.failed_commands) {
          store.Spent(id, at), failed
            if id == command.command && failed < row.terms.max_attempts
          -> #(row, Ok(store.Receipt(row.terms, at)))
          _, _ -> #(next, reply)
        }
      ForgetsCommands -> #(forget(next), reply)
      // Stores the attempts that remain, and reads the limit from both.
      KeepsTheLastWrongCommand -> {
        let failed_commands = list.take(next.failed_commands, 1)
        let max_attempts =
          store.remaining_attempts(next) + list.length(failed_commands)
        let terms = store.Terms(..next.terms, max_attempts:)
        #(store.Row(..next, terms:, failed_commands:), reply)
      }
      DropsAtExpiry if time >= row.terms.expires_at -> #(
        row,
        Error(store.Missing),
      )
      HidesThatItExpired if next.status == store.TimedOut -> #(row, reply)
      MisdatesReceipts -> #(
        next,
        result.map(reply, fn(receipt) {
          store.Receipt(..receipt, authenticated_at: 0)
        }),
      )
      RedatesRepeats -> #(
        next,
        result.map(reply, fn(receipt) {
          store.Receipt(..receipt, authenticated_at: time)
        }),
      )
      ReturnsAnotherReceipt -> #(
        next,
        result.map(reply, fn(receipt) {
          store.Receipt(..receipt, terms: store.Terms(..row.terms, id: "other"))
        }),
      )
      _ -> #(next, reply)
    }
  }
  let started_at = now()
  store.Store(
    now: fn() {
      case flaw {
        StopsItsClock -> Ok(started_at)
        _ -> Ok(now())
      }
    },
    issue: fn(terms) {
      run(fn(rows) {
        let kept = case dict.get(rows, terms.id), flaw {
          Error(_), _ | Ok(_), Overwrites -> False
          Ok(store.Row(status: store.Spent(_, _), ..)), _ -> True
          Ok(row), OverwritesWithdrawn -> row.status != store.Withdrawn
          Ok(_), _ -> flaw != OverwritesUnlessUsed
        }
        case kept {
          True -> #(rows, Error(store.IncompatibleData))
          False -> #(
            dict.insert(rows, terms.id, store.issued(terms)),
            Ok(Ok(Nil)),
          )
        }
      })
    },
    verify: fn(command) {
      case flaw {
        // Consumes with one conditional write, and counts guesses apart.
        LosesGuesses -> {
          let #(row, reply) =
            run(fn(rows) {
              let assert Ok(row) = dict.get(rows, command.id)
              let #(next, reply) = judge(command, row)
              case next.status {
                store.Spent(_, _) -> #(
                  dict.insert(rows, command.id, next),
                  #(next, reply),
                )
                _ -> #(rows, #(next, reply))
              }
            })
          case row.status {
            store.Spent(_, _) -> Nil
            _ -> {
              process.sleep(20)
              run(fn(rows) {
                let assert Ok(current) = dict.get(rows, command.id)
                let row = store.Row(..row, status: current.status)
                #(dict.insert(rows, command.id, row), Nil)
              })
            }
          }
          Ok(reply)
        }
        // Consumes once and counts each guess, but a wrong answer also writes
        // the status read before it, so a used challenge is active again.
        RestoresTheStatus -> {
          let assert Ok(store.Row(status:, ..)) =
            run(fn(rows) { #(rows, dict.get(rows, command.id)) })
          process.sleep(20)
          run(fn(rows) {
            let assert Ok(row) = dict.get(rows, command.id)
            let #(next, reply) = judge(command, row)
            let next = case reply {
              Error(store.WrongAnswer) -> store.Row(..next, status:)
              _ -> next
            }
            #(dict.insert(rows, command.id, next), Ok(reply))
          })
        }
        ReadsAndSavesApart -> {
          let assert Ok(row) =
            run(fn(rows) { #(rows, dict.get(rows, command.id)) })
          process.sleep(20)
          let #(next, reply) = judge(command, row)
          run(fn(rows) { #(dict.insert(rows, command.id, next), Nil) })
          Ok(reply)
        }
        // Answers after a withdrawal at the same time has read the row.
        RevokesWithoutTheLock -> {
          process.sleep(5)
          run(fn(rows) {
            let assert Ok(row) = dict.get(rows, command.id)
            let #(next, reply) = judge(command, row)
            #(dict.insert(rows, command.id, next), Ok(reply))
          })
        }
        _ ->
          run(fn(rows) {
            let assert Ok(row) = dict.get(rows, command.id)
            let #(next, reply) = judge(command, row)
            let used = case row.status {
              store.Spent(_, _) -> True
              _ -> False
            }
            case flaw {
              AnswersBeforeSaving -> #(rows, Ok(reply))
              SavesOnlyUntilUsed if used -> #(rows, Ok(reply))
              _ -> #(dict.insert(rows, command.id, next), Ok(reply))
            }
          })
      }
    },
    revoke: fn(command) {
      let judge = fn(rows: Rows) {
        let assert Ok(row) = dict.get(rows, command.id)
        let time = case flaw {
          RevokesInSeconds -> now() / 1000
          _ -> now()
        }
        case flaw == DropsAtExpiry && time >= row.terms.expires_at {
          True -> #(row, Error(store.NoSuchChallenge))
          False -> store.revoke_row(row, command, time)
        }
      }
      let save = fn(rows, next) { dict.insert(rows, command.id, next) }
      case flaw {
        RevokesWithoutTheLock -> {
          let #(next, reply) = run(fn(rows) { #(rows, judge(rows)) })
          process.sleep(20)
          run(fn(rows) { #(save(rows, next), Ok(reply)) })
        }
        _ ->
          run(fn(rows) {
            let #(next, reply) = judge(rows)
            #(save(rows, next), Ok(reply))
          })
      }
    },
  )
}

fn forget(row: store.Row(a)) -> store.Row(a) {
  let status = case row.status {
    store.Spent(_, at) -> store.Spent("forgotten", at)
    status -> status
  }
  store.Row(
    ..row,
    status:,
    failed_commands: list.map(row.failed_commands, fn(_) { "forgotten" }),
  )
}

@external(erlang, "correio_auth_memory_ffi", "system_milliseconds")
fn now() -> Int
