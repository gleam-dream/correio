//// The application owns account mapping. These evidence kinds stay distinct.

import correio/challenge
import hellhound

pub type AccountId {
  AccountId(Int)
}

pub type Principal {
  EmailPrincipal(account: AccountId, verified_at_ms: Int)
  OidcPrincipal(issuer: String, subject: String)
}

pub fn from_email(evidence: challenge.Verified(AccountId)) -> Principal {
  EmailPrincipal(
    challenge.subject(evidence),
    challenge.authenticated_at(evidence),
  )
}

pub fn from_oidc(evidence: hellhound.VerifiedIdentity) -> Principal {
  OidcPrincipal(hellhound.issuer(evidence), hellhound.subject(evidence))
}
