# Polypointer

Polypointer is a macOS menu-bar app that lets AI agents work in windows of your Mac while you keep working.
Each agent gets its own cursor and its own window, and the app tries not to take your keyboard focus or disturb what you type.
You can stop every agent at any time, with one shortcut or one menu item.

## State

Polypointer is in development. Nothing is released and there are no versions to download.

- **Tests.** The unit tests use fake clocks, fake windows and fake input signals. They run with `swift test`.
- **Measured on a real screen.** Fourteen gate files in [`Gates/`](Gates/README.md), all on one Mac with macOS build 26C62 (macOS 27.3). Three hold 1,352 trials in total:
  - `browser-background`: `go` (367 of 367 trials). The app does not use it yet: it has no browser feature in this version.
  - `other-app-first-mouse-click`: `go` (800 of 800 trials). The app keeps it off in this version, see [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md).
  - `same-app-focus`: `no-go`. The recipe that was tried for acting in the app you are using brought the window behind in front of yours in 5 of 5 trials.
- **The accessibility driver, on our own test application only.** Six gate files, `ax-live-*-run-21`, from one run on the same Mac and build. No real application was opened. In every round, nothing in front, in focus or under the pointer changed. A press of a button in a window behind another application was right in 550 of 550 rounds, and so was entering text into a field of such a window. A button that was replaced after it was seen was refused as stale in 50 of 50 rounds, and the refusal to press in the application you are using was right in 50 of 50. Each case has 50 rounds or more, so each shows a pass rate in [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md). An earlier build, in run 20, entered text right in 49 of 50 rounds and refused right in 19 of 20, because round 3 stopped at one check of the driver. That check was repaired before run 21. The five gate files of run 20 stay in `Gates/` as what the earlier build did. Not tried: real applications, Korean text, emoji, line breaks, and a person typing meanwhile.
- **The event driver, on our own test application only, and off in the app.** Run 22 (25 December 2026, build fb32dca7f3222775) made 240 clicks into a window behind another application. All 240 were delivered, 216 were counted, 24 were set aside by a rule fixed before the run, and none failed or was lost. In the application you are using, 200 of 200 clicks were not offered and no event arrived. `check-gates` has no rule for these logs, so there is no gate file and no table row: the numbers are in [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md) as a sentence. No real application was tried, and what happens to a click if the app dies in the middle was never shown.
- **Not measured.** The other gates have no gate file: key hold, second mouse, and the private variants. A feature that is not measured on your macOS build is off.
- **Everything else** in this repository is built and tested with fakes only. [SECURITY.md](SECURITY.md) says which sentences rest on a real-screen measurement.

## What an agent sees

An agent gets the app, the title, the bundle identifier, the process number and the window number of every window that is not protected, and it picks the window it works in itself.
It also learns whether you are using that window, whether another agent holds it, and that the Mac slept, was locked or changed its user.
Every picture and text of its window goes to the program the agent belongs to, and from there wherever that program sends it. Polypointer cannot see or limit that, and it saves none of it.
Protected are System Settings, the windows in which macOS asks for a password, Polypointer itself and the password managers in `Sources/SeatEngine/Resources/lease-deny-list.json`.
Polypointer asks you before a program may connect, and it can ask before an action.
While agents are stopped, they get none of this. See How you stop agents.

## How you stop agents

- Press **Control + Option + Command + Esc**, or
- open the Polypointer icon in the menu bar and choose **Stop All Agents**.

No agent acts or reads after that until you choose **Resume Agents…**. `windows_list`, `window_lease`, `observe` and `wait_for` then answer only `stopped`, with no title, no text and no picture, and a read that was running ends and gives nothing. An agent that disconnects still gives up its window.
Sleep, a locked screen and a change of user stop agents in the same way.
If another app already uses the shortcut, the menu shows the one Polypointer uses instead.
The shortcut was heard in the open menu of our test program on a screen (6 of 6) but was not tried in the installed app, and a click on **Stop All Agents** after the menu has been open for a while was not shown to work.

## Requirements

- macOS 15 or later (`Package.swift` declares `.macOS(.v15)`). Gated features run only on macOS builds that were measured; today that is 26C62.
- Swift tools 6.0 with the Swift 6 language mode, and Xcode Command Line Tools. `Package.swift` names their testing plugin path, so `swift test` expects them at `/Library/Developer/CommandLineTools`.
- Built and tested here with Swift 6.4.2 on macOS 27.3.

## Build and test

From a clean clone:

```sh
git clone https://github.com/stevenahhh/polypointer.git
cd polypointer
swift build
swift test
scripts/check-gates
```

`scripts/check-gates` recomputes every gate file from its logs and prints no screen. `swift test --filter SeatEngineTests` runs one test target.

To build and install the apps, run `scripts/build-app`. It needs:

- a valid code-signing identity in your keychain. By default the single "Apple Development" identity is used. Set `POLY_SIGN_IDENTITY` to a name or a SHA-1 to choose another;
- the Command Line Tools.

It builds a release, signs the apps with the hardened runtime, and installs `Polypointer.app` into `~/Applications`, and the two test apps `ProbeDriver.app` and `ProbeTarget.app` into `~/Applications/PolypointerProbes`. Set `POLY_INSTALL_ROOT` to install somewhere else.
Open Polypointer once, and allow Accessibility and Screen Recording in its Permissions page. Agents get no window titles and no pictures without Screen Recording.

## Connect an agent

Choose **How to Connect an Agent…** in the menu. It shows one command, the helper `Polypointer.app/Contents/Helpers/SeatRelay`. Add that command as an MCP server in the settings of your agent app.
When the agent app connects, Polypointer asks you whether to allow it. Answer with a mouse or trackpad click; keys do not answer. The answer lasts until Polypointer quits, or until you take it back under **Apps That Asked to Connect**.
Agents use these tools: `windows_list`, `window_lease`, `observe`, `click`, `type_text`, `press_key`, `scroll`, `drag` and `wait_for`. `press_key` is listed, but nothing in this version can press a key, see Limits. Only one agent can hold a window at a time.

## Limits

- Another program of the same user may be able to approve its own connection by forging the origin of a click.
- An approval covers everything the approved program starts, and the check of who is asking can be bypassed by an exec.
- Waits after a denied or unanswered prompt are forgotten when Polypointer restarts.
- No key can be pressed in this version. `press_key`, and a click at a point, answer `no_backend` and do nothing.
- Clicks into apps you are not using are off in this version, and so is the browser. Dragging, double clicks, right clicks and long presses are not possible in the background.
- A picture of a window can be off, and one can arrive just after its window closed.
- A window of another Space, such as one in a full-screen app, can be read and used after Polypointer has seen it on screen once. A window that was not on screen since Polypointer started answers `window_on_other_space` until you show it once, and all of this is tested with fakes only.
- Polypointer is not a sandbox. It runs as you.

[SECURITY.md](SECURITY.md) has the full list, and how to report a problem.

## Screen test harness

An earlier version of the screen test harness once ended every program of the person at the Mac. It is repaired since the merge of the guarded signals, and nobody should run the harness of an earlier version.
The harness moves windows of its own test apps and posts input, so read `scripts/gui-run` before you run it.
The commands under Build and test do not use the harness.

## License

The source is public to read. No reuse rights are granted, and there is no license file.
Third-party licenses are kept in [`notices/`](notices/README.md) and listed in [PROVENANCE.md](PROVENANCE.md).
