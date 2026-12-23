//// The messages tests start from. Rendering reads neither a clock nor a random
//// source, so tests that need a distinct identity or time say so.

import correio/address
import correio/message
import gleam/time/timestamp

pub fn id() -> message.MessageId {
  let assert Ok(id) = message.id("test-message")
  id
}

/// 2026-01-02T03:04:05Z, a Friday.
pub fn at() -> timestamp.Timestamp {
  timestamp.from_unix_seconds(1_767_323_045)
}

/// A message from a@example.com to itself.
pub fn mail(subject: String, body: message.Body) -> message.Message {
  let assert Ok(a) = address.parse("a@example.com")
  between(a, a, subject, body)
}

pub fn between(
  from: address.Address,
  to: address.Address,
  subject: String,
  body: message.Body,
) -> message.Message {
  let assert Ok(mail) = message.new(from, to, subject, body, id: id(), at: at())
  mail
}
