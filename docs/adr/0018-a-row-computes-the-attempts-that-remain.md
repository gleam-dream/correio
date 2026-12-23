<a id="adr-0018"></a>

# ADR-0018: A row computes the attempts that remain

Status: accepted
Date: 2026-12-23

This changes the row that
[ADR 0015](0015-challenge-rules-are-pure-functions-the-service-applies.md)
names as the stored form.

## Decision

- `store.Terms` holds what was issued, with the limit of attempts. Nothing
  changes it. A store's `issue` receives it, and a receipt returns it.
- `store.Row` holds the terms, the status, and the failed commands.
  `store.remaining_attempts` computes what remains.
- The PostgreSQL column keeps the count that remains. The adapter is the one
  place that converts it.

## Rationale

- The row stored the attempts that remain beside the failed commands that
  determine them, so the two could disagree. An issue command repeated nine
  fields of a row.
- Changing the column would need a database migration and would strand challenges
  issued before an upgrade.

## Consequences

- Breaking for custom stores, and for an application that stores a row through
  its own codec. The migration guide has the conversion.

## Verification

- `adapters/correio_postgres/test` reads the column after a wrong attempt, and
  verifies against a row whose column it wrote. No test reads a row that an
  earlier release wrote.
