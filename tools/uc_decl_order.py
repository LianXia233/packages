"""Static check for identifier errors in ucode sources that `ucode -c` cannot see.

ucode resolves identifiers in source order: a function only sees top-level bindings declared
BEFORE its own definition, and a name that is declared nowhere becomes a global lookup. In
strict mode (the -S flag or a 'use strict'; directive) such a reference stops the script with
"Reference error: access to undeclared variable"; without it the value is silently null. Both
pass the compile check and only show up when the script actually runs past that line.

Reports:
  order       a function refers to a top-level binding that is declared later in the file than
              the function's own definition, or top-level code refers to one declared later than
              the reference itself
  undeclared  an identifier is referred to but never declared, imported or builtin anywhere

It is a heuristic scanner meant to produce a short list for human review, not a proof.
Files are only read.

Usage: py -I uc_decl_order.py <path> [<path> ...]
       a directory is scanned for *.uc sources and rpcd ucode backends
Exit status: 0 = no findings, 1 = findings, 2 = a path could not be read
"""
import bisect
import os
import sys

KEYWORDS = set("""function return if else for in while do switch case default break continue
const let new delete true false null this try catch finally throw import export from as""".split())
IDENT_START = set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_$")
IDENT_CHARS = IDENT_START | set("0123456789")

# Global bindings of ucode itself as of the revision pinned by OpenWrt/ImmortalWrt (fda347dd,
# 2026-12-13): the 76 entries of uc_stdlib_functions (lib.c) plus the two the interpreter puts in
# scope on its own, ARGV (main.c, the script arguments) and global (vm.c, the scope object). Each
# name was checked against the built interpreter. ENV and REPLACE are often assumed to be globals;
# they are not (a reference to either is a real error).
BUILTINS = set("""ARGV arrtoip assert b64dec b64enc call chr clock die exists exit filter gc
getenv global gmtime hex hexdec hexenc include index int iptoarr join json keys lc length
loadfile loadstring localtime ltrim map match max min ord pop print printf proto push
rawdelete rawget rawset regexp render replace require reverse rindex rtrim shift signal
sleep slice sort sourcepath splice split sprintf strftime strptime substr system time timegm
timelocal trace trim type uc uchr uniq unshift values warn wildcard""".split())


class Tok(object):
    __slots__ = ("kind", "text", "line", "col")

    def __init__(self, kind, text, line, col):
        self.kind, self.text, self.line, self.col = kind, text, line, col


class Lexer(object):
    def __init__(self, src):
        self.src, self.n, self.i, self.line = src, len(src), 0, 1
        self.tokens = []
        self.brace_depth = 0

    def column(self):
        return self.i - (self.src.rfind("\n", 0, self.i) + 1)

    def run(self, stop_on_brace=False):
        src, tokens = self.src, self.tokens
        while self.i < self.n:
            c = src[self.i]
            if c == "\n":
                self.line += 1
                self.i += 1
                continue
            if c in " \t\r":
                self.i += 1
                continue
            if self.i == 0 and src.startswith("#!"):
                self.i = src.find("\n")
                continue
            if src.startswith("//", self.i):
                self.i = src.find("\n", self.i)
                continue
            if src.startswith("/*", self.i):
                end = src.find("*/", self.i + 2)
                end = self.n if end < 0 else end + 2
                self.line += src.count("\n", self.i, end)
                self.i = end
                continue
            start, line, col = self.i, self.line, self.column()
            if c in "'\"":
                self.i += 1
                while self.i < self.n and src[self.i] != c:
                    self.i += 2 if src[self.i] == "\\" else 1
                self.i += 1
                tokens.append(Tok("string", src[start:self.i], line, col))
                continue
            if c == "`":
                self.i += 1
                while self.i < self.n and src[self.i] != "`":
                    if src[self.i] == "\\":
                        self.i += 2
                    elif src.startswith("${", self.i):
                        self.i += 2
                        saved, self.brace_depth = self.brace_depth, 0
                        self.run(stop_on_brace=True)          # returns with self.i on the closing brace
                        self.brace_depth = saved
                    else:
                        self.i += 1
                self.i += 1
                tokens.append(Tok("template", "`", line, col))
                continue
            if c == "}" and stop_on_brace and self.brace_depth == 0:
                return                                       # leave the brace for the template scanner
            if c.isdigit():
                self.i += 1
                while self.i < self.n and src[self.i] in "0123456789abcdefABCDEFxX._":
                    self.i += 1
                tokens.append(Tok("number", src[start:self.i], line, col))
                continue
            if c in IDENT_START:
                self.i += 1
                while self.i < self.n and src[self.i] in IDENT_CHARS:
                    self.i += 1
                tokens.append(Tok("ident", src[start:self.i], line, col))
                continue
            if c == "/" and self.regex_allowed():
                self.i += 1
                in_class = False
                while self.i < self.n:
                    ch = src[self.i]
                    if ch == "\\":
                        self.i += 2
                        continue
                    if ch == "[":
                        in_class = True
                    elif ch == "]":
                        in_class = False
                    elif ch == "/" and not in_class:
                        break
                    elif ch == "\n":
                        break
                    self.i += 1
                self.i += 1
                while self.i < self.n and src[self.i].isalpha():
                    self.i += 1
                tokens.append(Tok("regex", src[start:self.i], line, col))
                continue
            if c == "{":
                if stop_on_brace:
                    self.brace_depth += 1
            elif c == "}":
                if stop_on_brace:
                    self.brace_depth -= 1
            for op in ("...", "?.", "=>"):
                if src.startswith(op, self.i):
                    self.i += len(op)
                    tokens.append(Tok("punct", op, line, col))
                    break
            else:
                self.i += 1
                tokens.append(Tok("punct", c, line, col))

    def regex_allowed(self):
        if not self.tokens:
            return True
        prev = self.tokens[-1]
        if prev.kind in ("number", "string", "template", "regex"):
            return False
        if prev.kind == "ident":
            return prev.text in KEYWORDS
        return prev.text not in (")", "]")


def tokenize(src):
    lexer = Lexer(src)
    lexer.run()
    lexer.tokens.append(Tok("eof", "", lexer.line, 0))        # keeps tokens[i + 1] valid at the end
    return lexer.tokens


def match_pairs(tokens):
    stack, pairs = [], {}
    for idx, tok in enumerate(tokens):
        if tok.kind == "punct" and tok.text in "([{":
            stack.append(idx)
        elif tok.kind == "punct" and tok.text in ")]}":
            if stack:
                opener = stack.pop()
                pairs[opener], pairs[idx] = idx, opener
    return pairs


def bind(seq):
    """Binding names in a declaration list or parameter list, as (name, token) pairs."""
    found, depth, in_init, i = [], 0, False, 0
    while i < len(seq):
        tok = seq[i]
        if tok.kind == "punct" and tok.text in "([{":
            depth += 1
        elif tok.kind == "punct" and tok.text in ")]}":
            depth -= 1
        elif tok.kind == "punct" and tok.text == "=" and depth == 0:
            in_init = True
        elif tok.kind == "punct" and tok.text == "," and depth == 0:
            in_init = False
        elif tok.kind == "ident" and tok.text not in KEYWORDS and not in_init:
            nxt = seq[i + 1].text if i + 1 < len(seq) else None
            prev = seq[i - 1].text if i else None
            if prev == "...":
                found.append((tok.text, tok))
            elif depth == 0 and nxt in (",", "=", ";", ")", "in", None):   # `in`: for-in loop variable
                found.append((tok.text, tok))
            elif depth >= 1 and nxt in (",", "]", "}", "=", ")", None):
                found.append((tok.text, tok))
            elif depth >= 1 and nxt == ":" and i + 2 < len(seq) and seq[i + 2].kind == "ident":
                found.append((seq[i + 2].text, seq[i + 2]))
                i += 2
        i += 1
    return found


def analyze(path):
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        src = handle.read()
    lines = src.split("\n")
    tokens = tokenize(src)
    pairs = match_pairs(tokens)
    decls, imports, bodies = [], set(), []

    def add_body(brace, line, name, params):
        bodies.append(dict(start=brace, end=pairs[brace], line=line, name=name, params=params))

    i = 0
    while i < len(tokens):
        tok = tokens[i]
        nxt = tokens[i + 1] if i + 1 < len(tokens) else Tok("eof", "", -1, -1)
        if tok.kind == "ident" and tok.text == "import":
            j = i + 1
            while j < len(tokens) and tokens[j].text != ";":
                if tokens[j].kind == "ident" and tokens[j].text not in KEYWORDS:
                    if tokens[j - 1].text == "as":
                        imports.discard(tokens[j - 2].text)
                    imports.add(tokens[j].text)
                j += 1
            i = j
        elif tok.kind == "ident" and tok.text == "function":
            j, name = i + 1, None
            if tokens[j].kind == "ident":
                name = tokens[j].text
                decls.append((name, tokens[j], tok.col == 0))
                j += 1
            if tokens[j].text == "(":
                close = pairs[j]
                params = bind(tokens[j + 1:close])
                decls.extend((n, t, False) for n, t in params)
                if tokens[close + 1].text == "{":
                    add_body(close + 1, tok.line, name or "(anonymous function)", set(n for n, _ in params))
        elif tok.kind == "ident" and tok.text in ("const", "let"):
            j, depth = i + 1, 0
            while j < len(tokens):
                x = tokens[j]
                if x.kind == "punct" and x.text in "([{":
                    depth += 1
                elif x.kind == "punct" and x.text in ")]}":
                    if depth == 0:
                        break
                    depth -= 1
                elif x.text == ";" and depth == 0:
                    break
                j += 1
            decls.extend((n, t, tok.col == 0) for n, t in bind(tokens[i + 1:j]))
        elif tok.kind == "ident" and tok.text == "catch" and nxt.text == "(":
            decls.extend((n, t, False) for n, t in bind(tokens[i + 2:pairs[i + 1]]))
        elif tok.kind == "punct" and tok.text == "=>":
            prev = tokens[i - 1]
            params = bind(tokens[pairs[i - 1] + 1:i - 1]) if prev.text == ")" else (
                [(prev.text, prev)] if prev.kind == "ident" and prev.text not in KEYWORDS else [])
            decls.extend((n, t, False) for n, t in params)
            if nxt.text == "{":
                add_body(i + 1, tok.line, "(arrow function)", set(n for n, _ in params))
        elif tok.kind == "ident" and tok.text not in KEYWORDS and nxt.text == "(" and i and tokens[i - 1].text in ("{", ","):
            after = tokens[pairs[i + 1] + 1]
            if after.text == "{":                                  # method shorthand: a property, not a variable
                params = bind(tokens[i + 2:pairs[i + 1]])
                decls.extend((n, t, False) for n, t in params)
                add_body(pairs[i + 1] + 1, tok.line, "(method) " + tok.text, set(n for n, _ in params))
        i += 1

    bodies.sort(key=lambda b: b["start"])
    starts = [b["start"] for b in bodies]
    inner_of = {}
    for pos in range(len(tokens)):
        k = bisect.bisect_right(starts, pos) - 1
        if k >= 0 and pos <= bodies[k]["end"]:
            inner_of[id(tokens[pos])] = bodies[k]

    def chain_of(body):
        chain, cur = [], body
        while cur is not None:
            chain.append(cur)
            k = bisect.bisect_left(starts, cur["start"]) - 1
            cur = bodies[k] if k >= 0 and cur["start"] <= bodies[k]["end"] else None
        return chain

    top_decls = {}
    for name, tok, is_top in decls:
        if is_top and id(tok) not in inner_of:
            top_decls.setdefault(name, tok.line)
    for name in imports:
        top_decls.setdefault(name, 0)
    known = set(n for n, _, _ in decls) | imports | BUILTINS | KEYWORDS
    declared_ids = set(id(t) for _, t, _ in decls) | set(id(t) for t in tokens if t.kind == "ident" and t.text in imports)

    def is_method_call(pos):
        return (tokens[pos - 1].text in ("{", ",") and tokens[pos + 1].text == "("
                and tokens[pairs[pos + 1] + 1].text == "{")

    findings = []
    for pos, tok in enumerate(tokens):
        if tok.kind != "ident" or tok.text in KEYWORDS or tok.text in BUILTINS or id(tok) in declared_ids:
            continue
        if not pos:
            continue
        prev, nxt = tokens[pos - 1].text, tokens[pos + 1].text
        if prev in (".", "?.", "as") or (nxt == ":" and prev in ("{", ",")) or is_method_call(pos):
            continue
        if tok.text not in known:
            findings.append(("undeclared", tok.line, tok.text, lines[tok.line - 1].strip()[:90]))
            continue
        if tok.text not in top_decls or top_decls[tok.text] <= tok.line:
            continue
        chain = chain_of(inner_of.get(id(tok)))
        if any(tok.text in b["params"] for b in chain):
            continue
        for body in chain:                                       # a local of any enclosing function shadows it
            for name, dtok, _ in decls:
                if body["start"] < tokens.index(dtok) < body["end"] and name == tok.text:
                    break
            else:
                continue
            break
        else:
            definition = min((b["line"] for b in chain), default=tok.line)   # top-level code: the reference's own line
            where = "inside %s (line %d)" % (chain[-1]["name"], definition) if chain else "in top-level code"
            if top_decls[tok.text] > definition:
                findings.append(("order", tok.line, tok.text,
                                 "%s  <- declared at line %d, referred to %s" % (lines[tok.line - 1].strip()[:60], top_decls[tok.text], where)))
    return findings


def collect(path):
    if os.path.isdir(path):
        found = []
        for root, _, names in os.walk(path):
            for name in names:
                full = os.path.join(root, name)
                if name.endswith(".uc") or (os.sep + "rpcd" + os.sep + "ucode" + os.sep) in full:
                    found.append(full)
        return sorted(found)
    return [path]


def main():
    files = []
    for path in sys.argv[1:]:
        files.extend(collect(path))
    if not files:
        print(__doc__.strip(), file=sys.stderr)
        sys.exit(2)
    status = 0
    for path in files:
        try:
            findings = analyze(path)
        except OSError as e:
            print("%s: cannot read (%s)" % (path.replace("\\", "/").split("/")[-1], e.strerror))
            status = 2
            continue
        print("%s: %d finding(s)" % (path.replace("\\", "/").split("/")[-1], len(findings)))
        for kind, line, name, text in sorted(findings, key=lambda f: (f[0], f[1], f[2])):
            print("  %-10s line %-4d %-24s %s" % (kind, line, name, text))
        if findings:
            status = 1
    sys.exit(status)


if __name__ == "__main__":
    main()
