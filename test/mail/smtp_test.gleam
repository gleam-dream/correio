import correio/address
import correio/delivery
import correio/message
import correio/smtp
import gleam/bit_array
import gleam/list
import gleam/result
import gleam/string
import gleeunit/should
import mail/fixture

type Peer

type Mode {
  Accepting
  RefuseSecond
  RejectData
  DisconnectAfterData
  NoStarttls
  HangData
  HangBanner
  ImplicitTls
  Starttls
}

@external(erlang, "correio_mail_test_ffi", "peer")
fn peer(mode: Mode) -> #(Int, Peer)

@external(erlang, "correio_mail_test_ffi", "report")
fn report(peer: Peer) -> #(List(String), BitArray, Bool)

@external(erlang, "correio_mail_test_ffi", "certificate")
fn certificate() -> BitArray

fn mail() -> message.Message {
  let assert Ok(from) = address.parse("sender@example.com")
  let assert Ok(to) = address.parse("to@example.com")
  let assert Ok(bcc) = address.parse("private@example.com")
  let mail = fixture.between(from, to, "Hello", message.Text("hello\nworld"))
  message.add_bcc(mail, bcc)
}

pub fn smtp_acceptance_includes_private_envelope_recipient_test() {
  let #(port, peer) = peer(Accepting)
  let assert Ok(config) = smtp.local_test("127.0.0.1", port, "localhost")
  let assert delivery.Accepted(receipt) = smtp.send(config, mail())
  list.length(receipt.recipients) |> should.equal(2)
  let #(commands, raw, _) = report(peer)
  list.any(commands, string.contains(_, "RCPT TO:<private@example.com>"))
  |> should.be_true
  let assert Ok(raw) = bit_array.to_string(raw)
  string.contains(raw, "private@example.com") |> should.be_false
  // A later bounce or reply can be matched to this send.
  let id = receipt.message_id
  id |> should.equal(message.message_id(mail()))
  string.contains(raw, "\r\nMessage-ID: " <> id <> "\r\n") |> should.be_true
}

pub fn partial_recipient_refusal_aborts_before_data_test() {
  let #(port, peer) = peer(RefuseSecond)
  let assert Ok(config) = smtp.local_test("127.0.0.1", port, "localhost")
  smtp.send(config, mail())
  |> should.equal(delivery.Rejected(delivery.Permanent))
  let #(commands, raw, _) = report(peer)
  list.contains(commands, "DATA\r\n") |> should.be_false
  raw |> should.equal(<<>>)
}

pub fn lost_data_acknowledgement_is_unknown_without_retry_test() {
  let #(port, peer) = peer(DisconnectAfterData)
  let assert Ok(config) = smtp.local_test("127.0.0.1", port, "localhost")
  smtp.send(config, mail()) |> should.equal(delivery.OutcomeUnknown)
  let #(commands, _, _) = report(peer)
  commands
  |> list.filter(fn(x) { x == "DATA\r\n" })
  |> list.length
  |> should.equal(1)
}

pub fn definite_negative_data_reply_is_rejected_test() {
  let #(port, peer) = peer(RejectData)
  let assert Ok(config) = smtp.local_test("127.0.0.1", port, "localhost")
  smtp.send(config, mail())
  |> should.equal(delivery.Rejected(delivery.Temporary))
  let _ = report(peer)
}

pub fn mandatory_starttls_never_sends_without_tls_test() {
  let #(port, peer) = peer(NoStarttls)
  let assert Ok(config) = smtp.starttls("127.0.0.1", port, "localhost")
  let assert delivery.NotSent(_) = smtp.send(config, mail())
  let #(commands, _, _) = report(peer)
  list.any(commands, string.starts_with(_, "MAIL")) |> should.be_false
  list.any(commands, string.starts_with(_, "AUTH")) |> should.be_false
}

pub fn deadline_before_banner_is_no_send_test() {
  let #(port, peer) = peer(HangBanner)
  let assert Ok(config) =
    smtp.local_test("127.0.0.1", port, "localhost")
    |> result.try(smtp.deadline(_, 100))
  smtp.send(config, mail())
  |> should.equal(delivery.NotSent(delivery.DeadlineExceeded))
  let _ = report(peer)
}

pub fn explicit_ca_allows_verified_implicit_tls_test() {
  let #(port, peer) = peer(ImplicitTls)
  let assert Ok(config) =
    smtp.implicit_tls("localhost", port, "localhost")
    |> result.try(smtp.trust_roots(_, certificate()))
  let assert delivery.Accepted(_) = smtp.send(config, mail())
  let _ = report(peer)
}

pub fn untrusted_certificate_never_transmits_test() {
  let #(port, peer) = peer(ImplicitTls)
  let assert Ok(config) = smtp.implicit_tls("localhost", port, "localhost")
  let assert delivery.NotSent(_) = smtp.send(config, mail())
  let #(commands, raw, _) = report(peer)
  commands |> should.equal([])
  raw |> should.equal(<<>>)
}

pub fn explicit_ca_allows_verified_starttls_test() {
  let #(port, peer) = peer(Starttls)
  let assert Ok(config) =
    smtp.starttls("localhost", port, "localhost")
    |> result.try(smtp.trust_roots(_, certificate()))
  let assert delivery.Accepted(_) = smtp.send(config, mail())
  let #(commands, _, _) = report(peer)
  list.contains(commands, "STARTTLS\r\n") |> should.be_true
}

pub fn hostname_mismatch_never_sends_credentials_or_content_test() {
  let #(port, peer) = peer(Starttls)
  let assert Ok(config) =
    smtp.starttls("127.0.0.1", port, "localhost")
    |> result.try(smtp.trust_roots(_, certificate()))
    |> result.try(smtp.credentials(_, "private-user", "private-password"))
  let assert delivery.NotSent(_) = smtp.send(config, mail())
  let #(commands, raw, _) = report(peer)
  list.any(commands, string.starts_with(_, "AUTH")) |> should.be_false
  list.any(commands, string.starts_with(_, "MAIL")) |> should.be_false
  raw |> should.equal(<<>>)
}

pub fn deadline_after_data_is_unknown_and_closes_the_socket_test() {
  let #(port, peer) = peer(HangData)
  let assert Ok(config) =
    smtp.local_test("127.0.0.1", port, "localhost")
    |> result.try(smtp.deadline(_, 100))
  smtp.send(config, mail()) |> should.equal(delivery.OutcomeUnknown)
  let #(_, _, closed) = report(peer)
  closed |> should.be_true
}

pub fn configured_authentication_cannot_silently_downgrade_test() {
  let #(port, peer) = peer(Starttls)
  let assert Ok(config) =
    smtp.starttls("localhost", port, "localhost")
    |> result.try(smtp.trust_roots(_, certificate()))
    |> result.try(smtp.credentials(_, "private-user", "private-password"))
  smtp.send(config, mail())
  |> should.equal(delivery.NotSent(delivery.AuthenticationFailed))
  let #(commands, raw, _) = report(peer)
  list.any(commands, string.starts_with(_, "MAIL")) |> should.be_false
  raw |> should.equal(<<>>)
}

/// An application may log any of these values, or crash while it holds one.
pub fn no_printed_value_shows_the_password_test() {
  let #(port, peer) = peer(Starttls)
  let assert Ok(config) =
    smtp.starttls("localhost", port, "localhost")
    |> result.try(smtp.trust_roots(_, certificate()))
    |> result.try(smtp.credentials(_, "private-user", "private-password"))
  let outcome = smtp.send(config, mail())
  outcome |> should.equal(delivery.NotSent(delivery.AuthenticationFailed))
  let _ = report(peer)
  shows_password(config) |> should.be_false
  shows_password(smtp.deadline(config, 1000)) |> should.be_false
  shows_password(smtp.sender(config)) |> should.be_false
  shows_password(outcome) |> should.be_false
  // The search finds a password that is there.
  shows_password(#("private-password")) |> should.be_true
}

fn shows_password(value: a) -> Bool {
  string.contains(string.inspect(value), "private-password")
  || string.contains(erlang_format(value), "private-password")
}

/// The value as crash reports and Erlang's logger print it.
@external(erlang, "correio_auth_test_ffi", "erlang_format")
fn erlang_format(value: a) -> String

pub fn invalid_message_refuses_before_connecting_test() {
  let assert Ok(config) = smtp.local_test("127.0.0.1", 1, "localhost")
  let assert Ok(limits) = message.limits(1, 10, 8192, 1000, 1000, 10_000)
  smtp.send(smtp.limits(config, limits), mail())
  |> should.equal(
    delivery.NotSent(delivery.InvalidMessage(message.TooManyRecipients)),
  )
}

pub fn smtp_configuration_rejects_invalid_boundaries_test() {
  smtp.starttls("https://mail.example.com", 587, "localhost") |> should.be_error
  smtp.starttls("-bad.example.com", 587, "localhost") |> should.be_error
  smtp.starttls("mail.example.com", 0, "localhost") |> should.be_error
  smtp.local_test("mail.example.com", 25, "localhost") |> should.be_error
  let assert Ok(local) = smtp.local_test("127.0.0.1", 25, "localhost")
  smtp.deadline(local, 0) |> should.equal(Error(smtp.InvalidDeadline))
  let assert Ok(tls) = smtp.starttls("mail.example.com", 587, "localhost")
  smtp.credentials(tls, "", "pass")
  |> should.equal(Error(smtp.InvalidCredentials))
  smtp.trust_roots(tls, <<>>) |> should.equal(Error(smtp.InvalidTrustRoots))
}

pub fn terminal_line_feed_in_smtp_host_is_refused_test() {
  smtp.starttls("mail.example.test\n", 587, "localhost")
  |> should.equal(Error(smtp.InvalidHost))
}

/// RFC 5321 section 4.1.1.1: EHLO names the client, never a guessed default.
pub fn ehlo_sends_the_configured_client_name_test() {
  use name <- list.each(["client.example.com", "[192.0.2.1]"])
  let #(port, peer) = peer(Accepting)
  let assert Ok(config) = smtp.local_test("127.0.0.1", port, name)
  let assert delivery.Accepted(_) = smtp.send(config, mail())
  let #(commands, _, _) = report(peer)
  list.contains(commands, "EHLO " <> name <> "\r\n") |> should.be_true
}

/// RFC 5321 sections 4.1.2 and 4.1.3: a domain or a bracketed address literal.
pub fn client_name_must_be_a_domain_or_address_literal_test() {
  [
    "mail.example.com", "localhost", "a-b.example", "x1", "[192.0.2.1]",
    "[0.0.0.0]", "[IPv6:2001:db8::1]", "[IPv6:::1]",
    "[IPv6:2001:db8:0:0:0:0:0:1]", "[IPv6:::ffff:192.0.2.1]",
    // RFC 5234 section 2.3: the ABNF string "IPv6:" is case-insensitive.
    "[ipv6:::1]", "[IpV6:2001:DB8::1]",
  ]
  |> list.each(fn(name) {
    smtp.starttls("smtp.example.com", 587, name) |> should.be_ok
  })
  [
    "",
    "client example",
    "client.example.",
    ".example",
    "-bad.example",
    "bad-.example",
    "under_score.example",
    "192.0.2.1",
    "[192.0.2.256]",
    "[192.0.2]",
    "[ 192.0.2.1]",
    "192.0.2.1]",
    "[IPv6:2001:db8::g]",
    "[IPv6:192.0.2.1]",
    "[IPv6:1:2:3:4:5:6:7:8:9]",
    "[IPv6:1::2::3]",
    "[IPv6:1:2:3:4:5:6:7::8]",
    "[IPv6:::ffff:192.0.2]",
    "[IPv6:12345::1]",
    "[x-tag:anything]",
    "[]",
    "client.example\r\nRCPT TO:<x@example.com>",
    "client.example\n",
    "café.example",
    string.repeat("a", 64) <> ".example",
    string.repeat("a.", 127) <> "ab",
  ]
  |> list.each(fn(name) {
    smtp.starttls("smtp.example.com", 587, name)
    |> should.equal(Error(smtp.InvalidClientName))
  })
}
