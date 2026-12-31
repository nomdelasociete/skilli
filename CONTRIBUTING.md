# Contributing to skil.li

Every contribution is welcome: a bug report, an idea, a skillie, a fix, a
feature. This page says how to make yours land.

## Start with an issue

Open an issue before you write code, and say what you want to change and
why. skil.li is opinionated: agreeing on the *what* first means your time
goes into a change that will be merged. A typo or an obvious one-line fix
can go straight to a pull request.

- **A bug:** what you did, what happened, what you expected, your macOS and
  skil.li version (Settings → About → Copy Diagnostics).
- **An idea:** the problem first, then the change you have in mind.

## The bar every change meets

1. **[The manifesto](docs/MANIFESTO.md).** Every feature answers to it: one
   key away, fast, your typing stays yours, undo rather than questions, quiet
   once taught, nothing leaves the Mac unless listed.
2. **[AGENTS.md](AGENTS.md).** The rules behind it: speed budgets, how keys
   and cards behave, the Settings layout, the words the app uses. It is
   written for coding agents and for people alike; read the parts your
   change touches.

## Making the change

1. Fork, then branch from `main`. One change per pull request.
2. Build with your own Apple team (from Xcode → Settings → Accounts):

   ```sh
   SKILLI_TEAM=<your team ID> ./script/build_and_run.sh run
   ```

   Requires macOS 26, Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).
3. Match the code around yours: Swift 6, the same naming, comments that say
   why. Logic that can be tested without the app goes in `SkilliCore`, with
   unit tests.
4. Test:
   - `./script/build_and_run.sh test`: the unit tests pass.
   - `SKILLI_LOCAL_UI=1 ./script/build_and_run.sh selftest <scope>`: the real
     app, driven end to end (the scopes are listed in
     `Sources/Skilli/Support/SelfTest.swift`). It takes over the keyboard and
     the screen and needs Accessibility for your build: run it on a Mac or a
     user account nobody is using at the time.
   - A change to the launcher or anything on a keystroke's path:
     `SKILLI_LOCAL_UI=1 ./script/build_and_run.sh benchmark`, and give the
     numbers in the pull request.
5. Keep the docs true in the same change: a feature in
   [docs/FEATURES.md](docs/FEATURES.md) (a test checks it), a rule or a
   behaviour in AGENTS.md.
6. Open the pull request: what it changes, why, the issue it closes, and how
   you tested it.

## Inspecting a layout locally

Build Debug, then invoke the executable directly from the build products
directory. Both flags are required. The inspector exits before normal app
startup, leaves a running copy alone and needs no permissions.

```sh
Skilli.app/Contents/MacOS/Skilli --demo --inspect --mode clipboard --query Camille \
  --appearance light --screenshot clipboard.png --output clipboard.json
Skilli.app/Contents/MacOS/Skilli --demo --inspect --mode settings --pane launcher
```

- `--mode` selects `launcher` (default), `clipboard`, `actions` (⌘K), `ask`,
  `settings` or `recorder`. `--appearance` accepts `dark` (default) or `light`.
- `--query` filters the launcher, clipboard or actions rows, or sets the Ask
  title. Settings and recorder reject it. No search providers, clipboard,
  models or recording devices are used. Settings accepts a pane
  identifier or sidebar title with `--pane` (default General). The sidebar
  and headers use the app's views. The form uses inert controls from
  `SettingsTable` because live panes read accounts, permissions and files.
- PNG and JSON paths are optional. Without `--output`, JSON goes to stdout.
  Findings leave the exit status at 0. Invalid arguments, rendering or write
  errors and builds without `SKILLI_SELFTEST` return 2 with a diagnostic on stderr.
- Every report includes `"fixture": true`. The recorder uses a real card with
  synthetic source states. Clipboard dates use a fixed day in UTC and
  `en_US_POSIX` formatting.
- JSON includes `mode`, `query`, `appearance`, `windowSize` as `[width,height]`,
  `nodeCount`, `tree`, `findings`, and, when supplied, `pane` and `screenshotPath`.
  Each node has `className`, `role`, `frame`, `bounds`, `isHidden`, `isTruncated`
  and ordered `children`. Optional fields are `identifier`, `accessibilityLabel`,
  `title`, `text` and the occupied span of a label, `textFrame`. Rectangles use
  `[[x,y],[width,height]]` in points. Frames share the window's bottom-left
  origin. Bounds are local.
- Each finding has a JSON Pointer `path`, `message`, `frame`, `severity` and
  `kind`. Warnings cover `outOfBounds`, `siblingOverlap` (intersection frame),
  `missingAccessibilityLabel` and `zeroSize` (a control, editable field or
  label with no width or height). Containment and overlap checks allow
  2 points of slack. Overlap compares controls, text and images that share
  a direct parent. It skips containers and decorations, so content in
  separate containers can overlap undetected. `truncatedText` is
  informational because ellipses can be intentional.
  For example, `jq '.findings[] | select(.severity == "warning")' clipboard.json`
  lists just the warnings.

The tree covers AppKit views. SwiftUI can draw several elements inside one
view. Offscreen PNGs approximate Liquid Glass and vibrancy. Use end-to-end
checks for the live panes, exact materials and interaction.

## A few rules

- **Privacy.** No telemetry. Anything new that sends data to a provider is
  listed in Settings → Privacy, with its switch.
- **Test data is invented.** Made-up people at made-up companies,
  `example.com` addresses, fake keys. Never a real name, address or secret.
- **Words in the app.** The interface says *SI* (it reveals *AI* under the
  pointer) and *Hyper Key* (✦). A success the user sees is not announced.

## Sharing a skillie

A skillie is a script that becomes a command in skil.li. Add yours to
[`skillies/`](skillies/README.md) in a pull request; it then appears in the
website's catalog.

## License

skil.li is under the [GNU GPL v3.0](LICENSE). By contributing, you agree
that your contribution is licensed under it too.

Everyone taking part follows the [code of conduct](CODE_OF_CONDUCT.md).
Security issues: [SECURITY.md](SECURITY.md), never a public issue.
