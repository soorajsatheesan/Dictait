"""Local preferences and deterministic text processing. No audio or app context is persisted."""
from datetime import datetime
import json
import os
from pathlib import Path
import re
import tempfile

SECTIONS = ("Draft", "Context", "Task", "Requirements", "Constraints", "Output")
NUMBERS = dict(zip("zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty".split(), range(21)))
_HEX_WORDS = {"bee": "b", "see": "c", "eff": "f"}
_DEV_EXACT = {"npm run dev", "npm install", "git status", "git pull", "n p m run dev"}
_HEX_RE = re.compile(r"[a-f0-9]+")
_HOST_RE = re.compile(r"local ?host ([a-z]+|[0-9]{1,5})( thousand)?")
_CSS_RE = re.compile(r"(margin|padding|height|width|gap) (-?\d+|[a-z]+) (?:pixels?|px)")
_NAME_RE = re.compile(r"(create a function called|function named|camel case|snake case|kebab case|pascal case|file name) ([a-z][a-z0-9]*(?: [a-z0-9]+){0,11})")
_SOUND_TABLE = str.maketrans("cqz", "kks")
_SOUND_VOWEL_RE = re.compile(r"[aeiouy]")
_SOUND_DUP_RE = re.compile(r"(.)\1+")
_LOWER_ALPHA_RE = re.compile(r"[a-z]{5,40}")
_WORD_RE = re.compile(r"[^\W\d_]+")
_TOKEN_RE = re.compile(r"[^\W_]+")
_HAS_WORD_RE = re.compile(r"[^\W_]")
_SKIP_DIRS = {"node_modules", "dist", "build", "target", "venv", "vendor", "out", "Pods", "__pycache__"}
_CODE_EXTS = {".js", ".jsx", ".ts", ".tsx", ".py", ".go", ".rs", ".java", ".kt", ".swift", ".cs", ".cpp"}
_IDENT_RE = re.compile(r"\b(?:func|function|class|struct|interface|enum|def|const|fn)\s+([a-zA-Z]\w{3,55})")
_VALID_IDENT_RE = re.compile(r"[a-zA-Z][a-zA-Z0-9_-]{3,55}")
_CAMEL_RE = re.compile(r"([a-z0-9])([A-Z])")
_SEP_RE = re.compile(r"[_-]+")
_SNIPPET_PREFIX = r"(?:insert|paste)[\W_]{1,3}"
_SNIPPET_OPT = "(?:" + _SNIPPET_PREFIX + ")?"


def developer(text):
    value = text.lower().strip(" .!?\n")
    if value in _DEV_EXACT:
        return value.replace("n p m", "npm")
    if value.startswith("hex "):
        code, repeat = "", False
        for part in value[4:].replace("#", "").split():
            if part == "hash" and not code:
                continue
            if part == "double" and not repeat:
                repeat = True
                continue
            digit = str(NUMBERS.get(part, _HEX_WORDS.get(part, part)))
            if not _HEX_RE.fullmatch(digit) or (repeat and len(digit) != 1):
                return text
            code += digit * (2 if repeat else 1)
            repeat = False
        if not repeat and len(code) in (3, 4, 6, 8):
            return "#" + code.upper()
    host = _HOST_RE.fullmatch(value.replace(",", ""))
    if host:
        number = host[1]
        port = (int(number) if number.isdigit() else NUMBERS.get(number, 0)) * (1000 if host[2] else 1)
        if 0 < port < 65536:
            return f"localhost:{port}"
    css = _CSS_RE.fullmatch(value)
    if css and (css[2] in NUMBERS or css[2].lstrip("-").isdigit()):
        return f"{css[1]}: {NUMBERS.get(css[2], css[2])}px;"
    name = _NAME_RE.fullmatch(value)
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
    return _SOUND_DUP_RE.sub(r"\1", _SOUND_VOWEL_RE.sub("a", key.translate(_SOUND_TABLE)))


def close_name(a, b):
    if len(a) == len(b):
        return sum(x != y for x, y in zip(a, b)) <= 1
    if len(a) < len(b):
        a, b = b, a
    return len(a) == len(b) + 1 and any(a[:i] + a[i + 1:] == b for i in range(len(a)))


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


def _compile_spell(entries, phonetic):
    exact, keys = {}, {}
    for aliases, word in entries:
        for alias in [*aliases.split("|"), word]:
            key = alias.strip().lower()
            if key:
                exact.setdefault(key, word)
    if not exact:
        return None
    if phonetic:
        for key, word in exact.items():
            if word[0].isupper() and _LOWER_ALPHA_RE.fullmatch(key):
                keys.setdefault(sound(key), {})[key] = word
    # Collapse phonetic buckets down to unambiguous (single target word) tuples for O(1) checks.
    unambiguous = {k: (next(iter(set(v.values()))), tuple(v.keys())) for k, v in keys.items() if len(set(v.values())) == 1}
    choices = [re.escape(k) for k in sorted(exact, key=len, reverse=True)]
    if unambiguous:
        choices.append("[A-Za-z]{5,40}")
    pattern = re.compile(r"(?<![\w@./-])(?:" + "|".join(choices) + r")(?![\w@/-]|\.[a-z])", re.I)

    def replace(m):
        raw = m[0]
        token = raw.lower()
        hit = exact.get(token)
        if hit is not None:
            return hit
        bucket = unambiguous.get(sound(token))
        if bucket is not None and any(close_name(token, k) for k in bucket[1]):
            return bucket[0]
        return raw

    return lambda text: pattern.sub(replace, text) if text else text


def spell(text, entries, phonetic):
    matcher = _compile_spell(entries, phonetic)
    return matcher(text) if matcher else text


def _compile_snippets(rules):
    if not rules:
        return None, None, ()
    standalone, inline, templates = [], [], []
    for trigger, body in sorted(rules, key=lambda r: -len(r[0])):
        tokens = _TOKEN_RE.findall(trigger)
        phrase = r"[\W_]{0,3}".join(map(re.escape, tokens))
        standalone.append(r"[\W_]*(?:(?:please|okay|ok|um+|uh+)[\W_]+)?" + _SNIPPET_OPT + r"(?:my[\W_]+)?" + phrase + r"[\W_]*")
        inline.append("(" + (_SNIPPET_PREFIX if len(tokens) == 1 else _SNIPPET_OPT) + phrase + ")")
        templates.append(body.replace(r"\n", "\n"))
    full_re = [re.compile(p, re.I) for p in standalone]
    inline_re = re.compile(r"(?<![\w@])(?:" + "|".join(inline) + r")(?![\w@])", re.I)
    return full_re, inline_re, tuple(templates)


def _expand_template(template, stamp):
    if "{{" not in template:
        return template
    return template.replace("{{date}}", stamp[0]).replace("{{time}}", stamp[1])


def correction(old, new):
    a, b = _WORD_RE.findall(old), _WORD_RE.findall(new)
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
        self._invalidate()

    def _invalidate(self):
        self._parsed = None
        self._snippets = None
        self._spell_cache = {}

    def _ensure_parsed(self):
        if self._parsed is None:
            data = self.data
            self._parsed = (
                [(k.casefold(), a, b) for k, a, b in parse_rules(data["projects"], 3)],
                [(a, b) for a, b in parse_rules(data["vocabulary"], 2)],
                parse_rules(data["snippets"], 2),
            )
            self._snippets = _compile_snippets(self._parsed[2])
        return self._parsed

    def save(self, **changes):
        data = {**self.data, **changes}
        for field, count in (("projects", 3), ("vocabulary", 2), ("snippets", 2)):
            for rule in parse_rules(data[field], count):
                if field == "snippets" and not _HAS_WORD_RE.search(rule[0]):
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
            if any(k in changes for k in ("projects", "vocabulary", "snippets", "phonetic")):
                self._invalidate()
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

    def _spell_matcher(self, title):
        projects, vocab, _ = self._ensure_parsed()
        matched_idx = tuple(i for i, (key, _, _) in enumerate(projects) if key in title) if title and projects else ()
        if matched_idx not in self._spell_cache:
            entries = [(projects[i][1], projects[i][2]) for i in matched_idx]
            entries.extend(vocab)
            if len(self._spell_cache) >= 32:
                self._spell_cache.clear()
            self._spell_cache[matched_idx] = _compile_spell(entries, self.data["phonetic"])
        return self._spell_cache[matched_idx]

    def render(self, raw, context=""):
        data = self.data
        self._ensure_parsed()
        full_res, inline_re, templates = self._snippets
        stamp = None

        def get_stamp():
            nonlocal stamp
            if stamp is None:
                now = datetime.now()
                stamp = (now.date().isoformat(), now.strftime("%H:%M"))
            return stamp

        if full_res:
            for regex, template in zip(full_res, templates):
                if regex.fullmatch(raw):
                    return _expand_template(template, get_stamp()) if "{{" in template else template

        title = (data["project"] or context).casefold()
        matcher = self._spell_matcher(title)
        cursor, pieces = 0, []
        if inline_re is not None:
            for m in inline_re.finditer(raw):
                segment = raw[cursor:m.start()]
                tpl = templates[m.lastindex - 1]
                pieces.append(matcher(segment) if matcher else segment)
                pieces.append(_expand_template(tpl, get_stamp()) if "{{" in tpl else tpl)
                cursor = m.end()
        tail = raw[cursor:]
        pieces.append(matcher(tail) if matcher else tail)
        output = "".join(pieces) if len(pieces) > 1 else pieces[0]
        return developer(raw) if data["developer"] and not cursor and output == raw else output


def project_rules(folder):
    root = Path(folder)
    names, seen, remaining = set(), 0, 3000000
    stack = [str(root)]
    while stack:
        current = stack.pop()
        try:
            with os.scandir(current) as it:
                entries = list(it)
        except OSError:
            continue
        dirs, files = [], []
        for entry in entries:
            try:
                if entry.is_dir(follow_symlinks=False):
                    if not entry.name.startswith(".") and entry.name not in _SKIP_DIRS:
                        dirs.append(entry)
                elif entry.is_file(follow_symlinks=False):
                    files.append(entry)
            except OSError:
                continue
        dirs.sort(key=lambda e: e.name)
        files.sort(key=lambda e: e.name)
        seen += len(files) + len(dirs)
        for entry in files:
            dot = entry.name.rfind(".")
            if dot < 0 or entry.name[dot:] not in _CODE_EXTS:
                continue
            names.add(entry.name[:dot])
            try:
                size = entry.stat(follow_symlinks=False).st_size
                if size <= min(128000, remaining):
                    with open(entry.path, "rb") as src:
                        source = src.read(size).decode("utf-8", "ignore")
                    remaining -= size
                    names.update(_IDENT_RE.findall(source))
            except OSError:
                continue
        if seen >= 3000:
            break
        # Push reversed so sorted(dirs) pops in ascending lexicographical order (matches os.walk).
        for d in reversed(dirs):
            stack.append(d.path)
    rules = []
    for name in sorted(names):
        if _VALID_IDENT_RE.fullmatch(name):
            alias = _SEP_RE.sub(" ", _CAMEL_RE.sub(r"\1 \2", name)).lower()
            if " " in alias:
                rules.append(f"{root.name} => {alias} => {name}")
    return "\n".join(rules[:100])
