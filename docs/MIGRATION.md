# Migrating from Correio 0.4 to 0.5

Correio 0.5 is a breaking release of the core package and of `correio_postgres`. Stored challenges keep their form, so challenges issued before the upgrade still verify and no database migration is needed.

Upgrading from 0.3 or earlier? Follow the [guide kept at the v0.4.0 tag](https://github.com/gleam-dream/correio/blob/v0.4.0/docs/MIGRATION.md) first, then this one.

## 1. Cleanup takes no limit

Affects applications that call a store's `cleanup`, and custom stores.

**What changed.** `store.Store.cleanup` is `fn() -> Result(Int, WriteFault)` (section 3 describes `WriteFault`). One call removes at most 1000 rows past retention and returns how many it removed.

**Why.** A limit outside 1 through 1000 returned `Capacity`, the fault for a full store, although only the argument was wrong. No caller needs to choose the batch size.

**Before.**

```gleam
let assert Ok(removed) = store.cleanup(100)
```

**After.**

```gleam
let assert Ok(removed) = store.cleanup()
```

A caller that repeats until everything is removed stops when the result is 0, not when it is below its former limit. A custom store drops the parameter and removes one batch of at most 1000.

## 2. An SMTP configuration carries its transport in its type

Affects code that names the type `smtp.Config`, chooses plaintext or TLS at run time, or matches `smtp.PlaintextCredentialsForbidden`.

**What changed.** `smtp.starttls` and `smtp.implicit_tls` return `smtp.Config(smtp.Tls)`. `smtp.local_test` returns `smtp.Config(smtp.LocalPlaintext)`. `smtp.credentials` and `smtp.trust_roots` accept only `smtp.Config(smtp.Tls)`; `deadline`, `limits`, `send`, and `sender` accept both. `smtp.PlaintextCredentialsForbidden` and the type `smtp.Security` are gone.

**Why.** Trust roots set on a plaintext configuration were accepted and never used. Credentials on plaintext were refused only at run time. Neither compiles now.

Code that builds one kind of configuration and passes it straight to `smtp.sender` does not change. Choosing between `starttls` and `implicit_tls` does not change either, because both are TLS.

**Before.**

```gleam
let config: Result(smtp.Config, smtp.ConfigError) = case local {
  True -> smtp.local_test("localhost", 2525, "localhost")
  False -> smtp.starttls("smtp.example.com", 587, "app.example.com")
}
let assert Ok(sender) = config |> result.map(smtp.sender)
```

**After.** Join the branches at `delivery.Sender`.

```gleam
let sender: Result(delivery.Sender, smtp.ConfigError) = case local {
  True ->
    smtp.local_test("localhost", 2525, "localhost") |> result.map(smtp.sender)
  False ->
    smtp.starttls("smtp.example.com", 587, "app.example.com")
    |> result.map(smtp.sender)
}
```

## 3. Only a write can be uncertain

Affects code that names `store.Unknown`, matches the error of a store command directly, or implements a custom store, and code that matches the error of `correio_postgres.migrate`.

**What changed.** `store.Unknown` is gone, and `store.Fault` names definite failures only. The store commands that write (`issue`, `verify`, `revoke`, `cleanup`) and `correio_postgres.migrate` fail with `store.WriteFault`: `Failed(Fault)` or `Uncertain`. `now` still fails with `Fault`.

The service's own types keep their names. `IssueFailed`, `VerifyFailed`, and `RevokeFailed` still carry a `store.Fault`, and `IssueUnknown`, `VerifyUnknown`, and `RevokeUnknown` still carry the recovery handle.

**Why.** A failed clock read made `passwordless.issue` return `IssueFailed(store.Unknown)`, although nothing had been written and a retry was safe. It returns `IssueFailed(store.Unavailable)` now. See [ADR 0017](https://github.com/gleam-dream/correio/blob/main/docs/adr/0017-only-a-write-can-be-uncertain.md).

**Before.** A store that wraps another one, such as a test fake.

```gleam
store.Store(..inner, verify: fn(command) {
  case inner.verify(command) {
    Ok(_) -> Error(store.Unknown)
    Error(_) -> Error(store.Unavailable)
  }
})
```

**After.**

```gleam
store.Store(..inner, verify: fn(command) {
  case inner.verify(command) {
    Ok(_) -> Error(store.Uncertain)
    Error(_) -> Error(store.Failed(store.Unavailable))
  }
})
```

Delete any arm that matches `store.Unknown` inside `IssueFailed`, `VerifyFailed`, or `RevokeFailed`. No such value exists.

## 4. An issue command holds its row, and the store module answers a replay

Affects custom stores and tests that build a `store.Issue`. Applications that use `correio/passwordless` with a store from Correio do not change.

**What changed.** `store.Issue` is `Issue(row: Row(a), incarnation: String)`. `store.issued` is gone, because the command holds the row to insert. `store.replay_issue(row, command, now)` replaces the public `store.same_issue` and the retention check around it.

**Why.** `Issue` repeated nine fields of `Row`, and both stores wrote the same replay rule.

**Before.**

```gleam
case find(command.id) {
  Error(Nil) -> insert(store.issued(command))
  Ok(row) ->
    case store.same_issue(row, command), now < row.retain_until {
      False, _ -> Error(store.IdentityCollision)
      True, False -> Error(store.IssueExpired)
      True, True -> Ok(row)
    }
}
```

**After.**

```gleam
case find(command.row.id) {
  Error(Nil) -> insert(command.row)
  Ok(row) -> store.replay_issue(row, command, now)
}
```

## 5. The length of an email code is a closed type

Affects applications that issue email codes with `passwordless.EmailCode` or `challenge.random_code`, and code that matches every `passwordless.IssueError` or `challenge.ConfigError`.

**What changed.** `EmailCode` takes a `challenge.CodeLength`: `SixDigits`, `SevenDigits`, `EightDigits`, `NineDigits`, or `TenDigits`. `challenge.random_code` takes the same type and returns a `String`, no longer a `Result`. `passwordless.InvalidMethod` and `challenge.InvalidCodeLength` are gone.

**Why.** Any number compiled, so every issue could fail for a length that the application fixed in its source.

**Before.**

```gleam
passwordless.issue(auth, account, email, passwordless.EmailCode(6))
let assert Ok(code) = challenge.random_code(8)
```

**After.**

```gleam
passwordless.issue(
  auth,
  account,
  email,
  passwordless.EmailCode(challenge.SixDigits),
)
let code = challenge.random_code(challenge.EightDigits)
```

An application that reads the length from its settings maps the number itself, and refuses one it does not support when it starts.

## The adapters

`correio_postgres` changes with this release (sections 1, 3, and 4). `correio_postmark` and `correio_mailbox` use none of the changed names. Raise each installed adapter to its release for Correio 0.5 in the same change as the `correio` range.

## Checklist for 0.5

- [ ] Drop the argument of every `cleanup` call, and repeat until it returns 0 (section 1).
- [ ] Give each written `smtp.Config` annotation its transport, and join plaintext and TLS at `delivery.Sender` (section 2).
- [ ] Replace `store.Unknown` with `store.Uncertain`, and wrap definite write faults in `store.Failed`, in custom and test stores (section 3).
- [ ] Read an issue command through `command.row`, and answer a replay with `store.replay_issue`, in custom stores (section 4).
- [ ] Replace `EmailCode(6)` with `EmailCode(challenge.SixDigits)`, and likewise for other lengths (section 5).
