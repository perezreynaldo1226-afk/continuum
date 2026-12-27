# Contribution rules

- Work on your assigned branch only. Never push to main, force-push, merge a PR, publish a release, or change repository permissions.
- Begin from the agreed common commit and check qualification/baseline.json. Keep upstream commits, dependency pins, licenses and existing patch order intact unless a separately reviewed change is required.
- The repository is a patch qualification harness, not a complete upstream checkout. Materialize the exact public upstream sources in disposable directories; never modify upstream remotes or use moving release binaries.
- Complete the agreed work package in one coherent batch. Run basic checks during development; comprehensive peer review occurs after implementation. Do not claim tests or device results that did not run.
- Add scoped incremental patches after existing patches. Keep shared changes coordinated; report overlaps before touching them. Regenerate candidate digests with qualification/rebuild_candidate_manifest.py only after exact clean-source checks. A new digest is not approval.
- Do not weaken assertions, skip failures, remove safety gates, introduce signed artifacts, use credentials, create installable binaries, or run live-device operations. Stop and report an unresolved prerequisite rather than inventing evidence.
- Keep code and factual results minimal. Do not publish private design/research notes, personal information, credentials, or sensitive logs.
- Return a draft PR or branch commit, exact changed paths, tests actually run, test output, limitations and outstanding blockers. No self-approval. Integration and peer review occur separately.
