# Security policy

## Reporting a problem

Use GitHub private vulnerability reporting: open the **Security** tab of this repository and choose **Report a vulnerability**. Please do not open a public issue for a security problem, and do not send reports anywhere else. Include the macOS version, the build you ran, and the steps that reproduce it.

Polypointer has no released versions yet, so only the current source is looked at. No response time is promised.

## What Polypointer protects, and what it does not

Polypointer is built to let an AI agent drive one window while the person at the Mac keeps their own keyboard focus. These are the limits you should know before you rely on it.

Everything below says what the code is built to do and what its tests showed. Those tests use fake clocks, fake windows and fake input signals. Only a few measurements on a real screen have been run so far. A sentence that rests on one says so and names the macOS version; no other sentence claims a protection that was measured on a real screen.

- **A program of the same user may be able to approve itself.** When a program asks to connect, Polypointer shows a prompt, and the person answers it with a click. The prompt is built to refuse keys, accessibility presses and synthetic clicks that do not hide their origin. In our tests on macOS 27.3 (26C62), the test program showed the prompt itself and posted clicks at the HID and session event taps. They arrived with its own process number although it had set another one, and the prompt refused them. Clicks from another program and other ways of posting were not measured. A program running as the same user that forges the origin of a click may be able to approve its own request. The project has not shown that approval prompts accept only hardware input, so it does not claim that. Software that moves the pointer onto the Allow button under a real click is not covered either.
- **An approval covers everything the approved program starts.** Allowing a program allows what it launches. If you allow a shell or a script runtime, that includes every script it runs. The answer lasts until Polypointer quits. Apple-signed and developer-signed programs stay approved across their own updates until then; an unsigned build asks again for every new build.
- **The check of who is asking can be bypassed by an exec.** Polypointer identifies the program that started its connection helper. A program can start the helper from a child process and then replace that child with an approved program in the same process; the check then sees the approved program. No way to detect this was found.
- **Waits are forgotten when the app restarts.** Waits after a denial or an unanswered prompt, held connection requests, and earlier answers are kept in memory only. Quitting or crashing Polypointer forgets them, and the connection helper starts the app again. A program that can make Polypointer quit can therefore connect again and get a fresh prompt, without a limit. Nobody has tested such a loop. The waits give no protection against a program that does this.
- **Some honest input is refused too.** The prompt is built to refuse clicks from assistive or remapping software, keys and VoiceOver presses, so a person who depends on those cannot approve a program.
- **A picture of a window can be off.** Polypointer compares the size of a window before and after it takes a picture. A window that changes its size and back in between can give a picture whose points are off, and nothing notices it. Agents are told to take the targets of their actions from the elements of the window and not from the picture, but nothing forces them to.

Polypointer is not a sandbox. It runs as you, with the permissions you grant it.

## Checking the history before it is published

`scripts/audit-public` scans every blob, commit message, commit and tag header, file name and ref name reachable from the refs to be pushed. It looks for common token kinds, credentials assigned in files, private keys, email addresses other than GitHub noreply, home-directory paths, and the signing identities, team identifiers, account names and device serial numbers of the Mac it runs on. It never prints a value. Exit 0 means no hit, 1 means hits, and 2 means the scan could not run or could not finish (for example a shallow or partial clone, or no signing identity found); 2 is never a clean result.

It searches ASCII, UTF-8 and UTF-16 text. It does **not** search values that are base64-encoded, compressed or otherwise encoded, or values split across lines, and after a credential name it does not search a value of letters only (an identifier looks the same), a dotted value whose parts are all short and have at most one run of digits (it looks like a name such as `SecureEnclave.P256.Signing`), or a value that is a dollar sign and a name (it looks like a variable). It also has length limits: a value shorter than 16 characters (20 after `Bearer`), more than 40 characters between a credential word and its colon or equals sign, a user name or password in a URL of more than 4096 characters, the local part of an address over 64 characters, and a home name that begins with a dot are not found. UTF-16 without a byte order mark is recognised only when most of its text is ASCII: UTF-16 that is mostly Hangul or other non-Latin text and has no byte order mark, or that lies inside a binary file, is missed. Git notes, stashes and a detached HEAD are scanned only when named or with `--all`. A clean result is therefore not proof that nothing leaked.
