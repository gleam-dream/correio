<a id="adr-0017"></a>

# ADR-0017: Only a write can be uncertain

Status: accepted
Date: 2026-12-22

This supersedes one statement of
[ADR 0012](0012-memory-store-runs-under-the-application-supervisor.md): that a
failed clock read at the start of an issue ends `Unknown` without a handle.

## Decision

`store.Fault` names definite failures only: the store wrote nothing. The store
commands that write (`issue`, `verify`, `revoke`, and `cleanup`) fail with
`store.WriteFault`, which is either `Failed(Fault)` or `Uncertain`. The clock
read, `now`, fails with a `Fault`, and a read that fails or times out is
`Unavailable`.

The service maps `Uncertain` to the outcome that carries a recovery handle
(`IssueUnknown`, `VerifyUnknown`, `RevokeUnknown`) and `Failed` to the definite
error. `correio_postgres.migrate` writes too, so it also fails with
`WriteFault`.

## Rationale

- One fault type served reads and writes, so a read could claim an uncertain
  write. A failed clock read in the memory store made `passwordless.issue`
  return `IssueFailed(Unknown)` although no issue command existed, and an
  application treated a safe retry as unsafe.
- The same type allowed `VerifyFailed(Unknown)` and `RevokeFailed(Unknown)`. No
  code returned them, and returning one would have lost the recovery handle
  that an uncertain command must carry. Neither can be written now.

## Consequences

- Breaking: `store.Unknown` is gone. A custom store wraps a definite failure of
  a write in `Failed` and returns `Uncertain` for a lost acknowledgement.
- The memory store now agrees with the PostgreSQL store, which already
  reported a timed-out clock read as `Unavailable`.
- Every uncertain service outcome carries a recovery handle.

## Alternatives considered

- Mapping `Unknown` to `Unavailable` only in the memory store's `now`. It fixes
  the reproduced case and leaves every store able to make the same mistake.
