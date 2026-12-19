#!/usr/bin/env python3
"""Compile synerr.gram into the tables synerr.asm runs.

    python3 src/compiler/gen_synerr.py > src/compiler/synerr_tables.asm

A rule is a run of four-byte instructions: an operation, a slot, and a word.
Each alternative starts with ALT, which says where the next one is.  A group,
an optional group and a repeated group become rules of their own.
"""
import os
import re
import sys
import token

HERE = os.path.dirname(os.path.abspath(__file__))

OPS = ("END ALT ALT_INVALID TOK RULE OPT_TOK OPT_RULE STAR PLUS GATHER DATA "
       "AND_TOK NOT_TOK AND_RULE NOT_RULE FORCE CUT SOFT AND_SOFT RET NODE "
       "ERROR CALL").split()
KINDS = ("Node Token Name Seq Join Starred List Tuple Compare In Args "
         "DoubleStar Comprehension Attribute Subscript Lambda Call Operation "
         "GeneratorExp Yield Await ListComp SetComp DictComp Dict Set "
         "JoinedStr Literal None False True Ellipsis IfExp NamedExpr "
         "Pattern").split()
MODES = "last next range from key_end".split()
CALLS = ("target_star target_for target_del legacy forgot_comma bare_genexp "
         "positional_after barry conversion typevar_tuple typevar_param "
         "ensure_real ensure_imaginary string strings or_pattern "
         "formatted").split()
NAMED = {"NAME": token.NAME, "NUMBER": token.NUMBER, "STRING": token.STRING,
         "NEWLINE": token.NEWLINE, "INDENT": token.INDENT,
         "DEDENT": token.DEDENT, "ENDMARKER": token.ENDMARKER,
         "FSTRING_START": token.FSTRING_START,
         "FSTRING_MIDDLE": token.FSTRING_MIDDLE,
         "FSTRING_END": token.FSTRING_END,
         "ASYNC": token.ASYNC, "AWAIT": token.AWAIT}
SOFT = {"match": "TF_SOFT_MATCH", "case": "TF_SOFT_CASE",
        "type": "TF_SOFT_TYPE", "_": "TF_SOFT_UNDER"}
ANY_SOFT = " | ".join(SOFT.values())

LEX = re.compile(r"""\s*(?:(\{(?:"(?:\\.|[^"\\])*"|[^}"])*\})|('[^']*'|"[^"]*")|(\w+)|(&&|[][()|=*+.&!~]))""")


def lex(text):
    out, at = [], 0
    text = text.rstrip()
    while at < len(text):
        m = LEX.match(text, at)
        if not m:
            sys.exit("synerr.gram: cannot read %r" % text[at:at + 40])
        out.append(m.group(0).strip())
        at = m.end()
    return out


class Parser:
    """alternatives -> [(items, action)], item -> (name, kind, argument)"""

    def __init__(self, toks):
        self.toks, self.at = toks, 0

    def peek(self, n=0):
        return self.toks[self.at + n] if self.at + n < len(self.toks) else None

    def take(self):
        self.at += 1
        return self.toks[self.at - 1]

    def alternatives(self, end):
        alts = [self.alternative(end)]
        while self.peek() == "|":
            self.take()
            alts.append(self.alternative(end))
        if end:
            if self.take() != end:
                sys.exit("synerr.gram: expected " + end)
        return alts

    def alternative(self, end):
        items, action = [], None
        while self.peek() not in ("|", end, None):
            if self.peek()[0] == "{":
                action = self.take()[1:-1].strip()
            else:
                items.append(self.item())
        return items, action

    def item(self):
        name = None
        if self.peek(1) == "=":
            name = self.take()
            self.take()
        t = self.peek()
        if t == "~":
            self.take()
            return name, "cut", None
        if t in ("&&", "&", "!"):
            self.take()
            return name, {"&&": "force", "&": "and", "!": "not"}[t], self.atom()
        if t == "[":
            self.take()
            alts = self.alternatives("]")
            if len(alts) == 1 and len(alts[0][0]) == 1 and not alts[0][1]:
                inner = alts[0][0][0]
                if inner[1] == "one":
                    return name, "opt", inner[2]
            return name, "opt", alts
        atom = self.atom()
        if self.peek() == ".":
            self.take()
            elem = self.atom()
            self.take()
            return name, "gather", (atom, elem)
        if self.peek() in ("*", "+"):
            return name, "star" if self.take() == "*" else "plus", atom
        return name, "one", atom

    def atom(self):
        if self.peek() == "(":
            self.take()
            return self.alternatives(")")
        return self.take()


class Compiler:
    def __init__(self):
        self.rules, self.numbers, self.todo = [], {}, []
        self.messages = []

    def rule(self, name, flags, alts):
        self.numbers[name] = len(self.rules)
        self.rules.append([name, flags, alts])

    def inner(self, alts):
        """The number of a rule for a group, or for a repeated token."""
        for i, (_, _, known) in enumerate(self.rules):
            if known == alts and self.rules[i][0].startswith("."):
                return i
        name = ".%d" % len(self.rules)
        self.rule(name, 0, alts)
        return self.numbers[name]

    def message(self, text):
        if text not in self.messages:
            self.messages.append(text)
        return self.messages.index(text)

    def token(self, atom):
        """(operation, number) for an atom that is a token, else None"""
        if not isinstance(atom, str):
            return None
        if atom[0] == '"' and atom[1:-1] in SOFT:
            return "SOFT", SOFT[atom[1:-1]]
        if atom[0] in "'\"":
            s = atom[1:-1]
            if s.isalpha():
                return "TOK", "SE_KEYWORD + TOK_" + s.upper()
            return "TOK", {**token.EXACT_TOKEN_TYPES, "!": token.EXCLAMATION}[s]
        if atom == "SOFT_KEYWORD":
            return "SOFT", ANY_SOFT
        if atom in NAMED:
            return "TOK", NAMED[atom]
        return None

    def number(self, atom):
        if isinstance(atom, str) and atom in self.numbers:
            return self.numbers[atom]
        return self.inner([([(None, "one", atom)], None)]
                          if isinstance(atom, str) else atom)

    def action(self, text, slots, emit):
        def ref(name):
            return 0 if name == "." else slots[name]

        def refs(s):
            found = [ref(n) for n in re.findall(r"\w+", s)]
            return (found + [0, 0])[:2]

        if text[0] == "=":
            return emit("RET", ref(text[1:]))
        m = re.match(r'raise (\w+)(?:\(([^)]*)\))? "((?:\\.|[^"\\])*)"(?: (name|text)\((\w+)\))?$', text)
        if m:
            mode, where, msg, what, of = m.groups()
            a, b = refs(where or "")
            if mode == "at":
                mode, b = "range", a
            emit("ERROR", MODES.index(mode), self.message(msg.replace('\\"', '"')))
            kind = {None: 0, "name": 1, "text": 2}[what]
            return emit("DATA", 0, a | b << 4 | (ref(of) if of else 0) << 8 | kind << 12)
        m = re.match(r'indent "([^"]*)"(?: (\w+))?$', text)
        if m:
            emit("ERROR", 0, self.message(m.group(1)))
            return emit("DATA", 1, (ref(m.group(2)) << 8 | 3 << 12) if m.group(2) else 0)
        m = re.match(r"(\w+)\((.*)\)$", text)
        if m:
            a, b = refs(m.group(2))
            return emit("CALL", CALLS.index(m.group(1)), a | b << 4)
        kind, *parts = text.split()
        a, b = ([ref(p) for p in parts] + [0, 0])[:2]
        emit("NODE", 0, KINDS.index(kind) | a << 8 | b << 12)

    def body(self, alts):
        code = []

        def emit(op, slot=0, arg=0):
            code.append([op, slot, arg])

        for items, action in alts:
            start = len(code)
            alone = len(items) == 1 and str(items[0][2]).startswith("invalid_")
            emit("ALT_INVALID" if alone else "ALT")
            used = set(re.findall(r"\w+", re.sub(r'"(?:\\.|[^"\\])*"', "", action or "")))
            real = [n for n, i in enumerate(items) if i[1] not in ("and", "not")]
            if action is None and len(real) == 1:
                items = list(items)
                items[real[0]] = ("only",) + items[real[0]][1:]
                action, used = "=only", {"only"}
            slots = {}
            for name, kind, arg in items:
                slot = 0
                if name in used:
                    slot = slots[name] = len(slots) + 1
                if kind == "cut":
                    emit("CUT")
                    continue
                if kind == "gather":
                    emit("GATHER", slot, self.number(arg[1]))
                    emit("DATA", 0, self.token(arg[0])[1])
                    continue
                tok = self.token(arg)
                if kind in ("star", "plus"):
                    emit(kind.upper(), slot, self.number(arg))
                elif kind == "force":
                    emit("FORCE", 0, tok[1])
                    emit("DATA", 0, self.message("expected %s" % arg))
                elif tok and not (kind in ("opt", "not") and tok[0] == "SOFT"):
                    op = {"one": "", "opt": "OPT_", "and": "AND_", "not": "NOT_"}[kind]
                    emit(op + tok[0], slot, tok[1])
                else:
                    op = {"one": "RULE", "opt": "OPT_RULE", "and": "AND_RULE", "not": "NOT_RULE"}[kind]
                    emit(op, slot, self.number(arg))
            if action is None:
                emit("NODE")
            else:
                self.action(action, slots, emit)
            code[start][2] = len(code) - start
        emit("END")
        return code


def main():
    text = open(os.path.join(HERE, "synerr.gram")).read()
    comp = Compiler()
    for block in re.split(r"\n\s*\n", re.sub(r"(?m)^#.*$", "", text)):
        if not block.strip():
            continue
        head, body = block.strip().split(":", 1)
        name, _, flag = head.partition(" ")
        flags = {"": 0, "(memo)": 1, "(left)": 2}[flag]
        if name.endswith("_without_invalid"):
            flags |= 4
        toks = lex(body)
        comp.rule(name, flags, Parser(toks[1:]).alternatives(None))
    w = print
    w("; synerr_tables.asm - generated by gen_synerr.py from synerr.gram.")
    w("; Do not edit; run `make regen`.")
    w()
    w('%include "macros.inc"')
    w('%include "compiler.inc"')
    w('%include "synerr.inc"')
    w()
    for prefix, names in (("SEO_", OPS), ("SEK_", KINDS), ("SEM_", MODES),
                          ("SEC_", CALLS)):
        for i, name in enumerate(names):
            w("%%if %s%s != %d" % (prefix, name.upper(), i))
            w("%%error synerr.inc and gen_synerr.py differ over %s%s"
              % (prefix, name.upper()))
            w("%endif")
    w()
    w("section .rodata")
    w("global se_code, se_rules, se_messages")
    w("global se_r_statement, se_r_interactive, se_r_eval")
    w("%macro I 3")
    w("    db SEO_%1, %2")
    w("    dw %3")
    w("%endmacro")
    w("align 4")
    w("se_code:")
    starts, at, i = [], 0, 0
    while i < len(comp.rules):          # compiling one can add others
        name, flags, alts = comp.rules[i]
        code = comp.body(alts)
        starts.append((at, flags, name))
        w("; %d %s" % (i, name))
        for op, slot, arg in code:
            w("    I %s, %d, %s" % (op, slot, arg))
        at += len(code)
        i += 1
    w("align 8")
    w("se_rules:                       ; where its code starts, its flags")
    for at, flags, name in starts:
        w("    dd %d, %d" % (at, flags))
    for name in ("statement", "interactive", "eval"):
        w("se_r_%s: dd %d" % (name, comp.numbers[name]))
    w("align 8")
    w("se_messages:")
    for i, _ in enumerate(comp.messages):
        w("    dq .m%d" % i)
    for i, msg in enumerate(comp.messages):
        w(".m%d: db `%s`, 0" % (i, msg.replace("`", "\\`")))


main()
