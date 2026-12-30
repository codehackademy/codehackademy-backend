# Code Hackademy V2 backlog

Status as of 30 December 2026. Tracking only. No item here is part of the V1 release.

## Agreed work

| Area | V1 behavior | V2 acceptance check |
|---|---|---|
| Student and test isolation | Shared Docker container and shared test process where applicable | Separate trusted grading from student execution. Student code cannot read private tests or the reference answer, or control the trusted result stream. Exercise Node, Python and browser assignments, forged output, timeouts, resource limits and cleanup. |
| GitHub authentication | Permanent scoped PATs and existing Actions OIDC checks | Replace PATs with GitHub App installation tokens. Check least privilege, expiry, revocation and repository ownership. Preserve run binding, signature checks and replay protection. |

## Specification roadmap

- Evaluate Saturday Challenge AI detection only. Include flags, moderation, appeals, notifications, configurable thresholds, penalty cap and resolution before leaderboard release. Keep normal assignments outside the penalty path.
- Evaluate stronger sandboxing, load testing and the deferred Turborepo decision when resources allow.
- Optional AI-assisted feedback requires a separate design and privacy review.

## Open choices

Private student repository support remains outside V1. Decide its scope separately from the GitHub App migration. No production credentials, private test code or personal data belong in this tracker.
