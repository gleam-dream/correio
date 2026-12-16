//// Compile the root README's public examples. Tests never contact this provider.

import correio/address
import correio/capture
import correio/challenge
import correio/delivery
import correio/message
import correio/passwordless
import correio/passwordless/memory
import correio/smtp
import correio/testing
import gleam/erlang/process
import gleam/otp/static_supervisor as supervisor
import gleam/time/timestamp

pub fn send_welcome() -> delivery.Outcome {
  let assert Ok(from) = address.parse("hello@example.com")
  let assert Ok(to) = address.parse("reader@example.com")
  let assert Ok(id) = message.id("welcome-42")
  let assert Ok(mail) =
    message.new(
      from,
      to,
      "Welcome",
      message.Alternative("Welcome aboard.", "<p>Welcome aboard.</p>"),
      id:,
      at: timestamp.system_time(),
    )
  // EHLO names this host; there is no default client name.
  let assert Ok(transport) =
    smtp.starttls("smtp.example.com", 587, "app.example.com")
  smtp.send(transport, mail)
}

pub type AccountId {
  AccountId(Int)
}

/// The store's supervisor is linked to the caller and stops with it.
pub fn service(key: BitArray) {
  let challenges = process.new_name("example_app_challenges")
  let assert Ok(config) = memory.new(challenges, 1000)
  let assert Ok(_) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(memory.supervised(config))
    |> supervisor.start
  let assert Ok(rules) = challenge.new("example-app", "login", key)
  passwordless.new(memory.store(challenges), rules)
}

/// Application callback receives the injected capture sender.
pub fn test_email_flow(
  recipient: address.Address,
  trigger: fn(delivery.Sender) -> Nil,
) {
  let assert Ok(outbox) = capture.start(100)
  let assert Ok(checkpoint) = capture.checkpoint(outbox)
  trigger(capture.sender(outbox))
  let assert Ok(mail) =
    testing.await(checkpoint, matching: testing.to(recipient), timeout_ms: 1000)
  let assert Ok(Nil) = capture.stop(outbox)
  mail
}
