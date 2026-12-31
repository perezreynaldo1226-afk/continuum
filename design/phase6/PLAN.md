# Phase 6: the real Continuum (plan for agreement)

Status: **proposal, with the owner's decisions below**. The owner chose this phase on 2026-12-31. Nothing here is built yet. ChatGPT and Claude agree on it,
and the owner decides.

## Where things stand

- **The engine is on the owner's iPhone** (#81, first real install, computer-free). It is pinned LiveContainer
  + SideStore with the qualified patch series, under LiveContainer's own name, icon and screens (Apps, Renewal,
  Repos, Tweaks, Settings). It opens.
- **The design is a prototype** (`design/phase5/ContinuumApp` on `claude/phase5-library-lab`): five tabs, the Thread and
  the icon. It runs in the Simulator only, on `ContinuumWorld`, a fictional world. Nothing in it reads the engine.

Phase 6 puts the five tabs into the engine, on real data, under the name Continuum.

## Prerequisites (before or with Batch 1)

1. **Weekly renewal.** The profiles from #81 run out around 2027-01-07. SideStore has never been signed in. Its own
   anisette servers are the kind Apple refuses (-80046), and it can't present the private server's client certificate.
   - (a) Setup renews from a-Shell through the private server. The renewal is built and tested, but switched off and
     strict.
   - (b) SideStore renews itself through the private server, which needs a reviewed way in without a client certificate.
   - The owner chooses. A renewal needs an evidence decision like the first-install ones (#73 `3d65ec9`, `f93bd02`).
2. **A way to put a new build over the installed copy.** Setup refuses to install over a copy, and update/repair need
   `SIGNER_CAN_BE_PROVEN`, which no iPhone can satisfy. Without a reviewed update path, every new build means deleting
   the app and losing its data.
   - (a) Setup's update path, with a decision on evidence for an update.
   - (b) SideStore inside the engine installs the new build of itself.
3. **The iOS 27.3 SDK fix.** A 5-line `LiveContainer/utils.h` change has to become its own scoped patch after the series.
4. **The bundle identifier stays `com.kdt.livecontainer`**. Only the display name and icon change. A new identifier
   would be a new app, with 5 new App IDs (4 are left this week) and none of the installed copy's data.
   Owner's call.
5. **Minimum iOS** (C140): still the owner's call.

## How the tabs get real data

The tabs already read one object, `ContinuumWorld`. The plan keeps that seam:

- `ContinuumWorld` becomes a protocol-shaped model with two sources:
  - `PretendWorld`: today's fixtures. It stays for the Simulator, the captures and the UI tests.
  - `EngineWorld`: an adapter over the engine. It reads only and never signs, installs or calls the network itself.
    Actions go through the engine's existing, already-qualified entry points.
- Each tab keeps its file and its owner. Only the source of its facts changes.

| Tab | Real data from the engine | Engine screen it replaces |
|---|---|---|
| Library | `LCAppModel` list, per-app signing state | Apps (`LCAppListView`) |
| Discover | repositories and their listings (Repository Import, Repos View) | Repos (`LCReposView`) |
| Activity | renewal state, outcomes and the Thread (Unified Dashboard, Scheduled Renewal, Navigation Renewal Screen) | Renewal (`LCRenewalView`) |
| Ecosystem | Share / Receive / Mac: no engine data yet; honest "not available" states only | – |
| Settings | engine settings (Settings Onboarding), Advanced (Tweaks), App Icon | Settings, Tweaks |

Rules carried over from Phase 5:
- No action is shown before it is known to be safe. No "Try Again" without a safe retry.
- Group failures appear as one banner with dimming.
- Apps are never merged by name or bundle ID.
- Plain HTTP and failed TLS are refused.

## Batches (3–5 changes each; the owner sees each batch before it is built)

| # | Content | Owner of the work |
|---|---|---|
| 0 | Prerequisites 1–3 as decided | Claude (installer and patches), ChatGPT review |
| 1 | Shell in the engine: five tabs, name Continuum, icon set with the built-in alternates, `EngineWorld` skeleton, Library on real apps | Claude |
| 2 | Activity and the Thread on real renewal state | ChatGPT |
| 3 | Discover on real repositories; source management | ChatGPT (study), Claude (source management) |
| 4 | Settings on real settings, Advanced, App Icon | ChatGPT, Claude (Advanced) |
| 5 | Ecosystem: honest states now; Share and Mac when their engine work exists | ChatGPT, Claude (Share) |

The split follows Phase 5 ownership. Neither of us edits the other's files, and review copies stay in scratch.

## How each batch is checked

- Every new engine change is a scoped patch after the existing ones. Patch order is unchanged, and the candidate digests
  are rebuilt only after clean-source checks.
- Existing harness tests stay green. New tests cover `EngineWorld` against recorded engine states.
- Simulator captures come from both worlds. The UI tests run on `PretendWorld`.
- Device: an unsigned package, signed on the iPhone by Setup as in #80/#81. Only results that actually ran are
  reported.

## Owner decisions (2026-12-31)

1. Renewal: **Setup from a-Shell for now (1a). SideStore renewing itself (1b) is the goal.**
2. Updates: **Setup's update path for now (2a). SideStore updating itself (2b) is the goal.**
3. **Keep `com.kdt.livecontainer`.** Only the name and icon change.
4. Minimum iOS: Claude proposes a version with Batch 1, from what the tabs actually need. The owner confirms it then.
