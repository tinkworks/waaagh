#!/usr/bin/env python3
"""Triage the open issues of one or more GitHub repositories: snapshot, audit, merge, apply; and
between two passes, diff and ready; and research, one measurement per pass.

Usage: triage.py snapshot OUT REPO... [--checkout OWNER/REPO=DIR]... [--settings FILE]
       triage.py audit OUT [--since YYYY-MM-DD] [--all] [--shard-size N]
       triage.py merge PLAN FRAGMENT...
       triage.py apply PLAN --snapshot OUT [--only PARTS] [--yes PLAN_ID]
       triage.py diff OLD NEW
       triage.py ready SNAPSHOT [--sent FILE [--record SESSION]]
       triage.py research SNAPSHOT --rotation FILE [--record RESULT --draft FRAGMENT]

  snapshot  read every open issue, label and milestone of each REPO (OWNER/NAME, or OWNER/* for all
            its repositories that aren't archived) into OUT/snapshot.json. --checkout names a local
            clone, whose origin default branch is read for commits that name an issue.
            --settings is a JSON file (SKILL.md, "Settings"), kept in the snapshot.
            When GitHub refuses GraphQL (an HTTP 403 naming it: Claude Code cloud sessions), it reads
            over REST into the same shape; ORCHESTRATE_GH_API=auto|rest|graphql as in _lib.sh. REST
            has no pull request that closes an issue: the repository's "partial" names that field.
  audit     find gaps; offline. Writes OUT/audit.md, overview.tsv, mechanical.json and shards/.
  merge     join plan fragments into PLAN (its folder is made); offline. The first fragment wins;
            exit 3 when two disagree.
  apply     check a plan against the snapshot and print each action and the plan's id; offline.
            With --yes PLAN_ID it writes those actions to GitHub, and no others. The id covers the
            plan, the snapshot and --only. PARTS: labels,milestones,new,issues,comments,closes.
            erk (ORCHESTRATE_ERK, default erk on PATH) scans the text of every action first (#759): a
            plan with a finding is refused. Without a working erk, or when it takes longer than
            ORCHESTRATE_ERK_TIMEOUT seconds (default 20), the check says so and --yes refuses.
  diff      what changed between two snapshots (OLD and NEW are OUT folders); offline. One line each,
            tab-separated: KIND, issue, title, detail. KIND: new (open now, not in OLD: opened or
            reopened), closed (not open any more: closed, moved or deleted), changed (its title, body or
            comments; only the count and the last three comments are in a snapshot), unblocked (what
            held it in OLD, below, is gone). A repository that only one of them has isn't compared.
  ready     the issues of SNAPSHOT that can start; offline. One line each, tab-separated: issue,
            labels, title. Held, so left out: an open blocker, or a label needs-decision,
            needs-evidence, needs-human or blocked. Epics and skip_labels issues are left out too.
            --sent FILE also leaves out each issue that FILE has and whose title, body and comments are
            the same since (a label or link alone is no change). --record SESSION adds the issues it
            prints to FILE as sent to SESSION, under a lock: run it after they were delivered.
  research  which repository of the rotation FILE (SKILL.md, "Research") to measure next: the one
            measured longest ago. Tab-separated: "skip", repository, why (an open speed issue, or not in
            SNAPSHOT); "next", repository, tool; "earlier", date, commit, result. It names one only
            when host-load.sh admits, else exit 75. --record adds the measurement in RESULT (JSON) to
            FILE, under a lock, and writes the plan fragment FRAGMENT, one new issue, only when the
            median of the runs is above the limit. FRAGMENT must not exist yet. It
            measures nothing itself and asks GitHub nothing.

Finished writes go to PLAN.applied.jsonl, so a rerun doesn't repeat them; only one run at a time can
hold that file. What can be found on GitHub (a comment, a new issue, a link) is looked for before it is
written, so a copy of a plan without that file doesn't post it twice. A finished write that a newer
snapshot shows undone is printed as GONE, and isn't written again. Each issue is read again before it is
changed, and both issues of a link before the link is written. Exit: 0 ok | 1 a write failed | 2 usage | 3 the plan has problems, or merge
found conflicts | 4 GitHub, or the host's load, couldn't be read | 75 rate limit, or the host is too
loaded to measure: run the same command later.
"""
import argparse
import collections
import contextlib
import datetime
import fcntl
import fnmatch
import hashlib
import io
import itertools
import json
import math
import os
import pathlib
import re
import shutil
import statistics
import subprocess
import sys
import time
import urllib.parse

HERE = pathlib.Path(__file__).resolve().parent
ORCHESTRATE = pathlib.Path(os.environ.get("TRIAGE_ORCHESTRATE", HERE.parent.parent / "orchestrate/scripts"))
ERK = os.environ.get("ORCHESTRATE_ERK") or "erk"
PAUSE = float(os.environ.get("TRIAGE_PAUSE", "1.2"))
STATE_ROOT = pathlib.Path(os.environ.get("ORCHESTRATE_STATE_DIR") or pathlib.Path.home() / ".claude/orchestrate")
NO_GRAPHQL = STATE_ROOT / "gh-no-graphql"
MAX_AGE_HOURS = 24
MAX_SUB_ISSUES = 100
PARTS = ["labels", "milestones", "new", "issues", "comments", "closes"]
DEFAULTS = {
    "types": ["bug", "enhancement", "documentation", "research", "test", "ci", "performance", "verification"],
    "epic_labels": ["epic", "tracking"],
    # Set by a workflow, a worker or Dependabot; their meaning is an event, so triage never touches them.
    # Names can have the wildcards of a shell.
    "bot_labels": ["bench-regression", "ci:mac", "ci:windows", "cloud-dispatch*", "cloud-repair*", "cloud-review*",
                   "cloud-tick", "cloud-triage", "cloud-triaging", "dependencies", "docker", "fleet-pause", "github_actions",
                   "hive-*", "hive: *", "javascript", "main-red*", "orchestrate-pause", "red-from-main",
                   "route-request", "rust", "rust_toolchain_package_manager", "schedule-red", "superseded-candidate",
                   "verify-on-main"],
    # Issues a workflow opens and closes. Not schedule-red: nothing closes those by itself, so they are triaged like others.
    "skip_labels": ["main-red"],
    # An open issue with one of these is about speed or size, so research leaves its repository alone.
    "speed_labels": ["performance", "bench-regression"],
}
# Labels that scripts and lanes count on in every repository (taxonomy.md): audit puts each one that a
# repository lacks in mechanical.json, so apply makes it once the user said yes to the plan.
SHARED_LABELS = [
    {"name": "from-decision", "color": "0e8a16", "description": "Implements a recorded owner decision"},
]
# issue-close.sh refuses to close these too.
KEEP_OPEN = {"pinned", "epic", "needs-human", "needs-decision"}
CANT_START = {"blocked", "needs-decision"}
REPO = re.compile(r"^[\w.-]+/[\w.-]+$")
REF = re.compile(r"^(?:([\w.-]+(?:/[\w.-]+)?))?#([1-9]\d*)$")


class Limited(Exception):
    pass


class Failed(Exception):
    """A failed call; str() is the message cut to its first and last 300 characters (the error is often
    at the end, after other stderr output), .code the exit code of gh-read.sh when it made the call."""

    def __init__(self, msg, code=None):
        super().__init__(msg)
        self.code = code


def stop(code, *lines):
    print("triage.py:", *lines, sep=" " if len(lines) == 1 else "\n  ", file=sys.stderr)
    sys.exit(code)


# ---- GitHub


def run(args, stdin=None):
    r = subprocess.run(args, capture_output=True, text=True, input=stdin)
    if r.returncode:
        msg = (r.stderr + r.stdout).strip()
        if r.returncode == 75 or re.search(r"rate limit|HTTP 429|abuse detection", msg, re.I):
            raise Limited(msg[:300])
        short = msg if len(msg) <= 600 else f"{msg[:300]} ... {msg[-300:]}"
        raise Failed(short or f"{args[0]} exited {r.returncode}")
    return r.stdout


def gh(*args, stdin=None):
    return run(["gh", *args], stdin)


def gh_graphql(*args):
    """One GraphQL read through gh-read.sh, which says what kind of failure it was as it does for the
    shell scripts, so a refusal is the same thing to both (fall_back). One attempt, and time for every
    page of a large repository."""
    r = subprocess.run([str(ORCHESTRATE / "gh-read.sh"), "--tries", "1", "--timeout", "600", "--", *args],
                       capture_output=True, text=True)
    if r.returncode:
        said = [x for x in r.stderr.splitlines() if x.startswith("gh-read: ")]  # its last line is the outcome
        msg = said[-1] if said else r.stderr.strip()[-300:] or f"gh-read.sh exited {r.returncode}"
        if r.returncode in (6, 9) or re.search(r"rate limit|abuse detection", msg, re.I):
            raise Limited(msg)
        raise Failed(msg, r.returncode)
    return r.stdout


def documents(text):
    """`gh api --paginate` prints one JSON document per page."""
    out, at, read = [], 0, json.JSONDecoder()
    text = text.strip()
    while at < len(text):
        doc, at = read.raw_decode(text, at)
        out.append(doc)
        while at < len(text) and text[at].isspace():
            at += 1
    return out


def pages(path):
    return [x for page in documents(gh("api", "--paginate", path)) for x in page]


def send(path, method="GET", body=None):
    args = ["api", "-X", method, path] + (["--input", "-"] if body is not None else [])
    out = gh(*args, stdin=json.dumps(body) if body is not None else None)
    return json.loads(out) if out.strip() else None


# ---- snapshot

QUERY = """
query($owner:String!,$name:String!,$endCursor:String){repository(owner:$owner,name:$name){
 nameWithOwner visibility defaultBranchRef{name}
 issues(states:OPEN,first:50,after:$endCursor){totalCount pageInfo{hasNextPage endCursor} nodes{
  number title body createdAt updatedAt author{login}
  labels(first:100){totalCount nodes{name}} milestone{title}
  comments(last:3){totalCount nodes{author{login __typename} authorAssociation createdAt updatedAt body}}
  parent{number title state repository{nameWithOwner}}
  subIssues(first:100){totalCount nodes{number state repository{nameWithOwner}}}
  blockedBy(first:50){totalCount nodes{number state repository{nameWithOwner}}}
  closedByPullRequestsReferences(first:10,includeClosedPrs:true){nodes{number mergedAt repository{nameWithOwner}}}
 }}}}"""


def ref_of(node):
    return f"{node['repository']['nameWithOwner']}#{node['number']}"


def api_mode():
    """graphql or rest: what to read issues with first. ORCHESTRATE_GH_API as _lib.sh reads it, and a
    refusal it remembered (<state root>/gh-no-graphql) for 12 hours."""
    mode = os.environ.get("ORCHESTRATE_GH_API", "auto")
    if mode not in ("auto", "rest", "graphql"):
        stop(2, "ORCHESTRATE_GH_API must be auto, rest or graphql")
    if mode != "auto":
        return mode
    try:
        at = int(NO_GRAPHQL.read_text().split()[0])
    except (OSError, ValueError, IndexError):
        return "graphql"
    return "rest" if 0 <= time.time() - at < 43200 else "graphql"


def fall_back(e):
    """True, and the refusal remembered, when a failed GraphQL read may be done again over REST: GitHub
    refused GraphQL itself, as Claude Code cloud sessions do for every call. _lib.sh's orch_gh_refused
    decides, for the shell scripts and for this one."""
    if e.code is None or subprocess.run(
            ["bash", "-c", '. "$1/_lib.sh" && orch_gh_refused "$2" "$3"', "triage.py", str(ORCHESTRATE), str(e.code), str(e)],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
        return False
    print("GitHub refused GraphQL; reading over REST", file=sys.stderr)
    return True


def read_issues(repo):
    """The repository and its open issues, as GraphQL nodes, and the fields that couldn't be read."""
    if api_mode() == "graphql":
        try:
            return (*read_issues_graphql(repo), [])
        except Failed as e:
            if not fall_back(e):
                raise
    return read_issues_rest(repo)


def read_issues_graphql(repo):
    owner, name = repo.split("/")
    docs = documents(gh_graphql("api", "graphql", "--paginate", "-f", f"owner={owner}", "-f", f"name={name}",
                                "-f", f"query={QUERY}"))
    got = [d["data"]["repository"] for d in docs]
    if not got or not all(got):
        raise Failed(f"{repo}: GitHub shows no such repository")
    seen = {n["number"]: n for r in got for n in r["issues"]["nodes"]}
    if len(seen) < got[-1]["issues"]["totalCount"]:
        raise Failed(f"{repo}: read {len(seen)} of {got[-1]['issues']['totalCount']} open issues")
    return got[0], seen


# What REST has no read for: the pull requests that close an issue (closedByPullRequestsReferences).
REST_LACKS = ["merged_prs"]


def repo_of(url):
    """o/r from an API URL https://api.github.com/repos/o/r."""
    return "/".join(url.rstrip("/").split("/")[-2:])


def rest_links(path):
    return {"totalCount": None, "nodes": [
        {"number": x["number"], "state": x["state"].upper(), "repository": {"nameWithOwner": repo_of(x["repository_url"])}}
        for x in pages(path)]}


def last_comments(repo, counts):
    """{issue: its last 3 comments, oldest first} for counts, {issue: how many it has}. The repository's
    newest comments come 100 a call for all issues together: read on while a page finishes at least two
    issues, then read what is left issue by issue (one call each, so a page never costs more than it saves
    but for the last one)."""
    got, left, page = collections.defaultdict(dict), {n for n, c in counts.items() if c}, 0
    while len(left) > 1:
        page += 1
        new = send(f"repos/{repo}/issues/comments?sort=created&direction=desc&per_page=100&page={page}") or []
        before = len(left)
        for c in new:
            n = int(c["issue_url"].rstrip("/").split("/")[-1])
            if n in left:
                got[n][c["id"]] = c  # by id: a comment written meanwhile shifts the pages
                if len(got[n]) == min(3, counts[n]):
                    left.discard(n)
        if len(new) < 100 or before - len(left) < 2:
            break
    out = {n: list(cs.values())[::-1] for n, cs in got.items() if n not in left}
    for n in left:
        # One page, never --paginate: the page before the last only when the last has fewer than 3.
        path, at = f"repos/{repo}/issues/{n}/comments?per_page=100&page=", (counts[n] - 1) // 100 + 1
        out[n] = (send(f"{path}{at}") or [])[-3:]
        if len(out[n]) < 3 and at > 1:
            out[n] = ((send(f"{path}{at - 1}") or []) + out[n])[-3:]
    return out


# The repositories whose issues came with a parent_issue_url, in this run. GitHub leaves the field out of
# an issue that has no parent, so only a server that never sends it needs a read of /parent per issue.
PARENT_URLS = []


def read_issues_rest(repo):
    """The same nodes as the GraphQL query, over REST: a read per issue for its sub-issues and one for
    its blockers, each only when the issue's summary says it has any; the last comments of all issues
    together (last_comments); parents from the list of issues."""
    head = send(f"repos/{repo}")
    if not head or "full_name" not in head:
        raise Failed(f"{repo}: GitHub shows no such repository")
    full = head["full_name"]
    nodes = {}
    issues = [x for x in pages(f"repos/{full}/issues?state=open&per_page=100") if "pull_request" not in x]
    if any("parent_issue_url" in x for x in issues):
        PARENT_URLS.append(full)
    comments = last_comments(full, {x["number"]: x["comments"] for x in issues})
    for x in issues:
        n, base = x["number"], f"repos/{full}/issues/{x['number']}"
        if PARENT_URLS:  # .../repos/o/r/issues/N, null or left out
            u = (x.get("parent_issue_url") or "").rstrip("/").split("/")
            up = {"number": int(u[-1]), "repository_url": "/".join(u[:-2])} if len(u) > 4 else None
        else:
            try:
                up = send(f"{base}/parent")
            except Failed as e:
                if "HTTP 404" not in str(e):
                    raise
                up = None
        subs = (x.get("sub_issues_summary") or {}).get("total")
        # total_blocked_by counts closed blockers too (blocked_by only open ones), as GraphQL's blockedBy
        # lists them; without the summary, read the list.
        blocked = (x.get("issue_dependencies_summary") or {}).get("total_blocked_by")
        nodes[n] = {
            "number": n, "title": x["title"], "body": x["body"], "createdAt": x["created_at"],
            "updatedAt": x["updated_at"], "author": {"login": x["user"]["login"]} if x.get("user") else None,
            "labels": {"totalCount": len(x["labels"]), "nodes": [{"name": y["name"]} for y in x["labels"]]},
            "milestone": {"title": x["milestone"]["title"]} if x.get("milestone") else None,
            "comments": {"totalCount": x["comments"], "nodes": [
                {"author": {"login": c["user"]["login"], "__typename": c["user"].get("type")} if c.get("user") else None,
                 "createdAt": c["created_at"], "updatedAt": c.get("updated_at"),
                 "authorAssociation": c.get("author_association"), "body": c["body"]} for c in comments.get(n, [])]},
            "parent": {"number": up["number"], "repository": {"nameWithOwner": repo_of(up["repository_url"])}} if up else None,
            "subIssues": rest_links(f"{base}/sub_issues?per_page=100") if subs != 0 else {"totalCount": 0, "nodes": []},
            "blockedBy": rest_links(f"{base}/dependencies/blocked_by?per_page=100") if blocked != 0
            else {"totalCount": 0, "nodes": []},
            "closedByPullRequestsReferences": {"nodes": []},
        }
    found = {"nameWithOwner": full, "visibility": (head.get("visibility") or ("private" if head.get("private") else "public")).upper(),
             "defaultBranchRef": {"name": head["default_branch"]} if head.get("default_branch") else None}
    return found, nodes, REST_LACKS


def can_decide(c):
    """Whether an "Owner decision" by this comment's author counts: an OWNER or MEMBER, or the waaagh-bot
    App, which recorded decisions until 2026-12-13 (created and last edited before 2026-12-14). GraphQL
    leaves the [bot] out of an App's login."""
    if c.get("association") in ("OWNER", "MEMBER"):
        return True
    return (c.get("bot") is True and c["author"] in ("waaagh-bot", "waaagh-bot[bot]")
            and c["created"] < "2026-12-14" and (c.get("updated") or "9") < "2026-12-14")


def flatten(repo, n):
    for k in ("labels", "subIssues", "blockedBy"):
        if (n[k]["totalCount"] or 0) > len(n[k]["nodes"]):
            raise Failed(f"{repo}#{n['number']}: read {len(n[k]['nodes'])} of {n[k]['totalCount']} {k}")
    return {
        "ref": f"{repo}#{n['number']}", "repo": repo, "number": n["number"], "title": n["title"],
        "body": n["body"] or "", "created": n["createdAt"], "updated": n["updatedAt"],
        "author": (n["author"] or {}).get("login"),
        "labels": sorted(x["name"] for x in n["labels"]["nodes"]),
        "milestone": (n["milestone"] or {}).get("title"),
        "comments": n["comments"]["totalCount"],
        "last_comments": [{"author": (c["author"] or {}).get("login"), "association": c.get("authorAssociation"),
                           "bot": (c["author"] or {}).get("__typename") == "Bot", "updated": c.get("updatedAt"),
                           "created": c["createdAt"], "body": c["body"]}
                          for c in n["comments"]["nodes"]],
        "parent": ref_of(n["parent"]) if n["parent"] else None,
        "sub_issues": {ref_of(x): x["state"] for x in n["subIssues"]["nodes"]},
        "blocked_by": {ref_of(x): x["state"] for x in n["blockedBy"]["nodes"]},
        "merged_prs": [ref_of(x) for x in n["closedByPullRequestsReferences"]["nodes"] if x["mergedAt"]],
    }


def read_mentions(folder, repo, branch):
    origin = run(["git", "-C", folder, "remote", "get-url", "origin"]).strip()
    if not re.search(rf"[/:]{re.escape(repo)}(\.git)?/?$", origin, re.I):
        raise Failed(f"{folder} is a clone of {origin}, not of {repo}")
    run(["git", "-C", folder, "fetch", "-q", "origin", branch])
    out = collections.defaultdict(list)
    for line in run(["git", "-C", folder, "log", "FETCH_HEAD", "--format=%h %s"]).splitlines():
        for n in dict.fromkeys(re.findall(r"(?<![\w/])#(\d+)", line)):
            out[n].append(line.strip())
    return out


def list_repos(owner):
    """OWNER's repositories that aren't archived: `gh repo list` (GraphQL), else REST."""
    if api_mode() == "graphql":
        try:
            return [x["nameWithOwner"] for x in json.loads(
                gh_graphql("repo", "list", owner, "-L", "1000", "--no-archived", "--json", "nameWithOwner"))]
        except Failed as e:
            if not fall_back(e):
                raise
    try:
        got = pages(f"orgs/{owner}/repos?type=all&per_page=100")
    except Failed as e:
        if "HTTP 404" not in str(e):
            raise
        got = pages(f"users/{owner}/repos?type=owner&per_page=100")
    return [x["full_name"] for x in got if not x.get("archived")]


def snapshot(a):
    settings = json.loads(pathlib.Path(a.settings).read_text()) if a.settings else {}
    check_settings(settings)
    folders = {}
    for c in a.checkout:
        repo, sep, folder = c.partition("=")
        if not sep or not REPO.match(repo):
            stop(2, f"--checkout takes OWNER/REPO=DIR, not {c!r}")
        folders[repo.lower()] = folder
    names = []
    for r in a.repos:
        if r.endswith("/*") and REPO.match(r[:-1] + "x"):
            found = list_repos(r[:-2])
            if not found:
                raise Failed(f"{r}: no repositories found")
            names += found
        elif REPO.match(r):
            names.append(r)
        else:
            stop(2, f"{r!r} is not OWNER/NAME or OWNER/*")
    out = {"taken": now().isoformat(timespec="seconds"), "settings": settings, "repos": {}, "issues": {}}
    for name in dict.fromkeys(n.lower() for n in names):
        head, nodes, lacks = read_issues(name)
        repo = head["nameWithOwner"]  # GitHub's own spelling
        mentions = None
        if name in folders and head["defaultBranchRef"]:
            mentions = read_mentions(folders.pop(name), repo, head["defaultBranchRef"]["name"])
        out["repos"][repo] = {
            "public": head["visibility"] == "PUBLIC",
            "labels": {x["name"]: x["description"] for x in pages(f"repos/{repo}/labels?per_page=100")},
            "milestones": {x["title"]: {"number": x["number"], "state": x["state"], "description": x["description"]}
                           for x in pages(f"repos/{repo}/milestones?state=all&per_page=100")},
            "mentions": mentions,
            # Fields this read couldn't give: their checks are skipped, and audit.md says so.
            "partial": lacks,
        }
        for n in nodes.values():
            i = flatten(repo, n)
            out["issues"][i["ref"]] = i
        print(f"{repo}: {len(nodes)} open issues" + ("" if mentions is not None else ", no checkout")
              + (f", over REST (no {', '.join(lacks)})" if lacks else ""))
    if folders:
        stop(2, f"--checkout for a repository that isn't in the snapshot: {', '.join(sorted(folders))}")
    d = pathlib.Path(a.out)
    d.mkdir(parents=True, exist_ok=True)
    (d / "snapshot.json").write_text(json.dumps(out, indent=1))
    print(f"{len(out['issues'])} open issues in {len(out['repos'])} repositories: {d / 'snapshot.json'}")


def check_settings(s):
    repos = s.get("repos", {}) if isinstance(s, dict) else None
    if not isinstance(repos, dict) or not all(isinstance(own, dict) for own in repos.values()):
        stop(2, "settings: needs an object, and in it \"repos\" an object with one object per repository")
    every = [(k, k, v) for k, v in s.items() if k != "repos"]
    every += [(f"repos.{repo}.{k}", k, v) for repo, own in repos.items() for k, v in own.items()]
    bad = [name for name, k, _ in every if k not in DEFAULTS]
    if bad:
        stop(2, f"unknown settings: {', '.join(bad)}")
    bad = [name for name, _, v in every if not strings(v)]
    if bad:
        stop(2, f"settings that need a list of strings: {', '.join(bad)}")


def strings(v):
    return isinstance(v, list) and all(isinstance(e, str) for e in v)


def now():
    return datetime.datetime.now(datetime.timezone.utc)


class Snap:
    def __init__(self, folder):
        self.dir = pathlib.Path(folder)
        try:
            self.bytes = (self.dir / "snapshot.json").read_bytes()
        except FileNotFoundError:
            stop(2, f"no snapshot.json in {folder}; run triage.py snapshot first")
        data = json.loads(self.bytes)
        self.taken = datetime.datetime.fromisoformat(data["taken"])
        self.repos, self.issues, self.settings = data["repos"], data["issues"], data["settings"]
        self.names = {r.lower(): r for r in self.repos}
        short = collections.Counter(r.split("/")[1].lower() for r in self.repos)
        self.names.update({r.split("/")[1].lower(): r for r in self.repos if short[r.split("/")[1].lower()] == 1})

    def setting(self, repo, key):
        own = {k.lower(): v for k, v in self.settings.get("repos", {}).items()}.get(repo.lower(), {})
        return own.get(key, self.settings.get(key, DEFAULTS[key]))

    def bot_label(self, repo, name):
        return any(fnmatch.fnmatchcase(name, x) for x in self.setting(repo, "bot_labels"))

    def repo(self, name):
        """GitHub's spelling of a repository in the snapshot, else None."""
        return self.names.get((name or "").lower())

    def ref(self, text, home=None):
        """OWNER/REPO#N from '#N', 'repo#N' or 'owner/repo#N'; 'new:key' as it is; else None."""
        if str(text).startswith("new:"):
            return text
        m = REF.match(str(text))
        if not m:
            return None
        if not m[1]:
            repo = home or (next(iter(self.repos)) if len(self.repos) == 1 else None)
        else:
            repo = self.repo(m[1]) or (m[1] if "/" in m[1] else None)
        return f"{repo}#{m[2]}" if repo else None


# ---- audit

# "Part of #3" as a statement of its own. In the middle of a sentence it can say anything ("not part of #3").
PART = re.compile(r"(?im)(?:^[\s>*_-]*|[.!?]\s+)part of:?\s+([\w./-]*#\d+)(?=\W*$|[.,;:)]|\s+and\b)")
PART_PROSE = re.compile(r"(?i)\bpart of:?\s+([\w./-]*#\d+)")
BLOCK = re.compile(r"(?i)\b(?:blocked by|depends on|waits (?:on|for)|needs|after)\s+([\w./-]*#\d+)")
DECIDE = re.compile(r"(?i)\bowner (?:decides|picks|chooses|to decide)|needs an? (?:owner )?decision"
                    r"|open questions? for the owner|nobody has decided")
DONE = re.compile(r"(?i)done when|acceptance|- \[[ x]\]")


def audit(a):
    s = Snap(a.out)
    if a.since and not re.match(r"^\d{4}-\d\d-\d\d$", a.since):
        stop(2, "--since takes YYYY-MM-DD")
    found, judge, fix = collections.defaultdict(list), set(), {}

    def note(kind, i, text="", judgment=True):
        found[kind].append((i["ref"], text))
        if judgment:
            judge.add(i["ref"])

    def mech(i, why, **kw):
        it = fix.setdefault(i["ref"], {"ref": i["ref"], "why": ""})
        for k, v in kw.items():
            it[k] = it.get(k, []) + v if isinstance(v, list) else v
        it["why"] = "; ".join(x for x in (it["why"], why) if x)

    def above(i):
        """The issues above this one, nearest first, as far as the snapshot goes."""
        seen = {i["ref"]}
        while i["parent"] in s.issues and i["parent"] not in seen:
            seen.add(i["parent"])
            i = s.issues[i["parent"]]
            yield i

    skipped = {r for r, i in s.issues.items() if set(i["labels"]) & set(s.setting(i["repo"], "skip_labels"))}
    for ref, i in s.issues.items():
        if ref in skipped:
            continue
        repo, labels, body = i["repo"], set(i["labels"]), i["body"]
        has = s.repos[repo]["labels"]
        epic = bool(labels & set(s.setting(repo, "epic_labels")))
        decision = i["title"].lower().startswith("decision") or "needs-decision" in labels
        types = set(s.setting(repo, "types")) & set(has)
        # Ask only for what the repository has labels for.
        if types and not labels & types and not epic and not decision:
            note("no type", i)
        for group in ("priority", "size", "area"):
            if not any(x.startswith(group + ":") for x in has) or (group == "size" and (epic or decision)):
                continue
            n = sum(x.startswith(group + ":") for x in labels)
            if not n and not (group == "area" and "ci" in labels):
                note(f"no {group}", i)
            if n > 1 and group != "area":
                note(f"more than one {group}", i)
        opened = {t for t, m in s.repos[repo]["milestones"].items() if m["state"] == "open"}
        if not i["milestone"] and opened:
            up = next((p for p in above(i) if p["repo"] == repo and p["milestone"]), None)
            if up and up["milestone"] in opened:
                note("no milestone, parent has one", i, f"{up['milestone']} (from {up['ref']})", judgment=False)
                mech(i, f"{up['ref']} above it is in this milestone", milestone=up["milestone"])
            else:
                note("no milestone", i)
        if not i["parent"]:
            # An issue that the snapshot can't name still counts as another one.
            refs = {s.ref(x, repo) or x for x in PART.findall(body)} - {ref}
            said = {s.ref(x, repo) or x for x in PART_PROSE.findall(body)} - refs - {ref}
            live = sorted(refs & set(s.issues))
            if len(refs) == 1 and live and not said:
                note("'Part of' without a sub-issue link", i, live[0], judgment=False)
                mech(i, f"the body says 'Part of {live[0]}'", parent=live[0])
            elif live:
                note("several 'Part of'", i, " ".join(sorted(refs | said)))
            elif said & set(s.issues):
                note("'part of' within a sentence", i, " ".join(sorted(said & set(s.issues))))
        prose = ({s.ref(x, repo) for x in BLOCK.findall(body)} & set(s.issues)) - set(i["blocked_by"]) - {ref, i["parent"]}
        if prose:
            note("the body names a blocker that isn't linked", i, " ".join(sorted(prose)))
        waits = [b for b, state in i["blocked_by"].items() if state == "OPEN"]
        ready = labels & {"cloud-ready", "queued"}
        if waits and "blocked" not in labels and "blocked" in has and not epic and not ready:
            note("open blocker, no 'blocked' label", i, " ".join(waits), judgment=False)
            mech(i, f"blocked by {' '.join(waits)}, which is open", add_labels=["blocked"])
        if "blocked" in labels and not waits:
            note("'blocked' with no open blocker", i)
        if "cloud-ready" in labels and (waits or labels & CANT_START):
            note("'cloud-ready', but it can't start", i, " ".join(waits))
        if "queued" in labels and (waits or labels & CANT_START):
            note("'queued', but it can't start", i, " ".join(waits))
        if decision and "needs-decision" not in labels and "needs-decision" in has:
            note("decision without 'needs-decision'", i)
        if DECIDE.search(body) and not decision and not any(
                c["body"].startswith("Owner decision (") and can_decide(c) for c in i["last_comments"]):
            note("decision lead, no 'needs-decision'", i)
        if not epic and not decision and not DONE.search(body):
            note("no 'Done when'", i, judgment=False)
        if i["sub_issues"] and set(i["sub_issues"].values()) == {"CLOSED"}:
            note("every sub-issue is closed", i, f"{len(i['sub_issues'])} closed")
        num = i["number"]
        weak = re.compile(rf"(?i)(?:part of|follow-?ups? (?:to|from|of)|for|from)\s+#{num}\b")
        hits = [m for m in (s.repos[repo]["mentions"] or {}).get(str(num), []) if not weak.search(m)]
        if (hits or i["merged_prs"]) and not epic and "likely-done" not in labels:
            note("done lead: a merged change names it", i, hits[0] if hits else i["merged_prs"][0], judgment=False)
    same = collections.defaultdict(list)
    for ref, i in s.issues.items():
        same[re.sub(r"\W+", " ", i["title"].lower()).strip()].append(ref)
    for refs in same.values():
        for r in refs if len(refs) > 1 else []:
            note("same title as another open issue", s.issues[r], " ".join(x for x in refs if x != r))

    every = set(s.issues) - skipped
    if a.all:
        judge = every
    elif a.since:
        judge |= {r for r in every if s.issues[r]["created"][:10] >= a.since}

    # Shards: one repository at a time, and an epic's issues side by side where they fit.
    def key(ref):
        tops = [p["ref"] for p in above(s.issues[ref])]
        top = tops[-1] if tops else ref
        return s.issues[ref]["repo"], s.issues[top]["repo"], s.issues[top]["number"], s.issues[ref]["number"]

    order = sorted(judge, key=key)
    shards = [order[k:k + a.shard_size] for k in range(0, len(order), a.shard_size)]
    shutil.rmtree(s.dir / "shards", ignore_errors=True)
    (s.dir / "shards").mkdir()
    why = collections.defaultdict(list)
    for kind, rows in found.items():
        for ref, text in rows:
            why[ref].append(f"{kind}: {text}" if text else kind)
    for k, refs in enumerate(shards, 1):
        rows = [{**s.issues[r], "findings": why[r],
                 "commits": (s.repos[s.issues[r]["repo"]]["mentions"] or {}).get(str(s.issues[r]["number"]), [])[:5]}
                for r in refs]
        (s.dir / "shards" / f"{k:02}.json").write_text(json.dumps(rows, indent=1))
    with open(s.dir / "overview.tsv", "w") as f:
        for ref, i in sorted(s.issues.items(), key=lambda x: (x[1]["repo"], x[1]["number"])):
            print(ref, i["milestone"] or "-", i["parent"] or "-", ",".join(i["labels"]) or "-",
                  " ".join(i["title"].split()), sep="\t", file=f)
    declare, lacks = shared_labels(s)
    (s.dir / "mechanical.json").write_text(
        json.dumps({"labels": declare, "issues": [fix[r] for r in sorted(fix)]}, indent=2))

    head = [f"{len(s.issues)} open issues in {len(s.repos)} repositories; {len(judge)} need judgment "
            f"({len(shards)} shards); {len(fix)} have a mechanical fix; {len(skipped)} belong to a bot."]
    head += [f"Shared label '{x['name']}' to make in: {', '.join(x['repos'])}." for x in declare] + lacks
    blind = [r for r, v in s.repos.items() if v["mentions"] is None]
    if blind:
        head.append(f"No checkout, so commits weren't read: {', '.join(blind)}.")
    rest = [r for r, v in s.repos.items() if "merged_prs" in v.get("partial", [])]
    if rest:
        dark = [r for r in rest if r in blind]
        head.append(f"Read over REST, which has no pull request that closes an issue: {', '.join(rest)}. "
                    "Check skipped: 'done lead' from a merged pull request"
                    + (f"; and with no checkout, the whole 'done lead' check: {', '.join(dark)}." if dark else "."))
    table = ["| Finding | Issues |", "| --- | --- |"]
    table += [f"| {k} | {len(v)} |" for k, v in sorted(found.items(), key=lambda x: -len(x[1]))]
    with open(s.dir / "audit.md", "w") as f:
        print("# Issue triage audit\n", *head, "", *table, sep="\n", file=f)
        for kind, rows in sorted(found.items(), key=lambda x: len(x[1])):
            print(f"\n## {kind} ({len(rows)})\n", file=f)
            for ref, text in rows:
                print(f"- {ref} {s.issues[ref]['title'][:100]}" + (f": {text}" if text else ""), file=f)
    print(*head, "", *table, sep="\n")


def own_labels(repo):
    """{shared name: the repository's own}, from labels.tsv in its state dir. decision.sh reads it too."""
    try:
        lines = (STATE_ROOT / repo.replace("/", "__") / "labels.tsv").read_text().splitlines()
    except FileNotFoundError:
        return {}
    rows = [x.split("\t") for x in lines]
    return {x[0]: x[1] for x in rows if len(x) > 1 and x[1]}


def shared_labels(s):
    """The labels to declare, and a line for each one that a repository's own label file must add."""
    declare, lacks = [], []
    for x in SHARED_LABELS:
        repos = []
        for repo, v in s.repos.items():
            own = own_labels(repo).get(x["name"])
            if (own or x["name"]).lower() in {n.lower() for n in v["labels"]}:
                continue
            if own:
                lacks.append(f"{repo} lacks the label '{own}', its own name for '{x['name']}': "
                             "add it to that repository's label file.")
            else:
                repos.append(repo)
        if repos:
            declare.append({**x, "repos": repos})
    return declare, lacks


# ---- diff and ready: what a recurring pass reports

HOLD = {"blocked", "needs-decision", "needs-evidence", "needs-human"}


def by_number(i):
    return i["repo"], i["number"]


def line(*fields):
    print(*(" ".join(str(f).split()) for f in fields), sep="\t")


def waits_for(i):
    """The open blockers of an issue, and its labels that hold it."""
    return sorted(b for b, state in i["blocked_by"].items() if state == "OPEN"), sorted(HOLD & set(i["labels"]))


def said(i):
    """The comments a snapshot has, without what GraphQL and REST spell differently (an App's login)."""
    return [i["comments"], [[c["created"], c["body"]] for c in i["last_comments"]]]


def fingerprint(i):
    return hashlib.sha256(json.dumps([i["title"], i["body"], said(i)]).encode()).hexdigest()[:16]


def diff(a):
    old, new = Snap(a.old), Snap(a.new)
    if old.taken > new.taken:
        stop(2, f"{a.old} was taken after {a.new}; the older snapshot goes first")
    both = set(old.repos) & set(new.repos)
    for repo in sorted(set(old.repos) ^ set(new.repos)):
        print(f"{repo}: only in {a.old if repo in old.repos else a.new}, not compared", file=sys.stderr)
    rows = collections.defaultdict(list)
    for ref, i in new.issues.items():
        if i["repo"] not in both:
            continue
        was = old.issues.get(ref)
        if not was:
            rows["new"].append((i, f"opened {i['created'][:10]}"))
            continue
        what = [k for k in ("title", "body") if was[k] != i[k]]
        more = i["comments"] - was["comments"]
        if more:
            what.append(f"{abs(more)} comment(s) {'more' if more > 0 else 'fewer'}")
        elif said(was) != said(i):
            what.append("comments")
        if what:
            rows["changed"].append((i, ", ".join(what)))
        (waited, held), (waits, holds) = waits_for(was), waits_for(i)
        # Also when only the last blocker closed: a `blocked` label that stayed is stale, and shown.
        if (waited or held) and not waits and (waited or not holds):
            rows["unblocked"].append((i, f"was: {' '.join(waited + held)}" + (f"; still labelled {' '.join(holds)}" if holds else "")))
    rows["closed"] = [(i, "") for ref, i in old.issues.items() if i["repo"] in both and ref not in new.issues]
    for kind in ("new", "closed", "changed", "unblocked"):
        for i, text in sorted(rows[kind], key=lambda x: by_number(x[0])):
            line(kind, i["ref"], i["title"], text)
    sys.stdout.flush()
    print(", ".join(f"{len(rows[k])} {k}" for k in ("new", "closed", "changed", "unblocked")), file=sys.stderr)


def read_sent(f, name):
    """The fingerprint each issue was last reported with. A line that can't be read stops the pass: to
    skip it would report its issue again."""
    text, out = f.read(), {}
    if text and not text.endswith("\n"):
        stop(3, f"{name}: the last line is cut off; complete or remove it")
    for n, row in enumerate(text.split("\n")[:-1], 1):
        x = row.split("\t")
        if len(x) != 4 or not REF.match(x[1]) or not re.fullmatch("[0-9a-f]{16}", x[2]):
            stop(3, f"{name}:{n}: not DATE, ISSUE, FINGERPRINT and SESSION, tab-separated")
        out[x[1]] = x[2]
    return out


def ready(a):
    if a.record is not None and not a.sent:
        stop(2, "--record needs --sent FILE")
    if a.record is not None and (not a.record.strip() or len(a.record.splitlines()) != 1 or "\t" in a.record):
        stop(2, "--record takes a session's name, on one line and without tabs")
    s = Snap(a.snapshot)
    can = [i for i in sorted(s.issues.values(), key=by_number) if not any(waits_for(i))
           and not set(i["labels"]) & {*s.setting(i["repo"], "epic_labels"), *s.setting(i["repo"], "skip_labels")}]

    def report(sent):
        rows = [i for i in can if sent.get(i["ref"]) != fingerprint(i)]
        for i in rows:
            line(i["ref"], ",".join(i["labels"]) or "-", i["title"])
        sys.stdout.flush()  # the list before its count, and before it is recorded
        print(f"{len(rows)} ready" + (f", {len(can) - len(rows)} more already sent" if a.sent else ""), file=sys.stderr)
        return rows

    path = pathlib.Path(a.sent) if a.sent else None
    if a.record is None and not (path and path.exists()):
        report({})
        return
    if a.record is not None:
        path.parent.mkdir(parents=True, exist_ok=True)
    # newline="": a CR stays what it is, so that a line that isn't ours is refused.
    with open(path, "r" if a.record is None else "a+", encoding="utf-8", newline="") as f:
        fcntl.flock(f, fcntl.LOCK_SH if a.record is None else fcntl.LOCK_EX)
        f.seek(0)
        rows = report(read_sent(f, path))
        if a.record is not None:
            at = now().isoformat(timespec="seconds")
            f.write("".join(f"{at}\t{i['ref']}\t{fingerprint(i)}\t{a.record}\n" for i in rows))


# ---- research: one measurement per pass

SPEED = re.compile(r"(?i)\b(?:slow(?:er|ly|ness)?|speed|faster|latency|perf|performance)\b")
COMMIT = re.compile(r"[0-9a-f]{40}")
ROTATION = ["Repository", "Tool", "Commit", "Date", "Result"]
RESULT = ("repo", "commit", "command", "machine", "unit", "limit_from")  # strings; and runs, limit


def day(text):
    try:
        return datetime.date.fromisoformat(text).isoformat() == text
    except ValueError:
        return False


def read_rotation(f, name):
    """{repository, in lower case: its rows, in order}. The table is the end of the file, because a result
    is added there. A line that can't be read stops the pass: to skip it would measure its repository again."""
    text, out, table = f.read(), {}, 0
    if text and not text.endswith("\n"):
        stop(3, f"{name}: the last line is cut off; complete or remove it")
    for n, row in enumerate(text.split("\n")[:-1], 1):
        if not table and not row.startswith("|"):
            continue
        table += 1
        x = [c.strip().replace("\\|", "|") for c in re.split(r"(?<!\\)\|", row)]
        x = x[1:-1] if len(x) == 7 and not x[0] and not x[-1] else []
        if table == 1 and x == ROTATION or table == 2 and x and all(re.fullmatch(":?-+:?", c) for c in x):
            continue
        measured = x and COMMIT.fullmatch(x[2]) and day(x[3]) and x[4] not in ("", "-")
        if table < 3 or not x or not REPO.match(x[0]) or not x[1] or not (measured or x[2:] == ["-"] * 3):
            stop(3, f"{name}:{n}: not a row of | {' | '.join(ROTATION)} | (SKILL.md, \"Research\")")
        out.setdefault(x[0].lower(), []).append({**dict(zip(("repo", "tool", "commit", "date", "result"), x)), "line": n})
    if not out:
        stop(3, f"{name}: no repository in the rotation (SKILL.md, \"Research\")")
    return out


def speed_issue(s, repo):
    """The first open issue of a repository that is about speed: by its label, or by its title."""
    for i in sorted(s.issues.values(), key=by_number):
        if i["repo"] == repo and (set(i["labels"]) & set(s.setting(repo, "speed_labels")) or SPEED.search(i["title"])):
            return i
    return None


def admitted():
    """Stops unless host-load.sh admits. Without --lag-admit: a number taken on a busy host is no number."""
    try:
        r = subprocess.run([str(ORCHESTRATE / "host-load.sh"), "--top", "0"], capture_output=True, text=True)
    except OSError as e:
        stop(4, f"host-load.sh can't run, so nothing is measured: {e}")
    if r.returncode in (3, 4):
        stop(75, "host-load.sh holds, so nothing is measured: " + " ".join(r.stdout.partition("\n")[0].split()[1:]))
    if r.returncode:
        stop(4, f"host-load.sh failed (exit {r.returncode}), so nothing is measured: {r.stderr.strip()[-300:]}")


def read_result(name):
    """A measurement, whole: an issue without its command, commit, machine or numbers can't be checked."""
    x = json.loads(pathlib.Path(name).read_text())
    if not isinstance(x, dict):
        stop(3, f"{name}: it isn't a JSON object")

    def number(v):
        return type(v) in (int, float) and math.isfinite(v) and v > 0

    bad = [f"unknown field {k!r}" for k in sorted(set(x) - {*RESULT, "runs", "limit"})]
    bad += [f"{k} needs one line of text" for k in RESULT
            if not isinstance(x.get(k), str) or not x[k].strip() or len(x[k].splitlines()) != 1]
    if not COMMIT.fullmatch(str(x.get("commit"))):
        bad.append("commit needs all 40 characters")
    if not isinstance(x.get("runs"), list) or len(x["runs"]) < 3 or not all(map(number, x["runs"])):
        bad.append("runs needs 3 numbers above 0, or more")
    if not number(x.get("limit")):
        bad.append("limit needs a number above 0")
    if bad:
        stop(3, f"{name}: nothing recorded:", *bad)
    return x


def exact(v):
    """A number with all its digits: a size in bytes has more than the 6 that :g keeps."""
    return str(int(v)) if v == int(v) else repr(v)


def middle(runs):
    """The median. Between two runs it is computed, so without the last digits that a float adds."""
    m = statistics.median(runs)
    return m if m in runs else float(f"{m:.15g}")


def draft(s, repo, tool, x, median):
    """The plan fragment for a gap."""
    unit, runs = x["unit"], ", ".join(map(exact, x["runs"]))
    fence = "`" * max(3, 1 + max(map(len, re.findall("`+", x["command"])), default=0))
    body = f"""## What

{tool}: {exact(median)} {unit}, the median of {len(x['runs'])} runs. The limit is {exact(x['limit'])} {unit} ({x['limit_from']}).

{fence}text
{x['command']}
{fence}

- Runs: {runs} {unit}
- Commit: {x['commit']}
- Machine: {x['machine']}

## Why

It is {median / x['limit']:.2f} times its limit.

## Done when

- [ ] The command's median is at most {exact(x['limit'])} {unit} on the same machine, over {len(x['runs'])} runs or more
"""
    labels = [n for n in s.setting(repo, "speed_labels") if n in s.repos[repo]["labels"] and not s.bot_label(repo, n)]
    return {"new_issues": [{
        "key": f"research-{repo.replace('/', '-').lower()}", "repo": repo,
        # "performance" is what speed_issue finds it by, in a repository without such a label.
        "title": f"performance: {tool} measures {exact(median)} {unit}, above its limit of {exact(x['limit'])} {unit}",
        "body": body, "labels": labels[:1],
        "why": f"Measured {exact(median)} {unit} at {x['commit'][:12]}, against {exact(x['limit'])} {unit} ({x['limit_from']})"}]}


def research(a):
    if (a.record is None) != (a.draft is None):
        stop(2, "--record and --draft go together")
    s = Snap(a.snapshot)
    if a.record is None:
        with open(a.rotation, encoding="utf-8", newline="") as f:
            fcntl.flock(f, fcntl.LOCK_SH)
            rotation = read_rotation(f, a.rotation)
        # Longest ago first: the "-" of one never measured sorts before a date. On one day, the order of the rows.
        for rows in sorted(rotation.values(), key=lambda rows: max((r["date"], r["line"]) for r in rows)):
            name, tool = rows[-1]["repo"], rows[-1]["tool"]
            repo = s.repo(name)
            if not repo:
                line("skip", name, "not in the snapshot, so its open issues are unknown")
                continue
            issue = speed_issue(s, repo)
            if issue:
                line("skip", repo, f"{issue['ref']} is open: {issue['title']}")
                continue
            sys.stdout.flush()
            admitted()
            line("next", repo, tool)
            for r in rows:
                if r["commit"] != "-":
                    line("earlier", r["date"], r["commit"], r["result"])
            return
        sys.stdout.flush()
        print("nothing to measure", file=sys.stderr)
        return
    x = read_result(a.record)
    with open(a.rotation, "r+", encoding="utf-8", newline="") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        rows = read_rotation(f, a.rotation).get(x["repo"].lower())
        repo = s.repo(x["repo"])
        if not rows or not repo:
            stop(3, f"{x['repo']} isn't in {a.rotation if not rows else 'the snapshot'}; nothing recorded")
        issue = speed_issue(s, repo)
        if issue:
            stop(3, f"{issue['ref']} is open for this already; nothing recorded")
        if os.path.lexists(a.draft):  # else a result without a gap would leave an old gap for merge
            stop(3, f"{a.draft} exists, from an earlier result; use another name, nothing recorded")
        median, tool = middle(x["runs"]), rows[-1]["tool"]
        gap = median > x["limit"]
        if gap:  # first: a row without its draft would hide the gap
            pathlib.Path(a.draft).write_text(json.dumps(draft(s, repo, tool, x, median), indent=2) + "\n")
        said = (f"{'gap' if gap else 'no gap'}: {exact(median)} {x['unit']}, median of {len(x['runs'])}, limit {exact(x['limit'])} "
                f"{x['unit']} ({x['limit_from']}); {x['command']}; {x['machine']}")
        cells = [repo, tool, x["commit"], now().date().isoformat(), said]
        f.seek(0, os.SEEK_END)
        f.write("| " + " | ".join(c.replace("|", "\\|") for c in cells) + " |\n")
    line("gap" if gap else "no gap", repo, f"{exact(median)} {x['unit']}", f"limit {exact(x['limit'])} {x['unit']}",
         *([a.draft] if gap else []))


# ---- merge


def merge(a):
    labels, milestones, issues, new, conflicts = {}, {}, {}, {}, []
    whys = collections.defaultdict(dict)  # {issue: its reasons, in order, each once}

    def keep(store, key, item, what, name):
        if key in store and store[key] != item:
            conflicts.append(f"{what}: two versions, kept the first ({name})")
        store.setdefault(key, item)

    for name in a.fragments:
        p = json.loads(pathlib.Path(name).read_text())
        bad = form(p)
        if bad:
            stop(3, f"{name} doesn't have the form it should:", *bad)
        for x in p.get("labels", []):
            for repo in x["repos"]:
                keep(labels, (repo.lower(), x["name"]), {**x, "repos": [repo]}, f"label {x['name']} in {repo}", name)
        for x in p.get("milestones", []):
            keep(milestones, (x["repo"].lower(), x["title"]), x, f"milestone {x['title']} in {x['repo']}", name)
        for x in p.get("new_issues", []):
            keep(new, x["key"], x, f"new issue {x['key']}", name)
        for x in p.get("issues", []):
            cur = issues.setdefault(x["ref"].lower(), {"ref": x["ref"]})
            for k in LISTS:
                if x.get(k):
                    cur[k] = sorted(set(cur.get(k, []) + x[k]))
            for k in set(x) - {"ref", "why", *LISTS}:
                if k in cur and cur[k] != x[k]:
                    conflicts.append(f"{x['ref']} {k}: kept {cur[k]!r}, dropped {x[k]!r} ({name})")
                cur.setdefault(k, x[k])
            if x.get("why"):
                whys[x["ref"].lower()][x["why"]] = None
    for key, x in issues.items():
        x["why"] = "; ".join(whys[key])
        both = set(x.get("add_labels", [])) & set(x.get("remove_labels", []))
        if both:
            conflicts.append(f"{x['ref']} adds and removes {', '.join(sorted(both))}")
    plan = {"labels": list(labels.values()), "milestones": list(milestones.values()),
            "issues": [issues[k] for k in sorted(issues)], "new_issues": list(new.values())}
    pathlib.Path(a.plan).parent.mkdir(parents=True, exist_ok=True)
    pathlib.Path(a.plan).write_text(json.dumps(plan, indent=2) + "\n")
    print(" ".join(f"{k}={len(v)}" for k, v in plan.items()))
    for c in conflicts:
        print("CONFLICT", c)
    sys.exit(3 if conflicts else 0)


# ---- check a plan

FIELDS = {
    "plan": {"labels", "milestones", "issues", "new_issues"},
    "labels": {"repos", "name", "color", "description", "why"},
    "milestones": {"repo", "title", "description", "why"},
    "issues": {"ref", "add_labels", "remove_labels", "milestone", "parent", "blocked_by", "blocks",
               "comment", "close", "move", "why"},
    "new_issues": {"key", "repo", "title", "body", "labels", "milestone", "parent", "blocked_by", "blocks", "why"},
    "close": {"as", "pr", "of", "platforms", "devices", "evidence"},
}


LISTS = ("add_labels", "remove_labels", "blocked_by", "blocks", "move")
REQUIRED = {"labels": ["repos", "name"], "milestones": ["repo", "title"], "issues": ["ref"],
            "new_issues": ["key", "title", "body"]}


def form(plan):
    """What is wrong with a plan's shape, before anything reads it."""
    if not isinstance(plan, dict):
        return ["it isn't a JSON object"]
    bad = [f"unknown field {k!r}" for k in set(plan) - FIELDS["plan"]]
    for kind in sorted(FIELDS["plan"]):
        rows = plan.get(kind, [])
        if not isinstance(rows, list) or not all(isinstance(x, dict) for x in rows):
            bad.append(f"{kind}: needs a list of objects")
            continue
        for n, x in enumerate(rows):
            where = f"{kind}[{n}] {x.get('ref') or x.get('key') or x.get('name') or x.get('title') or ''}".strip()
            bad += [f"{where}: unknown field {k!r}" for k in set(x) - FIELDS[kind]]
            bad += [f"{where}: no {k}" for k in REQUIRED[kind] if not x.get(k)]
            for k, v in x.items():
                if k in (*LISTS, "labels", "repos"):
                    ok, want = strings(v), "a list of strings"
                elif k == "close":
                    ok, want = isinstance(v, dict) and not set(v) - FIELDS["close"], "an object with " + ", ".join(sorted(FIELDS["close"]))
                else:
                    ok, want = isinstance(v, str), "a string"
                if not ok:
                    bad.append(f"{where}: {k} needs {want}")
                elif k == "close":
                    for f, e in v.items():
                        if f == "devices":
                            ok, want = strings(e), "a list of strings, each platform=evidence"
                        elif f in ("pr", "of"):
                            ok, want = type(e) in (int, str) and str(e).isdigit(), "a number"
                        else:
                            ok, want = isinstance(e, str), "a string"
                        if not ok:
                            bad.append(f"{where}: close needs {f!r} as {want}")
            if set(x.get("move", [])) - {"milestone", "parent"}:
                bad.append(f"{where}: move takes \"milestone\" and \"parent\"")
    return bad


def cycle(edges):
    """One cycle in {node: {nodes}}, as a list, or None."""
    state = {}
    for start in edges:
        if state.get(start):
            continue
        state[start], stack = 1, [(start, iter(edges[start]))]
        while stack:
            node, rest = stack[-1]
            nxt = next(rest, None)
            if nxt is None:
                state[node] = 2
                stack.pop()
            elif state.get(nxt) == 1:
                path = [x for x, _ in stack]
                return path[path.index(nxt):] + [nxt]
            elif not state.get(nxt):
                state[nxt] = 1
                stack.append((nxt, iter(edges.get(nxt, ()))))
    return None


def home(x, s):
    """The repository of a new issue, or None."""
    return s.repo(x.get("repo") or (next(iter(s.repos)) if len(s.repos) == 1 else ""))


def new_op(x, repo):
    return f"new issue {x['key']} in {repo}: {x['title']}"


def same(a, b):
    """Whether GitHub's text is the one that was posted."""
    return (a or "").replace("\r\n", "\n").strip() == (b or "").replace("\r\n", "\n").strip()


def made(i):
    return datetime.datetime.fromisoformat(i["created_at"].replace("Z", "+00:00"))


def own_issues(plan, s, ledger):
    """{new:key: ref} of the plan's new issues that an earlier run made. One whose answer was lost is
    known by its title and body in the snapshot."""
    own = {}
    for x in plan["new_issues"]:
        repo = home(x, s)
        op = new_op(x, repo)
        if op in ledger.done:
            own[f"new:{x['key']}"] = f"{repo}#{ledger.done[op]}"
        elif op in ledger.started:
            ref = next((r for r, i in s.issues.items()
                        if i["repo"] == repo and i["title"] == x["title"] and same(i["body"], x["body"])), None)
            if ref:
                own[f"new:{x['key']}"] = ref
    return own


def check(plan, s, ledger):
    """Make every reference whole, in place, and return (problems, notes, own_issues)."""
    bad, notes = form(plan), []
    if bad:
        return bad, notes, {}
    for k in FIELDS["plan"]:
        plan.setdefault(k, [])
    own = own_issues(plan, s, ledger)

    def real(ref):
        return own.get(ref, ref)

    private = {r for r, v in s.repos.items() if not v["public"]}

    def public_text(where, repo, *texts):
        for r in private if s.repos[repo]["public"] else ():
            name = rf"(?<![\w.-]){re.escape(r)}(?![\w-])|(?<![\w./-]){re.escape(r.split('/')[1])}#\d"
            if any(re.search(name, t or "", re.I) for t in texts):
                bad.append(f"{where}: names the private repository {r} in a public one")

    labels = {r: set(v["labels"]) for r, v in s.repos.items()}
    opened = {r: {t for t, m in v["milestones"].items() if m["state"] == "open"} for r, v in s.repos.items()}
    for x in plan["labels"]:
        x["repos"] = list(s.repos) if x["repos"] == ["*"] else x["repos"]
        if not re.match(r"^[0-9a-f]{6}$", x.get("color", "")) or not x.get("description"):
            bad.append(f"label {x['name']}: needs a color of 6 hex digits and a description")
        for n, name in enumerate(x["repos"]):
            repo = s.repo(name)
            if not repo:
                bad.append(f"label {x['name']}: {name} isn't in the snapshot")
                continue
            x["repos"][n] = repo
            if s.bot_label(repo, x["name"]):
                bad.append(f"label {x['name']} belongs to a bot")
            public_text(f"label {x['name']} in {repo}", repo, x["name"], x["description"])
            labels[repo].add(x["name"])
    for x in plan["milestones"]:
        repo = s.repo(x["repo"])
        if not repo:
            bad.append(f"milestone {x['title']}: {x['repo']} isn't in the snapshot")
            continue
        x["repo"] = repo
        if x["title"] in s.repos[repo]["milestones"] and x["title"] not in opened[repo]:
            bad.append(f"milestone {x['title']} in {repo} is closed; triage doesn't reopen it")
        opened[repo].add(x["title"])
        public_text(f"milestone {x['title']} in {repo}", repo, x["title"], x.get("description"))

    keys = collections.Counter(x["key"] for x in plan["new_issues"])
    bad += [f"new issue key {k} is used {n} times" for k, n in keys.items() if n > 1]

    def item(where, repo, x, added):
        if not x.get("why"):
            bad.append(f"{where}: no 'why'")
        for name in added:
            if name not in labels[repo]:
                bad.append(f"{where}: label {name!r} doesn't exist in {repo} and isn't declared")
        for name in added + x.get("remove_labels", []):
            if s.bot_label(repo, name):
                bad.append(f"{where}: label {name!r} belongs to a bot")
        if x.get("milestone") and x["milestone"] not in opened[repo]:
            bad.append(f"{where}: {repo} has no open milestone {x['milestone']!r} and none is declared")

        def whole(text):
            r = s.ref(text, repo)
            if not r or (r.startswith("new:") and r[4:] not in keys):
                bad.append(f"{where}: can't tell which issue {text!r} is")
                return text
            if r != where and not r.startswith("new:") and r not in s.issues:
                known = r.split("#")[0] in s.repos
                notes.append(f"{where} names {r}, which is " + ("not an open issue" if known else "outside the snapshot"))
            return r

        if x.get("parent"):
            x["parent"] = whole(x["parent"])
        for k in ("blocked_by", "blocks"):
            x[k] = [whole(r) for r in x.get(k, [])]
        # These two change the other issue, so it has to be one that was triaged.
        for r in x["blocks"] + [x.get("parent") or "new:"]:
            if not str(r).startswith("new:") and str(r).split("#")[0] not in s.repos:
                bad.append(f"{where}: {r} is in a repository outside the snapshot")

    seen, closed = collections.Counter(), []
    for x in plan["issues"]:
        ref = s.ref(x["ref"])
        if ref not in s.issues and f"{ref} close as {(x.get('close') or {}).get('as')}" in ledger.done:
            closed.append(x)  # by an earlier run of this plan
            continue
        if ref not in s.issues:
            bad.append(f"{x['ref']}: not an open issue in the snapshot")
            continue
        x["ref"] = ref
        seen[ref] += 1
        cur = s.issues[ref]
        repo = cur["repo"]
        if set(cur["labels"]) & set(s.setting(repo, "skip_labels")):
            bad.append(f"{ref}: a bot opens and closes this issue")
        item(ref, repo, x, x.get("add_labels", []))
        for k in ("milestone", "parent"):
            want = real(x.get(k)) if k == "parent" else x.get(k)
            if want and cur[k] and cur[k] != want and k not in x.get("move", []) and not ledger.wrote(f"{ref} {k} {x[k]}"):
                bad.append(f"{ref}: its {k} is {cur[k]!r}; say \"move\": [\"{k}\"] to change it")
        c = x.get("close")
        said = [e for v in (c or {}).values() for e in (v if isinstance(v, list) else [v])]
        public_text(ref, repo, x.get("comment"), *map(str, said))
        if c:
            need = {"fixed": "pr", "duplicate": "of", "completed": None, "not_planned": None}
            if c.get("as") not in need:
                bad.append(f"{ref}: close needs \"as\": fixed, duplicate, completed or not_planned")
                continue
            if len(str(c.get("evidence", ""))) < 20:
                bad.append(f"{ref}: close needs evidence of 20 characters or more")
            if need[c["as"]] and not str(c.get(need[c["as"]], "")).isdigit():
                bad.append(f"{ref}: close as {c['as']} needs {need[c['as']]!r}, a number in {repo}")
            keep = (set(cur["labels"]) | set(x.get("add_labels", []))) & (KEEP_OPEN | set(s.setting(repo, "epic_labels")))
            if keep or "OPEN" in cur["sub_issues"].values():
                bad.append(f"{ref}: can't close it: it has {', '.join(sorted(keep)) or 'open sub-issues'}")
    bad += [f"{r}: {n} items for one issue; merge them" for r, n in seen.items() if n > 1]
    notes += [f"{x['ref']}: an earlier run of this plan closed it (as {x['close']['as']}); nothing is left to do" for x in closed]
    plan["issues"] = [x for x in plan["issues"] if x not in closed]

    titles = {(i["repo"], i["title"].strip().lower()): r for r, i in s.issues.items()}
    for x in plan["new_issues"]:
        where = f"new:{x['key']}"
        repo = home(x, s)
        if not repo:
            bad.append(f"{where}: repository {x.get('repo')!r} isn't in the snapshot")
            continue
        x["repo"] = repo
        item(where, repo, x, x.get("labels", []))
        public_text(where, repo, x["title"], x["body"])
        t = (repo, x["title"].strip().lower())
        if t in titles and where not in own:
            bad.append(f"{where}: {titles[t]} already has this title")
        titles[t] = where
    if bad:
        return bad, notes, own

    waits = {r: {b for b, state in i["blocked_by"].items() if state == "OPEN"} for r, i in s.issues.items()}
    before = {r: set(w) for r, w in waits.items()}
    parents = {r: {i["parent"]} if i["parent"] else set() for r, i in s.issues.items()}
    kids = {r: set(i["sub_issues"]) for r, i in s.issues.items()}
    gained = collections.Counter()
    changes = {real(me): x for me, x in items(plan)}
    for me, x in changes.items():
        waits.setdefault(me, set()).update(map(real, x["blocked_by"]))
        for b in map(real, x["blocks"]):
            waits.setdefault(b, set()).add(me)
        if x.get("parent"):
            up = real(x["parent"])
            parents[me] = {up}
            if me not in kids.get(up, ()):
                kids.setdefault(up, set()).add(me)
                gained[up] += 1
    for p in gained:
        if len(kids[p]) > MAX_SUB_ISSUES:
            bad.append(f"{p} would have {len(kids[p])} sub-issues; GitHub's limit is {MAX_SUB_ISSUES}, closed ones included")
    made = set(own.values())
    for r, w in waits.items():
        x, had = changes.get(r, {}), set(s.issues[r]["labels"]) if r in s.issues else set()
        added = set(x.get("add_labels", [])) | (set() if r in made else set(x.get("labels", [])))
        left = (had | added) - set(x.get("remove_labels", []))
        if "cloud-ready" in left and (w or left & CANT_START) and (
                added & {"cloud-ready", *CANT_START} or w - before.get(r, set())):
            bad.append(f"{r}: 'cloud-ready' on an issue that can't start")
    for name, edges in (("blocked-by", waits), ("parent", parents)):
        c = cycle(edges)
        if c:
            bad.append(f"{name} cycle: {' -> '.join(c)}")
    return bad, notes, own


def items(plan):
    return [(x["ref"], x) for x in plan["issues"]] + [(f"new:{x['key']}", x) for x in plan["new_issues"]]


# ---- apply


class Skip(Exception):
    """An action that no longer applies; str() says why."""


class Ledger:
    """What earlier runs of a plan wrote: PLAN.applied.jsonl."""

    def __init__(self, path):
        self.path, self.done, self.at, self.started = path, {}, {}, set()
        self.labels = {}  # {(ref, label): the write that added it}
        for line in path.read_text().splitlines() if path.exists() else []:
            e = json.loads(line)
            if "result" in e:
                self.done[e["op"]] = e["result"]
                self.at[e["op"]] = e.get("at")  # none in a ledger from before it was written down
                ref, plus, names = e["op"].partition(" +")
                if plus and REF.match(ref):  # older ledgers have the names in the op only
                    names = e["result"] if isinstance(e["result"], list) else names.split(", ")
                    self.labels.update({(ref, n): e["op"] for n in names})
            else:
                self.started.add(e["op"])

    def wrote(self, op):
        """The finished write `op`, whatever it replaced: "(was X)" in its name comes from the snapshot
        of that run. Else None."""
        return next((d for d in self.done if d == op or d.startswith(op + " (was ")), None)

    def undone(self, op, s):
        """Whether the snapshot, which doesn't show the write, was taken after it."""
        at = self.at.get(op)
        return bool(at) and datetime.datetime.fromisoformat(at) < s.taken


class Writer:
    """Goes through a plan. Not live, it prints each action and asks GitHub nothing. Live, it does
    an action only when it is in `approved`: what the plan and the snapshot call for."""

    def __init__(self, plan, s, only, ledger, own, approved=None, fresh=False):
        self.plan, self.s, self.only, self.ledger, self.own = plan, s, only, ledger, own
        self.live, self.approved, self.fresh = approved is not None, approved, fresh
        self.done, self.errors, self.ops = dict(ledger.done), [], set()
        self.created, self.got = {}, {}
        self.texts = []  # (action, the text it posts)
        self.milestones = {(r, t): m["number"] for r, v in s.repos.items()
                           for t, m in v["milestones"].items() if m["state"] == "open"}

    def log(self, **entry):
        with open(self.ledger.path, "a") as f:
            f.write(json.dumps(entry) + "\n")
            f.flush()
            os.fsync(f.fileno())

    def do(self, op, write, find=None, show=None, seen=False):
        """One write, once. `find` looks for its result on GitHub first: an earlier run that never heard
        back, or a run of a copy of this plan, may have written it, and a second write would leave a
        second copy, or fail. `seen`: a snapshot taken after this write would show it, and this one doesn't."""
        if op in self.done and not self.fresh:
            self.finished(op, op, seen)
            return self.done[op]
        if self.live and op not in self.approved:
            print(f"  skip {op}: not in what was approved")
            return None
        self.ops.add(op)
        print(("APPLY " if self.live else "WOULD ") + op, flush=True)
        if not self.live:
            if show is not None:  # "" too: a milestone without a description still posts its title
                self.texts.append((op, show))
            for line in (show or "").splitlines():
                print("      | " + line)
            return None
        try:
            result = find() if find else None
            if result is not None:
                print("  already on GitHub, not written again")
            else:
                if find:
                    self.log(op=op)
                result = write()
                time.sleep(PAUSE)
        except Limited:
            raise
        except Skip as e:
            self.ops.discard(op)
            print(f"  skip {op}: {e}")
            return None
        except Exception as e:
            self.errors.append(f"{op}: {e}")
            print("  ERROR", e)
            return None
        result = True if result is None else result
        self.log(op=op, result=result, at=now().isoformat(timespec="seconds"))
        self.done[op] = result
        return result

    def finished(self, op, name, seen):
        """Say in a check that `name`, all or a part of the finished write `op`, is done, or was undone."""
        if not self.live and seen and self.ledger.undone(op, self.s):
            print(f"GONE  {name}: written {self.ledger.at[op]}, undone in the newer snapshot; not written again")
        elif not self.live:
            print("DONE  " + name)

    def has_labels(self, where, repo, names):
        """GitHub makes up a label it doesn't know, so each must exist, or be made before this."""
        lacks = [n for n in names if n not in self.s.repos[repo]["labels"] and f"label {n} in {repo}" not in self.done
                 and (self.live or "labels" not in self.only)]
        if lacks:
            raise Failed(f"{where}: {repo} doesn't have the label {', '.join(lacks)} yet")

    def milestone(self, where, repo, title):
        num = self.milestones.get((repo, title)) or self.done.get(f"milestone {title} in {repo}")
        if not num and (self.live or "milestones" not in self.only):
            raise Failed(f"{where}: {repo} doesn't have the milestone {title!r} yet")
        return num

    def read(self, target):
        got = send(f"repos/{target[0]}/issues/{target[1]}")
        if got.get("pull_request"):
            raise Failed(f"{target[0]}#{target[1]} is a pull request")
        if not got["repository_url"].lower().endswith(f"/repos/{target[0]}".lower()):
            raise Failed(f"{target[0]}#{target[1]} moved to another repository")
        return got

    def where(self, ref):
        """(repo, number), or None for a new issue that doesn't exist."""
        if ref.startswith("new:"):
            return self.created.get(ref[4:])
        repo, num = ref.split("#")
        return repo, int(num)

    def current(self, target):
        """The issue as this run read it, once."""
        if target not in self.got:
            self.got[target] = self.read(target)
        return self.got[target]

    def real(self, ref):
        """The issue behind new:key when an earlier run made it, else `ref`."""
        return self.own.get(ref, ref)

    def relate(self, me, x):
        cur = self.s.issues.get(self.real(me))
        old = cur and cur["parent"]

        def link(op, target, path, field, other, extra=None, seen=False):
            t, o = self.where(target), self.where(other)
            if self.live and not (t and o):
                print(f"  skip {op}: its new issue doesn't exist")
                return
            at = f"repos/{t[0]}/issues/{t[1]}/{path}" if t else ""

            def find():
                for ref, side in ((target, t), (other, o)):
                    if self.current(side)["state"] != "open" and self.real(ref) in self.s.issues:
                        raise Skip(f"{ref} closed since the snapshot")
                return next((True for x in pages(at + "?per_page=100") if x["id"] == self.current(o)["id"]), None)

            def write():
                if extra:  # replaces a parent: only the one that the plan's reader saw
                    up = send(f"repos/{o[0]}/issues/{o[1]}/parent")
                    if f"{up['repository_url'].split('/repos/')[1]}#{up['number']}".lower() != old.lower():
                        raise Failed("its parent changed since the snapshot")
                send(at, "POST", {field: self.current(o)["id"], **(extra or {})})

            self.do(op, write, find, seen=seen)

        if x.get("parent") and old != self.real(x["parent"]):
            # A new issue had no parent in the plan, so one that it has now is somebody's choice.
            move = old and not me.startswith("new:")
            op = f"{me} parent {x['parent']}"
            op = self.ledger.wrote(op) or op + (f" (was {old})" if move else "")
            if old and not move and op not in self.done:
                print(f"  skip {op}: its parent is {old} now")
            else:
                link(op, x["parent"], "sub_issues", "sub_issue_id", me, {"replace_parent": True} if move else None,
                     seen=cur is not None)
        for child, blocker in [(me, b) for b in x["blocked_by"]] + [(b, me) for b in x["blocks"]]:
            shown = self.s.issues.get(self.real(child))
            if self.real(blocker) not in (shown or {}).get("blocked_by", {}):
                link(f"{child} blocked by {blocker}", child, "dependencies/blocked_by", "issue_id", blocker,
                     seen=shown is not None)

    def comment(self, ref, path, text):
        mark = hashlib.sha256(text.encode()).hexdigest()[:8]
        return self.do(f"{ref} comment {mark}",
                       lambda: send(f"{path}/comments", "POST", {"body": text})["html_url"],
                       lambda: next((c["html_url"] for c in pages(f"{path}/comments?per_page=100")
                                     if same(c["body"], text)), None), text)

    def new_issue(self, x):
        repo, op = x["repo"], new_op(x, x["repo"])
        if "new" not in self.only and op not in self.done:
            return
        body = {"title": x["title"], "body": x["body"], "labels": x.get("labels", [])}
        self.has_labels(f"new:{x['key']}", repo, body["labels"])
        if x.get("milestone"):
            body["milestone"] = self.milestone(f"new:{x['key']}", repo, x["milestone"])

        def find():
            mine = self.own.get(f"new:{x['key']}")
            if mine:
                return self.where(mine)[1]
            # The snapshot had no open issue with this title, so one made since is this one, edited or not.
            # Newest first: read on until the page ends before the snapshot.
            for page in itertools.count(1):
                got = send(f"repos/{repo}/issues?state=all&sort=created&per_page=100&page={page}")
                for i in got:
                    if i["title"] == x["title"] and not i.get("pull_request") and (
                            same(i["body"], x["body"]) or made(i) >= self.s.taken):
                        return i["number"]
                if len(got) < 100 or made(got[-1]) < self.s.taken:
                    return None

        num = self.do(
            op,
            lambda: send(f"repos/{repo}/issues", "POST", body)["number"],
            find,
            f"labels: {', '.join(body['labels']) or '-'}; milestone: {x.get('milestone') or '-'}\n{x['body']}")
        if num:
            self.created[x["key"]] = (repo, num)

    def issue(self, x):
        ref = x["ref"]
        repo, num = self.where(ref)
        path, cur = f"repos/{repo}/issues/{num}", self.s.issues[ref]
        have, milestone = set(cur["labels"]), cur["milestone"]
        if self.live:
            now_ = self.got[(repo, num)] = self.read((repo, num))
            if now_["state"] != "open":
                print(f"  skip {ref}: closed since the snapshot")
                return
            have, milestone = {n["name"] for n in now_["labels"]}, (now_["milestone"] or {}).get("title")
        if "issues" in self.only:
            # The snapshot says what to do; GitHub's state now can only make it less.
            add = sorted(set(x.get("add_labels", [])) - set(cur["labels"]))
            # Label by label: a person may have taken away one of several that were added together.
            before = collections.defaultdict(list)
            for n in add:
                if (ref, n) in self.ledger.labels:
                    before[self.ledger.labels[ref, n]].append(n)
            for op, names in before.items():
                self.finished(op, f"{ref} +{', '.join(names)}", True)
            add = [n for n in add if (ref, n) not in self.ledger.labels]
            todo = [n for n in add if not self.live or n not in have]
            if todo:
                self.has_labels(ref, repo, todo)
                self.do(f"{ref} +{', '.join(add)}", lambda: (send(f"{path}/labels", "POST", {"labels": todo}), add)[1])
            for name in sorted(set(x.get("remove_labels", [])) & set(cur["labels"]) & have):
                self.do(f"{ref} -{name}",
                        lambda name=name: send(f"{path}/labels/{urllib.parse.quote(name, safe='')}", "DELETE") and None, seen=True)
            want = x.get("milestone")
            op = f"{ref} milestone {want}"
            wrote = self.ledger.wrote(op)
            if want and wrote and cur["milestone"] != want:
                self.finished(wrote, wrote, True)
            elif want and cur["milestone"] != want != milestone:
                if milestone != cur["milestone"]:
                    print(f"  skip {ref} milestone: changed to {milestone!r} since the snapshot")
                else:
                    new = self.milestone(ref, repo, want)
                    self.do(op + (f" (was {milestone})" if milestone else ""),
                            lambda: send(path, "PATCH", {"milestone": new}) and None)
            self.relate(ref, x)
        if "comments" in self.only and x.get("comment"):
            self.comment(ref, path, x["comment"])
        c = x.get("close")
        if not c or "closes" not in self.only:
            return
        if have & KEEP_OPEN:
            print(f"  skip {ref} close: it has {', '.join(sorted(have & KEEP_OPEN))}")
            return
        if c["as"] == "not_planned":  # issue-close.sh has no such reason
            if self.comment(ref, path, c["evidence"]) or not self.live:
                self.do(f"{ref} close as not_planned",
                        lambda: send(path, "PATCH", {"state": "closed", "state_reason": "not_planned"}) and None, seen=True)
            return
        args = [str(ORCHESTRATE / "issue-close.sh"), "--repo", repo, "--issue", str(num), "--as", c["as"],
                "--evidence", c["evidence"]]
        for k in ("pr", "of", "platforms"):
            if c.get(k):
                args += [f"--{k}", str(c[k])]
        for d in c.get("devices", []):
            args += ["--device", d]
        self.do(f"{ref} close as {c['as']}", lambda: run(args).strip(), show=" ".join(args[1:]), seen=True)

    def all(self):
        for x in self.plan["labels"] if "labels" in self.only else []:
            for repo in x["repos"]:
                if x["name"] not in self.s.repos[repo]["labels"]:
                    body = {k: x[k] for k in ("name", "color", "description")}
                    self.do(f"label {x['name']} in {repo}",
                            lambda b=body, r=repo: send(f"repos/{r}/labels", "POST", b) and None,
                            lambda b=body, r=repo: next((True for y in pages(f"repos/{r}/labels?per_page=100")
                                                         if y["name"] == b["name"]), None),
                            f"{x['color']} {x['description']}", seen=True)
        for x in self.plan["milestones"]:
            repo, op = x["repo"], f"milestone {x['title']} in {x['repo']}"
            if (repo, x["title"]) in self.milestones or ("milestones" not in self.only and op not in self.done):
                continue
            body = {"title": x["title"], "description": x.get("description", "")}
            num = self.do(op, lambda: send(f"repos/{repo}/milestones", "POST", body)["number"],
                          lambda: next((y["number"] for y in pages(f"repos/{repo}/milestones?state=all&per_page=100")
                                        if y["title"] == body["title"]), None), body["description"], seen=True)
            if num:
                self.milestones[(repo, x["title"])] = num
        for part, todo, one in (
            (None, self.plan["new_issues"], self.new_issue),
            ("new", self.plan["new_issues"], lambda x: self.relate(f"new:{x['key']}", x)),
            (None, self.plan["issues"], self.issue),
        ):
            for x in todo if part is None or part in self.only else []:
                try:
                    one(x)
                except Limited:
                    raise
                except Exception as e:
                    self.errors.append(str(e) if isinstance(e, Failed) else f"{x.get('ref') or x['key']}: {e!r}")
                    print("  ERROR", self.errors[-1])


def scan(texts):
    """(problems, why it could not be scanned) of the texts that the actions post. A problem says where
    the secret is, never the secret: an action whose own name has it is given by its first word."""
    lines, at = [], []
    for op, text in texts:
        # Split as erk counts lines: splitlines() has more line ends than \n.
        for n, line in enumerate(f"{op}\n{text}".split("\n")):
            lines.append(line)
            at.append((op, max(0, n - op.count("\n"))))  # 0: in the name, which can have line breaks
    if not lines:
        return [], None
    limit = os.environ.get("ORCHESTRATE_ERK_TIMEOUT", "")
    limit = int(limit) if re.fullmatch("[0-9]+", limit) else 20
    try:
        r = subprocess.run([ERK, "scan", "-"], capture_output=True, input=("\n".join(lines) + "\n").encode(), timeout=limit)
    except subprocess.TimeoutExpired:
        return [], f"erk scan did not finish in {limit} s"
    except OSError:
        return [], f"erk not found ({ERK}); install erk 0.1.0 or newer (https://github.com/tinkworks/erk), or set ORCHESTRATE_ERK to its path"
    if r.returncode == 0:
        return [], None
    found = re.findall(r"(?m)^-:(\d+):(\d+) (\S+) ", r.stdout.decode(errors="replace"))
    if r.returncode != 1 or not found or any(not 0 < int(f[0]) <= len(at) for f in found):
        return [], f"erk scan failed (exit {r.returncode})"
    hits = [(*at[int(line) - 1], column, kind) for line, column, kind in found]
    named = {op for op, n, _, _ in hits if n == 0}
    return [f"{op.split()[0] + ' ...' if op in named else op}: erk found what looks like a secret in "
            + (f"line {n} column {column} of its text" if n else "its name") + f" ({kind})"
            for op, n, column, kind in hits], None


def apply(a):
    only = [p for p in a.only.split(",") if p]
    if not only or set(only) - set(PARTS):
        stop(2, f"--only takes some of {','.join(PARTS)}")
    only = [p for p in PARTS if p in only]
    s = Snap(a.snapshot)
    text = pathlib.Path(a.plan).read_bytes()
    plan = json.loads(text)
    path = pathlib.Path(a.plan + ".applied.jsonl")
    lock = None
    if a.yes:  # before the ledger is read
        lock = open(path, "a")
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            stop(3, "another run is applying this plan")
    ledger = Ledger(path)
    bad, notes, own = check(plan, s, ledger)
    if bad:
        stop(3, f"{len(bad)} problem(s), nothing applied:", *bad)
    # All that this plan, this snapshot and --only call for. The id stands for it.
    whole = Writer(plan, s, only, ledger, own, fresh=True)
    with contextlib.redirect_stdout(io.StringIO()):
        whole.all()
    if whole.errors:
        stop(3, f"{len(whole.errors)} problem(s), nothing applied:", *whole.errors)
    secrets, unscanned = scan(whole.texts)
    if secrets:
        stop(3, f"{len(secrets)} problem(s), nothing applied:", *secrets)
    if unscanned and a.yes:
        stop(3, f"nothing applied, the plan was not scanned for secrets: {unscanned}")
    if unscanned:
        notes.append(f"not scanned for secrets, so --yes will refuse: {unscanned}")
    plan_id = hashlib.sha256(b"\0".join([text, s.bytes, ",".join(only).encode()])).hexdigest()[:12]
    if a.yes and a.yes != plan_id:
        stop(3, f"--yes {a.yes} is for another plan, snapshot or --only; this one is {plan_id}. Show it and ask again.")
    if a.yes and now() - s.taken > datetime.timedelta(hours=MAX_AGE_HOURS):
        stop(3, f"the snapshot is older than {MAX_AGE_HOURS} hours; take a new one, check the plan again and ask again")
    for n in notes:
        print("NOTE  ", n)
    w = Writer(plan, s, only, ledger, own, whole.ops if a.yes else None)
    code = 0
    try:
        w.all()
    except Limited as e:
        print(f"\nRate limit, stopped: {e}\nRun the same command later; finished writes aren't repeated.")
        code = 75
    print(f"\n{len(w.ops)} action(s)" + ("" if a.yes else f"; nothing written. Plan id: {plan_id}"))
    if w.errors:
        print(f"{len(w.errors)} error(s):", *w.errors, sep="\n  ")
        code = code or 1
    sys.exit(code)


def main():
    if sys.argv[1:] in (["-h"], ["--help"]):
        print(__doc__.strip())
        return
    p = argparse.ArgumentParser(prog="triage.py", usage="triage.py snapshot|audit|merge|apply|diff|ready|research ... (--help)", add_help=False)
    sub = p.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("snapshot", add_help=False)
    c.add_argument("out")
    c.add_argument("repos", nargs="+")
    c.add_argument("--checkout", action="append", default=[])
    c.add_argument("--settings")
    c = sub.add_parser("audit", add_help=False)
    c.add_argument("out")
    c.add_argument("--since")
    c.add_argument("--all", action="store_true")
    c.add_argument("--shard-size", type=int, default=30)
    c = sub.add_parser("merge", add_help=False)
    c.add_argument("plan")
    c.add_argument("fragments", nargs="+")
    c = sub.add_parser("apply", add_help=False)
    c.add_argument("plan")
    c.add_argument("--snapshot", required=True)
    c.add_argument("--only", default=",".join(PARTS))
    c.add_argument("--yes")
    c = sub.add_parser("diff", add_help=False)
    c.add_argument("old")
    c.add_argument("new")
    c = sub.add_parser("ready", add_help=False)
    c.add_argument("snapshot")
    c.add_argument("--sent")
    c.add_argument("--record")
    c = sub.add_parser("research", add_help=False)
    c.add_argument("snapshot")
    c.add_argument("--rotation", required=True)
    c.add_argument("--record")
    c.add_argument("--draft")
    a = p.parse_args()
    if a.cmd == "audit" and a.shard_size < 1:
        stop(2, "--shard-size takes a number above 0")
    # Every gh call goes through the shared pacer, as the scripts beside this one do.
    if (ORCHESTRATE / "gh-shim").is_dir() and os.environ.get("TRIAGE_PACER") != "off":
        os.environ["PATH"] = f"{ORCHESTRATE / 'gh-shim'}:{os.environ['PATH']}"
    try:
        {"snapshot": snapshot, "audit": audit, "merge": merge, "apply": apply,
         "diff": diff, "ready": ready, "research": research}[a.cmd](a)
    except Limited as e:
        stop(75, f"rate limit: {e}")
    except Failed as e:
        stop(4, str(e))
    except FileNotFoundError as e:
        stop(2, str(e))
    except (json.JSONDecodeError, KeyError) as e:
        stop(3, f"a file doesn't have the form it should: {e!r}")


if __name__ == "__main__":
    main()
