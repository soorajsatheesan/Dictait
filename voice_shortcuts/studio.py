"""Local preferences and deterministic text processing. No audio or app context is persisted."""
from datetime import datetime
import json
import os
from pathlib import Path
import re
import tempfile

SECTIONS = ("Draft", "Context", "Task", "Requirements", "Constraints", "Output")
NUMBERS = dict(zip("zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty".split(), range(21)))


def developer(text):
    value = text.lower().strip(" .!?\n")
    if value in ("npm run dev", "npm install", "git status", "git pull", "n p m run dev"):
        return value.replace("n p m", "npm")
    if value.startswith("hex "):
        code, repeat = "", False
        for part in value[4:].replace("#", "").split():
            if part == "hash" and not code:
                continue
            if part == "double" and not repeat:
                repeat = True
                continue
            digit = str(NUMBERS.get(part, {"bee":"b", "see":"c", "eff":"f"}.get(part, part)))
            if not re.fullmatch("[a-f0-9]+", digit) or (repeat and len(digit) != 1):
                return text
            code += digit * (2 if repeat else 1)
            repeat = False
        if not repeat and len(code) in (3, 4, 6, 8):
            return "#" + code.upper()
    host = re.fullmatch(r"local ?host ([a-z]+|[0-9]{1,5})( thousand)?", value.replace(",", ""))
    if host:
        number = host[1]
        port = (int(number) if number.isdigit() else NUMBERS.get(number, 0)) * (1000 if host[2] else 1)
        if 0 < port < 65536:
            return f"localhost:{port}"
    css = re.fullmatch(r"(margin|padding|height|width|gap) (-?\d+|[a-z]+) (?:pixels?|px)", value)
    if css and (css[2] in NUMBERS or css[2].lstrip("-").isdigit()):
        return f"{css[1]}: {NUMBERS.get(css[2], css[2])}px;"
    name = re.fullmatch(r"(create a function called|function named|camel case|snake case|kebab case|pascal case|file name) ([a-z][a-z0-9]*(?: [a-z0-9]+){0,11})", value)
    if not name:
        return text
    kind, words = name[1], name[2].split()
    if kind == "file name":
        return "_".join(words[:-2]) + "." + words[-1] if len(words) >= 3 and words[-2] == "dot" else text
    if kind in ("snake case", "kebab case"):
        return ("_" if kind == "snake case" else "-").join(words)
    first = words[0].capitalize() if kind == "pascal case" else words[0]
    return first + "".join(w.capitalize() for w in words[1:]) + ("()" if "function" in kind else "")


def sound(word):
    key = word.lower().replace("ph", "f").replace("ck", "k").replace("sh", "s")
    return re.sub(r"(.)\1+", r"\1", re.sub("[aeiouy]", "a", key.translate(str.maketrans("cqz", "kks"))))


def close_name(a, b):
    if len(a) == len(b):
        return sum(x != y for x, y in zip(a, b)) <= 1
    if len(a) < len(b):
        a, b = b, a
    return len(a) == len(b) + 1 and any(a[:i] + a[i+1:] == b for i in range(len(a)))


def parse_rules(source, fields):
    rules = []
    for i, line in enumerate(source.splitlines(), 1):
        if not line.strip():
            continue
        parts = [s.strip() for s in line.split("=>", fields - 1)]
        if len(parts) != fields or not all(parts) or any(len(p) > 100 for p in parts[:-1]) or len(parts[-1]) > 2000:
            raise ValueError(f"Check line {i}. Separate each field with =>.")
        rules.append(parts)
    if len(rules) > 350:
        raise ValueError("Keep up to 350 rules per list.")
    return rules


def spell(text, entries, phonetic):
    exact, keys = {}, {}
    for aliases, word in entries:
        for alias in [*aliases.split("|"), word]:
            key = alias.strip().lower()
            if key:
                exact.setdefault(key, word)
    if not exact:
        return text
    if phonetic:
        for key, word in exact.items():
            if word[0].isupper() and re.fullmatch("[a-z]{5,40}", key):
                keys.setdefault(sound(key), {})[key] = word
    choices = [re.escape(k) for k in sorted(exact, key=len, reverse=True)]
    if keys:
        choices.append("[A-Za-z]{5,40}")

    def replace(m):
        token = m[0].lower()
        if token in exact:
            return exact[token]
        options = keys.get(sound(token), {})
        if len(set(options.values())) == 1 and any(close_name(token, k) for k in options):
            return next(iter(options.values()))
        return m[0]
    return re.sub(r"(?<![\w@./-])(?:" + "|".join(choices) + r")(?![\w@/-]|\.[a-z])", replace, text, flags=re.I)


def correction(old, new):
    a, b = (re.findall(r"[^\W\d_]+", s) for s in (old, new))
    edits = [(x, y) for x, y in zip(a, b) if x != y]
    if len(a) == len(b) and len(edits) == 1:
        x, y = edits[0]
        if x[0].lower() == y[0].lower() and all(3 <= len(w) <= 40 for w in (x, y)):
            return x.lower() + " => " + y


class Studio:
    def __init__(self, folder):
        self.path = Path(folder) / "studio.json"
        self.capture = ""
        self.data = dict(phonetic=False, learning=False, developer=False, projects="", vocabulary="",
                         snippets="", blocks={}, corrections={}, project="")
        if self.path.exists():
            self.data.update(json.loads(self.path.read_text(encoding="utf-8")))

    def save(self, **changes):
        data = {**self.data, **changes}
        for field, count in (("projects", 3), ("vocabulary", 2), ("snippets", 2)):
            for rule in parse_rules(data[field], count):
                if field == "snippets" and not re.search(r"[^\W_]", rule[0]):
                    raise ValueError("Use words in snippet triggers.")
        if not data["learning"]:
            data["corrections"] = {}
        self.path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        fd, tmp = tempfile.mkstemp(dir=self.path.parent)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as out:
                json.dump(data, out, ensure_ascii=False)
            os.replace(tmp, self.path)
            self.data = data
        finally:
            Path(tmp).unlink(missing_ok=True)

    def store(self, section, value):
        if section not in SECTIONS or len(value) > 100000:
            raise ValueError("Select a section and keep it under 100,000 characters.")
        self.save(blocks={**self.data["blocks"], section: value})

    def append(self, text):
        old = self.data["blocks"].get(self.capture, "")
        self.store(self.capture, old + ("\n\n" if old else "") + text)

    def prompt(self):
        blocks = self.data["blocks"]
        return "\n\n".join(k + "\n" + blocks[k].strip() for k in SECTIONS[1:] if blocks.get(k, "").strip())

    def learn(self, old, new):
        if not self.data["learning"]:
            return
        pair = correction(old, new)
        counts = self.data["corrections"].copy()
        if pair and (pair in counts or len(counts) < 100):
            counts[pair] = counts.get(pair, 0) + 1
            self.save(corrections=counts)
            return pair if counts[pair] >= 2 else None

    def render(self, raw, context=""):
        data = self.data
        title = (data["project"] or context).casefold()
        entries = [(a, b) for key, a, b in parse_rules(data["projects"], 3) if key.casefold() in title]
        entries.extend(parse_rules(data["vocabulary"], 2))
        now = datetime.now()
        triggers, contents = [], []
        for trigger, body in sorted(parse_rules(data["snippets"], 2), key=lambda r: -len(r[0])):
            tokens = re.findall(r"[^\W_]+", trigger)
            phrase = r"[\W_]{0,3}".join(map(re.escape, tokens))
            prefix = r"(?:insert|paste)[\W_]{1,3}"
            optional = "(?:" + prefix + ")?"
            expanded = body.replace(r"\n", "\n").replace("{{date}}", now.date().isoformat()).replace("{{time}}", now.strftime("%H:%M"))
            if re.fullmatch(r"[\W_]*(?:(?:please|okay|ok|um+|uh+)[\W_]+)?" + optional + r"(?:my[\W_]+)?" + phrase + r"[\W_]*", raw, re.I):
                return expanded
            triggers.append("(" + (prefix if len(tokens) == 1 else optional) + phrase + ")")
            contents.append(expanded)
        cursor, pieces = 0, []
        if triggers:
            for m in re.finditer(r"(?<![\w@])(?:" + "|".join(triggers) + r")(?![\w@])", raw, re.I):
                pieces.extend([spell(raw[cursor:m.start()], entries, data["phonetic"]), contents[m.lastindex-1]])
                cursor = m.end()
        pieces.append(spell(raw[cursor:], entries, data["phonetic"]))
        output = "".join(pieces)
        return developer(raw) if data["developer"] and not cursor and output == raw else output


def project_rules(folder):
    root = Path(folder)
    names, seen, remaining = set(), 0, 3000000
    for directory, dirs, files in os.walk(root):
        dirs[:] = sorted(d for d in dirs if not d.startswith(".") and d not in {
            "node_modules", "dist", "build", "target", "venv", "vendor", "out", "Pods", "__pycache__"})
        seen += len(files) + len(dirs)
        for filename in sorted(files):
            file = Path(directory) / filename
            if file.suffix not in {".js",".jsx",".ts",".tsx",".py",".go",".rs",".java",".kt",".swift",".cs",".cpp"}:
                continue
            if file.is_symlink() or not file.is_file():
                continue
            names.add(file.stem)
            try:
                size = file.stat().st_size
                if size <= min(128000, remaining):
                    with file.open("rb") as src:
                        source = src.read(size).decode("utf-8", "ignore")
                    remaining -= size
                    names.update(re.findall(r"\b(?:func|function|class|struct|interface|enum|def|const|fn)\s+([a-zA-Z]\w{3,55})", source))
            except OSError:
                continue
        if seen >= 3000:
            break
    rules = []
    for name in sorted(names):
        if re.fullmatch(r"[a-zA-Z][a-zA-Z0-9_-]{3,55}", name):
            alias = re.sub(r"[_-]+", " ", re.sub(r"([a-z0-9])([A-Z])", r"\1 \2", name)).lower()
            if " " in alias:
                rules.append(f"{root.name} => {alias} => {name}")
    return "\n".join(rules[:100])
