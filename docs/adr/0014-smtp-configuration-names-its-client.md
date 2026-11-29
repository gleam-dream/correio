<a id="adr-0014"></a>

# ADR-0014: Every SMTP configuration names its client

Status: accepted
Date: 2026-11-29

## Decision

`smtp.starttls`, `smtp.implicit_tls`, and `smtp.local_test` take a required
client name, which the exchange sends in its EHLO greeting. There is no
default.

The name is validated when the configuration is built and refused with
`InvalidClientName` unless it is one of:

- a `Domain` as RFC 5321 section 4.1.2 defines it: dot-separated labels of
  letters, digits, and inner hyphens, each at most 63 octets, at most 255
  octets in all (section 4.5.3.1.2);
- an IPv4 address literal such as `[192.0.2.1]` (section 4.1.3);
- an IPv6 address literal such as `[IPv6:2001:db8::1]` (section 4.1.3).

A bare dotted IPv4 address is refused, because section 4.1.3 writes an address
as a literal in brackets. A general address literal with any other tag is
refused, because no other tag is standardized.

## Rationale

- RFC 5321 section 4.1.1.1 says the EHLO argument is the client's fully
  qualified domain name, and that a client without a meaningful domain name
  sends an address literal instead.
- The exchange used to send `localhost` on every connection. Receiving
  servers and spam filters judge a sender partly by its greeting, and a
  production server that greets as `localhost` looks misconfigured or forged.
- Only the application knows the name of the host it runs on. Guessing it
  from the operating system gives an unqualified or private name in
  containers, which is as wrong as `localhost`.
- Checking the name when the configuration is built keeps line breaks and
  spaces out of the SMTP command stream, and reports a mistake before any
  connection.

## Consequences

- Breaking: every SMTP constructor gains a third argument. Tests against a
  local peer pass `"localhost"`.
- `smtp.ConfigError` gains `InvalidClientName`.
