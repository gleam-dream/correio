//// The identity and time a test gives its message. Rendering reads neither a
//// clock nor a random source, so tests that need distinct messages say so.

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
