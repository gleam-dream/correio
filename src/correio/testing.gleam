//// Flow assertions over an explicitly owned capture. These helpers inspect mail;
//// they neither deliver messages nor activate links or authentication challenges.

import correio/address.{type Address}
import correio/capture.{type Checkpoint}
import correio/message.{type Message}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Error {
  InvalidTimeout
  TimedOut
  CaptureFailed(capture.Error)
}

/// Match a normalized envelope mailbox, including Cc and Bcc. Display names do
/// not affect matching; domains are case-insensitive and local parts retain case.
pub fn to(recipient: Address) -> fn(Message) -> Bool {
  fn(mail) {
    mail
    |> message.envelope
    |> fn(envelope) { envelope.1 }
    |> list.any(fn(candidate) {
      address.email(candidate) == address.email(recipient)
    })
  }
}

/// Return the earliest retained matching message after the checkpoint.
/// Wait duration must be 0 through 60,000 milliseconds. Zero performs one capture
/// inspection (bounded by its one-second query timeout), without polling.
/// Positive waits bound capture queries and polling by a monotonic deadline.
/// Predicates run in the caller, should be pure, and may run more than once;
/// predicate execution time and runtime scheduling remain caller-owned.
/// Inspection is non-consuming, so the same checkpoint can return the same mail.
pub fn await(
  checkpoint: Checkpoint,
  matching matching: fn(Message) -> Bool,
  timeout_ms timeout_ms: Int,
) -> Result(Message, Error) {
  case timeout_ms {
    duration if duration < 0 || duration > 60_000 -> Error(InvalidTimeout)
    0 ->
      case inspect(checkpoint, matching, 1000) {
        Ok(Some(message)) -> Ok(message)
        Ok(None) -> Error(TimedOut)
        Error(error) -> Error(CaptureFailed(error))
      }
    duration -> poll(checkpoint, matching, now_ms() + duration)
  }
}

fn inspect(
  checkpoint: Checkpoint,
  matching: fn(Message) -> Bool,
  timeout_ms: Int,
) -> Result(Option(Message), capture.Error) {
  read_since(checkpoint, timeout_ms)
  |> result.map(fn(messages) {
    list.find(messages, matching) |> option.from_result
  })
}

fn poll(
  checkpoint: Checkpoint,
  matching: fn(Message) -> Bool,
  deadline: Int,
) -> Result(Message, Error) {
  let remaining = deadline - now_ms()
  case remaining <= 0 {
    True -> Error(TimedOut)
    False ->
      case inspect(checkpoint, matching, int.min(remaining, 1000)) {
        Ok(Some(message)) -> Ok(message)
        Ok(None) -> {
          process.sleep(int.clamp(deadline - now_ms(), 0, 10))
          poll(checkpoint, matching, deadline)
        }
        Error(capture.DeadlineExceeded) ->
          case now_ms() >= deadline {
            True -> Error(TimedOut)
            False -> Error(CaptureFailed(capture.DeadlineExceeded))
          }
        Error(error) -> Error(CaptureFailed(error))
      }
  }
}

@external(erlang, "correio_capture_ffi", "since_for")
fn read_since(
  checkpoint: Checkpoint,
  timeout_ms: Int,
) -> Result(List(Message), capture.Error)

@external(erlang, "correio_capture_ffi", "now_ms")
fn now_ms() -> Int
