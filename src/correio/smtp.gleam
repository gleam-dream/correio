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
import gleam/result
import gleam/string

pub type ConfigError {
  InvalidHost
  InvalidClientName
  InvalidPort
  InvalidDeadline
  InvalidCredentials
  InvalidTrustRoots
  PlaintextCredentialsForbidden
}

pub type Security {
  StartTlsRequired
  ImplicitTls
  LocalTestPlaintext
}

pub opaque type Config {
  Config(
    host: String,
    port: Int,
    client_name: String,
    security: Security,
    credentials: Option(#(String, String)),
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
) -> Result(Config, ConfigError) {
  configure(host, port, client_name, StartTlsRequired)
}

/// Submit over TLS from the first byte, usually port 465.
pub fn implicit_tls(
  host: String,
  port: Int,
  client_name: String,
) -> Result(Config, ConfigError) {
  configure(host, port, client_name, ImplicitTls)
}

/// Plaintext is restricted to the literal loopback addresses and localhost.
/// Credentials cannot be added to this configuration.
pub fn local_test(
  host: String,
  port: Int,
  client_name: String,
) -> Result(Config, ConfigError) {
  configure(host, port, client_name, LocalTestPlaintext)
}

fn configure(
  host: String,
  port: Int,
  client_name: String,
  security: Security,
) -> Result(Config, ConfigError) {
  case
    valid_host(host),
    port > 0 && port <= 65_535,
    valid_client_name(client_name),
    security
  {
    False, _, _, _ -> Error(InvalidHost)
    _, False, _, _ -> Error(InvalidPort)
    _, _, False, _ -> Error(InvalidClientName)
    True, True, True, LocalTestPlaintext ->
      case list.contains(["localhost", "127.0.0.1", "::1"], host) {
        True ->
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
        False -> Error(InvalidHost)
      }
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
  config: Config,
  username: String,
  password: String,
) -> Result(Config, ConfigError) {
  let valid =
    username != ""
    && password != ""
    && bit_array.byte_size(bit_array.from_string(username)) <= 4096
    && bit_array.byte_size(bit_array.from_string(password)) <= 4096
    && !string.contains(username, "\u{0000}")
    && !string.contains(password, "\u{0000}")
  case config.security, valid {
    LocalTestPlaintext, _ -> Error(PlaintextCredentialsForbidden)
    _, False -> Error(InvalidCredentials)
    _, True -> Ok(Config(..config, credentials: Some(#(username, password))))
  }
}

/// Deadline includes connection, TLS, authentication and message exchange.
/// Values range from 1 ms through 120 seconds.
pub fn deadline(
  config: Config,
  milliseconds: Int,
) -> Result(Config, ConfigError) {
  case milliseconds > 0 && milliseconds <= 120_000 {
    True -> Ok(Config(..config, deadline_ms: milliseconds))
    False -> Error(InvalidDeadline)
  }
}

/// Replace system roots with explicit PEM certificate authorities. Peer and
/// hostname verification remain mandatory. Certificates are parsed immediately.
pub fn trust_roots(
  config: Config,
  pem: BitArray,
) -> Result(Config, ConfigError) {
  case valid_roots(pem) {
    True -> Ok(Config(..config, trust_roots: Some(pem)))
    False -> Error(InvalidTrustRoots)
  }
}

pub fn limits(config: Config, limits: Limits) -> Config {
  Config(..config, limits: limits)
}

pub fn send(config: Config, message: Message) -> Outcome {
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
          config.credentials,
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

pub fn sender(config: Config) -> delivery.Sender {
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
  credentials: Option(#(String, String)),
  deadline_ms: Int,
  roots: Option(BitArray),
  from: String,
  to: List(String),
  raw: BitArray,
) -> Submission

@external(erlang, "correio_smtp_ffi", "valid_host")
fn valid_host(value: String) -> Bool

/// RFC 5321 section 4.1.1.1: EHLO names the client by a Domain or a bracketed
/// address literal (sections 4.1.2 and 4.1.3). A bare dotted IPv4 address is
/// neither, and a literal carries no zone. Section 4.5.3.1.2 bounds a domain to
/// 255 octets.
fn valid_client_name(name: String) -> Bool {
  case string.starts_with(name, "["), string.ends_with(name, "]") {
    True, True -> {
      let literal = name |> string.drop_start(1) |> string.drop_end(1)
      case string.split_once(literal, ":") {
        Ok(#(tag, address)) ->
          string.lowercase(tag) == "ipv6"
          && !string.contains(address, "%")
          && ipv6_address(address)
        Error(Nil) -> ipv4_address(literal)
      }
    }
    _, _ ->
      bit_array.byte_size(bit_array.from_string(name)) <= 255
      && valid_domain(name)
      && !dotted_quad(name)
  }
}

/// Four numeric labels, whatever their range.
fn dotted_quad(domain: String) -> Bool {
  case string.split(domain, ".") {
    [_, _, _, _] as labels ->
      list.all(labels, fn(label) { result.is_ok(int.parse(label)) })
    _ -> False
  }
}

@external(erlang, "correio_smtp_ffi", "valid_domain")
fn valid_domain(value: String) -> Bool

@external(erlang, "correio_smtp_ffi", "ipv4_address")
fn ipv4_address(value: String) -> Bool

@external(erlang, "correio_smtp_ffi", "ipv6_address")
fn ipv6_address(value: String) -> Bool

@external(erlang, "correio_smtp_ffi", "valid_roots")
fn valid_roots(value: BitArray) -> Bool
