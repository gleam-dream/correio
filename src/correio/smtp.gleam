//// One bounded SMTP exchange per send. No connection pool or automatic retry.
//// SMTP aborts before DATA if any recipient is refused; it never partially
//// delivers a transaction. Accepted means every admitted envelope recipient.
////
//// Every configuration names the client in its EHLO greeting. The client name
//// is the sending host's fully qualified domain name, or a bracketed address
//// literal such as `[192.0.2.1]` or `[IPv6:2001:db8::1]` when it has none
//// (RFC 5321 sections 4.1.1.1 and 4.1.3). There is no default: receiving
//// servers judge a sender by this name, and a guessed one is usually wrong.
//// A name that is neither is refused with `InvalidClientName`.

import correio/address
import correio/delivery.{type Outcome}
import correio/message.{type Limits, type Message}
import correio/mime
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

pub type ConfigError {
  InvalidHost
  InvalidClientName
  InvalidPort
  InvalidDeadline
  InvalidCredentials
  InvalidTrustRoots
}

/// Marks a configuration whose exchange runs over verified TLS.
pub type Tls

/// Marks a loopback configuration whose exchange is not encrypted.
pub type LocalPlaintext

type Security {
  StartTlsRequired
  ImplicitTls
  LocalTestPlaintext
}

/// `transport` is `Tls` or `LocalPlaintext`. Credentials and trust roots exist
/// only for TLS, so `credentials` and `trust_roots` accept only `Config(Tls)`.
/// Code that chooses between the two at run time joins them at
/// `delivery.Sender`, which `sender` returns for either.
///
/// Printing a configuration shows neither the user name nor the password. Code
/// that inspects a function's captured values can still read both.
pub opaque type Config(transport) {
  Config(
    host: String,
    port: Int,
    client_name: String,
    security: Security,
    /// Gives the user name and password to the exchange. As plain fields, they
    /// would be printed by every log line and crash report that shows this
    /// value.
    login: Option(fn() -> #(String, String)),
    deadline_ms: Int,
    trust_roots: Option(BitArray),
    limits: Limits,
  )
}

/// Submit over plaintext upgraded with mandatory STARTTLS, usually port 587.
pub fn starttls(
  host: String,
  port: Int,
  client_name: String,
) -> Result(Config(Tls), ConfigError) {
  configure(host, port, client_name, StartTlsRequired)
}

/// Submit over TLS from the first byte, usually port 465.
pub fn implicit_tls(
  host: String,
  port: Int,
  client_name: String,
) -> Result(Config(Tls), ConfigError) {
  configure(host, port, client_name, ImplicitTls)
}

/// Plaintext is restricted to the literal loopback addresses and localhost.
/// This configuration accepts neither credentials nor trust roots.
pub fn local_test(
  host: String,
  port: Int,
  client_name: String,
) -> Result(Config(LocalPlaintext), ConfigError) {
  configure(host, port, client_name, LocalTestPlaintext)
}

fn configure(
  host: String,
  port: Int,
  client_name: String,
  security: Security,
) -> Result(Config(transport), ConfigError) {
  case
    valid_host(host),
    port > 0 && port <= 65_535,
    valid_client_name(client_name),
    security
  {
    False, _, _, _ -> Error(InvalidHost)
    _, False, _, _ -> Error(InvalidPort)
    _, _, False, _ -> Error(InvalidClientName)
    _, _, _, LocalTestPlaintext
      if host != "localhost" && host != "127.0.0.1" && host != "::1"
    -> Error(InvalidHost)
    True, True, True, _ ->
      Ok(Config(
        host,
        port,
        client_name,
        security,
        None,
        10_000,
        None,
        message.default_limits(),
      ))
  }
}

pub fn credentials(
  config: Config(Tls),
  username: String,
  password: String,
) -> Result(Config(Tls), ConfigError) {
  let valid =
    username != ""
    && password != ""
    && bit_array.byte_size(bit_array.from_string(username)) <= 4096
    && bit_array.byte_size(bit_array.from_string(password)) <= 4096
    && !string.contains(username, "\u{0000}")
    && !string.contains(password, "\u{0000}")
  case valid {
    False -> Error(InvalidCredentials)
    True -> Ok(Config(..config, login: Some(fn() { #(username, password) })))
  }
}

/// Deadline includes connection, TLS, authentication and message exchange.
/// Values range from 1 ms through 120 seconds.
pub fn deadline(
  config: Config(transport),
  milliseconds: Int,
) -> Result(Config(transport), ConfigError) {
  case milliseconds > 0 && milliseconds <= 120_000 {
    True -> Ok(Config(..config, deadline_ms: milliseconds))
    False -> Error(InvalidDeadline)
  }
}

/// Replace system roots with explicit PEM certificate authorities. Peer and
/// hostname verification remain mandatory. Certificates are parsed immediately.
pub fn trust_roots(
  config: Config(Tls),
  pem: BitArray,
) -> Result(Config(Tls), ConfigError) {
  case valid_roots(pem) {
    True -> Ok(Config(..config, trust_roots: Some(pem)))
    False -> Error(InvalidTrustRoots)
  }
}

pub fn limits(config: Config(transport), limits: Limits) -> Config(transport) {
  Config(..config, limits: limits)
}

pub fn send(config: Config(transport), message: Message) -> Outcome {
  case mime.render_with_limits(message, config.limits) {
    Error(error) -> delivery.NotSent(delivery.InvalidMessage(error))
    Ok(rendered) -> {
      let #(sender, recipients) = message.envelope(message)
      case
        submit(
          config.host,
          config.port,
          config.client_name,
          config.security,
          config.login,
          config.deadline_ms,
          config.trust_roots,
          address.email(sender),
          list.map(recipients, address.email),
          rendered.bytes,
        )
      {
        Accepted ->
          delivery.Accepted(delivery.Receipt(
            message_id: rendered.message_id,
            provider_id: None,
            recipients:,
          ))
        BeforeSend(error) -> delivery.NotSent(error)
        Refused(rejection) -> delivery.Rejected(rejection)
        Uncertain -> delivery.OutcomeUnknown
      }
    }
  }
}

pub fn sender(config: Config(transport)) -> delivery.Sender {
  fn(message) { send(config, message) }
}

type Submission {
  Accepted
  BeforeSend(delivery.Failure)
  Refused(delivery.Rejection)
  Uncertain
}

@external(erlang, "correio_smtp_ffi", "submit")
fn submit(
  host: String,
  port: Int,
  client_name: String,
  security: Security,
  login: Option(fn() -> #(String, String)),
  deadline_ms: Int,
  roots: Option(BitArray),
  from: String,
  to: List(String),
  raw: BitArray,
) -> Submission

@external(erlang, "correio_smtp_ffi", "valid_host")
fn valid_host(value: String) -> Bool

/// RFC 5321 section 4.1.1.1: EHLO names the client by a Domain or an
/// address-literal. Section 4.1.2 defines Domain and section 4.1.3 the IPv4
/// and IPv6 literals; no other General-address-literal tag is standardized.
/// The tag is an ABNF string, so it matches case-insensitively (RFC 5234
/// section 2.3). Section 4.5.3.1.2 bounds a domain to 255 octets.
fn valid_client_name(name: String) -> Bool {
  case string.starts_with(name, "["), string.ends_with(name, "]") {
    True, True -> {
      let inner = string.drop_start(name, 1) |> string.drop_end(1)
      case string.split_once(inner, ":") {
        Ok(#(tag, address)) ->
          string.lowercase(tag) == "ipv6" && ipv6_literal(address)
        Error(Nil) -> ipv4_literal(inner)
      }
    }
    _, _ -> {
      let size = bit_array.byte_size(bit_array.from_string(name))
      size > 0
      && size <= 255
      && !ipv4_literal(name)
      && list.all(string.split(name, "."), sub_domain)
    }
  }
}

fn sub_domain(label: String) -> Bool {
  let characters = string.to_graphemes(label)
  case characters, list.last(characters) {
    [first, ..], Ok(last) ->
      bit_array.byte_size(bit_array.from_string(label)) <= 63
      && alphanumeric(first)
      && alphanumeric(last)
      && list.all(characters, fn(c) { c == "-" || alphanumeric(c) })
    _, _ -> False
  }
}

fn alphanumeric(character: String) -> Bool {
  string.contains(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz",
    character,
  )
  || digit(character)
}

fn digit(character: String) -> Bool {
  string.contains("0123456789", character)
}

fn ipv4_literal(address: String) -> Bool {
  case string.split(address, ".") {
    [_, _, _, _] as parts -> list.all(parts, snum)
    _ -> False
  }
}

fn snum(part: String) -> Bool {
  let digits = string.to_graphemes(part)
  let count = list.length(digits)
  count >= 1
  && count <= 3
  && list.all(digits, digit)
  && case int.parse(part) {
    Ok(value) -> value <= 255
    Error(Nil) -> False
  }
}

/// IPv6-full, IPv6-comp, IPv6v4-full, and IPv6v4-comp.
fn ipv6_literal(address: String) -> Bool {
  case string.split_once(address, "::") {
    Error(Nil) ->
      case groups(address) {
        Ok(#(8, False)) | Ok(#(7, True)) -> True
        _ -> False
      }
    Ok(#(left, right)) ->
      case groups(left), groups(right) {
        Ok(#(l, False)), Ok(#(r, False)) -> l + r <= 6
        Ok(#(l, False)), Ok(#(r, True)) -> l + r <= 5
        _, _ -> False
      }
  }
}

/// Counts hex groups; a trailing IPv4 literal counts as one more group and is
/// reported as `True`.
fn groups(part: String) -> Result(#(Int, Bool), Nil) {
  case part {
    "" -> Ok(#(0, False))
    _ -> {
      let pieces = string.split(part, ":")
      let count = list.length(pieces)
      let #(leading, last) = list.split(pieces, count - 1)
      case list.all(leading, hex), last {
        True, [final] ->
          case hex(final), ipv4_literal(final) {
            True, _ -> Ok(#(count, False))
            False, True -> Ok(#(count, True))
            False, False -> Error(Nil)
          }
        _, _ -> Error(Nil)
      }
    }
  }
}

fn hex(group: String) -> Bool {
  let characters = string.to_graphemes(group)
  let count = list.length(characters)
  count >= 1
  && count <= 4
  && list.all(characters, fn(c) { string.contains("0123456789abcdefABCDEF", c) })
}

@external(erlang, "correio_smtp_ffi", "valid_roots")
fn valid_roots(value: BitArray) -> Bool
