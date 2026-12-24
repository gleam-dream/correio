#import "../.render/designlib.typ": *
#let title = [Evidence]
#let accent = "amber"
#let body = [
  #section(title: "Foundation", lead: "Each check names its authority and its limits. Distinct kinds of evidence are never merged into one claim.", body: [
    #goal(title: "Make failure and scale measurable")[Executable consumers establish transport, persistence, recovery, and concurrency behavior. Repeatable benchmarks describe measured throughput and latency.]
    #goal(title: "Judge behavior against pinned independent implementations")[Oracle comparisons execute exact upstream sources, not imitations of their algorithms.]
    #goal(title: "Keep documented usage executable")[Each documented usage topic is code that compiles and runs in the repository gate, so documentation cannot drift from the library.]
    #no-goal(title: "Qualify a live provider or certify a throughput level")[Scripted local peers qualify no remote provider, and no benchmark imposes a machine-independent threshold.]
    #invariant(title: "Evidence kinds stay distinct", enforcement: "mechanism")[Compiler checks, oracle comparisons, real transport tests, PostgreSQL fault tests, browser checks, and benchmarks each report separately with their own limits.]
    #invariant(title: "Oracle sources are pinned", enforcement: "mechanism")[An oracle run checks exact source revisions and the SHA-256 of every fetched template file before it executes.]
    #invariant(title: "Documented usage runs in the gate", enforcement: "mechanism")[Every usage example is compiled and executed by the fast gate, so an API change that breaks an example fails the gate.]
    #principle(title: "State the limit with the result")[Every evidence row records what it does not establish.]
  ])

  #section(title: "Evidence classes", lead: "Each class exercises one contract and declares its limit.", body: [
    #md-table(3, (
      [Evidence], [Contract exercised], [Limit],
      [Gleam compiler and separate consumer], [Ordinary and advanced public calls with application-native types], [Compilation alone proves no network or database behavior],
      [Swoosh oracle], [Normalized recipients, bodies, headers, attachment bytes, and MIME structure], [No inbox-delivery or provider-wide parity claim],
      [Phoenix oracle], [Sequential challenge acceptance, expiry, purpose and destination binding, and reuse refusal], [Generated application policy is compared only where Correio's contract matches],
      [AshAuthentication oracle], [Concurrent single-use consumption on separate PostgreSQL connections], [Upstream success does not establish Correio's store correctness],
      [Usage examples], [Ordinary use, typed refusal, and recovery for each documented topic, run offline against scripted peers and a disposable cluster], [Examples contact no live provider and demonstrate rather than qualify a contract],
      [Native transport and database faults], [TLS refusal, ambiguous submission, commit uncertainty, lock expiry, restart, and concurrency], [Scripted local peers do not qualify every remote provider],
      [Store check], [One consumption, bounded guesses before and after it, expiry on one clock, and stored outcomes, run against the memory store, the PostgreSQL store, and any store an application writes], [It cannot see when a store samples its time, a failed save after a successful read, or a row dropped before its challenge expires],
      [Browser check], [Cookie navigation policy through a real Chromium session], [Negative origin, CSRF, and recovery cases run in separate HTTP tests],
      [Benchmarks], [Message preparation, verification, database throughput and latency, and contention], [Recorded host, concurrency, workload, and revision delimit the result],
    ))
    #points([All checks use #term("term-scripted-peer") values and a #term("term-disposable-cluster"). None needs provider credentials, a live provider, or an existing database.], [The native, browser, and benchmark harness targets Linux. The library itself targets Erlang.])
  ])

  #section(title: "Oracle comparisons", lead: "An oracle judges a named subset of behavior. Each comparison states its normalization and its limit.", body: [
    #points([An #term("term-oracle") manifest pins version, exact source revision, license, fixture inputs, command, normalization, and intentional differences. The dependency lock retains every transitive version. Swoosh and AshAuthentication use exact Git revisions, and the Phoenix templates are fetched from the pinned revision at run time, checked against the manifest hash, and never committed.], [A run produces an #term("term-oracle-receipt") that includes platform, source revisions, the Correio source digest, and scenario counts. Raw authentication answers are never serialized. Authentication random values are never compared; only outcomes and connection counts are.])
    #points([Swoosh judges message semantics, Phoenix sequential challenge behavior, and AshAuthentication concurrent single use. Each upstream runs through its own public path against a real peer or PostgreSQL, and an independent MIME parser normalizes both sides of a message comparison.], [Correio must independently pass each observable result, because upstream success does not establish Correio's correctness. Account policy, browser policy, sessions, and unrelated upstream strategies are outside every comparison. The pinned AshAuthentication dependency has published advisories that the isolated oracle never exercises. #adr(4)])
    #points([The pinned sources, per-source normalization, outcome classification, exclusions, run command, and last receipt are retained in the #lnk("../../ORACLE.md")[oracle reference]. Its measurement counterpart is the #lnk("../../BENCHMARKS.md")[benchmark reference].])
  ])

  #section(title: "Benchmarks", lead: "Benchmarks describe measured throughput and latency on one recorded host. They never gate a change.", body: [
    #points([Each workload fixes its warmup, repetitions, concurrency, and policy, and calls only the public API.], [Every run starts from an empty database. Samples include every outcome, infrastructure failures are counted separately and fail the command after the report is preserved, and refusals never count as authentications.], [A run retains every observed latency and outcome with its host, tool versions, workload configuration, and a source digest that includes uncommitted files. The command imposes no throughput or latency threshold, because host load, scheduler count, database settings, and warm caches affect results. #adr(5)])
    #points([The workloads, method, run command, limits, and dated results of the last recorded run are retained in the #lnk("../../BENCHMARKS.md")[benchmark reference]. Its correctness counterpart is the #lnk("../../ORACLE.md")[oracle reference].])
  ])

  #section(title: "Usage examples", lead: "Documented usage is runnable code that the gate executes.", body: [
    #points([Each documented topic is one #term("term-usage-example"), a runnable module in the separate consumer: constructing a message, acting on each delivery outcome, testing an email flow, mounting the development mailbox, verifying a native subject with recovery, and verifying over PostgreSQL. The Postmark adapter carries its own example against a scripted peer. #adr(9)], [Every example shows ordinary use, a typed refusal, and recovery where one exists. Examples need no credentials, live provider, or existing database. The PostgreSQL example runs against a #term("term-disposable-cluster").], [The README quotes marked regions of compiled, tested examples through the shared pinned Snips tool and links the rest. No standalone prose guide exists, and an API change updates its example in the same change.])
  ])

  #section(title: "Continuous integration", lead: "CI runs shared formatting and design checks alongside native and oracle tests. It runs benchmarks only on explicit dispatch.", body: [
    #points([Shared formatting and design-layer validators run directly in CI. Local scripts own application behavior. #adr(10)], [The application runner compiles and tests the package, every adapter, and the consumer including every usage example, then runs the native protocol and database suites. Every database suite receives a new #term("term-disposable-cluster") and uses no existing database or live provider.], [CI requires the native checks, shared repository formatting and design validation, and the pinned oracle comparisons. The benchmark workflow runs only when dispatched and imposes no machine-dependent threshold.], [The consumer resolves Hellhound and the Postmark adapter resolves HTTP Gun from the package registry. Each package's manifest locks its registry dependencies with their checksums. The consumer and the oracle fixture resolve sibling packages of this repository by local path, without a checksum. Checkouts keep no persisted credentials.], [Cold builds reach GitHub, Nix binary caches, and Hex to fetch the locked toolchain and dependencies, and the oracle suite fetches pinned Git revisions. Tests then communicate only with local peers.], [CI restores no shared compiled dependency cache. Lock files and oracle source checks remain authoritative.], [Failed jobs retain their logs and available machine-readable receipts. Native and oracle artifacts expire after fourteen days and benchmark observations after thirty. No credential, database data, or authentication answer belongs in an artifact.])
  ])

  #section(title: "Browser evidence", lead: "A real Chromium session exercises cookie navigation policy that HTTP-level tests cannot.", body: [
    #points([Chromium submits the issue form, opens a link from a separate localhost webmail origin into the loopback application, follows the clean confirmation redirect, submits the rendered CSRF form, and checks the authenticated session and its rotated cookie.], [A database assertion between preview and POST proves that navigation did not consume the challenge.], [The same session opens the mailbox inbox and a message detail page and proves that hostile scripts, forms, images, frames, and refresh markup neither execute nor request a sign-in URL. A missing browser fails the check.])
  ])
]
