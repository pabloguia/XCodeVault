# ADR 0020: Dependency updates are proposed, not applied

- Status: accepted
- Date: 2026-12-13
- Related: issue #19 (Actions pinned by commit SHA), ADR-0010 and ADR-0016 (what CI is allowed to sign)

## Context

Checked against `origin/main` at `68e7b61` on 2026-12-13.

The repository had no `.github/dependabot.yml`. Vulnerability alerts were disabled, so were Dependabot security updates, and `app/dependabot` had never opened a pull request. Secret scanning and push protection were already on. Code scanning had no analysis; SonarQube is the scanner this repository runs, and it stays that.

The only Swift dependency, `swift-argument-parser`, was already at the newest tag (`1.8.2`, the floor in `Package.swift` is `1.5.0`, the pin is `Package.resolved`). The Actions were pinned by SHA, which is the control issue #19 asked for, and several of those SHAs were a major behind the tag current that day:

| Action | Pinned | Newest tag that day |
|---|---|---|
| `actions/checkout` | v6.1.0 | v7.0.1 |
| `actions/upload-artifact` | v6.0.0 | v7.0.2 |
| `actions/download-artifact` | v8.0.2 | v8.0.2 |
| `actions/setup-java` | v5.7.0 | v6.3.0 |
| `SonarSource/sonarqube-scan-action` | v6.0.0 | v8.5.1 |
| `actions/attest-build-provenance` | v4.2.2 | v4.2.2 |

A major of `checkout`, `upload-artifact`, `setup-java` or the Sonar action can change what a release job does. Applying them in the same change as a product fix is how a green CI stops meaning what it meant.

## Decision

- **Dependabot proposes. It does not merge.** `.github/dependabot.yml` asks weekly, on Monday, for `github-actions` (one grouped pull request) and for `swift`. Pull requests are labelled `ci`. The open-pull-request caps are 5 and 2.
- **SHA pins stay.** A Dependabot pull request replaces the SHA and the version comment together. Review that diff. Do not unpin to a floating tag to make the bump easier.
- **Vulnerability alerts are on**, enabled 2026-12-13. **Automated security fixes stay off**: an alert is a signal, and the pull request that answers it is opened by a person who has read it. A root daemon is in the release bundle (ADR-0016); an unreviewed bump of the action that checks out that bundle is the wrong default.
- **This decision does not bump anything.** The majors in the table above are the backlog the first Dependabot pull requests will carry. They are not applied here.

## Consequences

- A week with no new tags produces no pull request. A week with one produces a review, which is the cost.
- Alerts now exist for the dependency graph. They do not, by themselves, change `main`.
- Code scanning (CodeQL) is still not configured. Sonar remains the quality workflow. Adding a second scanner is a separate decision, because CI on this repository already runs for over an hour.
- Dependabot pull requests do not see repository secrets unless those secrets are also stored under Settings → Secrets → Dependabot. Sonar therefore skips `dependabot[bot]` actors (see `.github/workflows/sonar.yml`) so a red Sonar check is not mistaken for a bad pin. Review the Actions bump on a branch that has `SONAR_TOKEN`, or copy that secret into Dependabot's store.

## First majors reviewed (2026-12-13)

Dependabot opened PR #78 with the backlog from the table above. Review against the release notes, then applied on a non-Dependabot branch so Sonar could authenticate:

| Action | From → to | Why the major is acceptable here |
|---|---|---|
| `actions/checkout` | v6.1.0 → v7.0.1 | Refuses fork checkouts under `pull_request_target` / `workflow_run`. This repository does not use those triggers for untrusted code. |
| `actions/upload-artifact` | v6.0.0 → v7.0.2 | Adds optional `archive: false`; default stays zipped. Compatible with `download-artifact` v8.0.2 already pinned in `release.yml`. |
| `actions/setup-java` | v5.7.0 → v6.3.0 | Drops legacy Adopt distributions; we use Temurin. No workflow input change required. |
| `SonarSource/sonarqube-scan-action` | v6.0.0 → v8.5.1 | v8 defaults GPG verification on; GitHub-hosted runners have `gpg`/`dirmngr`. No `args` quoting change needed (we pass none). |

`actions/download-artifact` and `actions/attest-build-provenance` were already current that day and were not in the PR.

## Evidence

- GitHub API on 2026-12-13: `PUT /repos/pabloguia/XCodeVault/vulnerability-alerts` returned 204. Before that, `GET` returned 404, "Vulnerability alerts are disabled." `dependabot_security_updates` was `disabled`. No `.github/dependabot.yml` was in the tree.
- Tag list the same day, via the GitHub API, for the six actions above and for `apple/swift-argument-parser`.
- `Package.resolved` pin `1.8.2` (`6a52f3251125d74daf04fcbd5e6f08a75d074382`).
- PR #78 Sonar job 151238697037 failed with `Not authorized or organization not found` under `dependabot[bot]` after the scanner authenticated nothing; CI build+test on the same SHA was green on macos-15 and macos-26.
