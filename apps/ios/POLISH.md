# Design polish log (evan/customizations)

What the four design skills changed in the iOS app, and what was deliberately left
alone. Everything stays inside Quiet Ink (GOAL.md): no new colors beyond two
text-weight status tones, no materials, no decorative motion.

Nothing here has been compiled locally (written on Linux, no Xcode). The Swift was
syntax-checked with tree-sitter and reviewed by a second agent for API and type
errors; the `iOS validation` workflow now also runs on pushes to `evan/**`, and
that simulator build is the real check.

## Hallmark (Nutlope/hallmark)

Changed
- Status text contrast (gate 40). `Obs.good` and `Obs.bad` measure 2.7:1 and
  3.1:1 as text on light paper. New `Obs.goodText` (#117f57, 4.8:1) and
  `Obs.badText` (#b74f26, 4.8:1) keep the hue for text only; marks, sparklines
  and dark mode keep the investing-post values. Used for deltas, the sleep score,
  sleep debt, efficiency, the illness status, warnings and the battery figure.
- Disclosure chevrons moved from `Obs.trace` (the rule color, 1.2:1) to
  `Obs.muted` (5.2:1). They are the only cue that a row opens something.
- Arrow removed from the primary button ("Connect and sync"), and its height
  matches Pause (52pt) so the swap doesn't change the layout.
- Error and empty states name the next step (home error, empty vital trend).
- Finding values in the sleep report read in ink; the stage hue stays on the icon.

Not applied, and why
- Gate 67, no tracked capitals on labels: the tracked mono tags are the Quiet Ink
  voice. `ObsTag` now uses `.textCase(.uppercase)` so VoiceOver reads natural case.
- 11pt floor: the 9pt mono captions and chart axes stay. Raising them is a
  density decision for you, not a fix.
- One radius / one hairline recipe: the app mixes 10, 14 and 16pt radii and three
  hairline weights. Unifying them touches many upstream lines for little visible
  gain and would conflict with upstream on every rebase.
- Glow under chart lines, middle-dot joins, filled vs outline symbols: taste
  within the existing design, left as upstream drew them.
- Web-only rules (tokens at :root, hero/fold, sloplint, CSS states) don't apply.

## unslop (cursor/plugins pstack)

Changed
- Sync and pairing status lines in one voice: sentence case, full stops instead
  of em dashes, and a next step after a failure. Raw errors stay in the log.
- One term per concept: "vs baseline" (was "vs base"), "past 14 days" (was a mix
  of "two weeks" and "14 days"), "°C", "analyzed", sentence-case trend titles.
- "Getting to know you" (personified) became "Not enough nights yet", or "No
  result for last night" when that's the cause.

Not applied
- Straight quotes (U19): curly apostrophes are correct in UI strings.
- En dashes in ranges ("22:41–06:58"): data typography, not punctuation.
- Sentence case on mono labels: the house lowercase stays.

## jakubkrehel/skills

Changed
- Profile button has an accessible name; header and sync-light hit areas reach
  44pt through `contentShape`, so the header row keeps its height.
- Bedtime editor buttons, "show sources" and the illness disclosure reach 44pt.
- Profile form fields have visible labels (`LabeledContent`). A prefilled field
  never shows its placeholder, so age, height, weight and ring size were unlabeled.
- Removing Open Oura samples from Health asks first (destructive role).
- VoiceOver: vital cells read value, change and time; the bedtime control reads
  its times; the hourly chart is adjustable hour by hour; the day report's segment
  picker has a name; the sync outcome is announced after a sync started here.
- Steps are digit-grouped on the home card.

Not applied
- Dynamic Type. Every `Obs` font is a fixed size, so GOAL.md's "respects Dynamic
  Type" isn't true today. Fixing it means scaling the fonts centrally and checking
  every chart gutter at accessibility sizes; that needs a simulator, so it's left
  as the main open item.
- Day-report header buttons stay 34pt: at 375pt wide there isn't room for 44pt
  next to the segmented picker without a layout change.
- Dark-mode `muted` is APCA Lc 51 (WCAG 7.4:1): passes WCAG, watch item only.

## Emil Kowalski skills

Changed
- Motion tokens in Theme.swift: `.obsUI` and `.obsValue` (critically damped
  springs, no bounce, so a quick second tap reverses smoothly) and `.obsProgress`
  (linear). `Obs.motion(_:_:)` returns nil under Reduce Motion.
- The end of a sync eases instead of jumping (the key field, button and footnotes
  swap together).
- Progress moves linearly instead of easing out per update (surge-and-stall).
- Ring feature switches hold the position you chose while the ring confirms,
  with the spinner in a fixed slot beside them, and ease back on failure. Before,
  the switch snapped back, then turned into a spinner.
- Vital values and sleep debt roll in place when a sync changes them
  (`numericText`); Reduce Motion crossfades instead.
- Illness details: one chevron that turns instead of two glyphs swapping.
- Expanding sources and the bedtime editor ease open; the day report's refresh
  note fades out after a successful refresh instead of staying forever.
- The hourly heart-rate readout reserves two lines, so the chart doesn't drop
  when you touch it.
- Haptics, only for things you started: success after a sync from the ring
  screen and after copying JSON, error when a feature switch fails, selection
  ticks while scrubbing the hourly chart.

Not applied
- Entrance animations and staggers on home sections: seen many times a day, and
  this is a data screen.
- Chart redraws, count-ups on launch, rolling digits on the sync percentage or
  while scrubbing: data the user reads doesn't move for style.
- Bounce anywhere, custom sheets, shared-element transitions into the day
  report: nothing here carries momentum, and the platform's presentations suffice.
- A custom press style on cards: `.plain` already dims on press, and a custom
  `ButtonStyle` risked tinting labels with the accent color.

## Sync with upstream (December 18th, 2026)

- `main` fast-forwarded to Th0rgal/open_health (50 commits, no conflicts).
- `evan/customizations-synced` is your 20 commits rebased onto it, not merged,
  matching the daily workflow's linear history. `evan/customizations` is untouched.
- Conflicts resolved: project-ci.yml, project.yml and TESTFLIGHT.md keep
  upstream's 0.1.3 (43) with your CI build number and bundle id.
- Upstream removed `vendor/oura-store` for open_oura's `oura-store`. Your
  `BatchCommitter` moved into a new `crates/oura-pipeline` crate; your
  `prepare_cached` event insert and the `conn_for_tests` helper were dropped with
  the vendored copy.
- Your local fast time-sync helpers were removed: upstream's client now stops on
  the 0x13 reply itself, and the old counter they used is gone.
- Rust: `cargo test --workspace --locked` passes; UniFFI bindings regenerate
  byte-identical.

## Upstream sync workflow

- Root cause: since Tuesday, December 8th the daily rebase conflicted on upstream's
  0.1.3 (43) version bump in project-ci.yml and TESTFLIGHT.md, so every run failed.
  It also never updated `main`, which is why `main` was 50 behind.
- The workflow now fast-forwards `main` first (warning only if it can't).
- Every polish edit to an upstream-owned line is one more place the daily rebase
  can conflict. The broad accessibility and copy fixes would be cheaper to carry
  as an upstream PR.
