# Changes after Correio 0.5.0

## The Postmark adapter needs HTTP Gun 0.6

This change is not released yet. It affects applications that use `correio_postmark`.

**What changed.** The adapter after 0.3.1 needs `http_gun >= 0.6.0 and < 0.7.0`. A body limit on the HTTP Gun client that you give to the adapter now applies when it is smaller than `postmark.response_limit`. The adapter used to replace it.

**What to do.** Move your own `http_gun` requirement to the same range, and follow the [HTTP Gun changelog](https://github.com/gleam-dream/http_gun/blob/main/CHANGELOG.md) where you call `http_gun.with_body_limit`. If you give the adapter a client with a body limit, set the limit with `postmark.response_limit` instead. A message that Postmark accepted is reported as `OutcomeUnknown` when its reply passes the limit.

```gleam
// Before
postmark.new(http_gun.with_body_limit(client, 1000, http_gun.Fail), token)

// After
postmark.new(client, token)
```

`postmark.deadline` now bounds the whole send. The idle timeout of your HTTP Gun client, 30 seconds by default, ended a send on which Postmark stayed silent for longer, also under a longer deadline. If you set a short idle timeout on the client to end such a send, set `postmark.deadline` instead.

# Migrating from Correio 0.4 to 0.5

Correio 0.5 is a breaking release of the core package and of `correio_postgres`. The PostgreSQL table does not change, so challenges issued before the upgrade still verify and no database migration is needed. An application that stores rows with its own codec has work to do (section 4).

Servers of 0.4 and 0.5 can share the table during a deploy. A challenge is used once, and both count the same guesses until it is used.

- **An answer whose reply was lost on one version cannot be recovered on the other.** The two versions name their commands differently, so the right answer is refused as `Consumed`, and the person requests a new code.
- A 0.4 server does not count wrong answers on a used challenge, so it lets anyone find the code by guessing. The code gives evidence again only with the browser's own value, so never use one value for several people (section 3).
- For a used challenge without a guess left, a 0.4 server still answers as before: `Consumed` to the right answer and `WrongAnswer` to a wrong one. Its other challenges and its cleanup are not affected.
- `challenge.from_stored` in 0.4 refuses such a row as `InconsistentStatus`. This concerns only applications that store the row themselves.

Upgrading from 0.3 or earlier? Follow the [guide kept at the v0.4.0 tag](https://github.com/gleam-dream/correio/blob/v0.4.0/docs/MIGRATION.md) first, then this one.

## 1. Cleanup moves to the PostgreSQL adapter

Affects applications that call a store's `cleanup`, and custom stores.

**What changed.** `store.Store` has no `cleanup`. `correio_postgres.cleanup(pool, timeout_ms)` removes every row past retention in one call and returns how many. The memory store removes its rows by itself.

**Why.** The caller had to choose a limit and repeat the call until nothing was left. A caller who did not repeat it kept rows that hold email addresses.

**Before.**

```gleam
let assert Ok(removed) = store.cleanup(100)
```

**After.**

```gleam
let assert Ok(removed) = correio_postgres.cleanup(pool, 5000)
```

Drop the loop around the old call. `timeout_ms` bounds each statement, which removes at most 1000 rows. When a statement gives no answer, the result is `CleanupStopped(removed, fault)`: `removed` is the number of rows that the statements before it removed, and the last one may have removed up to 1000 more. A custom store drops the `cleanup` field.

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

## 3. Verification takes the browser's value

Affects every caller of `passwordless.verify`, callers that handle unknown or failed outcomes, callers that read `issued.challenge`, and custom stores.

**What changed.** `verify` takes one more argument: the random value that the application keeps in the browser's sign-in cookie. When the store gives no answer, `verify` returns `VerifyUnanswered`, and the person types the answer again in the same browser. `recover_issue`, `recover_verify`, and `recover_revoke` and their handles are gone.

**Why.** A verification could consume the challenge and lose its reply. If the store was then unavailable during `recover_verify`, the answer was `VerifyFailed`, which read as "nothing was written", and the next `verify` refused the right answer as already used. `IssueUnknown` also held the login code, so printing it showed the code.

**Before.**

```gleam
case passwordless.verify(auth, challenge.id(issued.challenge), email, answer) {
  Ok(evidence) -> sign_in(evidence)
  Error(passwordless.Refused(reason)) -> refuse(reason)
  Error(passwordless.VerifyFailed(_)) -> ask_for_the_code_again()
  Error(passwordless.VerifyUnknown(recovery)) -> keep(recovery)
}
```

**After.**

```gleam
case passwordless.verify(auth, id, email, typed, browser) {
  Ok(evidence) -> sign_in(evidence)
  Error(passwordless.Refused(reason)) -> refuse(reason)
  Error(passwordless.VerifyUnanswered(_)) -> ask_for_the_code_again()
}
```

- **`browser` is a random value that only this browser has.** Pass the one that your sign-in cookie already holds. If there is none, make one with `challenge.random_token` before the first answer. Keep it while the challenge lasts, also when the page is opened again.
- **Never pass a value that several people share**, such as a constant or an application's identifier. One link could then sign in twice, though never without the right answer. The library cannot detect that. It refuses a value shorter than 22 bytes as `Malformed`, and that uses no guess.
- **Ask for the answer again after `VerifyUnanswered`.** The same browser with the same answer asks the same question and gets its evidence. Another answer is judged as a new one. A page that posts without the answer after an outage must now send it.
- **Another browser that sends the right answer to a used challenge is refused** as `Consumed`. So is the same person after the cookie is lost.
- **Start one session for each `challenge.verification_id`**, and record that identity until the challenge expires. The same answer from the same browser returns the same evidence until then, also when no reply was lost. Keep the record also after the session ended, for example at sign-out. When a recorded identity comes back after its session ended, refuse it, and let the person request a new code.
- "Nothing was written" is no longer reported, because the library cannot know it. A wrong code typed during an outage can use up a guess. The same code typed again in the same browser uses no other one.
- **A wrong answer to a used challenge uses up a guess**, until the challenge expires. In 0.4 it did not. Once none is left, every new answer is refused as `Exhausted`, also the right one, and the person requests a new code. A wrong answer that the same browser repeats is still refused as `WrongAnswer`. A custom store needs no change for this when it saves every row that `store.verify_row` returns, also for a used challenge. `store_contract` finds one that does not.
- **Evidence ends when the challenge expires**, ten minutes after issue by default. In 0.4 it could be asked for until retention ended. After expiry the right answer to a used challenge is refused as `Expired`, as for an unused one.
- After an unanswered `issue` or `revoke`, call it again.
- An answer longer than 128 bytes is refused as `Malformed` and uses no guess, as before.

| 0.4                                                       | 0.5                                                              |
| --------------------------------------------------------- | ---------------------------------------------------------------- |
| `Issued(a)`, `issued.challenge`                           | `Issued`, `issued.id`, `issued.expires_at`                       |
| `VerifyError(a)`, `IssueError(a)`, `RevokeError(a)`       | `VerifyError`, `IssueError`, `RevokeError`                       |
| `VerifyFailed(fault)`, `VerifyUnknown(recovery)`          | `VerifyUnanswered(fault)`                                        |
| `IssueFailed(store.Capacity)`                             | `StoreFull`                                                      |
| `IssueFailed(fault)`, `IssueUnknown(recovery)`            | `IssueUnanswered(fault)`                                         |
| `InvalidIssue(challenge.InvalidDestination)`              | `InvalidDestination`                                             |
| `RevokeFailed(fault)`, `RevokeUnknown(recovery)`          | `RevokeUnanswered(fault)`                                        |
| `RevokeRefused(store.Consumed)`, `(store.Expired)`        | `RevokeRefused(store.AlreadyConsumed)`, `(store.AlreadyExpired)` |
| `RevokeRefused(store.Missing)`, `(store.BindingMismatch)` | `RevokeRefused(store.NoSuchChallenge)`, `(store.OtherBinding)`   |
| `RevokeRefused(store.Malformed)`                          | `RevokeRefused(store.NoSuchChallenge)`                           |

`challenge.revoke` returns the same `store.RevokeRefusal`.

**A custom store** changes in four places:

- `store.Fault` is `Unavailable` or `IncompatibleData`. Return `Unavailable` where you returned `Unknown`.
- `now` returns the milliseconds alone. `store.Instant` and the incarnation are gone.
- `issue` returns `Ok(Ok(Nil))`, or `Ok(Error(store.Full))` when the store is full. It must never replace a stored identifier: answer `Error(store.IncompatibleData)`. `store.same_issue` is gone.
- `revoke` returns `store.RevokeRefusal`, as `store.revoke_row` does. A challenge that is not stored is `NoSuchChallenge`.

The documentation of `correio/passwordless/store` lists every rule that a store must keep. Run `store_contract.broken_rules` and `store_contract.answers_without_storage` in the tests of the store: each returns an empty list for a sound one.

## 4. A row holds the issued terms apart from the progress

Affects custom stores, and applications that store a `store.Row` with their own codec.

**What changed.** `store.Row` is `Row(terms: Terms(a), status: Status, failed_commands: List(String))`. `store.Terms` holds what was issued, and nothing changes it. It replaces `store.Issue`: a store's `issue` receives the terms, and `store.issued(terms)` gives the first row. `store.Receipt` holds `terms` instead of `row`.

**Why.** An issue command had the fields of a row, and a row stored the attempts that remain beside the failed commands that determine them, so the two could disagree.

**Before.**

```gleam
row.id
row.attempts
```

**After.**

```gleam
row.terms.id
store.remaining_attempts(row)
```

`terms.max_attempts` is the limit, not the count that remains. A codec that stored `attempts` keeps that field:

- It reads a row as `max_attempts: attempts + list.length(failed_commands)`.
- It writes `store.remaining_attempts(row)`, never `terms.max_attempts`. The reading adds the failed commands, so a written limit would grow at each wrong guess and never stop a person who guesses.

Old and new rows then read the same. The PostgreSQL adapter does this, and its table does not change.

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

- [ ] Call `correio_postgres.cleanup(pool, timeout_ms)` on a schedule, and drop the loop around the old call (section 1).
- [ ] Give each written `smtp.Config` annotation its transport, and join plaintext and TLS at `delivery.Sender` (section 2).
- [ ] Pass the typed answer and the random value of the browser's sign-in cookie to `verify`, never a value that several people share (section 3).
- [ ] Keep that value while the challenge lasts, also when the page is opened again (section 3).
- [ ] After `VerifyUnanswered`, let the person type the answer again. A page for a link sends its answer again (section 3).
- [ ] Start one session for each `challenge.verification_id`, and record that identity until the challenge expires, also after the session ended. Refuse it when it comes back after that (section 3).
- [ ] Run `store_contract` in the tests of a custom store (section 3).
- [ ] Read `row.terms` and `store.remaining_attempts(row)` where code reads a stored row, and write that count where a codec stored `attempts` (section 4).
- [ ] Replace `EmailCode(6)` with `EmailCode(challenge.SixDigits)`, and likewise for other lengths (section 5).
