# Advanced lab (Claude's part of Settings, Phase 5, #65)

Simulator-only design study with fictional data. It reads no device, account, certificate, log or file, writes and
sends nothing, and has no network code. Build: `sh build.sh OUT`. Capture: `sh capture.sh UDID OUT NAME light large -- -screen report`.

- **Advanced**: three doors (Technical Details, Diagnostic Report, Safety Checks) and a Detailed Log switch that stays
  on the iPhone and clears after 7 days. Nothing here weakens a check.
- **Technical Details**: signing, pairing and versions as facts, never identifiers.
- **Diagnostic Report**: what's always included, what never is (no switch for those), two choices that are off by
  default (app names, source addresses; otherwise numbered), the exact text, and Share Report… (simulated).
- **Safety Checks**: the eight checks, explained, all always on.

Captures in `captures/`.
