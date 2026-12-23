//// Construct a message: addresses, recipients, custom header, inline
//// attachment and an explicit envelope sender. Nothing here sends mail.

import correio/address
import correio/message
import correio/mime
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/time/timestamp

pub fn run() -> Nil {
  // snips-start: compose-message
  // Parse addresses with ordinary `Result` handling. A display name is optional.
  let assert Ok(from) =
    address.parse("hello@example.com")
    |> result.try(address.named(_, "Correio Store"))
  let assert Ok(to) = address.parse("reader@example.com")
  let assert Ok(copy) = address.parse("copy@example.com")
  let assert Ok(audit) = address.parse("audit@example.com")
  let assert Ok(support) = address.parse("support@example.com")
  let assert Ok(bounce) = address.parse("bounces@example.com")

  // The application names the message and fixes its time, usually from the
  // record it is about. Keep both: a resend after an uncertain outcome is
  // then the same message, with the same Message-ID and Date.
  let assert Ok(id) = message.id("order-42")
  let placed_at = timestamp.from_unix_seconds(1_767_323_045)

  let assert Ok(mail) =
    message.new(
      from:,
      to:,
      subject: "Your order",
      body: message.Alternative(
        "Your order is ready.",
        "<p>Your order is ready.</p><img src=\"cid:logo\">",
      ),
      id:,
      at: placed_at,
    )
  assert message.message_id(mail) == "<order-42@example.com>"
  // snips-end: compose-message
  let assert Ok(mail) = message.header(mail, "X-Order-Id", "42")
  let assert Ok(logo) =
    message.attachment(
      "logo.png",
      "image/png",
      <<0, 1, 2, 255>>,
      message.Inline("logo"),
    )
  let mail =
    mail
    |> message.add_cc(copy)
    |> message.add_bcc(audit)
    |> message.set_reply_to(support)
    |> message.set_envelope_sender(bounce)
    |> message.attach(logo)

  // The view is a read-only projection of what will be submitted.
  let view = message.view(mail)
  assert view.subject == "Your order"
  assert view.reply_to == Some(support)
  assert view.headers == [#("X-Order-Id", "42")]
  assert list.length(view.attachments) == 1

  // Rendering reads no clock and generates nothing, so the same message
  // always renders to the same bytes.
  let assert Ok(first) = mime.render(mail)
  let assert Ok(again) = mime.render(mail)
  assert first.bytes == again.bytes
  assert first.message_id == "<order-42@example.com>"

  // The envelope sender is distinct from the visible From. Every recipient
  // appears in the envelope; Bcc recipients never appear in the headers.
  let #(envelope_sender, recipients) = message.envelope(mail)
  assert address.email(envelope_sender) == "bounces@example.com"
  assert list.map(recipients, address.email)
    == ["reader@example.com", "copy@example.com", "audit@example.com"]

  // Invalid input is a typed error, never a panic. A subject containing a
  // line break would allow header injection and is refused.
  assert message.new(
      from,
      to,
      "Hi\r\nBcc: x@example.com",
      message.Text("body"),
      id:,
      at: placed_at,
    )
    == Error(message.InvalidSubject)
  assert message.new(from, to, "Subject", message.Text(""), id:, at: placed_at)
    == Error(message.EmptyBody)
  // A Message-ID holds only what RFC 5322 allows; the domain is the sender's.
  assert message.id("order 42") == Error(message.InvalidMessageId)
  assert message.id("order-42@example.com") == Error(message.InvalidMessageId)
  assert message.header(mail, "Subject", "overridden")
    == Error(message.ReservedHeader)
  assert address.parse("not an address") |> result.is_error
  Nil
}
