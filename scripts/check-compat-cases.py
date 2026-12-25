"""The cases of `scripts/check-compat --self-test`: a planted fault for each rule, and the edge of 50 trials.
Each case states the exit status and the text that a correct checker prints. All values are invented.
usage: check-compat-cases.py CHECKER"""
import concurrent.futures
import json
import os
import shutil
import subprocess
import sys
import tempfile

BEGIN = "<!-- compat-table:begin -->"
END = "<!-- compat-table:end -->"
HEADER = "| Application | Case | OS build | Trials | Pass rate | Route or reason |"
MEASURED = "| Example | click | TEST1 | 60 | 100.0% (60 passed) | by events |"
UNTESTED = "| Other | all | - | 0 | untested | not opened |"
BEFORE, AFTER = "# Example\n\nBefore.\n\n", "\n\nAfter.\n"
FROM = {"gate": "example-gate", "sub": "click"}
ROWS = [{"application": "Example", "case": "click", "route": "by events", "from": FROM},
        {"application": "Other", "case": "all", "untested": "not opened"}]


class Root:
    def __init__(self, checker):
        self.checker, self.path, self.stash = checker, tempfile.mkdtemp(prefix="check-compat-"), None
        self.gate(60, 60)
        self.rows(ROWS)
        self.put("docs/COMPATIBILITY.md", BEFORE + BEGIN + "\n" + END + AFTER)

    def put(self, name, text):
        full = os.path.join(self.path, name)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", encoding="utf-8") as f:
            f.write(text)

    def gate(self, trials, passes, verdict="go", name="example-gate", sub="click"):
        self.put(f"Gates/{name}.json", json.dumps(
            {"osBuild": "TEST1", "subVerdicts": {sub: {"verdict": verdict, "trials": trials, "passes": passes}}}))

    def rows(self, rows):
        self.put("Compat/rows.json", json.dumps({"rows": rows}))

    def document(self):
        with open(os.path.join(self.path, "docs/COMPATIBILITY.md"), encoding="utf-8") as f:
            return f.read()

    def run(self, *args):
        return subprocess.run([sys.executable, "-I", "-B", self.checker, "--root", self.path, *args],
                              capture_output=True, text=True, timeout=60)

    def built(self):
        assert self.run("--update").returncode == 0
        return self

    def edit(self, old, new):
        """Plants a fault in the written table."""
        text = self.built().document()
        assert old in text
        self.put("docs/COMPATIBILITY.md", text.replace(old, new, 1))
        return self.run()

    def with_rows(self, rows):
        self.rows(rows)
        return self.run()


def all_cases(checker):
    cases = []

    def case(name, want_exit, want_text=None, fact=None):
        def register(fixture):
            cases.append((name, fixture, want_exit, want_text, fact))
            return fixture
        return register

    @case("a table that --update wrote passes", 0, "ok 2 rows, 1 measured, 1 untested")
    def _(r):
        return r.built().run()

    @case("--update writes the rows that the files give", 0, None,
          lambda r: HEADER in r.document() and MEASURED in r.document() and UNTESTED in r.document())
    def _(r):
        return r.run("--update")

    @case("--update leaves the text outside the marks as it was", 0, None,
          lambda r: r.document().startswith(BEFORE + BEGIN) and r.document().endswith(END + AFTER))
    def _(r):
        return r.run("--update")

    @case("a changed pass rate is refused and names its row", 1, "row Example / click: Pass rate says '99.0% (60 passed)'")
    def _(r):
        return r.edit("100.0% (60 passed)", "99.0% (60 passed)")

    @case("a changed number of trials is refused", 1, "Trials says '61'")
    def _(r):
        return r.edit("| 60 |", "| 61 |")

    @case("a changed OS build is refused", 1, "OS build says 'TEST2'")
    def _(r):
        return r.edit("| TEST1 |", "| TEST2 |")

    @case("a changed reason is refused", 1, "Route or reason says 'not tried'")
    def _(r):
        return r.edit("| not opened |", "| not tried |")

    @case("a gate file that changed under an unchanged table is refused", 1, "Pass rate says '100.0% (60 passed)'")
    def _(r):
        r.built().gate(60, 59)
        return r.run()

    @case("49 trials are untested and 50 are measured", 0, None,
          lambda r: "| Example | click | TEST1 | 49 | untested | by events; only 49 trials, 50 needed (gate part: go) |"
          in r.stash[0] and "| Example | click | TEST1 | 50 | 100.0% (50 passed) | by events |" in r.stash[1])
    def _(r):
        r.gate(49, 49)
        r.run("--update")
        first = r.document()
        r.gate(50, 50)
        result = r.run("--update")
        r.stash = (first, r.document())
        return result

    @case("a pass rate is not rounded up to 100", 0, None, lambda r: "99.9% (999 passed)" in r.document())
    def _(r):
        r.gate(1000, 999)
        return r.run("--update")

    @case("a row below 50 trials with a pass rate is refused", 1, "row Example / click has 49 trials, fewer than 50")
    def _(r):
        return r.edit("| 60 | 100.0% (60 passed) |", "| 49 | 100.0% (49 passed) |")

    @case("an untested row without a reason in the table is refused", 1, "row Other / all is untested and has no reason")
    def _(r):
        return r.edit("| not opened |", "|  |")

    @case("an untested row without a reason in the row list is refused", 1, "Other / all is untested and has no reason")
    def _(r):
        return r.with_rows([ROWS[0], {"application": "Other", "case": "all", "untested": "  "}])

    @case("a row without a gate part and without untested is refused", 1, "a row has application, case")
    def _(r):
        return r.with_rows([{"application": "Example", "case": "click", "route": "by events"}])

    @case("a row with a gate part and with untested is refused", 1, "a row has application, case")
    def _(r):
        return r.with_rows([{**ROWS[0], "untested": "not opened"}])

    @case("an unknown case is refused", 1, "case must be one of")
    def _(r):
        return r.with_rows([{**ROWS[0], "case": "drag"}])

    @case("the case all is only for an untested row", 1, "case must be one of")
    def _(r):
        return r.with_rows([{**ROWS[0], "case": "all"}])

    @case("a text with a pipe is refused", 1, "without '|'")
    def _(r):
        return r.with_rows([{**ROWS[0], "route": "by | events"}])

    @case("a route of only spaces is refused", 1, "route must be text")
    def _(r):
        return r.with_rows([{**ROWS[0], "route": " "}])

    @case("a repeated row is refused", 1, "repeats an earlier row")
    def _(r):
        return r.with_rows([ROWS[0], ROWS[0]])

    @case("a row list without rows is refused", 1, "at least one row")
    def _(r):
        return r.with_rows([])

    @case("a repeated key in the row list is refused", 1, "repeats a key")
    def _(r):
        r.put("Compat/rows.json", '{"rows": [], "rows": []}')
        return r.run()

    @case("a missing gate file is refused", 1, "Gates/nope.json is missing")
    def _(r):
        return r.with_rows([{**ROWS[0], "from": {"gate": "nope", "sub": "click"}}])

    @case("a part that the gate file lacks is refused", 1, "has no part absent")
    def _(r):
        return r.with_rows([{**ROWS[0], "from": {**FROM, "sub": "absent"}}])

    @case("more passes than trials are refused", 1, "0 <= passes <= trials")
    def _(r):
        r.gate(5, 6)
        return r.run("--update")

    @case("a part verdict that is not known is refused", 1, "needs osBuild, verdict")
    def _(r):
        r.gate(60, 60, verdict="fine")
        return r.run("--update")

    @case("a gate name that leaves Gates/ is refused", 1, "from needs a gate name")
    def _(r):
        return r.with_rows([{**ROWS[0], "from": {"gate": "../Compat/rows", "sub": "click"}}])

    @case("a symlinked gate file is refused", 1, "is a symlink")
    def _(r):
        os.symlink(os.path.join(r.path, "Gates/example-gate.json"), os.path.join(r.path, "Gates/linked.json"))
        return r.with_rows([{**ROWS[0], "from": {"gate": "linked", "sub": "click"}}])

    @case("a missing end mark is refused", 1, "needs the line")
    def _(r):
        r.put("docs/COMPATIBILITY.md", BEFORE + BEGIN + "\n" + AFTER)
        return r.run()

    @case("a repeated mark is refused, also by --update", 1, "needs the line")
    def _(r):
        r.put("docs/COMPATIBILITY.md", BEFORE + BEGIN + "\n" + END + "\n" + BEGIN + "\n" + END + AFTER)
        return r.run("--update")

    @case("marks in the wrong order are refused", 1, "needs the line")
    def _(r):
        r.put("docs/COMPATIBILITY.md", BEFORE + END + "\n" + BEGIN + AFTER)
        return r.run()

    @case("a missing document is refused", 1, "docs/COMPATIBILITY.md is missing")
    def _(r):
        os.remove(os.path.join(r.path, "docs/COMPATIBILITY.md"))
        return r.run()

    @case("a missing row is refused", 1, "the table has 1 rows, the files give 2")
    def _(r):
        return r.edit(UNTESTED + "\n", "")

    @case("an extra row is refused", 1, "the table has 3 rows, the files give 2")
    def _(r):
        return r.edit(UNTESTED, UNTESTED + "\n" + UNTESTED)

    @case("rows in another order are refused", 1, "row Example / click: Application says 'Other'")
    def _(r):
        return r.edit(MEASURED + "\n" + UNTESTED, UNTESTED + "\n" + MEASURED)

    @case("a changed header is refused", 1, "the header of the table is not")
    def _(r):
        return r.edit("| Pass rate |", "| Rate |")

    @case("a line that is not a row is refused", 1, "the line is not a row of 6 columns")
    def _(r):
        return r.edit(UNTESTED, "Other, not opened")

    @case("a table that only differs in spaces is refused", 1, "not what --update writes")
    def _(r):
        return r.edit("| Example |", "|  Example |")

    @case("text between the marks that is not a table is refused", 1, "the header of the table is not")
    def _(r):
        r.put("docs/COMPATIBILITY.md", BEFORE + BEGIN + "\nsome words\n" + END + AFTER)
        return r.run()

    @case("messages hold no absolute path", 1, "is missing",
          lambda r: r.path not in r.stash and os.path.expanduser("~") not in r.stash)
    def _(r):
        result = r.with_rows([{**ROWS[0], "from": {"gate": "nope", "sub": "click"}}])
        r.stash = result.stdout + result.stderr
        return result

    return cases


def judge(checker, case):
    _, fixture, want_exit, want_text, fact = case
    r = Root(checker)
    try:
        result = fixture(r)
        output = result.stdout + result.stderr
        ok = result.returncode == want_exit and (want_text is None or want_text in output)
        ok = ok and (fact is None or bool(fact(r)))
        last = output.strip().splitlines()[-1].strip() if output.strip() else ""
        return ok, f"exit {result.returncode}; {last[:150]}"
    except (OSError, AssertionError, LookupError, TypeError, ValueError, subprocess.SubprocessError) as error:
        return False, f"the fixture could not be judged ({type(error).__name__}: {error})"
    finally:
        shutil.rmtree(r.path, ignore_errors=True)


def self_test(checker):
    cases = all_cases(checker)
    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        results = list(pool.map(lambda case: judge(checker, case), cases))
    for (name, *_), (ok, detail) in zip(cases, results):
        print(f"{'PASS' if ok else 'FAIL'}  {name}: {detail}")
    passed = sum(ok for ok, _ in results)
    print(f"check-compat self-test: {passed}/{len(cases)} passed")
    return 0 if passed == len(cases) else 1


if __name__ == "__main__":
    sys.exit(self_test(sys.argv[1]))
