"""Text after the speech model: cleanup, Boost my words (vocabulary), styles and the Dictionary.

Everything here is rules only (no cloud, no language model) and runs in well under a millisecond
for a normal dictation. It is a port of the Mac app's TextCleanup / Vocabulary / DictationStyle
rules, kept deliberately conservative: a wrong "fix" is worse than a miss.

Order for one dictation:
    raw (speech model)
      -> style: Natural = cleanup rules, Polished = cleanup + polish rules, Exact = nothing
      -> Boost my words (vocabulary text pass) for Natural and Polished; Exact also gets it, since
         it only respells the user's own terms
      -> Dictionary fix-ups (user's "from -> to" replacements), always last
"""

from __future__ import annotations

import gzip
import re
import threading
from dataclasses import dataclass, field
from functools import lru_cache
from pathlib import Path

# ---------------------------------------------------------------------------------------------
# Cleanup (fillers, stutters, false starts, capitals, pause periods)
# ---------------------------------------------------------------------------------------------

FILLERS = ["um", "umm", "uh", "uhh", "uhm", "erm", "er", "ah", "eh", "hmm", "hm", "mm", "mmm"]
_ALT = "|".join(FILLERS)
_re_filler_commas = re.compile(rf"(?i)(?<=\w),\s*(?:{_ALT})\s*,(?=\s)")
_re_filler = re.compile(rf"(?i)(?<=[\s,.!?])(?:{_ALT})(?=[\s,.!?]),?")
_re_stutter = re.compile(r"(?i)\b(\w+)(?:[\s,]+\1\b){2,}")
_re_repeat_phrase = re.compile(r"(?i)\b((?:\w+[\s,]+){1,3}\w+)[\s,]+\1\b")
_re_fragment = re.compile(r"(?i)\b(\w{1,4})-\s+(?=\1)")
_re_space_before_punct = re.compile(r"\s+([,.!?;:])")
_re_comma_then_punct = re.compile(r",\s*([,.!?])")
_re_leading = re.compile(r"^[\s,]+")
_re_spaces = re.compile(r"\s{2,}")
_re_i = re.compile(r"\bi\b(?!\.)")
_re_i_contraction = re.compile(r"\bi(?='(?:m|d|ll|ve)\b)")

EVERYDAY = set(
    """the a an and but or so because then than that this these those it its it's is was are were be been
    being am do does did done have has had will would can could should might must may shall we you he she
    they them us our your his her their my me him we're you're they're we'll you'll they'll he's she's
    that's there's to of in on at for with from by about into onto over under up down out off after before
    until while when where what which who how why if not no yes just also too very really maybe like well
    there here some any all more most other another each every both get got go going make need want think
    know see use put take actually basically probably still even only now again already always never
    something anything everything nothing someone around through between kind sort lot thing things way
    time one two three first next last""".split()
)
PAUSE_JOINERS = {"and", "because", "or", "than", "which", "whatever", "to", "of", "nor", "was", "were"}
DANGLING_END = set(
    """the a an to of and or but because nor my your our their its with for from into onto at probably
    just very um uh than if when we they i he she is are was were""".split()
)
COPULA_ENDERS = set("it that this what where who how here there we you they he she i which whatever things".split())


def words(s: str) -> list[str]:
    return re.findall(r"[a-z0-9']+", s.lower())


def word_count(s: str) -> int:
    return len(re.findall(r"[\w'’]+", s))


def _is_pause_cut(prev: str, nxt: str, before_prev: str = "", next_ends_question: bool = False) -> bool:
    p, n = prev.lower(), nxt.lower()
    if n in PAUSE_JOINERS and not (next_ends_question and n in ("was", "were", "which")):
        return True
    if p in ("is", "are", "was", "were"):
        return before_prev.lower() not in COPULA_ENDERS
    return p in DANGLING_END


def _continuing(word: str) -> str:
    if word == "I" or word.startswith(("I'", "I’")):
        return word
    if word.lower() in EVERYDAY or word.lower() in PAUSE_JOINERS:
        return word[:1].lower() + word[1:]
    return word


_re_pause_period = re.compile(r"(?<![\w.'’])([^\W\d_]{2,}|[Ia])\. (?=([A-Z][\w'’]*))")


def merge_pause_periods(s: str) -> str:
    """Parakeet writes '.' where you pause: 'be there after lunch. And bring water' -> '... lunch and bring water'."""
    out, last = [], 0
    for m in _re_pause_period.finditer(s):
        prev, nxt = m.group(1), m.group(2)
        if m.start(1) >= last:
            out.append(s[last:m.start(1)] + prev)
        before_words = re.findall(r"[\w'’]+", s[: m.start(1)])
        before = before_words[-1] if before_words else ""
        rest = s[m.start(2):]
        q = next((c for c in rest if c in ".?!"), "") == "?"
        out.append(" " + _continuing(nxt) if _is_pause_cut(prev, nxt, before, q) else ". " + nxt)
        last = m.start(2) + len(nxt)
    if not out:
        return s
    return "".join(out) + s[last:]


def lower_stray_capitals(s: str) -> str:
    """'we need to. The motor' style artifacts: an everyday word capitalized mid-sentence goes lowercase."""

    def fix(m: re.Match) -> str:
        prev = m.string[m.start() - 1]
        word = m.group(2)
        if prev in '.!?:;"“”(' or word == "I" or word.startswith(("I'", "I’")):
            return m.group(0)
        if word.lower().replace("’", "'") in EVERYDAY:
            return m.group(1) + word.lower()
        return m.group(0)

    return re.sub(r"(?<=\S)(\s+)([A-Z][a-z'’]*)(?!\w)", fix, s)


def capitalize_sentences(s: str) -> str:
    out, cap = [], True
    for i, ch in enumerate(s):
        if cap and ch.isalpha():
            ch = ch.upper()
            cap = False
        elif cap and ch.isdigit():
            cap = False
        out.append(ch)
        if ch in ".!?" and s[i + 1 : i + 2] in ("", " "):
            cap = True
    return "".join(out)


def cleanup_rules(text: str) -> str:
    s = " " + text + " "
    s = _re_filler_commas.sub("", s)
    s = _re_filler.sub("", s)
    s = _re_stutter.sub(r"\1", s)
    s = _re_fragment.sub("", s)
    s = _re_repeat_phrase.sub(r"\1", s)
    s = _re_space_before_punct.sub(r"\1", s)
    s = _re_comma_then_punct.sub(r"\1", s)
    s = _re_leading.sub("", s)
    s = _re_spaces.sub(" ", s).strip()
    s = _re_i.sub("I", s)
    s = _re_i_contraction.sub("I", s)
    s = lower_stray_capitals(s)
    s = merge_pause_periods(s)
    return capitalize_sentences(s)


# ---------------------------------------------------------------------------------------------
# Polished style (rules only)
# ---------------------------------------------------------------------------------------------

QUESTION_STARTS = set(
    """can could would will should shall do does did is are was were what why how when where who which have
    has may might am isn't aren't don't doesn't didn't can't won't wouldn't couldn't shouldn't""".split()
)
OPENERS = {"so", "okay", "ok", "well", "alright", "right", "anyway"}
CONTRACTIONS = {
    "dont": "don't", "doesnt": "doesn't", "didnt": "didn't", "cant": "can't", "wont": "won't",
    "isnt": "isn't", "arent": "aren't", "wasnt": "wasn't", "werent": "weren't", "wouldnt": "wouldn't",
    "couldnt": "couldn't", "shouldnt": "shouldn't", "im": "I'm", "ive": "I've", "youre": "you're",
    "theyre": "they're", "thats": "that's", "whats": "what's", "hasnt": "hasn't", "havent": "haven't",
}


def _split_sentences(s: str) -> list[str]:
    out, cur = [], ""
    for i, c in enumerate(s):
        cur += c
        if c in ".!?" and i + 1 < len(s) and s[i + 1] == " ":
            out.append(cur)
            cur = ""
    if cur:
        out.append(cur)
    return out


def polish(text: str) -> str:
    s = text.strip()
    if not s:
        return s
    ws = s.split(" ")
    for i, w in enumerate(ws):
        core = w.strip(".,!?;:\"'()")
        fix = CONTRACTIONS.get(core.lower())
        if core and fix:
            if core[0].isupper() and fix[0].islower():
                fix = fix[0].upper() + fix[1:]
            ws[i] = w.replace(core, fix, 1)
    s = " ".join(ws)
    out = []
    for sentence in _split_sentences(s):
        sentence = sentence.strip()
        if not sentence:
            continue
        parts = sentence.split(" ")
        if len(parts) > 3 and parts[0].strip(".,!?;:").lower() in OPENERS:
            parts = parts[1:]
        sentence = " ".join(parts).strip(" ,")
        if not sentence:
            continue
        sentence = sentence[0].upper() + sentence[1:]
        first = parts[0].strip(".,!?;:").lower() if parts else ""
        is_q = first in QUESTION_STARTS
        last = sentence[-1]
        if last in ".!?":
            if is_q and last == ".":
                sentence = sentence[:-1] + "?"
        elif last in ",;:":
            sentence = sentence[:-1] + ("?" if is_q else ".")
        else:
            sentence += "?" if is_q else "."
        out.append(sentence)
    s = " ".join(out)
    s = s.replace(" ,", ",").replace(",,", ",").replace("..", ".").replace("  ", " ")
    return s


# ---------------------------------------------------------------------------------------------
# Boost my words (vocabulary text pass)
# ---------------------------------------------------------------------------------------------

DEFAULT_VOCABULARY = ["Scribe", "GitHub", "PowerPoint", "OneDrive", "YouTube"]
BUILT_IN_ALIASES = {
    "GitHub": ["git hub", "git-hub", "get hub", "githubs"],
    "PowerPoint": ["power point", "power-point"],
    "OneDrive": ["one drive", "one-drive"],
    "YouTube": ["you tube", "u tube"],
    "Xcode": ["x code", "ex code", "excode"],
    "SwiftUI": ["swift ui", "swift u i", "swift you i"],
}
APP_CONTEXT = set(
    "in into on onto to from open opened opening use used using with at via through inside check".split()
)
DIGIT_WORDS = dict(zip("0123456789", "zero one two three four five six seven eight nine".split()))

_words_lock = threading.Lock()
_english: set[str] | None = None
WORDLIST_PATH: Path | None = None  # set by the app; defaults to scribe/data/words.txt.gz


def english_words() -> set[str]:
    """Public-domain English word list (dwyl/english-words, Unlicense). Empty set = no near-miss guessing."""
    global _english
    with _words_lock:
        if _english is None:
            data = Path(__file__).resolve().parent / "data"
            # the MSIX ships words.txt unpacked (the App Certification Kit flags archive files)
            p = WORDLIST_PATH or (data / "words.txt" if (data / "words.txt").exists() else data / "words.txt.gz")
            try:
                opener = gzip.open if p.suffix == ".gz" else open
                with opener(p, "rt", encoding="utf-8") as f:
                    _english = {w.strip().lower() for w in f if w.strip()}
            except Exception:  # noqa: BLE001
                _english = set()
        return _english


def is_english_word(word: str, d: set[str] | None = None) -> bool:
    d = english_words() if d is None else d
    w = word.lower().replace("’", "'").strip(".,!?;:\"'()")
    if not w or not d:
        return True  # no list: treat everything as a real word, so nothing is guessed
    if w in d:
        return True
    for c in ("'s", "'re", "'ll", "'ve", "'d", "'m", "n't"):
        if w.endswith(c) and len(w) > len(c) + 1 and w[: -len(c)] in d:
            return True
    stems = []
    for suf, adds in (("ies", ["y"]), ("ied", ["y"]), ("es", [""]), ("s", [""]), ("ed", ["", "e"]),
                      ("ing", ["", "e"]), ("er", ["", "e"]), ("est", ["", "e"]), ("ly", [""]), ("ness", [""])):
        if w.endswith(suf) and len(w) >= len(suf) + 2:
            base = w[: -len(suf)]
            stems += [base + a for a in adds]
            if len(base) >= 3 and base[-1] == base[-2]:
                stems.append(base[:-1])
    return any(len(x) >= 2 and x in d for x in stems)


def edit_distance(a: str, b: str, limit: int = 99) -> int:
    if abs(len(a) - len(b)) > limit:
        return limit + 1
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        cur = [i] + [0] * len(b)
        best = cur[0]
        for j, cb in enumerate(b, 1):
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (ca != cb))
            best = min(best, cur[j])
        if best > limit:
            return limit + 1
        prev = cur
    return prev[-1]


@dataclass(frozen=True)
class Term:
    text: str
    aliases: tuple = ()
    common_word: bool = False  # also an everyday word ("Scribe", "Notion"): only after "in/open/use…"


def make_terms(items: list[str]) -> list[Term]:
    seen, out = set(), []
    d = english_words()
    for raw in items:
        t = raw.strip()
        if not t or t.lower() in seen:
            continue
        seen.add(t.lower())
        common = " " not in t and t.lower() in d and t.lower() != t
        out.append(Term(t, tuple(BUILT_IN_ALIASES.get(t, [])), common))
    return out


def spoken_forms(term: Term) -> list[str]:
    t = term.text
    forms = {a.lower() for a in term.aliases}
    forms.add(t.lower())
    split = ""
    for i, c in enumerate(t):
        if i > 0 and c.isupper() and t[i - 1].islower():
            split += " "
        elif i > 0 and c.isupper() and i + 1 < len(t) and t[i + 1].islower() and t[i - 1].isupper():
            split += " "
        split += c
    forms.add(split.lower())
    if 2 <= len(t) <= 5 and t.isalpha() and t.isupper():
        forms.add(" ".join(t.lower()))
    if any(c.isdigit() for c in t) and len(t) <= 6:
        spoken = [DIGIT_WORDS.get(c, c) for c in t.lower() if c.isdigit() or c.isalpha()]
        forms.add(" ".join(spoken))
    return sorted((f for f in forms if f), key=len, reverse=True)


@lru_cache(maxsize=16)
def _rules(terms: tuple) -> list[tuple[re.Pattern, Term]]:
    out = []
    for term in sorted(terms, key=lambda x: len(x.text), reverse=True):
        pats = []
        for form in spoken_forms(term):
            parts = [re.escape(p) for p in re.split(r"[ \-]+", form) if p]
            pats.append(r"[\s\-]+".join(parts))
        out.append((re.compile(r"(?i)(?<![\w'’])(?:" + "|".join(pats) + r")(?![\w’]|'(?!s\b))"), term))
    return out


def apply_vocabulary(text: str, terms: list[Term]) -> str:
    """Respell the user's terms. Never changes a real English word (except the term's own spelling)."""
    if not terms or not text:
        return text
    s = text
    for rx, term in _rules(tuple(terms)):
        def repl(m: re.Match, term=term) -> str:
            if term.common_word and m.group(0).lower() == term.text.lower():
                # "the notion that" / "a cad" stay everyday words; "open notion" -> "open Notion".
                # Spelled-out or split forms ("c a d", "power point") are never everyday words.
                before = m.string[: m.start()]
                prev = re.findall(r"[A-Za-z]+", before)
                if not prev or prev[-1].lower() not in APP_CONTEXT:
                    return m.group(0)
            return term.text

        s = rx.sub(repl, s)
    return _fuzzy(s, terms)


def _fuzzy(text: str, terms: list[Term]) -> str:
    cands = [t for t in terms if " " not in t.text and len(t.text) >= 6 and t.text.isalpha()]
    if not cands:
        return text
    d = english_words()
    if not d:
        return text

    def fix(m: re.Match) -> str:
        w = m.group(0)
        if len(w) < 5:
            return w
        lw = w.lower()
        if any(c.text == w for c in cands) or is_english_word(lw, d):
            return w
        for t in cands:
            lt = t.text.lower()
            if lt == lw or lt[0] != lw[0] or abs(len(lt) - len(lw)) > 2:
                continue
            k = 2 if len(lt) >= 9 else 1
            if edit_distance(lw, lt, k) <= k:
                return t.text
        return w

    return re.sub(r"[^\W\d_]+", fix, text)


# ---------------------------------------------------------------------------------------------
# Dictionary fix-ups ("sweet UI" -> "SwiftUI"), whole words, any case; always last
# ---------------------------------------------------------------------------------------------


def apply_dictionary(text: str, pairs: list[tuple[str, str]] | list[list[str]]) -> str:
    s = text
    for item in sorted(pairs, key=lambda p: len(p[0]), reverse=True):
        src, dst = (item[0] or "").strip(), item[1] if len(item) > 1 else ""
        if not src:
            continue
        parts = [re.escape(p) for p in src.split()]
        rx = re.compile(r"(?i)(?<![\w'’])" + r"\s+".join(parts) + r"(?![\w’])")
        s = rx.sub(lambda _m, d=dst: d, s)
    return re.sub(r"\s{2,}", " ", s).strip()


# ---------------------------------------------------------------------------------------------
# Styles
# ---------------------------------------------------------------------------------------------

STYLES = {
    "natural": ("Natural", "Light cleanup, keeps your voice",
                "“So um, can we move it to Thursday” → the “um” goes, your wording stays."),
    "polished": ("Polished", "Fixes punctuation and flow (rules, on this PC)",
                 "“So um, can we move it to Thursday” → “Can we move it to Thursday?”"),
    "exact": ("Exact", "Word for word", "“So um, can we move it to Thursday” stays exactly as heard."),
}


@dataclass
class TextSettings:
    style: str = "natural"
    remove_fillers: bool = True
    vocabulary: list = field(default_factory=lambda: list(DEFAULT_VOCABULARY))
    dictionary: list = field(default_factory=list)


def finish(raw: str, ts: TextSettings) -> str:
    """The text that gets pasted, for this style + vocabulary + dictionary."""
    s = (raw or "").strip()
    if not s:
        return s
    if ts.style == "exact":
        base = s
    else:
        base = cleanup_rules(s) if ts.remove_fillers else capitalize_sentences(merge_pause_periods(s))
        if ts.style == "polished":
            base = polish(base)
    base = apply_vocabulary(base, make_terms(ts.vocabulary))
    return apply_dictionary(base, ts.dictionary)
