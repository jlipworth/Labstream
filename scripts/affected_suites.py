"""Find the app-hosted test suites that exercise changed Swift code, from the source alone.

native-test-matrix.py uses this for its early check. It reads text, not a compiled index, so it
works on Linux without Xcode. It can miss a suite, which is why the full lanes stay in the plan.

A suite is picked when it, or a helper in its file, names either
- a top-level type or function whose lines changed, or
- a type together with one of its methods that leads to such a change. For example, no app test names
  DownloadLifecycleReducer, but many call DownloadStore.reconcile, which uses it.
"""
from __future__ import annotations

from collections import defaultdict
from dataclasses import dataclass, field
from functools import cache
from pathlib import Path
import re
import subprocess

TESTS = "LabstreamTests/"
ROOTS = ("PMSKit/Sources/", "Labstream/", TESTS)

WORD = re.compile(r"\w+")
LITERAL = re.compile(r'#"(?:.|\n)*?"#|"""(?:.|\n)*?"""|"(?:\\.|[^"\\\n])*"|//[^\n]*|/\*(?:.|\n)*?\*/')
DECLARATION = re.compile(r"(?<!import )\b(struct|class|enum|actor|protocol|extension|typealias|func)\s+(\w+)")
MEMBER = re.compile(r"\bfunc\s+(\w+)|\bvar\s+(\w+)[^=\n{]*(?=\{)")
TEST = re.compile(r"@Test\b|\bfunc\s+test\w*\s*\(\s*\)")
HUNK = re.compile(r"@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")


@dataclass
class Declaration:
    kind: str
    name: str
    first: int  # Line numbers.
    last: int
    text: str


@dataclass
class Change:
    """One changed file: its text and changed lines on both sides. None means every line."""
    old: str = ""
    new: str = ""
    old_lines: set[int] | None = field(default_factory=set)
    new_lines: set[int] | None = field(default_factory=set)


@dataclass
class Selection:
    suites: list[str]
    available: set[str]
    untraced: list[str]  # Changed files with code that belongs to no named declaration.


def is_source(path: str) -> bool:
    return path.endswith(".swift") and path.startswith(ROOTS)


def git(repo: Path, *args: str) -> str:
    result = subprocess.run(["git", "-c", "core.quotepath=off", *args], cwd=repo, capture_output=True)
    if result.returncode:
        raise RuntimeError(result.stderr.decode(errors="replace").strip() or "git command failed")
    return result.stdout.decode(errors="replace")


def read_sources(repo: Path, revision: str | None = None) -> dict[str, str]:
    """Every Swift source by path, from a commit or from the files on disk."""
    if revision is None:
        return {str(path.relative_to(repo)): path.read_text(errors="replace")
                for root in ROOTS for path in sorted((repo / root).rglob("*.swift"))}
    names = [name for name in git(repo, "ls-tree", "-r", "-z", "--name-only", revision, "--", *ROOTS).split("\0")
             if name.endswith(".swift")]
    data = subprocess.run(["git", "cat-file", "--batch"], cwd=repo, capture_output=True, check=True,
                          input="".join(f"{revision}:{name}\n" for name in names).encode()).stdout
    sources, at = {}, 0
    for name in names:
        start = data.index(b"\n", at) + 1
        end = start + int(data[at:start].split()[2])
        sources[name] = data[start:end].decode(errors="replace")
        at = end + 1
    return sources


def read_changes(repo: Path, base: str, head: str | None) -> dict[str, Change]:
    """Changed lines since the merge base. Without a head, up to the files on disk."""
    start = git(repo, "merge-base", base, head or "HEAD").strip()
    old, new = read_sources(repo, start), read_sources(repo, head)
    changes: dict[str, Change] = {}
    before = after = ""
    diff = git(repo, "diff", "-U0", "--no-renames", "--no-color", "--no-ext-diff", "--src-prefix=a/",
               "--dst-prefix=b/", start, *([head] if head else []), "--", *ROOTS)
    for line in diff.splitlines():
        if line.startswith("--- "):
            before = line[4:].rstrip("\t").removeprefix("a/")
        elif line.startswith("+++ "):
            after = line[4:].rstrip("\t").removeprefix("b/")
        elif match := HUNK.match(line):
            path = before if after == "/dev/null" else after
            if is_source(path):
                change = changes.setdefault(path, Change(old.get(path, ""), new.get(path, "")))
                a, n, b, m = (1 if part is None else int(part) for part in match.groups())
                change.old_lines.update(range(a, a + n))
                change.new_lines.update(range(b, b + m))
    for path in new.keys() - old.keys() - changes.keys():  # Not tracked by Git yet.
        changes[path] = Change(new=new[path], new_lines=None)
    return changes


@cache  # Every lane reads the same files.
def without_literals(text: str) -> str:
    """Blank comments and string contents, so only code is left. Positions stay the same."""
    return LITERAL.sub(lambda m: re.sub(r"[^\n]", " " if m[0][0] == "/" else '"', m[0]), text)


def for_platform(text: str, platform: str) -> str:
    """Blank the `#if` branches that this platform's Debug build leaves out."""
    lines, stack = [], []  # Per open #if: whether this branch is on, and whether any was so far.
    for line in text.split("\n"):
        word, _, condition = line.strip().partition(" ")
        if word == "#if":
            on = _holds(condition, platform)
            stack.append((on, on))
        elif word in ("#elseif", "#else") and stack:
            taken = stack[-1][1]
            on = not taken and (word == "#else" or _holds(condition, platform))
            stack[-1] = (on, taken or on)
        elif word == "#endif" and stack:
            stack.pop()
        elif all(on for on, _ in stack):
            lines.append(line)
            continue
        lines.append("")
    return "\n".join(lines)


def compiled(text: str, platform: str) -> str:
    return for_platform(without_literals(text), platform)


def _holds(condition: str, platform: str) -> bool:
    condition = re.sub(r"\bos\((\w+)\)", lambda m: str(m[1] == platform), condition)
    condition = re.sub(r"\btargetEnvironment\(\w+\)", str(platform != "macOS"), condition)
    # Keep code behind any other condition. Too many suites is better than too few.
    condition = re.sub(r"\b(?!True\b|False\b)\w+(?:\([^)]*\))?", "True", condition)
    condition = condition.replace("&&", " and ").replace("||", " or ").replace("!", " not ")
    if re.sub(r"\b(True|False|and|or|not)\b|[()\s]", "", condition):
        return True
    try:
        return bool(eval(condition.strip(), {"__builtins__": {}}))  # Only the words checked above.
    except SyntaxError:
        return True


def _block_end(text: str, start: int) -> int:
    depth = 0
    for match in re.compile(r"[{}]").finditer(text, start):
        depth += 1 if match[0] == "{" else -1
        if depth == 0:
            return match.end()
    return len(text)


def declarations(text: str) -> list[Declaration]:
    """The top-level types, extensions and functions."""
    found, at = [], 0
    while match := DECLARATION.search(text, at):
        if match[1] == "typealias":
            at = text.find("\n", match.end())
            at = len(text) if at < 0 else at
        else:
            at = _block_end(text, match.end())
        # Attributes and modifiers above belong to it, for example @Suite(...).
        start = max(text.rfind("}", 0, match.start()), text.rfind("\n\n", 0, match.start())) + 1
        start += len(text[start:]) - len(text[start:].lstrip())
        found.append(Declaration(match[1], match[2], text.count("\n", 0, start) + 1,
                                 text.count("\n", 0, at) + 1, text[start:at]))
    return found


def _touched(text: str, lines: set[int] | None, known: set[str]) -> tuple[set[str], bool]:
    """The declarations on these lines, and whether other code is on them too."""
    names, rest = set(), {number for number, line in enumerate(text.split("\n"), 1)
                          if line.strip() and not re.match(r"\s*(@\w+(\([^)]*\))?\s+)*import\b", line)
                          and (lines is None or number in lines)}
    for declaration in declarations(text):
        inside = {number for number in rest if declaration.first <= number <= declaration.last}
        # An extension of a system type has no name that leads to its users.
        if inside and declaration.name in known:
            names.add(declaration.name)
            rest -= inside
    return names, bool(rest)


def _callers(sources: dict[str, str], changed: set[str], known: set[str]) -> dict[str, set[str]]:
    """Members that lead to a changed declaration, by type. Follows calls within each file."""
    found: dict[str, set[str]] = defaultdict(set)
    for text in sources.values():
        if changed.isdisjoint(WORD.findall(text)):
            continue
        members, types = [], set()
        for declaration in declarations(text):
            if declaration.kind in ("protocol", "typealias"):
                continue
            if declaration.name in known and declaration.kind != "func":
                types.add(declaration.name)
            body = declaration.text
            members += [(match[1] or match[2], set(WORD.findall(body, match.end(), _block_end(body, match.end()))))
                        for match in MEMBER.finditer(body)]
        reached: set[str] = set()
        while more := {name for name, words in members
                       if name not in reached and not words.isdisjoint(changed | reached)}:
            reached |= more
        for name in types:
            found[name] |= reached
    return found


def suites(sources: dict[str, str]) -> dict[str, set[str]]:
    """Every test suite with the words it uses, including those of helpers in its files."""
    found: dict[str, set[str]] = defaultdict(set)
    parsed = [declarations(text) for path, text in sources.items() if path.startswith(TESTS)]
    names = {d.name for file in parsed for d in file if d.kind != "func" and TEST.search(d.text)}
    for file in parsed:
        shared = {word for d in file if d.name not in names for word in WORD.findall(d.text)}
        for declaration in file:
            if declaration.name in names:
                found[declaration.name] |= shared | set(WORD.findall(declaration.text))
    return dict(found)


def excluded_tests(project: str, target: str) -> set[str]:
    """Test files that the Xcode project leaves out of one test target."""
    return {TESTS + name.strip().strip('"') for block in
            re.finditer(r"membershipExceptions = \(([^)]*)\);\s*target = \w+ /\* (\w+) \*/", project)
            if block[2] == target for name in block[1].split(",") if name.strip()}


def select(sources: dict[str, str], changes: dict[str, Change], platform: str) -> Selection:
    """Pick suites for one test target, from the sources that target and its app compile."""
    code = {path: compiled(text, platform) for path, text in sources.items()}
    known = {d.name for text in code.values() for d in declarations(text) if d.kind != "extension"}
    changed: set[str] = set()
    untraced = []
    for path, change in sorted(changes.items()):
        old, new = compiled(change.old, platform), compiled(change.new, platform)
        gone = {d.name for d in declarations(old) if d.kind != "extension"}
        old_names, old_rest = _touched(old, change.old_lines, known | gone)
        new_names, new_rest = _touched(new, change.new_lines, known)
        changed |= old_names | new_names
        if old_rest or new_rest:
            untraced.append(path)
    callers = _callers({path: text for path, text in code.items() if not path.startswith(TESTS)},
                       changed, known)
    available = suites(code)
    picked = [name for name, words in available.items()
              if name in changed or not words.isdisjoint(changed)
              or any(name in words and not words.isdisjoint(members) for name, members in callers.items())]
    return Selection(sorted(picked), set(available), untraced)
