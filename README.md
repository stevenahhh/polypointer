# Polypointer

Polypointer is a macOS menu-bar app that lets AI agents work in windows of your Mac while you keep working.
Each agent gets its own cursor and its own window, and the app tries not to take your keyboard focus or disturb what you type.
You can stop every agent at any time, with one shortcut or one menu item.

## State

Polypointer is in development. Nothing is released and there are no versions to download.

- **Tests.** The unit tests use fake clocks, fake windows and fake input signals. They run with `swift test`.
- **Measured on a real screen.** On one Mac with macOS build 26C62 (macOS 27.3), against our own test application only; no real application was opened. The accessibility driver pressed a button in a window behind another application right in 550 of 550 rounds, entered text into a field of such a window right in 550 of 550, refused a button that was replaced after it was seen in 50 of 50, and refused to press in the application you are using in 50 of 50. In every round, nothing in front, in focus or under the pointer changed. Not tried: real applications, Korean text, emoji, line breaks, and a person typing meanwhile. The numbers, the earlier build that failed, and the routes that were measured and then removed are in [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md).
- **Acting in the app you use.** The recipe that was tried brought the window behind in front of yours in 5 of 5 trials, so it is off.
- **Not measured.** Key hold and the private variants. A feature that is not measured on your macOS build is off.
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

- macOS 15 or later (`Package.swift` declares `.macOS(.v15)`).
- Swift tools 6.0 with the Swift 6 language mode, and Xcode Command Line Tools. `Package.swift` names their testing plugin path, so `swift test` expects them at `/Library/Developer/CommandLineTools`.
- Built and tested here with Swift 6.4.2 on macOS 27.3.

## Build and test

From a clean clone:

```sh
git clone https://github.com/stevenahhh/polypointer.git
cd polypointer
swift build
swift test
```

`swift test --filter SeatEngineTests` runs one test target.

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
- Clicks by events into apps you are not using, and a browser, are not in this version. Dragging, double clicks, right clicks and long presses are not possible in the background.
- A picture of a window can be off, and one can arrive just after its window closed.
- A window of another Space, such as one in a full-screen app, can be read and used after Polypointer has seen it on screen once. A window that was not on screen since Polypointer started answers `window_on_other_space` until you show it once, and all of this is tested with fakes only.
- Polypointer is not a sandbox. It runs as you.

[SECURITY.md](SECURITY.md) has the full list, and how to report a problem.

## Screen test harness

An earlier version of the screen test harness once ended every program of the person at the Mac. It is repaired since the merge of the guarded signals, and nobody should run the harness of an earlier version.
The harness moves windows of its own test apps and posts input, so read `scripts/gui-run` before you run it. The commands under Build and test do not use it.

## License

The source is public to read. No reuse rights are granted, and there is no license file.
Third-party licenses are kept in [`notices/`](notices/README.md) and listed in [PROVENANCE.md](PROVENANCE.md).
