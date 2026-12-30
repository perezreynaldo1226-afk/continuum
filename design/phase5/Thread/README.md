# ContinuumThread (shared design component, Phase 5 #65)

One SwiftUI file, `ContinuumThread.swift`, for the design labs only: values in, a view out. It reads, sends and changes
nothing. LibraryLab compiles it in (`build.sh` passes `../Thread/*.swift`). ActivityLab can compile the same file
alongside its own source.

The whole library is drawn as one line, with one segment for each signature, its width `apps / total`. Width never means time.

| Segment | Shape | Meaning |
| --- | --- | --- |
| `ready` | solid, 3 pt, tint | the signature is known to be valid: not proof that an app launches |
| `expired` | thin, 1.5 pt, orange, cut short at both ends | the signature is confirmed expired |
| `unknown` | dashed grey | couldn't be checked; it may still be valid |
| `unconfirmed: true` | a knot (open ring) on the segment | an earlier renewal has no confirmed outcome; says nothing about the signature |

- A segment narrower than 16 pt that isn't simply ready keeps its true width, and a small marker is drawn over it
  (scissors for expired, `?` for unknown, the knot for unconfirmed).
- Segments with 0 apps are left out. An empty library shows a faint dotted hairline and the words "No apps yet": it makes
  no claim of readiness.
- It's one accessibility element whose label is `ContinuumThread.summary(segments)`. Shape, not colour alone, carries
  the state. There's no animation.

```swift
ContinuumThread([
    ThreadSegment(id: "shared", name: "Shared signature", apps: 11, readiness: .ready),
    ThreadSegment(id: "own-terminal", name: "Terminal", apps: 1, readiness: .expired),
])
ContinuumThread.summary(segments)   // "11 apps signed · 1 app needs renewal"
```
