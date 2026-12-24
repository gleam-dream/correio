#let terms = (
  (
    slug: "term-challenge",
    title: [Challenge],
    body: [A bounded opportunity to prove possession of a secret delivered to a particular address for one subject, scope, and purpose.],
  ),
  (
    slug: "term-consumption",
    title: [Consumption],
    body: [The atomic transition that grants one verification command the challenge's authentication evidence after checking its secret, attempt budget, and expiry.],
  ),
  (
    slug: "term-verification-evidence",
    title: [Verification evidence],
    body: [Opaque evidence of confirmed challenge consumption carrying the original application subject, destination, purpose, scope, and authentication time. It is not an OIDC identity or a permission grant.],
  ),
  (
    slug: "term-verification-identity",
    title: [Verification identity],
    body: [The stable identity of one confirmed consumption. An application uses it as the idempotency identity of its own session publication.],
  ),
  (
    slug: "term-browser-value",
    title: [Browser value],
    body: [The random value that an application keeps in the sign-in cookie of one browser. It lets the challenge service recognise an answer submitted again by that browser as the same question. It gives no evidence without that answer.],
  ),
  (
    slug: "term-retention",
    title: [Retention],
    body: [The interval after expiry during which a stored challenge still tells the right answer that it expired or was revoked. It gives no evidence.],
  ),
  (
    slug: "term-attempt-budget",
    title: [Attempt budget],
    body: [The bounded number of wrong answers a #term("term-challenge") accepts before it is exhausted. An answer submitted again with the same #term("term-browser-value") counts once.],
  ),
  (
    slug: "term-challenge-store",
    title: [Challenge store],
    body: [A typed port whose operations atomically serialize issue, verification, and revocation, including time sampling and attempt accounting. A generic compare-and-set does not satisfy it.],
  ),
)
