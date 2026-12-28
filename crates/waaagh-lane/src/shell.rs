//! A strict reader of shell commands, for zsh and bash.
//!
//! [`read`] turns a command line into its simple commands, in order, those inside substitutions,
//! subshells, loops, conditions and functions included. It never guesses: syntax it does not surely
//! read as both shells do goes to [`Script::unread`], and a caller must treat the whole line as only
//! partly known then. Quoted text, comments and heredoc bodies are data.

#![deny(clippy::arithmetic_side_effects)]

/// How deep substitutions and groups may nest before the reader gives up.
const MAX_DEPTH: usize = 24;

/// One part of a word.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Piece {
    /// Unquoted text, whose `*`, `?`, `[`, `{` and leading `~` the shell acts on.
    Plain(String),
    /// Quoted or escaped text, taken as it is.
    Quoted(String),
    /// `$NAME` or `${NAME}`.
    Var(String),
    /// `$!`, `$1`, `$@` and the like.
    Special(char),
    /// `$(...)` or backquotes: the commands `from..to` of the script.
    Sub { from: usize, to: usize },
    /// `<(...)` or `>(...)`: a file name the shell makes.
    ProcSub,
    /// `${NAME%x}`, `${NAME[@]}`: something made from what NAME holds.
    Part(String),
    /// Any other expansion: `${!NAME}`, `$((...))`.
    Unknown,
}

/// A word as written.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Word {
    pub pieces: Vec<Piece>,
    /// An expansion in it can make several words: one outside quotes, or `"$@"` and `"${A[@]}"`.
    pub splits: bool,
}

impl Word {
    /// The one piece it is, quoted or not.
    pub fn only(&self) -> Option<&Piece> {
        let mut parts = self.pieces.iter().filter(|p| !matches!(p, Piece::Quoted(t) if t.is_empty()));
        parts.next().filter(|_| parts.next().is_none())
    }

    /// The word's text when no expansion is in it (globs and braces kept as written).
    pub fn literal(&self) -> Option<String> {
        self.pieces
            .iter()
            .map(|p| match p {
                Piece::Plain(s) | Piece::Quoted(s) => Some(s.as_str()),
                _ => None,
            })
            .collect()
    }

    /// The text when it is wholly unquoted: a reserved word or a file descriptor.
    fn plain(&self) -> Option<&str> {
        match self.pieces.as_slice() {
            [Piece::Plain(s)] => Some(s),
            _ => None,
        }
    }

    /// The word as a reader would recognize it, for a message.
    pub fn show(&self) -> String {
        self.pieces
            .iter()
            .map(|p| match p {
                Piece::Plain(s) | Piece::Quoted(s) => s.clone(),
                Piece::Var(n) => format!("${n}"),
                Piece::Special(c) => format!("${c}"),
                Piece::Sub { .. } => "$(...)".to_owned(),
                Piece::ProcSub => "<(...)".to_owned(),
                Piece::Part(_) | Piece::Unknown => "${...}".to_owned(),
            })
            .collect()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RedirKind {
    /// `>`, `>>`, `>|`, `&>`, `<>`: the target is written.
    Write,
    /// `<`.
    Read,
    /// `2>&1`, `>&-`: a descriptor.
    Dup,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Redirect {
    pub kind: RedirKind,
    /// The descriptor redirected; `None` for `&>`, which is 1 and 2.
    pub fd: Option<u32>,
    pub target: Word,
}

/// A group of commands with a state of its own.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Scope {
    pub id: usize,
    /// A subshell or substitution: a `cd` or assignment inside ends with it. Otherwise a loop,
    /// condition or brace group.
    pub sub: bool,
    pub runs: Runs,
}

/// When the commands of a scope run.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Runs {
    /// Where they are written.
    Here,
    /// Again after the last of them: a loop.
    Again,
    /// Where it is called: a function.
    Called,
}

/// One simple command.
#[derive(Debug, Clone, Default)]
pub struct Cmd {
    pub words: Vec<Word>,
    pub assigns: Vec<(String, Option<Word>)>,
    pub redirects: Vec<Redirect>,
    /// `for NAME in WORDS`: the name and its words; it runs nothing itself.
    pub loop_var: Option<(String, Vec<Word>)>,
    /// Index into [`Script::heredocs`] of what it reads on stdin.
    pub heredoc: Option<usize>,
    pub herestring: Option<Word>,
    /// Commands joined by `&&` and `||` share a list.
    pub list: usize,
    /// It may not run: after `&&` or `||`, or inside a loop, condition or function.
    pub cond: bool,
    /// After `||`: the commands before it in the list may have failed.
    pub after_or: bool,
    pub piped_in: bool,
    pub piped_out: bool,
    /// Its stdin may be a pipe: its own, or that of the group, function or substitution it is in.
    pub fed: bool,
    /// It is the redirects after a group or subshell: this one.
    pub closes: Option<usize>,
    pub background: bool,
    pub scope: Vec<Scope>,
}

#[derive(Debug, Clone, Default)]
pub struct Heredoc {
    pub text: String,
    /// Nothing in the body is expanded, or nothing in it could be.
    pub literal: bool,
}

/// A command line as read.
#[derive(Debug, Clone, Default)]
pub struct Script {
    pub cmds: Vec<Cmd>,
    pub heredocs: Vec<Heredoc>,
    /// Each function's name and the scope of its body.
    pub functions: Vec<(String, usize)>,
    /// Names an arithmetic or parameter expansion may set.
    pub sets: Vec<String>,
    /// What the reader did not surely read, for a message; empty when it read everything.
    pub unread: Vec<String>,
}

/// In [`Script::sets`]: a name that is not known is set.
pub const ANY_NAME: &str = "!";

/// Reads `text`.
pub fn read(text: &str) -> Script {
    let mut r = Reader { src: text.chars().collect(), ..Reader::default() };
    if text.contains('\0') {
        r.unread("a NUL character");
        return r.out;
    }
    r.list(None);
    if r.stopped {
        return r.out;
    }
    if !r.waiting.is_empty() {
        r.unread("a heredoc with no body");
    }
    if r.at < r.src.len() {
        r.unread("a ) with no (");
    }
    r.out
}

struct Waiting {
    doc: usize,
    delim: String,
    quoted: bool,
    tabs: bool,
}

#[derive(Default)]
struct Reader {
    src: Vec<char>,
    at: usize,
    out: Script,
    waiting: Vec<Waiting>,
    scope: Vec<Scope>,
    /// For each scope: what is in it may read from a pipe.
    feeds: Vec<bool>,
    /// The list each open loop, condition or brace group stands in.
    groups: Vec<List>,
    /// The command being read may read from a pipe.
    fed: bool,
    /// `name()` was read: the group that follows is its body.
    body: bool,
    next_scope: usize,
    next_list: usize,
    depth: usize,
    /// Set at the first thing not read: nothing after it is known.
    stopped: bool,
}

fn name_start(c: char) -> bool {
    c.is_ascii_alphabetic() || c == '_'
}
fn name_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '_'
}
pub(crate) fn is_name(s: &str) -> bool {
    s.chars().next().is_some_and(name_start) && s.chars().all(name_char)
}

/// The list being read: which commands belong to it, for a later `&` or `|`.
#[derive(Clone, Copy)]
struct List {
    first: usize,
    pipe_first: usize,
    id: usize,
    cond: bool,
    after_or: bool,
    piped_in: bool,
}

impl Reader {
    fn unread(&mut self, what: &str) {
        self.stopped = true;
        self.out.unread.push(what.to_owned());
    }
    fn peek(&self) -> Option<char> {
        self.src.get(self.at).copied()
    }
    fn ahead(&self, n: usize) -> Option<char> {
        self.at.checked_add(n).and_then(|i| self.src.get(i)).copied()
    }
    fn starts(&self, s: &str) -> bool {
        s.chars().enumerate().all(|(i, c)| self.ahead(i) == Some(c))
    }
    fn skip(&mut self, n: usize) {
        self.at = self.at.saturating_add(n).min(self.src.len());
    }
    fn eat(&mut self, s: &str) -> bool {
        let hit = self.starts(s);
        if hit {
            self.skip(s.chars().count());
        }
        hit
    }

    fn push_scope(&mut self, sub: bool, runs: Runs) {
        self.next_scope = self.next_scope.saturating_add(1);
        self.scope.push(Scope { id: self.next_scope, sub, runs });
        self.feeds.push(self.fed);
    }
    fn pop_scope(&mut self) {
        self.scope.pop();
        self.feeds.pop();
    }

    /// The commands from `first` on run in a process of their own: a part of a pipeline, or a list
    /// sent to the background.
    fn apart(&mut self, first: usize) {
        self.next_scope = self.next_scope.saturating_add(1);
        let (at, own) = (self.scope.len(), Scope { id: self.next_scope, sub: true, runs: Runs::Here });
        for c in self.out.cmds.iter_mut().skip(first) {
            c.scope.insert(at.min(c.scope.len()), own);
        }
    }

    fn new_list(&mut self) -> List {
        self.next_list = self.next_list.saturating_add(1);
        let here = self.out.cmds.len();
        List { first: here, pipe_first: here, id: self.next_list, cond: false, after_or: false, piped_in: false }
    }

    /// Ends the command being read, if there is one.
    fn finish(&mut self, cmd: &mut Cmd, list: &List) {
        let mut done = std::mem::take(cmd);
        if done.words.is_empty()
            && done.assigns.is_empty()
            && done.redirects.is_empty()
            && done.loop_var.is_none()
            && done.heredoc.is_none()
            && done.herestring.is_none()
        {
            return;
        }
        done.list = list.id;
        done.cond = list.cond || self.scope.iter().any(|s| !s.sub);
        done.after_or = list.after_or;
        done.piped_in = list.piped_in;
        done.fed = list.piped_in || self.feeds.last().is_some_and(|f| *f);
        done.scope.clone_from(&self.scope);
        self.out.cmds.push(done);
    }

    /// Reads commands up to `end` (a `)`, consumed by the caller) or the end of the text.
    #[expect(clippy::too_many_lines, reason = "one arm per operator of the shell's grammar")]
    fn list(&mut self, end: Option<char>) {
        self.depth = self.depth.saturating_add(1);
        if self.depth > MAX_DEPTH {
            self.unread("commands nested too deep");
            return;
        }
        let groups = self.scope.len();
        let heredocs = self.waiting.len();
        let mut list = self.new_list();
        let mut cmd = Cmd::default();
        while let Some(c) = self.peek() {
            if self.stopped {
                return;
            }
            let starting = cmd.words.is_empty() && cmd.loop_var.is_none();
            self.fed = list.piped_in || self.feeds.last().is_some_and(|f| *f);
            match c {
                ' ' | '\t' => self.skip(1),
                '\\' if self.ahead(1) == Some('\n') => self.skip(2),
                '#' => {
                    while self.peek().is_some_and(|c| c != '\n') {
                        self.skip(1);
                    }
                }
                '\n' => {
                    self.finish(&mut cmd, &list);
                    self.skip(1);
                    if heredocs > 0 && !self.waiting.is_empty() {
                        self.unread("a heredoc whose line goes on in a substitution");
                        return;
                    }
                    self.bodies();
                    // After `&&`, `||` or `|` the list goes on.
                    if !self.continues(&list) {
                        list = self.new_list();
                    }
                }
                ';' => {
                    if self.starts(";;") {
                        self.unread("a case branch");
                        return;
                    }
                    self.finish(&mut cmd, &list);
                    self.skip(1);
                    list = self.new_list();
                }
                '&' if self.starts("&&") => {
                    self.finish(&mut cmd, &list);
                    self.skip(2);
                    list.cond = true;
                    list.piped_in = false;
                    list.pipe_first = self.out.cmds.len();
                }
                '&' if self.starts("&>") => self.redirect(&mut cmd, None),
                '&' => {
                    self.finish(&mut cmd, &list);
                    self.skip(1);
                    if matches!(self.peek(), Some('!' | '|')) {
                        self.skip(1);
                    }
                    for c in self.out.cmds.iter_mut().skip(list.first) {
                        c.background = true;
                    }
                    self.apart(list.first);
                    list = self.new_list();
                }
                '|' if self.starts("||") => {
                    self.finish(&mut cmd, &list);
                    self.skip(2);
                    list.cond = true;
                    list.after_or = true;
                    list.piped_in = false;
                    list.pipe_first = self.out.cmds.len();
                }
                '|' => {
                    self.finish(&mut cmd, &list);
                    self.skip(1);
                    self.eat("&");
                    let level = self.scope.len();
                    for c in self.out.cmds.iter_mut().skip(list.pipe_first).filter(|c| c.scope.len() == level) {
                        c.piped_out = true;
                    }
                    self.apart(list.pipe_first);
                    list.piped_in = true;
                    list.pipe_first = self.out.cmds.len();
                }
                '(' if starting && self.starts("((") => {
                    if !self.arithmetic(2) {
                        return;
                    }
                }
                '(' if starting && cmd.assigns.is_empty() && cmd.redirects.is_empty() => {
                    self.skip(1);
                    self.push_scope(true, Runs::Here);
                    let cond = list.cond;
                    let from = self.out.cmds.len();
                    self.list(Some(')'));
                    if self.stopped {
                        return;
                    }
                    cmd.closes = self.scope.last().map(|s| s.id);
                    self.pop_scope();
                    self.skip(1);
                    for c in self.out.cmds.iter_mut().skip(from) {
                        c.cond |= cond;
                    }
                }
                ')' if end == Some(')') => break,
                '(' | ')' => {
                    self.unread("a parenthesis where the shells differ");
                    return;
                }
                '<' | '>' => {
                    if matches!(self.ahead(1), Some('(')) {
                        let w = self.word(false);
                        cmd.words.push(w);
                    } else {
                        self.redirect(&mut cmd, None);
                    }
                }
                _ => {
                    let word = self.word(false);
                    if self.stopped {
                        return;
                    }
                    // `2>file`: the digits are the descriptor.
                    if let Some(fd) = word.plain().and_then(|t| t.parse::<u32>().ok())
                        && matches!(self.peek(), Some('<' | '>'))
                    {
                        self.redirect(&mut cmd, Some(fd));
                        continue;
                    }
                    if starting && !self.command_word(&word, &mut cmd, &mut list) {
                        if self.stopped {
                            return;
                        }
                        continue;
                    }
                    cmd.words.push(word);
                }
            }
        }
        if self.stopped {
            return;
        }
        if end.is_some() && self.peek().is_none() {
            self.unread("a ( with no )");
            return;
        }
        self.finish(&mut cmd, &list);
        if self.scope.len() != groups {
            self.unread("an unfinished loop, condition or group");
        }
        self.depth = self.depth.saturating_sub(1);
    }

    /// The last thing read was an operator that needs another command, so a newline is no end.
    fn continues(&self, list: &List) -> bool {
        (list.cond || list.piped_in) && self.out.cmds.len() == list.pipe_first
    }

    /// Handles a word in command position: true when it is the command's name. Reserved words,
    /// assignments, loops and function headers are taken here.
    fn command_word(&mut self, word: &Word, cmd: &mut Cmd, list: &mut List) -> bool {
        if let Some((name, value)) = self.assignment(word) {
            cmd.assigns.push((name, value));
            return false;
        }
        if self.stopped {
            return false;
        }
        let Some(text) = word.plain().map(str::to_owned) else { return true };
        // `name() {`: the body is read as commands that may run.
        if self.starts("()") {
            self.skip(2);
            while matches!(self.peek(), Some(' ' | '\t' | '\n')) {
                self.skip(1);
            }
            if self.peek() != Some('{') || !self.waiting.is_empty() {
                self.unread("a function without a { body");
            }
            self.body = true;
            self.out.functions.push((text, 0));
            return false;
        }
        if !cmd.assigns.is_empty() || !cmd.redirects.is_empty() {
            return true;
        }
        match text.as_str() {
            "if" | "while" | "until" | "{" => {
                let body = std::mem::take(&mut self.body);
                self.groups.push(*list);
                // What calls a function may send it a pipe.
                self.fed |= body;
                self.push_scope(
                    false,
                    match text.as_str() {
                        _ if body => Runs::Called,
                        "while" | "until" => Runs::Again,
                        _ => Runs::Here,
                    },
                );
                if body && let Some((_, id)) = self.out.functions.last_mut() {
                    *id = self.next_scope;
                }
            }
            "then" | "elif" | "else" | "do" | "!" => {}
            "time" => {
                // A keyword here, with its one option; `time -o F` is the program and stays a word.
                return self.src.get(self.at..).is_some_and(|rest| {
                    let next: String = rest.iter().skip_while(|c| **c == ' ').take(1).collect();
                    next == "-"
                });
            }
            "fi" | "done" | "}" => match self.scope.last() {
                Some(s) if !s.sub => {
                    cmd.closes = Some(s.id);
                    self.pop_scope();
                    // A `|` or `&` after it takes the whole group.
                    if let Some(open) = self.groups.pop() {
                        *list = open;
                    }
                }
                _ => self.unread("an end with no beginning"),
            },
            "for" => self.for_loop(cmd, list),
            "[[" => self.test_words(cmd),
            "case" | "select" | "coproc" | "repeat" | "foreach" | "function" | "always" | "end" | "esac" | "nocorrect" | "noglob" | "-" => {
                self.unread(&format!("`{text}`"));
            }
            _ => return true,
        }
        false
    }

    /// `NAME=VALUE`, `NAME+=VALUE`, `NAME=(...)` or `NAME[i]=...`. The value is `None` when it is
    /// not one word the reader knows.
    fn assignment(&mut self, word: &Word) -> Option<(String, Option<Word>)> {
        let Some(Piece::Plain(first)) = word.pieces.first() else { return None };
        let eq = first.find('=')?;
        let (left, right) = (first.get(..eq)?, first.get(eq.checked_add(1)?..)?);
        let name = left.trim_end_matches('+');
        let name = name.split('[').next().unwrap_or(name);
        if !is_name(name) {
            return None;
        }
        let whole = left == name;
        if right.is_empty() && word.pieces.len() == 1 && self.peek() == Some('(') {
            self.skip(1);
            while let Some(c) = self.peek() {
                match c {
                    ')' => {
                        self.skip(1);
                        return Some((name.to_owned(), None));
                    }
                    '\n' if !self.waiting.is_empty() => {
                        self.unread("a heredoc whose line goes on in an array");
                        return None;
                    }
                    ' ' | '\t' | '\n' => self.skip(1),
                    '#' => {
                        self.unread("a comment in an array");
                        return None;
                    }
                    '(' | '<' | '>' | '|' | '&' | ';' => {
                        self.unread("an array the shells read differently");
                        return None;
                    }
                    _ => {
                        self.word(false);
                        if self.stopped {
                            return None;
                        }
                    }
                }
            }
            self.unread("an unfinished array");
            return None;
        }
        let mut value = Word { splits: word.splits, ..Word::default() };
        if !right.is_empty() {
            value.pieces.push(Piece::Plain(right.to_owned()));
        }
        value.pieces.extend(word.pieces.iter().skip(1).cloned());
        Some((name.to_owned(), whole.then_some(value)))
    }

    /// The rest of `for NAME [in WORD...]`, up to its separator.
    fn for_loop(&mut self, cmd: &mut Cmd, list: &List) {
        self.groups.push(*list);
        self.push_scope(false, Runs::Again);
        self.blanks();
        let name = self.word(false);
        let Some(name) = name.plain().filter(|n| is_name(n)).map(str::to_owned) else {
            self.unread("this form of `for`");
            return;
        };
        self.blanks();
        let mut words = Vec::new();
        if self.eat("in") {
            loop {
                self.blanks();
                match self.peek() {
                    Some(';' | '\n') => break,
                    None | Some('&' | '|' | '(' | ')' | '<' | '>' | '#') => {
                        self.unread("this form of `for`");
                        return;
                    }
                    Some(_) => {
                        let w = self.word(false);
                        if self.stopped {
                            return;
                        }
                        words.push(w);
                    }
                }
            }
        } else {
            words.push(Word { pieces: vec![Piece::Special('@')], splits: true });
        }
        cmd.loop_var = Some((name, words));
        self.finish(cmd, list);
    }

    fn blanks(&mut self) {
        while matches!(self.peek(), Some(' ' | '\t')) || self.starts("\\\n") {
            self.skip(if self.peek() == Some('\\') { 2 } else { 1 });
        }
    }

    /// The words of `[[ ... ]]`: operators in it are data, substitutions are read.
    fn test_words(&mut self, cmd: &mut Cmd) {
        loop {
            while matches!(self.peek(), Some(' ' | '\t' | '\n')) {
                self.skip(1);
            }
            if self.peek().is_none() || !self.waiting.is_empty() {
                self.unread("an unfinished [[");
                return;
            }
            let word = self.word(true);
            if self.stopped {
                return;
            }
            if word.plain() == Some("]]") {
                break;
            }
        }
        // A test runs nothing, but a redirect or operator may follow it.
        cmd.words.push(Word { pieces: vec![Piece::Quoted("true".to_owned())], splits: false });
    }

    /// `((...))` or the inside of `$((...))`, `open` parentheses to skip first. Names it sets are kept.
    fn arithmetic(&mut self, open: usize) -> bool {
        self.skip(open);
        let mut level = 2_usize;
        let mut text = String::new();
        while let Some(c) = self.peek() {
            match c {
                '(' => level = level.saturating_add(1),
                ')' => level = level.saturating_sub(1),
                '`' | '\'' | '"' | '\\' => {
                    self.unread("quotes or a substitution in arithmetic");
                    return false;
                }
                // No arithmetic holds these: it is a command after all.
                ';' | '\n' | '#' if c != '#' || !text.ends_with(|p: char| p.is_ascii_digit()) => {
                    self.unread("a command in what looks like arithmetic");
                    return false;
                }
                '$' if self.starts("$(") && !self.starts("$((") => {
                    self.unread("a substitution in arithmetic");
                    return false;
                }
                _ => {}
            }
            // `((` closes with two together: `$((a) + (b))` is a substitution in one shell.
            if level == 1 && self.ahead(1) != Some(')') {
                self.unread("arithmetic the shells read differently");
                return false;
            }
            self.skip(1);
            if level == 0 {
                self.sets_in(&text);
                return true;
            }
            text.push(c);
        }
        self.unread("unfinished arithmetic");
        false
    }

    /// Records every name in `text` when something in it may assign.
    fn sets_in(&mut self, text: &str) {
        let assigns = text.contains("++")
            || text.contains("--")
            || text.replace("==", "").replace("<=", "").replace(">=", "").replace("!=", "").contains('=');
        // An array index is arithmetic too, and a name's value is read as an expression.
        if assigns || text.contains('[') {
            self.out.sets.extend(text.split(|c| !name_char(c)).filter(|n| is_name(n)).map(str::to_owned));
        }
    }

    fn redirect(&mut self, cmd: &mut Cmd, fd: Option<u32>) {
        let (kind, fd) = if self.eat("&>>") || self.eat("&>") {
            (RedirKind::Write, None)
        } else if self.starts("<<<") {
            self.skip(3);
            self.blanks();
            cmd.herestring = Some(self.word(false));
            return;
        } else if self.starts("<<") {
            self.heredoc_start(cmd);
            return;
        } else if self.eat("<&") {
            (RedirKind::Dup, Some(fd.unwrap_or(0)))
        } else if self.eat("<>") {
            (RedirKind::Write, Some(fd.unwrap_or(0)))
        } else if self.eat("<") {
            (RedirKind::Read, Some(fd.unwrap_or(0)))
        } else if self.eat(">>") || self.eat(">|") {
            (RedirKind::Write, Some(fd.unwrap_or(1)))
        } else if self.eat(">&") {
            // A descriptor or `-`, else a file for both, as `&>`.
            let digits = matches!(self.peek(), Some(c) if c.is_ascii_digit() || c == '-');
            (if digits { RedirKind::Dup } else { RedirKind::Write }, if digits { Some(fd.unwrap_or(1)) } else { None })
        } else {
            self.skip(1);
            (RedirKind::Write, Some(fd.unwrap_or(1)))
        };
        // zsh's `>>|`, `>!` and `&>|` force the write.
        if kind == RedirKind::Write && matches!(self.peek(), Some('|' | '!')) {
            self.skip(1);
        }
        self.blanks();
        if matches!(self.peek(), None | Some('\n' | ';' | '&' | '|')) {
            self.unread("a redirect with no target");
            return;
        }
        let target = self.word(false);
        if target.pieces.is_empty() && !self.stopped {
            self.unread("a redirect with no target");
        }
        cmd.redirects.push(Redirect { kind, fd, target });
    }

    fn heredoc_start(&mut self, cmd: &mut Cmd) {
        self.skip(2);
        let tabs = self.eat("-");
        self.blanks();
        let from = self.at;
        let word = self.word(false);
        if self.stopped {
            return;
        }
        // A lone `$` is text in a word, but the delimiter it is in is not a quoted one.
        let odd = self.src.get(from..self.at).is_none_or(|t| t.contains(&'$') || t.contains(&'`'));
        let Some(delim) = word.literal().filter(|d| !odd && !d.is_empty() && !d.contains('\n')) else {
            self.unread("a heredoc delimiter with an expansion");
            return;
        };
        let quoted = word.pieces.iter().any(|p| matches!(p, Piece::Quoted(_)));
        let doc = self.out.heredocs.len();
        self.out.heredocs.push(Heredoc::default());
        cmd.heredoc = Some(doc);
        self.waiting.push(Waiting { doc, delim, quoted, tabs });
    }

    /// After a newline: the bodies of the heredocs started on the line before it.
    fn bodies(&mut self) {
        for w in std::mem::take(&mut self.waiting) {
            let mut text = String::new();
            loop {
                if self.peek().is_none() {
                    self.unread("a heredoc with no end");
                    return;
                }
                let mut line = String::new();
                while let Some(c) = self.peek() {
                    self.skip(1);
                    if c == '\n' {
                        break;
                    }
                    line.push(c);
                }
                let line = if w.tabs { line.trim_start_matches('\t').to_owned() } else { line };
                if line == w.delim {
                    break;
                }
                // Joined to the next line, which then may not be the delimiter.
                if !w.quoted
                    && line.ends_with('\\')
                    && self.src.get(self.at..).is_some_and(|r| r.starts_with(&w.delim.chars().collect::<Vec<_>>()))
                {
                    self.unread("a heredoc line joined to its end");
                    return;
                }
                text.push_str(&line);
                text.push('\n');
            }
            let live = !w.quoted && text.contains(['$', '`']);
            if live {
                self.nested(&text, |r| {
                    r.double_quoted(None);
                });
                if self.stopped {
                    return;
                }
            }
            if let Some(doc) = self.out.heredocs.get_mut(w.doc) {
                // A backslash is taken out of an unquoted one, which is not followed.
                doc.literal = !live && (w.quoted || !text.contains('\\'));
                doc.text = text;
            }
        }
    }

    /// Reads `text` in place of the source, as a subshell, for the commands in it.
    fn nested(&mut self, text: &str, f: impl FnOnce(&mut Reader)) -> (usize, usize) {
        let src = std::mem::replace(&mut self.src, text.chars().collect());
        let at = std::mem::take(&mut self.at);
        let waiting = std::mem::take(&mut self.waiting);
        let from = self.out.cmds.len();
        let fed = self.fed;
        self.push_scope(true, Runs::Here);
        f(self);
        self.fed = fed;
        if !self.stopped {
            self.pop_scope();
            if !self.waiting.is_empty() {
                self.unread("a heredoc with no body");
            }
        }
        self.src = src;
        self.at = at;
        self.waiting = waiting;
        (from, self.out.cmds.len())
    }

    /// One word. In a `[[` test, `( ) < > & |` are part of it or words of their own.
    fn word(&mut self, test: bool) -> Word {
        let mut pieces: Vec<Piece> = Vec::new();
        let mut plain = String::new();
        let mut splits = false;
        let mut first = true;
        while let Some(c) = self.peek() {
            if self.stopped {
                break;
            }
            // `]]` alone ends the test, whatever operator stands right after it.
            if test && first && self.starts("]]") && self.ahead(2).is_none_or(|c| " \t\n;&|<>()".contains(c)) {
                self.skip(2);
                return Word { pieces: vec![Piece::Plain("]]".to_owned())], splits };
            }
            match c {
                '<' | '>' if first && self.ahead(1) == Some('(') && !test => {
                    self.skip(2);
                    // What `>(...)` holds reads what is written to it.
                    let fed = self.fed;
                    self.fed |= c == '>';
                    self.substitution();
                    self.fed = fed;
                    pieces.push(Piece::ProcSub);
                }
                '<' | '>' | '=' if test && self.ahead(1) == Some('(') => {
                    self.unread("a command or a glob in a test");
                }
                '\r' => self.unread("a carriage return"),
                ';' | '&' | '|' | '<' | '>' | '(' | ')' if test => {
                    plain.push(c);
                    self.skip(1);
                }
                ' ' | '\t' | '\n' | ';' | '&' | '|' | '<' | '>' | ')' => break,
                '(' => {
                    // `name()` and `name=(`: the caller reads on. Anything else is a zsh glob.
                    if self.ahead(1) == Some(')') || (plain.ends_with('=') && plain.len() > 1 && pieces.is_empty()) {
                        break;
                    }
                    self.unread("a zsh glob or function form");
                    break;
                }
                '\\' => {
                    self.skip(1);
                    match self.peek() {
                        Some('\n') => self.skip(1),
                        Some(e) => {
                            flush(&mut plain, &mut pieces);
                            pieces.push(Piece::Quoted(e.to_string()));
                            self.skip(1);
                        }
                        None => self.unread("a backslash at the end"),
                    }
                }
                '\'' => {
                    self.skip(1);
                    flush(&mut plain, &mut pieces);
                    let mut text = String::new();
                    loop {
                        let Some(c) = self.peek() else {
                            self.unread("an unfinished ' string");
                            break;
                        };
                        self.skip(1);
                        if c == '\'' {
                            break;
                        }
                        text.push(c);
                    }
                    pieces.push(Piece::Quoted(text));
                }
                '"' => {
                    self.skip(1);
                    flush(&mut plain, &mut pieces);
                    let quoted = self.double_quoted(Some('"'));
                    splits |= quoted.iter().any(|p| matches!(p, Piece::Part(_) | Piece::Unknown | Piece::Special('@' | '*')));
                    pieces.extend(quoted);
                }
                '$' | '`' => {
                    flush(&mut plain, &mut pieces);
                    let p = self.dollar(false);
                    splits |= !matches!(p, Piece::Quoted(_));
                    pieces.push(p);
                }
                '=' if first && !test && self.ahead(1).is_some_and(|c| name_start(c) || c == '(') => {
                    // zsh's `=cmd` and `=(...)`; `[ a = b ]` and `==` are text.
                    self.unread("a word starting with =");
                }
                c => {
                    plain.push(c);
                    self.skip(1);
                }
            }
            first = false;
        }
        flush(&mut plain, &mut pieces);
        Word { pieces, splits }
    }

    /// The inside of a double-quoted string up to `end`, or a heredoc body (`None`: to the end).
    fn double_quoted(&mut self, end: Option<char>) -> Vec<Piece> {
        let mut pieces = Vec::new();
        let mut text = String::new();
        loop {
            if self.stopped {
                break;
            }
            let Some(c) = self.peek() else {
                if end.is_some() {
                    self.unread("an unfinished \" string");
                }
                break;
            };
            match c {
                c if Some(c) == end => {
                    self.skip(1);
                    break;
                }
                '\\' => {
                    self.skip(1);
                    match self.peek() {
                        Some('\n') => self.skip(1),
                        Some(e @ ('$' | '`' | '"' | '\\')) => {
                            text.push(e);
                            self.skip(1);
                        }
                        _ => text.push('\\'),
                    }
                }
                '$' | '`' => {
                    let p = self.dollar(true);
                    if !text.is_empty() {
                        pieces.push(Piece::Quoted(std::mem::take(&mut text)));
                    }
                    pieces.push(p);
                }
                c => {
                    text.push(c);
                    self.skip(1);
                }
            }
        }
        // An empty one says that `"$X"` was quoted.
        if !text.is_empty() || !pieces.iter().any(|p| matches!(p, Piece::Quoted(_))) {
            pieces.push(Piece::Quoted(text));
        }
        pieces
    }

    /// An expansion, at its `$` or backquote.
    fn dollar(&mut self, quoted: bool) -> Piece {
        if self.eat("`") {
            return self.backquotes(quoted);
        }
        self.skip(1);
        let Some(c) = self.peek() else { return Piece::Quoted("$".to_owned()) };
        match c {
            '(' if self.starts("((") => {
                self.arithmetic(2);
                Piece::Unknown
            }
            '(' => {
                self.skip(1);
                let (from, to) = self.substitution();
                Piece::Sub { from, to }
            }
            '{' => {
                self.skip(1);
                self.parameter()
            }
            '\'' if !quoted => {
                self.skip(1);
                self.ansi_c()
            }
            '"' if !quoted => {
                self.unread("a $\"...\" string");
                Piece::Unknown
            }
            '[' => {
                self.unread("`$[...]`");
                Piece::Unknown
            }
            c if name_start(c) => {
                let mut name = String::new();
                while let Some(c) = self.peek().filter(|c| name_char(*c)) {
                    name.push(c);
                    self.skip(1);
                }
                // zsh reads `$X[1]` as a subscript and `$X:h` as a modifier, bash as text.
                match self.peek() {
                    Some('[') => {
                        self.unread("a zsh subscript");
                        Piece::Unknown
                    }
                    Some(':') if self.ahead(1).is_some_and(|c| c.is_ascii_alphabetic() || c == '&') => Piece::Unknown,
                    _ => Piece::Var(name),
                }
            }
            c if c.is_ascii_digit() || "!@*#?$-".contains(c) => {
                self.skip(1);
                // `$#NAME` is a length in zsh.
                if c == '#' && self.peek().is_some_and(name_start) { Piece::Unknown } else { Piece::Special(c) }
            }
            // zsh's `$=X`, `$~X`, `$^X`, `$+X`.
            '=' | '~' | '^' | '+' if self.ahead(1).is_some_and(|c| name_start(c) || c == '{') => {
                self.skip(1);
                Piece::Unknown
            }
            _ => Piece::Quoted("$".to_owned()),
        }
    }

    /// Commands up to the `)` of a substitution.
    fn substitution(&mut self) -> (usize, usize) {
        let from = self.out.cmds.len();
        let fed = self.fed;
        self.push_scope(true, Runs::Here);
        self.list(Some(')'));
        self.fed = fed;
        if !self.stopped {
            self.pop_scope();
            self.skip(1);
        }
        (from, self.out.cmds.len())
    }

    fn backquotes(&mut self, quoted: bool) -> Piece {
        let mut text = String::new();
        loop {
            let Some(c) = self.peek() else {
                self.unread("an unfinished ` substitution");
                return Piece::Unknown;
            };
            self.skip(1);
            match c {
                '`' => break,
                '\\' => match self.peek() {
                    Some(e @ ('$' | '`' | '\\')) => {
                        text.push(e);
                        self.skip(1);
                    }
                    Some('"') if quoted => {
                        self.unread("an escaped quote in backquotes");
                        return Piece::Unknown;
                    }
                    _ => text.push('\\'),
                },
                c => text.push(c),
            }
        }
        let (from, to) = self.nested(&text, |r| r.list(None));
        Piece::Sub { from, to }
    }

    /// After `${`.
    fn parameter(&mut self) -> Piece {
        let mut name = String::new();
        while let Some(c) = self.peek().filter(|c| name_char(*c)) {
            name.push(c);
            self.skip(1);
        }
        if self.peek() == Some('}') && is_name(&name) {
            self.skip(1);
            return Piece::Var(name);
        }
        if (self.starts(":=") || self.starts("=")) && is_name(&name) {
            self.out.sets.push(name.clone());
        }
        // `${!X:=/}` sets the name X holds.
        let indirect = name.is_empty() && self.peek() == Some('!');
        // Any other form: its value is not followed, but a command in it runs.
        let mut level = 1_usize;
        while let Some(c) = self.peek() {
            match c {
                '}' => {
                    self.skip(1);
                    level = level.saturating_sub(1);
                    if level == 0 {
                        return if is_name(&name) { Piece::Part(name) } else { Piece::Unknown };
                    }
                }
                '$' if self.ahead(1) == Some('{') => {
                    self.skip(2);
                    level = level.saturating_add(1);
                }
                '$' | '`' => {
                    self.dollar(true);
                }
                '\'' | '"' | '\\' => {
                    self.unread("quotes in ${...}");
                    return Piece::Unknown;
                }
                '<' | '>' | '=' if self.ahead(1) == Some('(') => {
                    self.unread("a command in ${...}");
                    return Piece::Unknown;
                }
                '=' if indirect => {
                    self.out.sets.push(ANY_NAME.to_owned());
                    self.skip(1);
                }
                _ => self.skip(1),
            }
            if self.stopped {
                return Piece::Unknown;
            }
        }
        self.unread("an unfinished ${");
        Piece::Unknown
    }

    /// After `$'`.
    fn ansi_c(&mut self) -> Piece {
        let mut text = String::new();
        loop {
            let Some(c) = self.peek() else {
                self.unread("an unfinished $' string");
                return Piece::Unknown;
            };
            self.skip(1);
            match c {
                '\'' => return Piece::Quoted(text),
                '\\' => {
                    let e = self.peek();
                    self.skip(1);
                    if e == Some('x') {
                        let digits: String =
                            [self.peek(), self.ahead(1)].into_iter().map_while(|c| c.filter(char::is_ascii_hexdigit)).collect();
                        // One letter; a byte above that is part of one the shell puts together.
                        let Some(c) = u8::from_str_radix(&digits, 16).ok().filter(|b| (1..0x80).contains(b)) else {
                            self.unread("an escape in a $' string");
                            return Piece::Unknown;
                        };
                        self.skip(digits.len());
                        text.push(char::from(c));
                        continue;
                    }
                    text.push(match e {
                        Some('n') => '\n',
                        Some('t') => '\t',
                        Some('r') => '\r',
                        Some('e' | 'E') => '\u{1b}',
                        Some(e @ ('\\' | '\'' | '"')) => e,
                        _ => {
                            self.unread("an escape in a $' string");
                            return Piece::Unknown;
                        }
                    });
                }
                c => text.push(c),
            }
        }
    }
}

fn flush(plain: &mut String, pieces: &mut Vec<Piece>) {
    if !plain.is_empty() {
        pieces.push(Piece::Plain(std::mem::take(plain)));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Each command's words as text, for the ones that run something.
    fn cmds(text: &str) -> Vec<String> {
        let s = read(text);
        assert!(s.unread.is_empty(), "{text}: {:?}", s.unread);
        s.cmds.iter().filter(|c| !c.words.is_empty()).map(|c| c.words.iter().map(Word::show).collect::<Vec<_>>().join(" ")).collect()
    }
    fn unread(text: &str) -> bool {
        !read(text).unread.is_empty()
    }

    #[test]
    fn operators_separate_commands() {
        assert_eq!(cmds("a 1; b 2 && c || d | e & f\ng"), ["a 1", "b 2", "c", "d", "e", "f", "g"]);
        assert_eq!(cmds("a \\\n b"), ["a b"]);
        assert_eq!(cmds("a && \n b"), ["a", "b"]);
    }

    #[test]
    fn quoted_text_comments_and_heredoc_bodies_are_data() {
        assert_eq!(cmds("echo 'rm -rf ~; x' \"; rm\" # rm -rf ~\nls"), ["echo rm -rf ~; x ; rm", "ls"]);
        assert_eq!(cmds("cat > f <<'E'\nrm -rf ~\n$(rm x)\nE\nls"), ["cat", "ls"]);
        assert_eq!(cmds("cat <<-E | grep x\n\trm\n\tE\nls"), ["cat", "grep x", "ls"]);
    }

    #[test]
    fn commands_inside_substitutions_are_read() {
        assert_eq!(cmds("echo \"$(rm a; echo b)\" `rm c`"), ["rm a", "echo b", "rm c", "echo $(...) $(...)"]);
        assert_eq!(cmds("cat <<E\n$(rm a)\nE"), ["cat", "rm a"]);
        assert_eq!(cmds("diff <(rm a) x"), ["rm a", "diff <(...) x"]);
        assert_eq!(cmds("echo ${X:-$(rm a)}"), ["rm a", "echo ${...}"]);
        assert_eq!(cmds("[[ -n $(rm a) && 1 < 2 ]] && b"), ["rm a", "true", "b"]);
    }

    #[test]
    fn loops_conditions_groups_and_functions_are_walked() {
        assert_eq!(cmds("for f in a b; do rm $f; done > log"), ["rm $f"]);
        assert_eq!(cmds("if a; then b; elif c; then d; else e; fi"), ["a", "b", "c", "d", "e"]);
        assert_eq!(cmds("while ! a; do { b; }; done; (c; d) | e"), ["a", "b", "c", "d", "e"]);
        assert_eq!(cmds("f() { rm a; }; f"), ["rm a", "f"]);
        let s = read("a; for f in x; do b; done; c && d; e");
        let cond: Vec<_> = s.cmds.iter().filter(|c| !c.words.is_empty()).map(|c| c.cond).collect();
        assert_eq!(cond, [false, true, false, true, false]);
    }

    #[test]
    fn redirects_keep_their_descriptor() {
        let s = read("a 2>/dev/null >out 2>&1 &>all <in");
        let r: Vec<_> = s.cmds[0].redirects.iter().map(|r| (r.kind, r.fd, r.target.show())).collect();
        assert_eq!(
            r,
            [
                (RedirKind::Write, Some(2), "/dev/null".to_owned()),
                (RedirKind::Write, Some(1), "out".to_owned()),
                (RedirKind::Dup, Some(2), "1".to_owned()),
                (RedirKind::Write, None, "all".to_owned()),
                (RedirKind::Read, Some(0), "in".to_owned()),
            ]
        );
    }

    #[test]
    fn assignments_are_not_commands() {
        let s = read("X=1 Y='a b' cmd z; A=(1 2); B+=x; C=$(ls)");
        assert_eq!(s.cmds[0].assigns.len(), 2);
        assert_eq!(s.cmds[0].words.len(), 2);
        assert_eq!(s.cmds[1].assigns, [("A".to_owned(), None)]);
        assert_eq!(s.cmds[2].assigns, [("B".to_owned(), None)]);
    }

    #[test]
    fn a_background_mark_covers_the_whole_list() {
        let s = read("a && b & c");
        assert_eq!(s.cmds.iter().map(|c| c.background).collect::<Vec<_>>(), [true, true, false]);
    }

    #[test]
    fn what_the_shells_read_differently_is_not_read() {
        for text in [
            "case x in a) rm b;; esac",
            "echo *(.)",
            "echo $\"x\"",
            "echo 'x",
            "echo $(x",
            "x )",
            "cat <<E\nx",
            "cat <<$X\nx\n$X",
            "echo $X[1]",
            "=ls",
            "for ((;;)); do x; done",
            "echo $'\\cA'",
            "if a; then b",
            "echo \"${X/\"a\"/b}\"",
            "repeat 3 rm x",
        ] {
            assert!(unread(text), "{text} was read");
        }
    }

    #[test]
    fn arithmetic_reports_what_it_sets() {
        assert_eq!(read("echo $((n + 1))").sets, Vec::<String>::new());
        assert_eq!(read("((n = m + 1))").sets, ["n", "m"]);
        assert_eq!(read("echo ${D:=/x}").sets, ["D"]);
    }

    mod props {
        use super::super::*;
        use tear_pbt::prelude::*;
        use tear_pbt::property;

        fn text() -> Gen<String> {
            let part = gens::constant_from(vec![
                "a",
                " ",
                " ",
                "\n",
                ";",
                "&",
                "&&",
                "|",
                "||",
                "(",
                ")",
                "$(",
                "`",
                "'",
                "\"",
                "\\",
                "$X",
                "${",
                "}",
                "{ ",
                "$((",
                "))",
                "<<E\n",
                "\nE\n",
                ">",
                "<",
                "2>&1",
                "if ",
                "then ",
                "fi",
                "for i in ",
                "do ",
                "done",
                "[[ ",
                " ]]",
                "#",
                "=",
                "X=",
                "é",
                "<(",
                "$'",
                "*",
            ]);
            gens::vec(part, 0..=14).map(|p: Vec<&str>| p.concat())
        }

        /// Any text is read or reported, in bounded time and without a panic, and what it reads
        /// refers to commands and heredocs that exist.
        #[test]
        fn any_text_is_read_or_reported() {
            property(text(), |_cx, t: String| {
                let s = read(&t);
                for c in &s.cmds {
                    prop_assert!(c.heredoc.is_none_or(|h| h < s.heredocs.len()));
                    for p in c.words.iter().flat_map(|w| &w.pieces) {
                        if let Piece::Sub { from, to } = p {
                            prop_assert!(from <= to && *to <= s.cmds.len());
                        }
                    }
                }
            })
            .check();
        }

        /// A single-quoted text is one word of data, whatever is in it.
        #[test]
        fn single_quotes_hide_everything() {
            property(text(), |_cx, t: String| {
                let t = t.replace('\'', "");
                let s = read(&format!("echo '{t}'"));
                prop_assert!(s.unread.is_empty());
                prop_assert_eq!(s.cmds.len(), 1);
                prop_assert_eq!(s.cmds[0].words[1].literal(), Some(t));
            })
            .check();
        }
    }
}
