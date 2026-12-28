# Correio PostgreSQL store

[![CI](https://github.com/gleam-dream/correio/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/gleam-dream/correio/actions/workflows/ci.yml)
[![correio on Hex](https://img.shields.io/hexpm/v/correio?label=Hex%3A%20correio)](https://hex.pm/packages/correio)
[![Gleam](https://img.shields.io/badge/Gleam-FFAFF3?logo=gleam&logoColor=000000)](https://gleam.run/)

> This adapter requires Correio 0.5. Upgrading from Correio 0.4? Read the [migration guide](https://github.com/gleam-dream/correio/blob/main/docs/MIGRATION.md). Its `cleanup` replaces the one of `store.Store`; see section 1.

Atomic challenge storage through a caller-owned named Pog pool. Semantics, limits, and recovery rules are specified in the [passwordless design](../../docs/design/design-layer.pdf).

Runnable example: [`passwordless_postgres`](../../apps/passwordless_demo/src/usage/passwordless_postgres.gleam), run against a disposable PostgreSQL by the repository gate.

## Installation

Add Correio and Pog from Hex and the PostgreSQL adapter from its Git subdirectory:

```toml
[dependencies]
correio = ">= 0.5.0 and < 0.6.0"
pog = ">= 4.0.0 and < 5.0.0"
correio_postgres = { git = "https://github.com/gleam-dream/correio.git", ref = "correio_postgres-v0.3.0", path = "adapters/correio_postgres" }
```

Commit `gleam.toml` and `manifest.toml` to retain the resolved versions and Git commit.

## Use

- Construct the store with `new(pool, codec)`, where `pool` is a `process.Name(pog.Message)` and `Codec(a)` serializes the application's native subject type. `with_timeout(pool, codec, milliseconds)` sets a 1–60000 ms query timeout; the default is five seconds.
- Call `migrate` explicitly during deployment. Authentication requests never run migrations.
- Run `cleanup(pool, milliseconds)` on a schedule. One call deletes every row past retention, at most 1000 in each statement, and returns how many. The time bounds each statement. `CleanupStopped` says how many rows were removed before a statement gave no answer; call it again.
- A timeout, a missing commit acknowledgement, a pool with no available connection, and a lock, resource, or cancellation error return `Unavailable`. None says whether the command was written, so ask again: call `verify` with the same browser value and the answer typed again, or call `issue`, `revoke`, or `migrate` again.
- A missing table, a constraint or data error, a row the codec cannot read, and a subject the codec does not return unchanged are `IncompatibleData`. Asking again does not help; an operator must act.

## Test

```sh
nix develop -c scripts/with-postgres.sh sh -c \
  'cd adapters/correio_postgres && gleam test && ./check-ownership.sh'
```
