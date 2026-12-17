import correio/address
import correio/message
import correio/mime
import gleam/bit_array
import gleam/list
import gleam/string
import gleam/time/timestamp
import gleeunit/should
import mail/fixture

pub fn bcc_is_envelope_only_test() {
  let assert Ok(from) = address.parse("sender@EXAMPLE.com")
  let assert Ok(to) = address.parse("recipient@example.com")
  let assert Ok(hidden) = address.parse("secret@example.com")
  let assert Ok(mail) =
    message.new(
      from,
      to,
      "Hello",
      message.Text("World"),
      id: fixture.id(),
      at: fixture.at(),
    )
  let mail = message.add_bcc(mail, hidden)
  message.envelope(mail).1 |> list.length |> should.equal(2)
  let assert Ok(rendered) = mime.render(mail)
  let assert Ok(raw) = bit_array.to_string(rendered.bytes)
  raw |> string.contains("secret@example.com") |> should.be_false
  address.email(from) |> should.equal("sender@example.com")
}

pub fn injection_and_empty_content_are_refused_test() {
  address.parse("a@example.com\r\nBcc: x@example.com") |> should.be_error
  address.parse("a..b@example.com") |> should.be_error
  let assert Ok(from) = address.parse("a@example.com")
  address.named(from, "name\nBcc: x") |> should.be_error
  address.named(from, "name\u{0085}Bcc: x") |> should.be_error
  address.named(from, "name\u{2028}Bcc: x") |> should.be_error
  message.new(
    from,
    from,
    "Subject\r\nBcc: x",
    message.Text("hello"),
    id: fixture.id(),
    at: fixture.at(),
  )
  |> should.be_error
  message.new(
    from,
    from,
    "Subject",
    message.Text(""),
    id: fixture.id(),
    at: fixture.at(),
  )
  |> should.be_error
  let assert Ok(mail) =
    message.new(
      from,
      from,
      "Subject",
      message.Text("hello"),
      id: fixture.id(),
      at: fixture.at(),
    )
  message.header(mail, "bCc", "x@example.com") |> should.be_error
  message.header(mail, "Content-Type", "bad") |> should.be_error
  message.header(mail, "X-Custom", "ok\r\nx: bad") |> should.be_error
}

pub fn envelope_deduplicates_mailboxes_with_distinct_names_test() {
  let assert Ok(a) = address.parse("a@example.com")
  let assert Ok(named) = address.named(a, "A different name")
  let assert Ok(mail) =
    message.new(
      a,
      a,
      "Hello",
      message.Text("body"),
      id: fixture.id(),
      at: fixture.at(),
    )
  message.add_cc(mail, named)
  |> message.envelope
  |> fn(e) { list.length(e.1) }
  |> should.equal(1)
}

pub fn metadata_and_encoded_submission_are_bounded_test() {
  let assert Ok(a) = address.parse("a@example.com")
  let assert Ok(mail) =
    message.new(
      a,
      a,
      "Hello",
      message.Text("body"),
      id: fixture.id(),
      at: fixture.at(),
    )
  let assert Ok(limits) = message.limits(1, 1, 20, 10, 10, 5000)
  message.add_to(mail, a)
  |> message.validate(limits)
  |> should.equal(Error(message.TooManyRecipients))
  let assert Ok(small) = message.limits(10, 10, 20, 10, 10, 1)
  mime.render_with_limits(mail, small)
  |> should.equal(Error(message.SubmissionTooLarge))
  let assert Ok(file) =
    message.attachment("empty.txt", "text/plain", <<>>, message.AttachmentFile)
  let many =
    list.fold(list.repeat(Nil, 10), mail, fn(m, _) { message.attach(m, file) })
  mime.render_with_limits(many, limits)
  |> should.equal(Error(message.SubmissionTooLarge))
  message.limits(-1, 1, 1, 1, 1, 1)
  |> should.equal(Error(message.InvalidLimits))
}

pub fn unsupported_nested_message_attachment_is_refused_test() {
  message.attachment(
    "bits",
    "application/octet-stream",
    <<1:size(1)>>,
    message.AttachmentFile,
  )
  |> should.equal(Error(message.InvalidAttachment))
  message.attachment(
    "forwarded.eml",
    "message/rfc822",
    <<>>,
    message.AttachmentFile,
  )
  |> should.equal(Error(message.InvalidAttachment))
  message.attachment("nested", "multipart/mixed", <<>>, message.AttachmentFile)
  |> should.equal(Error(message.InvalidAttachment))
  message.attachment("x", "text/plain", <<>>, message.Inline("bad>\r\n"))
  |> should.equal(Error(message.InvalidAttachment))
}

@external(erlang, "correio_mail_test_ffi", "wire_semantics")
fn wire_semantics(raw: BitArray) -> Bool

pub fn binary_attachment_and_text_decode_independently_test() {
  let assert Ok(a) = address.parse("a@example.com")
  let assert Ok(mail) =
    message.new(
      a,
      a,
      "Hello",
      message.Text("hello\nworld"),
      id: fixture.id(),
      at: fixture.at(),
    )
  let assert Ok(file) =
    message.attachment(
      "binary.dat",
      "application/octet-stream",
      <<0, 255, 128, 13, 10>>,
      message.AttachmentFile,
    )
  let assert Ok(rendered) = mail |> message.attach(file) |> mime.render
  wire_semantics(rendered.bytes) |> should.be_true
}

pub fn structured_custom_headers_preserve_wire_syntax_test() {
  let assert Ok(a) = address.parse("a@example.com")
  let assert Ok(mail) =
    message.new(
      a,
      a,
      "Hello",
      message.Text("body"),
      id: fixture.id(),
      at: fixture.at(),
    )
  let assert Ok(mail) =
    message.header(
      mail,
      "List-Unsubscribe",
      "<https://example.test/unsubscribe>",
    )
  let assert Ok(mail) =
    message.header(mail, "List-Unsubscribe-Post", "List-Unsubscribe=One-Click")
  let assert Ok(rendered) = mime.render(mail)
  let assert Ok(raw) = bit_array.to_string(rendered.bytes)
  string.contains(
    raw,
    "List-Unsubscribe: <https://example.test/unsubscribe>\r\n",
  )
  |> should.be_true
  string.contains(raw, "List-Unsubscribe-Post: List-Unsubscribe=One-Click\r\n")
  |> should.be_true
  message.header(mail, "X-Custom", "café")
  |> should.equal(Error(message.InvalidHeader))
  message.header(mail, "X-Custom", string.repeat("x", 1000))
  |> should.equal(Error(message.InvalidHeader))
}

pub fn terminal_line_feed_cannot_bypass_field_validation_test() {
  address.parse("a@example.test\n") |> should.be_error
  address.parse("a\n@example.test") |> should.be_error
  let assert Ok(a) = address.parse("a@example.test")
  let assert Ok(mail) =
    message.new(
      a,
      a,
      "Subject",
      message.Text("body"),
      id: fixture.id(),
      at: fixture.at(),
    )
  message.header(mail, "X-Test\n", "value") |> should.be_error
  message.attachment("file.txt", "text/plain\n", <<>>, message.AttachmentFile)
  |> should.be_error
  message.attachment("file.txt", "text/plain", <<>>, message.Inline("image\n"))
  |> should.be_error
}

/// RFC 5322 section 3.6.4 recommends a domain identifier on the right-hand
/// side; the author's domain belongs to the generator, a reserved name does not.
/// The Message-ID is a header value like any other, so the per-header bound
/// applies to it.
pub fn message_id_is_bounded_like_other_header_values_test() {
  let assert Ok(a) = address.parse("a@example.com")
  let assert Ok(long) = message.id(string.repeat("x", 512))
  let assert Ok(mail) =
    message.new(a, a, "Hello", message.Text("body"), id: long, at: fixture.at())
  let assert Ok(limits) = message.limits(1, 1, 128, 100, 10, 10_000)
  mime.render_with_limits(mail, limits)
  |> should.equal(Error(message.HeaderTooLarge))
  let assert Ok(short) = message.id(string.repeat("x", 100))
  let assert Ok(mail) =
    message.new(
      a,
      a,
      "Hello",
      message.Text("body"),
      id: short,
      at: fixture.at(),
    )
  let assert Ok(_) = mime.render_with_limits(mail, limits)
}

pub fn message_id_names_the_sender_domain_test() {
  let assert Ok(from) = address.parse("login@Mail.Example.org")
  let assert Ok(to) = address.parse("a@example.com")
  let assert Ok(id) = message.id("challenge-7")
  let assert Ok(mail) =
    message.new(
      from,
      to,
      "Subject",
      message.Text("body"),
      id:,
      at: fixture.at(),
    )
  message.message_id(mail) |> should.equal("<challenge-7@mail.example.org>")
  let assert Ok(rendered) = mime.render(mail)
  rendered.message_id |> should.equal("<challenge-7@mail.example.org>")
}

/// The caller names the message and its time; rendering reads neither a
/// clock nor a random source.
pub fn message_id_and_date_come_from_the_caller_test() {
  let assert Ok(a) = address.parse("a@example.com")
  let assert Ok(id) = message.id("order-42.receipt")
  let at = timestamp.from_unix_seconds_and_nanoseconds(1_767_323_045, 999)
  let assert Ok(mail) =
    message.new(a, a, "Subject", message.Text("body"), id:, at:)
  let assert Ok(rendered) = mime.render(mail)
  let assert Ok(raw) = bit_array.to_string(rendered.bytes)
  rendered.message_id |> should.equal("<order-42.receipt@example.com>")
  string.contains(raw, "\r\nMessage-ID: <order-42.receipt@example.com>\r\n")
  |> should.be_true
  string.contains(raw, "\r\nDate: Fri, 02 Jan 2026 03:04:05 +0000\r\n")
  |> should.be_true
}

/// Rendering is pure, so a message resent after an uncertain outcome is the
/// same message, multipart boundaries included.
pub fn rendering_the_same_message_twice_yields_identical_bytes_test() {
  let assert Ok(a) = address.parse("a@example.com")
  let assert Ok(mail) =
    message.new(
      a,
      a,
      "Subject",
      message.Alternative("text", "<p>html</p>"),
      id: fixture.id(),
      at: fixture.at(),
    )
  let assert Ok(image) =
    message.attachment(
      "logo.png",
      "image/png",
      <<1, 2, 3>>,
      message.Inline("logo"),
    )
  let assert Ok(file) =
    message.attachment(
      "a.bin",
      "application/octet-stream",
      <<0, 255>>,
      message.AttachmentFile,
    )
  let mail = mail |> message.attach(image) |> message.attach(file)
  let assert Ok(first) = mime.render(mail)
  let assert Ok(second) = mime.render(mail)
  second.bytes |> should.equal(first.bytes)
  let assert Ok(raw) = bit_array.to_string(first.bytes)
  string.contains(raw, "multipart/related") |> should.be_true
}

pub fn message_id_refuses_what_rfc_5322_forbids_test() {
  message.id("") |> should.equal(Error(message.InvalidMessageId))
  message.id("a b") |> should.equal(Error(message.InvalidMessageId))
  message.id("a@b") |> should.equal(Error(message.InvalidMessageId))
  message.id("<a>") |> should.equal(Error(message.InvalidMessageId))
  message.id(".a") |> should.equal(Error(message.InvalidMessageId))
  message.id("a.") |> should.equal(Error(message.InvalidMessageId))
  message.id("a..b") |> should.equal(Error(message.InvalidMessageId))
  message.id("a\r\nBcc: x") |> should.equal(Error(message.InvalidMessageId))
  message.id("café") |> should.equal(Error(message.InvalidMessageId))
  message.id(string.repeat("x", 513))
  |> should.equal(Error(message.InvalidMessageId))
  message.id(string.repeat("x", 512)) |> should.be_ok
  message.id("workflow-17/login") |> should.be_ok
  message.id("a.b!#$%&'*+-/=?^_`{|}~") |> should.be_ok
}

pub fn date_outside_four_digit_years_is_refused_test() {
  let assert Ok(a) = address.parse("a@example.com")
  let new = fn(seconds) {
    message.new(
      a,
      a,
      "Subject",
      message.Text("body"),
      id: fixture.id(),
      at: timestamp.from_unix_seconds(seconds),
    )
  }
  new(-2_208_988_801) |> should.equal(Error(message.InvalidDate))
  new(253_402_300_800) |> should.equal(Error(message.InvalidDate))
  let assert Ok(early) = new(-2_208_988_800)
  let assert Ok(rendered) = mime.render(early)
  let assert Ok(raw) = bit_array.to_string(rendered.bytes)
  string.contains(raw, "\r\nDate: Mon, 01 Jan 1900 00:00:00 +0000\r\n")
  |> should.be_true
  let assert Ok(late) = new(253_402_300_799)
  let assert Ok(rendered) = mime.render(late)
  let assert Ok(raw) = bit_array.to_string(rendered.bytes)
  string.contains(raw, "\r\nDate: Fri, 31 Dec 9999 23:59:59 +0000\r\n")
  |> should.be_true
}
