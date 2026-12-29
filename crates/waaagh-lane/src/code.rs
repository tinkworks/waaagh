//! Whether a line of Python, Perl, Ruby, JavaScript or PHP may write, delete or run something: the
//! code `xargs` splices its input into (`lane-safety.md`, "Code under xargs, by language").
//!
//! It reads names, not programs: a whole name that writes counts wherever it stands, and an `open`
//! counts unless its mode surely reads. What it cannot follow counts.

#![deny(clippy::arithmetic_side_effects)]

/// A language by the name of its program, `python3.12`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Lang {
    Python,
    Perl,
    Ruby,
    Node,
    Php,
}

fn lang(program: &str) -> Lang {
    match program {
        "perl" => Lang::Perl,
        "ruby" => Lang::Ruby,
        "node" => Lang::Node,
        "php" => Lang::Php,
        _ => Lang::Python,
    }
}

/// `code`, which `program` runs, may write, delete or run something.
pub(crate) fn writes(program: &str, code: &str) -> bool {
    let lang = lang(program);
    let mut text = code.to_owned();
    match lang {
        Lang::Python => {
            // These read a literal, name the system, and copy a list.
            text = text.replace("literal_eval", "").replace("platform.system", "").replace(".copy()", "");
            if LOOKS_UP.iter().any(|w| text.contains(w)) {
                // A name can be in a string.
                if ANY.iter().any(|w| text.contains(w)) {
                    return true;
                }
            } else {
                // `{}`, where xargs puts its input, is no field of an f-string.
                let spliced = text.replace("{}", "x");
                text = unquote(&spliced).unwrap_or(spliced);
            }
        }
        Lang::Node => {
            let tag = text.contains("$`") || names(&Code::new(&text)).iter().any(|n| matches!(n.text.as_str(), "zx" | "execa"));
            if text.contains('`') && tag {
                return true;
            }
            // A template literal: its text and what is in `${...}` are looked at as the rest is.
            text = text.replace('`', " ");
            // A comment could end where a regular expression seems to.
            if !text.contains("/*") {
                text = without_matches(&text);
            }
        }
        Lang::Ruby => {
            if ruby_command(&text) || ruby_deletes(&text) {
                return true;
            }
            text = without_keys(&text);
        }
        Lang::Perl => {
            if perl_command(&text) {
                return true;
            }
        }
        Lang::Php => {}
    }
    let c = Code::new(&text);
    let all = names(&c);
    text.contains('`')
        || (0..all.len()).any(|i| all.get(i).is_some_and(|n| c.at(n.end) != Some('?') && name_writes(&c, &all, i, lang)))
        || opens(lang, code)
}

/// Python that can look up a name given as text, or run one.
const LOOKS_UP: &[&str] = &[
    "Function",
    "Interpreter",
    "Profile",
    "__builtins__",
    "__dict__",
    "__import__",
    "attrgetter",
    "doctest",
    "getattr",
    "globals",
    "import_module",
    "locals",
    "methodcaller",
    "pdb",
    "profile",
    "runpy",
    "timeit",
    "vars",
];

/// Parts of names that write, for code that can look one up.
const ANY: &[&str] = &[
    "Write",
    "chmod",
    "chown",
    "copy",
    "eval",
    "exec",
    "move",
    "os.replace",
    "popen",
    "remove",
    "rename",
    "rmdir",
    "rmtree",
    "shutil",
    "spawn",
    "subprocess",
    "symlink",
    "system",
    "truncate",
    "unlink",
    "write",
];

struct Code(Vec<char>);

/// A whole name in the code.
struct Name {
    text: String,
    start: usize,
    end: usize,
}

fn name_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '_'
}

impl Code {
    fn new(text: &str) -> Code {
        Code(text.chars().collect())
    }
    fn at(&self, i: usize) -> Option<char> {
        self.0.get(i).copied()
    }
    /// From the start of its line or statement to `end`; nothing when that is too far away.
    fn statement(&self, end: usize) -> String {
        const MOST: usize = 500;
        let from = end.saturating_sub(MOST);
        let near = self.0.get(from..end).unwrap_or_default();
        match near.iter().rposition(|c| matches!(c, ';' | ':' | '\n' | '\r')) {
            Some(i) => self.text(from.saturating_add(i).saturating_add(1), end),
            None if from == 0 => self.text(0, end),
            None => String::new(),
        }
    }
    fn before(&self, i: usize) -> Option<char> {
        i.checked_sub(1).and_then(|i| self.at(i))
    }
    fn text(&self, from: usize, to: usize) -> String {
        self.0.get(from..to).unwrap_or_default().iter().collect()
    }
    /// The first place from `i` on that holds no `skip`.
    fn past(&self, i: usize, skip: impl Fn(char) -> bool) -> usize {
        let rest = self.0.get(i..).unwrap_or_default();
        i.saturating_add(rest.iter().take_while(|c| skip(**c)).count())
    }
    /// A call's `(` follows, after blanks.
    fn called(&self, i: usize) -> bool {
        self.at(self.past(i, |c| c == ' ')) == Some('(')
    }
}

fn names(c: &Code) -> Vec<Name> {
    let mut out = Vec::new();
    let mut i = 0;
    while i < c.0.len() {
        let end = c.past(i, name_char);
        if end > i {
            out.push(Name { text: c.text(i, end), start: i, end });
        }
        i = end.saturating_add(1);
    }
    out
}

/// The name at `i` of `all` is one that writes, deletes or runs something, and is not used as one of
/// the few that only read.
fn name_writes(c: &Code, all: &[Name], i: usize, lang: Lang) -> bool {
    let Some(n) = all.get(i) else { return false };
    let prev = |k: usize| i.checked_sub(k).and_then(|i| all.get(i));
    // The name `k` before this one is joined to the next by a dot.
    let dotted = |k: usize| {
        let next = if k == 1 { Some(n) } else { prev(k.saturating_sub(1)) };
        prev(k).filter(|p| next.is_some_and(|n| p.end.checked_add(1) == Some(n.start) && c.at(p.end) == Some('.')))
    };
    match n.text.as_str() {
        "rm" => c.called(n.end),
        "replace" => dotted(1).is_some_and(|p| p.text == "os"),
        // To the terminal: `sys.stdout.buffer.write(`.
        "write" if c.called(n.end) => {
            let to = dotted(1).and_then(|p| if p.text == "buffer" { dotted(2) } else { Some(p) });
            !to.is_some_and(|p| matches!(p.text.as_str(), "stdout" | "stderr" | "STDOUT" | "STDERR"))
        }
        // Python's module of that name, where it is imported and called.
        "copy" if lang == Lang::Python => {
            let outer = |n: &Name| c.before(n.start) != Some('.');
            let module = all.get(i.saturating_add(1)).is_some_and(|m| {
                outer(n)
                    && c.at(n.end) == Some('.')
                    && n.end.checked_add(1) == Some(m.start)
                    && matches!(m.text.as_str(), "copy" | "deepcopy")
                    && c.called(m.end)
            });
            let of_module = c.called(n.end) && dotted(1).is_some_and(|p| p.text == "copy" && outer(p));
            !(module || of_module || imported(&c.statement(n.start)))
        }
        t => writing(t),
    }
}

/// `before`, a statement up to a module's name, begins its import: `import json, `, `from `.
fn imported(before: &str) -> bool {
    let line = before.trim_start_matches([' ', '\t']);
    let blank = |t: &str| !t.is_empty() && t.chars().all(|c| c == ' ' || c == '\t');
    if line.strip_prefix("from").is_some_and(blank) {
        return true;
    }
    line.strip_prefix("import").is_some_and(|rest| {
        rest.starts_with([' ', '\t'])
            && (blank(rest)
                || rest.trim_end_matches([' ', '\t']).ends_with(',') && rest.chars().all(|c| name_char(c) || "., \t".contains(c)))
    })
}

/// A whole name that writes, deletes or runs something.
fn writing(name: &str) -> bool {
    const SYNC: &[&str] = &[
        "appendFile",
        "chmod",
        "chown",
        "copy",
        "copyFile",
        "cp",
        "exec",
        "execFile",
        "move",
        "remove",
        "rename",
        "rm",
        "rmdir",
        "symlink",
        "truncate",
        "unlink",
        "write",
    ];
    if name.strip_suffix("Sync").is_some_and(|n| SYNC.contains(&n)) {
        return true;
    }
    let after = |start: &str, ends: &[&str]| name.strip_prefix(start).is_some_and(|r| r.is_empty() || ends.contains(&r));
    let lower = |t: &str| t.chars().all(|c| c.is_ascii_lowercase());
    matches!(
        name,
        "FileUtils"
            | "appendFile"
            | "createWriteStream"
            | "file_put_contents"
            | "ftruncate"
            | "make_archive"
            | "rmdir"
            | "rmdirs"
            | "rmtree"
            | "system"
            | "truncate"
            | "unlink"
            | "unlinkat"
            | "unpack_archive"
    ) || after("remove", &["dirs", "xattr", "_dir", "_file", "_tree", "_entry", "_entry_secure"])
        || after("rename", &["s"])
        || after("copy", &["2", "file", "fileobj", "tree", "mode", "stat", "File", "_file", "_stream", "_entry"])
        || after("move", &["_uploaded_file"])
        || after("symlink", &["_to"])
        || after("exec", &["l", "v", "le", "ve", "lp", "vp", "lpe", "vpe", "File"])
        || name.strip_prefix("popen").is_some_and(|r| r.is_empty() || r.len() == 1 && r.chars().all(|c| c.is_ascii_digit()))
        || name.strip_prefix("posix_").unwrap_or(name).strip_prefix("spawn").is_some_and(lower)
        || matches!(name.strip_suffix("eval"), Some("" | "instance_" | "class_" | "module_"))
        || name.contains("subprocess") && !name.contains(|c: char| c.is_ascii_digit())
        || matches!(name.strip_suffix("_R").unwrap_or(name).trim_start_matches(['l', 'f']), "chmod" | "chown")
        || name.match_indices("write").any(|(at, _)| {
            // `fwrite`, `gzwrite`, `do_write`, and no `overwrite`.
            let before = name.get(..at).unwrap_or_default();
            ["", "f", "gz", "sys", "bin", "p"]
                .iter()
                .filter_map(|k| before.strip_suffix(k))
                .any(|b| b.is_empty() || b.ends_with('_') && b.chars().all(|c| c.is_ascii_lowercase() || c == '_'))
        })
}

/// JavaScript without `/x/.exec`, the match of a regular expression written out: `cp.exec(` stays, and
/// so does a `/` that divides.
fn without_matches(text: &str) -> String {
    let c = Code::new(text);
    let mut out = String::new();
    let mut i = 0;
    while let Some(ch) = c.at(i) {
        if ch == '/'
            && value_starts(&out)
            && let Some(end) = regex_exec(&c, i)
        {
            i = end;
            continue;
        }
        out.push(ch);
        i = i.saturating_add(1);
    }
    out
}

/// Ruby's `%x[rm a]`, which is a backquote by another name. `%x1` is a remainder.
fn ruby_command(text: &str) -> bool {
    text.match_indices("%x").any(|(i, m)| {
        let after = text.get(i.saturating_add(m.len())..).and_then(|t| t.chars().next());
        after.is_some_and(|c| !c.is_ascii_alphanumeric())
    })
}

/// Perl's `qx(rm a)`, a backquote too, or `readpipe`, the function both call, and not the variable `$qx`.
fn perl_command(text: &str) -> bool {
    let c = Code::new(text);
    names(&c).iter().any(|n| {
        let runs = n.text == "readpipe" || n.text == "qx" && c.at(n.end).is_some();
        runs && !matches!(c.before(n.start), Some('$' | '@'))
    })
}

/// A value, and no operator, can follow `before`. A `++` or a `}` can end a value, which a `/` divides.
fn value_starts(before: &str) -> bool {
    let t = before.trim_end_matches(' ');
    t.is_empty()
        || t.ends_with(['(', ',', '=', ':', '!', '&', '|', '?', '{', ';', '>', '['])
        || t.ends_with('+') && !t.ends_with("++")
        || before.ends_with("return ")
}

/// Where `.exec` ends after the regular expression that starts at `i`, when a call follows.
fn regex_exec(c: &Code, i: usize) -> Option<usize> {
    let mut at = i.checked_add(1)?;
    // An empty one, or `/*`, is a comment.
    if matches!(c.at(at), Some('/' | '*')) {
        return None;
    }
    let mut class = false;
    loop {
        match c.at(at)? {
            '\\' => {
                at = at.checked_add(1)?;
                if matches!(c.at(at)?, '\n' | '\r') {
                    return None;
                }
            }
            '[' if !class => class = true,
            ']' if class => class = false,
            ']' | '\n' | '\r' => return None,
            '/' if !class => break,
            _ => {}
        }
        at = at.checked_add(1)?;
    }
    // Its flags, and no name that is divided by.
    let end = c.past(at.checked_add(1)?, |c| "dgimsuvy".contains(c));
    let call = end.checked_add(5)?;
    (c.text(end, call) == ".exec" && c.called(call)).then_some(call)
}

/// Ruby's `File.delete` and `Dir.delete`, also by `method(:delete)` and `send`; any `delete` in code
/// that names `Pathname`. Any other is a string's or a hash's.
fn ruby_deletes(text: &str) -> bool {
    let c = Code::new(text);
    let all = names(&c);
    let gap = |a: &Name, b: &Name| c.text(a.end, b.start);
    let on_file = |i: usize| {
        let (Some(n), Some(p)) = (all.get(i), i.checked_sub(1).and_then(|p| all.get(p))) else { return false };
        matches!(p.text.as_str(), "File" | "Dir") && matches!(gap(p, n).trim(), "." | "::")
    };
    let path = text.contains("Pathname");
    all.iter().enumerate().any(|(i, n)| {
        n.text == "delete"
            && !matches!(c.at(n.end), Some('?' | '!'))
            && (path
                || on_file(i)
                || i.checked_sub(1).is_some_and(|p| {
                    all.get(p).is_some_and(|m| matches!(m.text.as_str(), "method" | "send" | "public_send" | "__send__")) && on_file(p)
                }))
    })
}

/// Ruby without the key of `x['key']`, a lookup by a quoted name. `['key']` alone is a list.
fn without_keys(text: &str) -> String {
    let c = Code::new(text);
    let mut out = String::new();
    let mut i = 0;
    while let Some(ch) = c.at(i) {
        out.push(ch);
        i = i.saturating_add(1);
        let lookup = ch == '[' && c.before(i.saturating_sub(1)).is_some_and(|p| name_char(p) || "])?!".contains(p));
        if let Some(end) = lookup.then_some(i).and_then(|i| quoted_key(&c, i)) {
            i = end;
        }
    }
    out
}

/// The `]` after one quoted plain name that starts at `i`.
fn quoted_key(c: &Code, i: usize) -> Option<usize> {
    let from = c.past(i, |c| c == ' ');
    let quote = c.at(from).filter(|q| matches!(q, '\'' | '"'))?;
    let start = from.checked_add(1)?;
    let end = c.past(start, |c| name_char(c) || c == ' ' || c == '-');
    let close = c.past(end.checked_add(1)?, |c| c == ' ');
    (end > start && c.at(end) == Some(quote) && c.at(close) == Some(']')).then_some(close)
}

/// Python without its comments and what its strings say: a string names nothing that runs. Of an
/// f-string the code in its `{...}` stays. `None` when a string or a field has no end it can see.
fn unquote(code: &str) -> Option<String> {
    let c = Code::new(code);
    let mut u = Unquote { c: &c, at: 0, out: String::new(), depth: 0 };
    while let Some(ch) = c.at(u.at) {
        match ch {
            '#' => u.at = c.past(u.at, |c| !matches!(c, '\n' | '\r')),
            '"' | '\'' => u.string()?,
            _ => {
                u.out.push(ch);
                u.at = u.at.saturating_add(1);
            }
        }
    }
    Some(u.out)
}

struct Unquote<'c> {
    c: &'c Code,
    at: usize,
    out: String,
    depth: usize,
}

impl Unquote<'_> {
    fn next(&mut self) {
        self.at = self.at.saturating_add(1);
    }

    /// The quote here opens a string with fields: `f"`, `rf'`, `t"`.
    fn has_fields(&self) -> bool {
        let before = self.c.0.get(..self.at).unwrap_or_default();
        let prefix: String = before.iter().rev().take_while(|c| name_char(**c)).collect::<String>().to_ascii_lowercase();
        matches!(prefix.as_str(), "f" | "t" | "rf" | "fr" | "rt" | "tr")
    }

    /// The string whose quote is here, to after its end.
    fn string(&mut self) -> Option<()> {
        self.depth = self.depth.checked_add(1).filter(|d| *d <= 16)?;
        let fields = self.has_fields();
        let quote = self.c.at(self.at)?;
        let code = self.c;
        let three = |at: usize| (0..3).all(|k| at.checked_add(k).and_then(|i| code.at(i)) == Some(quote));
        let long = three(self.at);
        self.out.push(quote);
        self.at = self.at.saturating_add(if long { 3 } else { 1 });
        loop {
            let ch = self.c.at(self.at)?;
            match ch {
                '\\' => {
                    self.next();
                    // It does not escape the brace of a field.
                    if !(fields && matches!(self.c.at(self.at), Some('{' | '}'))) {
                        self.next();
                    }
                }
                '\n' | '\r' if !long => return None,
                q if q == quote && (!long || three(self.at)) => {
                    self.at = self.at.saturating_add(if long { 3 } else { 1 });
                    break;
                }
                '{' if fields => {
                    if self.at.checked_add(1).and_then(|i| self.c.at(i)) == Some('{') {
                        self.at = self.at.saturating_add(2);
                    } else {
                        self.field()?;
                    }
                }
                _ => self.next(),
            }
        }
        self.out.push(quote);
        self.depth = self.depth.saturating_sub(1);
        Some(())
    }

    /// The `{...}` here, to after its end. After a colon outside brackets comes the format, where a
    /// quote is text: one there is not followed.
    fn field(&mut self) -> Option<()> {
        self.depth = self.depth.checked_add(1).filter(|d| *d <= 16)?;
        self.out.push('(');
        self.next();
        let (mut level, mut format) = (0_usize, false);
        loop {
            let ch = self.c.at(self.at)?;
            match ch {
                '\\' => return None,
                '#' if !format => return None,
                '"' | '\'' if format => return None,
                '"' | '\'' => {
                    self.string()?;
                    continue;
                }
                '{' if format => {
                    self.field()?;
                    continue;
                }
                '}' if level == 0 => break,
                '(' | '[' | '{' if !format => level = level.saturating_add(1),
                ')' | ']' | '}' if !format => level = level.checked_sub(1)?,
                ':' if level == 0 => format = true,
                _ => {}
            }
            self.out.push(ch);
            self.next();
        }
        self.out.push(')');
        self.next();
        self.depth = self.depth.saturating_sub(1);
        Some(())
    }
}

/// An `open(` in `code` may write or run something: its mode writes or is no literal, or the call is
/// none of those known to read.
fn opens(lang: Lang, code: &str) -> bool {
    let c = Code::new(code);
    let blank = |c: char| matches!(c, ' ' | '\t' | '\n' | '\r');
    names(&c).iter().any(|n| {
        let bare = n.text.strip_suffix("Sync").unwrap_or(&n.text);
        let open = c.past(n.end, blank);
        // `urlopen` and `fopen` too: whatever ends in it.
        if !bare.ends_with("open") || c.at(open) != Some('(') {
            return false;
        }
        let dot = n.start.saturating_sub(c.0.get(..n.start).unwrap_or_default().iter().rev().take_while(|c| blank(**c)).count());
        let joined = match c.before(dot) {
            Some('.') => true,
            Some(':' | '>') => matches!(lang, Lang::Ruby | Lang::Perl | Lang::Php),
            _ => false,
        };
        let receiver = joined.then(|| {
            let end = dot.saturating_sub(1);
            let from = c.0.get(..end).unwrap_or_default();
            let len = from.iter().rev().take_while(|c| name_char(**c)).count();
            c.text(end.saturating_sub(len), end)
        });
        let name = if c.before(n.start) == Some('$') { "$" } else { n.text.as_str() };
        !arguments(&c, open.saturating_add(1)).is_some_and(|args| open_reads(lang, name, receiver.as_deref(), &args))
    })
}

/// The arguments of a call from after its parenthesis; `None` when it does not end.
fn arguments(c: &Code, from: usize) -> Option<Vec<String>> {
    let mut out = Vec::new();
    let mut now = String::new();
    let mut level = 0_usize;
    let mut quote = None;
    let mut i = from;
    loop {
        let ch = c.at(i)?;
        i = i.checked_add(1)?;
        if let Some(q) = quote {
            now.push(ch);
            if ch == '\\' {
                now.extend(c.at(i));
                i = i.checked_add(1)?;
            } else if ch == q {
                quote = None;
            }
            continue;
        }
        match ch {
            '"' | '\'' => quote = Some(ch),
            '(' | '[' | '{' => level = level.saturating_add(1),
            ')' | ']' | '}' => {
                let Some(l) = level.checked_sub(1) else {
                    let last = now.trim();
                    if !last.is_empty() {
                        out.push(last.to_owned());
                    }
                    return Some(out);
                };
                level = l;
            }
            ',' if level == 0 => {
                out.push(now.trim().to_owned());
                now.clear();
                continue;
            }
            _ => {}
        }
        now.push(ch);
    }
}

/// The text of `arg` when it is one string written out, with python's prefixes.
fn literal(arg: &str) -> Option<&str> {
    let t = arg.strip_prefix(['r', 'R', 'b', 'B', 'u', 'U']).unwrap_or(arg);
    ['\'', '"'].iter().find_map(|q| t.strip_prefix(*q)?.strip_suffix(*q).filter(|t| !t.contains(*q)))
}

/// A mode that reads: `r`, `rb`, `rt`, and `r:gz` or `r|*` of an archive.
fn reading(arg: &str) -> bool {
    let mode = literal(arg).map(|m| m.split([':', '|']).next().unwrap_or_default());
    mode.is_some_and(|m| m.matches('r').count() == 1 && m.chars().all(|c| "rbtU".contains(c)))
}

/// The call `name(args)` on `receiver`, an empty one for an expression, only reads.
fn open_reads(lang: Lang, name: &str, receiver: Option<&str>, args: &[String]) -> bool {
    let second = args.get(1).map(String::as_str);
    let at = match lang {
        Lang::Perl => {
            let Some(mode) = second.and_then(literal).filter(|_| name == "open" && receiver.is_none()) else { return false };
            return if args.len() == 2 {
                // `<path`, and not `<&3`.
                mode.trim_start_matches(' ').strip_prefix('<').is_some_and(|p| !p.is_empty() && !p.starts_with('&'))
            } else {
                mode.strip_prefix('<').is_some_and(|l| {
                    l.is_empty() || l.starts_with(':') && l.len() > 1 && l.chars().all(|c| name_char(c) || "():-".contains(c))
                })
            };
        }
        Lang::Php => return receiver.is_none() && matches!(name, "fopen" | "gzopen") && second.is_some_and(reading),
        Lang::Python if name == "urlopen" => return args.len() == 1 && !args.iter().any(|a| a.starts_with('*')),
        Lang::Python if name == "open" => match receiver {
            None | Some("io" | "codecs" | "gzip" | "bz2" | "lzma" | "tarfile" | "Image" | "builtins") => 2,
            // `Path(p).open('r')`.
            Some(_) => 1,
        },
        Lang::Ruby if name == "open" && receiver == Some("File") => 2,
        Lang::Node if matches!(name, "open" | "openSync") && matches!(receiver, Some("fs" | "fsp" | "promises")) => 2,
        _ => return false,
    };
    let mut place = 0_usize;
    args.iter().all(|a| {
        if a.starts_with(['*', '&']) {
            return false;
        }
        if let Some((key, value)) = named(lang, a) {
            return match key {
                "mode" => reading(value),
                "file" | "name" | "filename" | "encoding" | "external_encoding" | "errors" | "newline" | "buffering" | "closefd" => true,
                _ => false,
            };
        }
        place = place.saturating_add(1);
        place != at || reading(a)
    })
}

/// `mode='r'`, or ruby's `mode: 'r'`.
fn named(lang: Lang, arg: &str) -> Option<(&str, &str)> {
    let end = arg.find(|c: char| !(c.is_ascii_alphabetic() || c == '_')).filter(|e| *e > 0)?;
    let (key, rest) = arg.split_at(end);
    let value = match rest.trim_start_matches(' ').strip_prefix('=') {
        Some(v) if !v.starts_with(['=', '~']) => v,
        _ => rest.strip_prefix(':').filter(|v| lang == Lang::Ruby && !v.starts_with(':'))?,
    };
    Some((key, value.trim()))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Each code that is not judged as `want`.
    fn wrong<'a>(program: &str, want: bool, codes: &[&'a str]) -> Vec<&'a str> {
        codes.iter().filter(|c| writes(program, c) != want).copied().collect()
    }

    /// Quadratic, this takes minutes.
    #[test]
    fn many_long_strings_are_read_in_one_pass() {
        assert!(!writes("python3", &"x = \"\"\"a\"\"\"\n".repeat(40_000)));
        assert!(writes("python3", &format!("import {}json", "copy, ".repeat(40_000))));
    }

    #[test]
    fn python_that_reads_passes_and_what_writes_does_not() {
        let reads = [
            "import json; json.load(open('{}'))",
            "import sys; sys.stdout.write('{}'); sys.stderr.buffer.write (b'{}')",
            "open('{}', encoding='utf-8', mode='r')",
            "import io; io.open('{}', 'rt')",
            "from pathlib import Path; Path('{}').open().read()",
            "import tarfile; tarfile.open('{}', 'r:gz')",
            "compile(open('{}').read(), '{}', 'exec')",
            "print('{}'.removesuffix('.py'))",
            "import json; print(json.load(open('{}'))['system'])",
            "import platform; print('{}', platform.system())",
            "import os; os.path.islink('{}')  # don't remove",
            "print('''it's a copy''', '{}')",
            "import copy, json; d = json.load(open('{}'))",
            "import json, copy; d = copy.deepcopy(json.load(open('{}')))",
            "import copy; print(copy.copy(['{}']))",
            "from copy import deepcopy; print(deepcopy(['{}']))",
            "print(f'copy {len(open(\"{}\").read())}')",
            "print(f'remove {{x}} {1:#x} {{{}}}')",
            "print(rf'move\\d {len('{}'):>{3}}')",
            "print('{}'.overwrite, copyright)",
        ];
        assert_eq!(wrong("python3", false, &reads), Vec::<&str>::new());
        let writes = [
            "open('{}', 'w')",
            "open('{}', 'r+')",
            "open('{}', mode = 'wb')",
            "open ('{}', 'w')",
            "m='w'; open('{}', m)",
            "open('{}', '\\x77')",
            "open(*('{}', 'w'))",
            "open('{}', **k)",
            "open('{}'); open('{}', 'w')",
            "open(str('{}'), 'w')",
            "print('{}', open('a,b(', 'w'))",
            "Path('{}').open('w')",
            "Path('{}').open(m)",
            "import os; os.open('{}', os.O_TRUNC)",
            "import sys; open('{}', 'r').write('x')",
            "import sys; sys.stdout.write('x'); f.write('{}')",
            "exec(open('{}').read())",
            "import os; getattr(os, 'remove')('{}')",
            "import os; print(f'{os.remove(\"{}\")}')",
            "import timeit; timeit.timeit('os.remove(\"{}\")', 'import os')",
            "# '''\nimport os; os.remove(\"{}\")\n# '''",
            "# don't\nimport os; os.remove(\"{}\")",
            "from shutil import copy; copy('a', '{}')",
            "import shutil as copy; copy.copy('a', '{}')",
            "import copy, shutil; shutil.copy('a', '{}')",
            "import os; print(f'{x:{os.remove(\"{}\")}}')",
            "import os; print(f'\\{os.remove(\"{}\")}')",
            "import os; print(f'{{{os.remove(\"{}\")}}}')",
            "import os; print(f\"{x:'>9}\"); os.remove('{}'); print('')",
            "import os; print(f'''{\"a\"}'''); os.remove('{}')",
            "import os; os.replace('a', '{}')",
            "open('{}",
        ];
        assert_eq!(wrong("python3.12", true, &writes), Vec::<&str>::new());
    }

    #[test]
    fn node_that_reads_passes_and_what_writes_does_not() {
        let reads = [
            "process.stderr.write('{}')",
            "console.log(fs.openSync('{}', 'r'))",
            "console.log(process.execPath, '{}')",
            "const p = require(\"./{}/package.json\"); console.log(`${p.name}@${p.version}`)",
            "console.log(/v(\\d+)/.exec(fs.readFileSync('{}', 'utf8'))[1])",
            "console.log(/[/\"](\\w+)\\/x/gi.exec(\"{}\"), /a|b/.exec(\"{}\"))",
            "const f = s => /x\\*/.exec(s); f(\"{}\")",
            "const o = require(\"./{}\"); delete o.key; console.log(o)",
            "1 + +/v(\\d+)/s.exec(\"{}\")[1]",
            "/v(\\d+)/dgimsuy.exec(\"{}\")",
        ];
        assert_eq!(wrong("node", false, &reads), Vec::<&str>::new());
        let writes = [
            "fs.open('{}', 'w', f)",
            "fs.openSync('{}', 'w')",
            "fs['unlinkSync']('{}')",
            "fs.createWriteStream('{}')",
            "fs.rm('{}', f)",
            "fs.appendFileSync('{}', 'x')",
            "cp.exec('{}')",
            "re.exec('{}')",
            "console.log(`${fs.unlinkSync(\"{}\")}`)",
            "fs[`unlinkSync`](\"{}\")",
            "$`rm {}`",
            "import(\"zx\").then(z => z.$({})`rm {}`)",
            "cp/**/.exec(\"{}\")",
            "cp /* =/a*/.exec(\"{}\")",
            "a = 1 / cp.exec(\"{}\")",
            "/x/.exec(\"a\"); cp.exec(\"{}\")",
            "/x/.exec(fs.unlinkSync(\"{}\"))",
            "i++/2/cp.exec(\"rm {}\")",
            "i++ /2/s.exec(\"rm {}\")",
            "x = {}/2/s.exec(\"rm {}\")",
            "x = 1 + a /2/cp.exec(\"rm {}\")",
        ];
        assert_eq!(wrong("node", true, &writes), Vec::<&str>::new());
    }

    #[test]
    fn ruby_perl_and_php_are_judged_by_name_and_mode() {
        let reads = [
            ("ruby", "puts File.open('{}').read"),
            ("ruby", "File.open('{}', 'r') { |f| puts f.read }"),
            ("ruby", "puts File.executable?('{}'), File.symlink?('{}')"),
            ("ruby", "puts JSON.parse(File.read(\"{}\"))[\"a\"][\"copy\"]"),
            ("ruby", "h = JSON.parse(File.read('{}')); h.delete('k'); puts h"),
            ("ruby", "puts Pathname('{}').basename"),
            ("ruby", "puts 7 %x1, '%08x' % File.size('{}')"),
            ("ruby", "puts %w[a {}]"),
            ("perl", "$qx = '{}'; print $qx, @qx, qxa => 1"),
            ("perl", "$readpipe = '{}'; print $readpipe, @readpipe, readpipes => 1"),
            ("perl", "open(F, '<', '{}'); print <F>"),
            ("perl", "open(F, '<{}'); print <F>"),
            ("php", "echo fgets(fopen('{}', 'r'));"),
        ];
        assert_eq!(reads.iter().filter(|(l, c)| writes(l, c)).collect::<Vec<_>>(), Vec::<&(&str, &str)>::new());
        let bad = [
            ("ruby", "File.open('{}', 'w')"),
            ("ruby", "File.open('{}', mode: 'w')"),
            ("ruby", "open('{}')"),
            ("ruby", "system '{}'"),
            ("ruby", "File::delete('{}')"),
            ("ruby", "Dir['{}/*'].each(&File.method(:delete))"),
            ("ruby", "File.send(:delete, '{}')"),
            ("ruby", "Pathname('{}').children.each(&:delete)"),
            ("ruby", "puts `rm {}`"),
            ("ruby", "send ['system'][0], '{}'"),
            ("ruby", "a['system']; system('{}')"),
            ("ruby", "puts %x[rm {}]"),
            ("ruby", "%x_rm {}_"),
            ("ruby", "puts %x['rm'], '{}'"),
            ("perl", "print qx(rm {})"),
            ("perl", "print qx\n(rm {})"),
            ("perl", "print 7 %qx/rm {}/"),
            ("perl", "print readpipe('rm {}')"),
            ("perl", "$_ = 'rm {}'; print readpipe"),
            ("perl", "open(F, '{}')"),
            ("perl", "open(F, '>', '{}')"),
            ("perl", "open(F, '+<', '{}')"),
            ("perl", "unlink '{}'"),
            ("php", "fopen('{}', 'w');"),
            ("php", "proc_open('{}', [], $p);"),
            ("php", "file_put_contents('{}', '');"),
        ];
        assert_eq!(bad.iter().filter(|(l, c)| !writes(l, c)).collect::<Vec<_>>(), Vec::<&(&str, &str)>::new());
    }

    mod props {
        use super::super::*;
        use tear_pbt::prelude::*;
        use tear_pbt::property;

        fn text() -> Gen<String> {
            let part = gens::constant_from(vec![
                "a", " ", "\n", "'", "\"", "'''", "f'", "{", "}", "{}", "{{", "(", ")", "[", "]", "/", "\\", "#", "`", "$", ":", ",", "=",
                ".", "open", "exec", "copy", "import ", "mode", "'r'", "é", "File", "delete", "[ 'k' ]", "/*",
            ]);
            gens::vec(part, 0..=16).map(|p: Vec<&str>| p.concat())
        }

        /// Any text is judged, and a deletion on a line of its own is found whatever stands before
        /// it, but in a string or a comment.
        #[test]
        fn nothing_before_it_hides_a_deletion() {
            property(text(), |_cx, t: String| {
                for (lang, call) in
                    [("python3", "\nos.remove(x)"), ("ruby", "\nFile.delete(x)"), ("perl", "\nunlink(x)"), ("node", "\nfs.unlinkSync(x)")]
                {
                    let quoted = lang == "python3" && t.contains(['\'', '"', '#']);
                    prop_assert!(writes(lang, &format!("{t}{call}")) || quoted, "{lang}: {t:?}");
                }
            })
            .check();
        }
    }
}
