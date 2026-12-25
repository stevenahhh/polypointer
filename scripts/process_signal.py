"""The only place in the scripts that sends a signal, with the rule of Sources/SystemKit/ProcessSignal.swift. A test
(SignalScanTests) reads the scripts for any other.

os.kill(-1, ...) reaches every process of the person, and os.kill(0, ...) the own group. On 2026-12-25 a signal to -1 ended
every program of the person. So nothing is sent to 1 and below, to this process, or to a process that is not the one that
was noted before, by the full path of its program and its start. The methods of subprocess.Popen are fine: they send only to an own child that was not reaped.
"""
import collections
import os
import subprocess
import time

# A process, told from a later one with the same number. macOS gives the start in whole seconds.
Known = collections.namedtuple("Known", "pid start executable")
# The session that an own child began, by its leader. The numbers of the leader, the group and the session are the same.
Group = collections.namedtuple("Group", "leader start")

# The cases replace these, so that none of them sends a signal.
_kill, _killpg = os.kill, os.killpg


def _ps(*arguments):
    # The language decides how a date looks.
    return subprocess.run(["/bin/ps", *arguments], capture_output=True, text=True, env={"LC_ALL": "C"}).stdout.splitlines()


def _look(pid):
    """When a process started and its program, or None. One that has ended and was not reaped has no program."""
    for line in _ps("-p", str(pid), "-o", "stat=", "-o", "lstart=", "-o", "comm="):
        words = line.split(None, 6)
        if len(words) == 7 and not words[0].startswith("Z"):
            return " ".join(words[1:6]), words[6].strip()
    return None


def _members(group):
    """The processes of a group that still run, with their sessions."""
    found = []
    for line in _ps("-axo", "pid=,pgid=,stat="):
        pid, own_group, state = line.split()
        if int(own_group) == group and not state.startswith("Z"):
            try:
                found.append((int(pid), os.getsid(int(pid))))
            except ProcessLookupError:
                continue
    return found


def _arguments(pid):
    """The command line of a process, as one line, or an empty text."""
    return " ".join(_ps("-p", str(pid), "-o", "command=")).strip()


def names_one(pid):
    """Whether the number names a single process that is not this one."""
    return isinstance(pid, int) and not isinstance(pid, bool) and 1 < pid < 2 ** 31 and pid != os.getpid()


def _names_program(path):
    """Whether it is the full path of one program. A folder would let every program in it pass, and "/" every one."""
    return isinstance(path, str) and path.startswith("/") and not path.startswith("//") and os.path.normpath(path) == path \
        and not os.path.isdir(path)


def known(pid, *programs):
    """The process with this number, if it runs one of these programs, each named by its full path. Otherwise None."""
    if not programs or not all(map(_names_program, programs)) or not names_one(pid):
        return None
    facts = _look(pid)
    return Known(pid, *facts) if facts and facts[1] in programs else None


def noted(pid, seconds, program, profile):
    """The process that somebody noted when it started, with the second of its start and the profile that it was given. The
    path and the start alone would also fit the Chrome of the person, if macOS names the wrong instance."""
    process = known(pid, program)
    if process is None or not isinstance(seconds, int) or isinstance(seconds, bool) or not 0 < seconds < 2 ** 33:
        return None
    if process.start != " ".join(time.asctime(time.localtime(seconds)).split()):
        return None
    given = f" --user-data-dir={profile}"
    line = _arguments(pid) + " "
    return process if isinstance(profile, str) and profile and given + " " in line else None


def send(sig, process):
    """Whether it was sent. The process is looked at again directly before."""
    if process is None or sig <= 0 or not names_one(process.pid) or _look(process.pid) != process[1:]:
        return False
    try:
        _kill(process.pid, sig)
        return True
    except ProcessLookupError:
        return False


def group_of(leader):
    """The group of a process that began its own session, noted while it runs. Otherwise None."""
    if not names_one(leader) or leader == os.getpgrp() or (leader, leader) not in _members(leader):
        return None
    facts = _look(leader)
    return Group(leader, facts[0]) if facts else None


def send_to_group(sig, group):
    """Whether it was sent. False when nothing of the group is left, and when its number belongs to somebody else by now."""
    if group is None or sig <= 0 or not names_one(group.leader) or group.leader == os.getpgrp():
        return False
    members = _members(group.leader)
    facts = _look(group.leader)
    if not members or any(session != group.leader for _, session in members) or facts and facts[0] != group.start:
        return False
    try:
        _killpg(group.leader, sig)
        return True
    except (ProcessLookupError, PermissionError):
        return False


def is_running(pid):
    """Whether any process has this number. None for a number that names no single process. It sends nothing."""
    if not isinstance(pid, int) or not 1 < pid < 2 ** 31:
        return None
    try:
        _kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
