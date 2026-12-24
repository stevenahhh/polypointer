# Security policy

## Reporting a problem

Use GitHub private vulnerability reporting: open the **Security** tab of this repository and choose **Report a vulnerability**. Please do not open a public issue for a security problem, and do not send reports anywhere else. Include the macOS version, the build you ran, and the steps that reproduce it.

Polypointer has no released versions yet, so only the current source is looked at. No response time is promised.

## What Polypointer protects, and what it does not

Polypointer is built to let an AI agent drive one window while the person at the Mac keeps their own keyboard focus. These are the limits you should know before you rely on it.

Everything below says what the code is built to do and what its tests showed. Those tests use fake clocks, fake windows and fake input signals. The measurements on a real screen with real input events have not been run yet, so no sentence here claims a protection that was measured on a real screen.

- **A program of the same user may be able to approve itself.** When a program asks to connect, Polypointer shows a prompt, and the person answers it with a click. The prompt is built to refuse keys, accessibility presses and synthetic clicks that do not hide their origin; this was not tested with real events on a real screen yet. A program running as the same user that forges the origin of a click may be able to approve its own request. The project has not shown that approval prompts accept only hardware input, so it does not claim that. Software that moves the pointer onto the Allow button under a real click is not covered either.
- **An approval covers everything the approved program starts.** Allowing a program allows what it launches. If you allow a shell or a script runtime, that includes every script it runs. The answer lasts until Polypointer quits. Apple-signed and developer-signed programs stay approved across their own updates until then; an unsigned build asks again for every new build.
- **The check of who is asking can be bypassed by an exec.** Polypointer identifies the program that started its connection helper. A program can start the helper from a child process and then replace that child with an approved program in the same process; the check then sees the approved program. No way to detect this was found.
- **Waits are forgotten when the app restarts.** Waits after a denial or an unanswered prompt, held connection requests, and earlier answers are kept in memory only. Quitting or crashing Polypointer forgets them, and the connection helper starts the app again. A program that can make Polypointer quit can therefore connect again and get a fresh prompt, without a limit. Nobody has tested such a loop. The waits give no protection against a program that does this.
- **Some honest input is refused too.** The prompt is built to refuse clicks from assistive or remapping software, keys and VoiceOver presses, so a person who depends on those cannot approve a program.

Polypointer is not a sandbox. It runs as you, with the permissions you grant it.
