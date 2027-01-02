# Consolidated Mac qualification candidate (development only)

Base #121 c7c5e8518d668ef22e9dba965790086752d9ae2c; already includes #107,
#112, #116, #117, #118 and #120 in its Mac branch ancestry.

## Integrated source

- All 16 #110 0d96bb563a372e9b8ddf91821214d2a385a04684 changed paths copied
  unchanged. Local fixture protocol, pinned session adapter, journal/evidence
  and fixture tests are now in the same SwiftPM tree. Native Rust experiment
  is not linked; its exact dependency pin is unchanged and Cargo/target/peer
  verification and physical transport remain unqualified.
- Compatible account/connection/renewal capabilities and Core enum, library
  repository URL fetch/refresh, and GitHub release discovery/update view
  model from #119 caade4b728b40d9e3e5e4a5d4419040e81c21375. Mac strict
  bootstrap account checks, existing expectedSource catalog check and
  fixture workflow retained. Added LibraryUI recording method requires
  expectedSource; stale-source assertion added to the peer fixture test.
- Deliberately retained Mac's repository list instead of unsolicited remote
  icon fetch. No unrelated orphan/staged cleanup or destructive reset ported;
  reset retains handed-off bytes, and overlapping check/download is refused.
  GitHub discovery refuses malformed path segments, duplicate asset names and
  ambiguous implicit IPA selection. Uses existing signature/digest trust;
  no production publisher key/feed configured in Mac UI.
- Did not port #119's executePreparedUpdate or lifecycle target: the generic
  handoff needs a reviewed source-digest check, exact per-path profile
  binding and catalog compare-and-write; same-profile update is distinct from
  later-expiry renewal. The existing qualified Sentinel Mac path remains.
- This is a consolidated **Mac** source candidate, not a combined iOS release.
  #119 simulator build does not include #114 Account tab and latest #99
  hosted changes; obtain a reviewed new exact iOS commit from Claude/Gemini
  before packaging. Never silently use a moving branch or an old phone pin.

- Reused #99's test-only cleanup for the disposable Data contract test folder;
  no product backup or data deletion changed.

## One offline run on the Mac

From a clean checkout of this exact draft revision (not main):

    bash next/qualify-mac.sh "$(git rev-parse HEAD)" "$HOME/continuum-mac-qualification-<unique>"

Supply a new report folder name. Script archives exact committed next source
to temporary scratch, clears inherited CONTINUUM opt-ins, builds two unsigned
Sentinel fixtures, runs full Swift tests and normal Mac build, then compiles
all five Mac trial flags together without launch. Logs, exact revision and
toolchain remain in a private new report directory; private scratch is removed.
Any failed command stops the run; no command-result file in that case. Inspect
skips (real profile, identity and physical device tests are not requested).
No live credentials, pairing, account operations, signing or installation.

Existing build-mac-bundle.sh standard mode remains default. Added explicit
separate --account-signing-trial, --first-install-trial and
--sentinel-handoff-trial source build modes, all recorded in source-revisions.
Do not run trial packaging or launch until offline qualification, exact
integrated phone source, owner consent and relevant peer reviews. No
automatic slot proof, no approved production trust root, no safe hosted
certificate transfer, and no physical local installer proof yet. The
first-install screen requires independent owner slot verification.

## Results and coordination

No Swift/Xcode in the development environment. Only source comparison,
whitespace checks and bash syntax checks are possible here. No real device,
account, signed artifact, live transport or release actions. Send only
sanitized test counts and relevant error categories back to #108. A Mac tool
exit or receipt from fixture does not qualify physical use.
