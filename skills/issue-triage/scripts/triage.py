#!/usr/bin/env python3
"""Triage the open issues of one or more GitHub repositories: snapshot, audit, merge, apply.

Usage: triage.py snapshot OUT REPO... [--checkout OWNER/REPO=DIR]... [--settings FILE]
       triage.py audit OUT [--since YYYY-MM-DD] [--all] [--shard-size N]
       triage.py merge PLAN FRAGMENT...
       triage.py apply PLAN --snapshot OUT [--only PARTS] [--yes PLAN_ID]

  snapshot  read every open issue, label and milestone of each REPO (OWNER/NAME, or OWNER/* for all
            its repositories that aren't archived) into OUT/snapshot.json. --checkout names a local
            clone, whose origin default branch is read for commits that name an issue.
            --settings is a JSON file (SKILL.md, "Settings"), kept in the snapshot.
  audit     find gaps; offline. Writes OUT/audit.md, overview.tsv, mechanical.json and shards/.
  merge     join plan fragments; offline. The first fragment wins; exit 3 when two disagree.
  apply     check a plan against the snapshot and print each action and the plan's id; offline.
            With --yes PLAN_ID it writes to GitHub. The id covers the plan's text and --only, so a
            yes to one plan can't apply another. PARTS: labels,milestones,new,issues,comments,closes.

Finished writes go to PLAN.applied.jsonl, so a rerun doesn't repeat them. Each issue is read again
before it is changed. Exit: 0 ok | 1 a write failed | 2 usage | 3 the plan has problems, or merge
found conflicts | 4 GitHub couldn't be read completely | 75 rate limit: run the same command later.
"""
import argparse
import collections
import datetime
import hashlib
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import time
import urllib.parse

HERE = pathlib.Path(__file__).resolve().parent
ORCHESTRATE = pathlib.Path(os.environ.get("TRIAGE_ORCHESTRATE", HERE.parent.parent / "orchestrate/scripts"))
PAUSE = float(os.environ.get("TRIAGE_PAUSE", "1.2"))
MAX_AGE_HOURS = 24
MAX_SUB_ISSUES = 100
PARTS = ["labels", "milestones", "new", "issues", "comments", "closes"]
DEFAULTS = {
    "types": ["bug", "enhancement", "documentation", "research", "test", "ci", "performance", "verification"],
    "epic_labels": ["epic", "tracking"],
    # Set by a workflow, a worker or Dependabot; their meaning is an event, so triage never touches them.
    "bot_labels": ["cloud-dispatch", "cloud-dispatched", "cloud-repair", "cloud-review", "cloud-tick",
                   "cloud-triage", "dependencies", "docker", "fleet-pause", "github_actions",
                   "hive-ready", "hive: in progress", "javascript", "main-red", "orchestrate-pause",
                   "route-request", "rust", "rust_toolchain_package_manager", "superseded-candidate"],
    # Issues a workflow opens and closes.
    "skip_labels": ["main-red"],
}
REPO = re.compile(r"^[\w.-]+/[\w.-]+$")
REF = re.compile(r"^(?:([\w.-]+(?:/[\w.-]+)?))?#([1-9]\d*)$")


class Limited(Exception):
    pass


class Failed(Exception):
    pass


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
        raise Failed(msg[:600] or f"{args[0]} exited {r.returncode}")
    return r.stdout


def gh(*args, stdin=None):
    return run(["gh", *args], stdin)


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
  comments(last:3){totalCount nodes{author{login} createdAt body}}
  parent{number title state repository{nameWithOwner}}
  subIssues(first:100){totalCount nodes{number state repository{nameWithOwner}}}
  blockedBy(first:50){totalCount nodes{number state repository{nameWithOwner}}}
  closedByPullRequestsReferences(first:10,includeClosedPrs:true){nodes{number mergedAt repository{nameWithOwner}}}
 }}}}"""


def ref_of(node):
    return f"{node['repository']['nameWithOwner']}#{node['number']}"


def read_issues(repo):
    owner, name = repo.split("/")
    docs = documents(gh("api", "graphql", "--paginate", "-f", f"owner={owner}", "-f", f"name={name}",
                        "-f", f"query={QUERY}"))
    got = [d["data"]["repository"] for d in docs]
    if not got or not all(got):
        raise Failed(f"{repo}: GitHub shows no such repository")
    seen = {n["number"]: n for r in got for n in r["issues"]["nodes"]}
    if len(seen) < got[-1]["issues"]["totalCount"]:
        raise Failed(f"{repo}: read {len(seen)} of {got[-1]['issues']['totalCount']} open issues")
    return got[0], seen


def flatten(repo, n):
    for k in ("labels", "subIssues", "blockedBy"):
        if n[k]["totalCount"] > len(n[k]["nodes"]):
            raise Failed(f"{repo}#{n['number']}: read {len(n[k]['nodes'])} of {n[k]['totalCount']} {k}")
    return {
        "ref": f"{repo}#{n['number']}", "repo": repo, "number": n["number"], "title": n["title"],
        "body": n["body"] or "", "created": n["createdAt"], "updated": n["updatedAt"],
        "author": (n["author"] or {}).get("login"),
        "labels": sorted(x["name"] for x in n["labels"]["nodes"]),
        "milestone": (n["milestone"] or {}).get("title"),
        "comments": n["comments"]["totalCount"],
        "last_comments": [{"author": (c["author"] or {}).get("login"), "created": c["createdAt"], "body": c["body"]}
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
            found = [x["nameWithOwner"] for x in json.loads(
                gh("repo", "list", r[:-2], "-L", "1000", "--no-archived", "--json", "nameWithOwner"))]
            if not found:
                raise Failed(f"{r}: no repositories found")
            names += found
        elif REPO.match(r):
            names.append(r)
        else:
            stop(2, f"{r!r} is not OWNER/NAME or OWNER/*")
    out = {"taken": now().isoformat(timespec="seconds"), "settings": settings, "repos": {}, "issues": {}}
    for name in dict.fromkeys(n.lower() for n in names):
        head, nodes = read_issues(name)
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
        }
        for n in nodes.values():
            i = flatten(repo, n)
            out["issues"][i["ref"]] = i
        print(f"{repo}: {len(nodes)} open issues" + ("" if mentions is not None else ", no checkout"))
    if folders:
        stop(2, f"--checkout for a repository that isn't in the snapshot: {', '.join(sorted(folders))}")
    d = pathlib.Path(a.out)
    d.mkdir(parents=True, exist_ok=True)
    (d / "snapshot.json").write_text(json.dumps(out, indent=1))
    print(f"{len(out['issues'])} open issues in {len(out['repos'])} repositories: {d / 'snapshot.json'}")


def check_settings(s):
    bad = [k for k in s if k not in DEFAULTS and k != "repos"]
    for repo, own in s.get("repos", {}).items():
        bad += [f"repos.{repo}.{k}" for k in own if k not in DEFAULTS]
    if bad:
        stop(2, f"unknown settings: {', '.join(bad)}")


def now():
    return datetime.datetime.now(datetime.timezone.utc)


class Snap:
    def __init__(self, folder):
        self.dir = pathlib.Path(folder)
        try:
            data = json.loads((self.dir / "snapshot.json").read_text())
        except FileNotFoundError:
            stop(2, f"no snapshot.json in {folder}; run triage.py snapshot first")
        self.taken = datetime.datetime.fromisoformat(data["taken"])
        self.repos, self.issues, self.settings = data["repos"], data["issues"], data["settings"]
        self.names = {r.lower(): r for r in self.repos}
        short = collections.Counter(r.split("/")[1].lower() for r in self.repos)
        self.names.update({r.split("/")[1].lower(): r for r in self.repos if short[r.split("/")[1].lower()] == 1})

    def setting(self, repo, key):
        own = {k.lower(): v for k, v in self.settings.get("repos", {}).items()}.get(repo.lower(), {})
        return own.get(key, self.settings.get(key, DEFAULTS[key]))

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

PART = re.compile(r"(?im)\bpart of\s+([\w./-]*#\d+)")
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
            refs = {s.ref(x, repo) for x in PART.findall(body)} - {ref, None}
            live = sorted(refs & set(s.issues))
            if len(refs) == 1 and live:
                note("'Part of' without a sub-issue link", i, live[0], judgment=False)
                mech(i, f"the body says 'Part of {live[0]}'", parent=live[0])
            elif live:
                note("several 'Part of'", i, " ".join(live))
        prose = ({s.ref(x, repo) for x in BLOCK.findall(body)} & set(s.issues)) - set(i["blocked_by"]) - {ref, i["parent"]}
        if prose:
            note("the body names a blocker that isn't linked", i, " ".join(sorted(prose)))
        waits = [b for b, state in i["blocked_by"].items() if state == "OPEN"]
        if waits and "blocked" not in labels and "blocked" in has and not epic:
            note("open blocker, no 'blocked' label", i, " ".join(waits), judgment=False)
            mech(i, f"blocked by {' '.join(waits)}, which is open", add_labels=["blocked"])
        if "blocked" in labels and not waits:
            note("'blocked' with no open blocker", i)
        if "cloud-ready" in labels and (waits or labels & {"blocked", "needs-decision"}):
            note("'cloud-ready', but it can't start", i, " ".join(waits))
        if DECIDE.search(body) and not decision and not any(
                c["body"].startswith("Owner decision (") for c in i["last_comments"]):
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
    (s.dir / "mechanical.json").write_text(json.dumps({"issues": [fix[r] for r in sorted(fix)]}, indent=2))

    head = [f"{len(s.issues)} open issues in {len(s.repos)} repositories; {len(judge)} need judgment "
            f"({len(shards)} shards); {len(fix)} have a mechanical fix; {len(skipped)} belong to a bot."]
    blind = [r for r, v in s.repos.items() if v["mentions"] is None]
    if blind:
        head.append(f"No checkout, so commits weren't read: {', '.join(blind)}.")
    table = ["| Finding | Issues |", "| --- | --- |"]
    table += [f"| {k} | {len(v)} |" for k, v in sorted(found.items(), key=lambda x: -len(x[1]))]
    with open(s.dir / "audit.md", "w") as f:
        print("# Issue triage audit\n", *head, "", *table, sep="\n", file=f)
        for kind, rows in sorted(found.items(), key=lambda x: len(x[1])):
            print(f"\n## {kind} ({len(rows)})\n", file=f)
            for ref, text in rows:
                print(f"- {ref} {s.issues[ref]['title'][:100]}" + (f": {text}" if text else ""), file=f)
    print(*head, "", *table, sep="\n")


# ---- merge


def merge(a):
    labels, milestones, issues, new, conflicts = {}, {}, {}, {}, []

    def keep(store, key, item, what, name):
        if key in store and store[key] != item:
            conflicts.append(f"{what}: two versions, kept the first ({name})")
        store.setdefault(key, item)

    for name in a.fragments:
        p = json.loads(pathlib.Path(name).read_text())
        for x in p.get("labels", []):
            for repo in x["repos"]:
                keep(labels, (repo.lower(), x["name"]), {**x, "repos": [repo]}, f"label {x['name']} in {repo}", name)
        for x in p.get("milestones", []):
            keep(milestones, (x["repo"].lower(), x["title"]), x, f"milestone {x['title']} in {x['repo']}", name)
        for x in p.get("new_issues", []):
            keep(new, x["key"], x, f"new issue {x['key']}", name)
        for x in p.get("issues", []):
            cur = issues.setdefault(x["ref"].lower(), {"ref": x["ref"]})
            for k in ("add_labels", "remove_labels", "blocked_by", "blocks"):
                if x.get(k):
                    cur[k] = sorted(set(cur.get(k, []) + x[k]))
            for k in set(x) - {"ref", "why", "add_labels", "remove_labels", "blocked_by", "blocks"}:
                if k in cur and cur[k] != x[k]:
                    conflicts.append(f"{x['ref']} {k}: kept {cur[k]!r}, dropped {x[k]!r} ({name})")
                cur.setdefault(k, x[k])
            cur["why"] = "; ".join(dict.fromkeys(w for w in (cur.get("why"), x.get("why")) if w))
    for x in issues.values():
        both = set(x.get("add_labels", [])) & set(x.get("remove_labels", []))
        if both:
            conflicts.append(f"{x['ref']} adds and removes {', '.join(sorted(both))}")
    plan = {"labels": list(labels.values()), "milestones": list(milestones.values()),
            "issues": [issues[k] for k in sorted(issues)], "new_issues": list(new.values())}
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


REQUIRED = {"labels": ["repos", "name"], "milestones": ["repo", "title"], "issues": ["ref"],
            "new_issues": ["key", "title", "body"]}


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


def check(plan, s):
    """Make every reference whole, in place, and return (problems, notes)."""
    bad, notes = [], []

    def fields(where, item, kind):
        for k in set(item) - FIELDS[kind]:
            bad.append(f"{where}: unknown field {k!r}")

    fields("plan", plan, "plan")
    for k in FIELDS["plan"]:
        for n, x in enumerate(plan.setdefault(k, [])):
            lacks = [f for f in REQUIRED[k] if not x.get(f)]
            if lacks:
                bad.append(f"{k}[{n}]: no {', '.join(lacks)}")
    if bad:
        return bad, notes
    labels = {r: set(v["labels"]) for r, v in s.repos.items()}
    opened = {r: {t for t, m in v["milestones"].items() if m["state"] == "open"} for r, v in s.repos.items()}
    for x in plan["labels"]:
        fields(f"label {x.get('name')}", x, "labels")
        x["repos"] = list(s.repos) if x["repos"] == ["*"] else x["repos"]
        if not re.match(r"^[0-9a-f]{6}$", x.get("color", "")) or not x.get("description"):
            bad.append(f"label {x['name']}: needs a color of 6 hex digits and a description")
        for n, name in enumerate(x["repos"]):
            repo = s.repo(name)
            if not repo:
                bad.append(f"label {x['name']}: {name} isn't in the snapshot")
                continue
            x["repos"][n] = repo
            if x["name"] in s.setting(repo, "bot_labels"):
                bad.append(f"label {x['name']} belongs to a bot")
            labels[repo].add(x["name"])
    for x in plan["milestones"]:
        fields(f"milestone {x.get('title')}", x, "milestones")
        repo = s.repo(x["repo"])
        if not repo:
            bad.append(f"milestone {x['title']}: {x['repo']} isn't in the snapshot")
            continue
        x["repo"] = repo
        if x["title"] in s.repos[repo]["milestones"] and x["title"] not in opened[repo]:
            bad.append(f"milestone {x['title']} in {repo} is closed; triage doesn't reopen it")
        opened[repo].add(x["title"])

    private = {r.lower() for r, v in s.repos.items() if not v["public"]}
    keys = collections.Counter(x["key"] for x in plan["new_issues"])
    bad += [f"new issue key {k} is used {n} times" for k, n in keys.items() if n > 1]

    def public_text(where, repo, *texts):
        if s.repos[repo]["public"]:
            for r in private:
                if any(re.search(rf"(?<![\w.-]){re.escape(r)}(?![\w-])", t or "", re.I) for t in texts):
                    bad.append(f"{where}: names the private repository {r} in a public one")

    def item(where, repo, x, added):
        if not x.get("why"):
            bad.append(f"{where}: no 'why'")
        for name in added:
            if name not in labels[repo]:
                bad.append(f"{where}: label {name!r} doesn't exist in {repo} and isn't declared")
        for name in added + x.get("remove_labels", []):
            if name in s.setting(repo, "bot_labels"):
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

    seen = collections.Counter()
    for x in plan["issues"]:
        ref = s.ref(x["ref"])
        fields(x["ref"], x, "issues")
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
            if x.get(k) and cur[k] and cur[k] != x[k] and not x.get("move"):
                bad.append(f"{ref}: its {k} is {cur[k]!r}; say \"move\": true to change it")
        public_text(ref, repo, x.get("comment"), json.dumps(x.get("close")))
        c = x.get("close")
        if c:
            need = {"fixed": "pr", "duplicate": "of", "completed": None, "not_planned": None}
            if not isinstance(c, dict) or c.get("as") not in need:
                bad.append(f"{ref}: close needs \"as\": fixed, duplicate, completed or not_planned")
                continue
            fields(f"{ref} close", c, "close")
            if len(c.get("evidence", "")) < 20:
                bad.append(f"{ref}: close needs evidence of 20 characters or more")
            if need[c["as"]] and not str(c.get(need[c["as"]], "")).isdigit():
                bad.append(f"{ref}: close as {c['as']} needs {need[c['as']]!r}, a number in {repo}")
        left = (set(cur["labels"]) | set(x.get("add_labels", []))) - set(x.get("remove_labels", []))
        waits = [b for b, st in cur["blocked_by"].items() if st == "OPEN"] + x["blocked_by"]
        if "cloud-ready" in x.get("add_labels", []) and (waits or left & {"blocked", "needs-decision"}):
            bad.append(f"{ref}: 'cloud-ready' on an issue that can't start")
    bad += [f"{r}: {n} items for one issue; merge them" for r, n in seen.items() if n > 1]

    titles = {(i["repo"], i["title"].strip().lower()): r for r, i in s.issues.items()}
    for x in plan["new_issues"]:
        where = f"new:{x['key']}"
        fields(where, x, "new_issues")
        repo = s.repo(x.get("repo") or (next(iter(s.repos)) if len(s.repos) == 1 else ""))
        if not repo:
            bad.append(f"{where}: repository {x.get('repo')!r} isn't in the snapshot")
            continue
        x["repo"] = repo
        item(where, repo, x, x.get("labels", []))
        public_text(where, repo, x["title"], x["body"])
        t = (repo, x["title"].strip().lower())
        if t in titles:
            bad.append(f"{where}: {titles[t]} already has this title")
        titles[t] = where
    if bad:
        return bad, notes

    waits = {r: set(i["blocked_by"]) for r, i in s.issues.items()}
    parents = {r: {i["parent"]} if i["parent"] else set() for r, i in s.issues.items()}
    kids = {r: set(i["sub_issues"]) for r, i in s.issues.items()}
    gained = collections.Counter()
    for me, x in items(plan):
        waits.setdefault(me, set()).update(x["blocked_by"])
        for b in x["blocks"]:
            waits.setdefault(b, set()).add(me)
        if x.get("parent"):
            parents[me] = {x["parent"]}
            if me not in kids.get(x["parent"], ()):
                kids.setdefault(x["parent"], set()).add(me)
                gained[x["parent"]] += 1
    for p in gained:
        if len(kids[p]) > MAX_SUB_ISSUES:
            bad.append(f"{p} would have {len(kids[p])} sub-issues; GitHub's limit is {MAX_SUB_ISSUES}, closed ones included")
    for name, edges in (("blocked-by", waits), ("parent", parents)):
        c = cycle(edges)
        if c:
            bad.append(f"{name} cycle: {' -> '.join(c)}")
    return bad, notes


def items(plan):
    return [(x["ref"], x) for x in plan["issues"]] + [(f"new:{x['key']}", x) for x in plan["new_issues"]]


# ---- apply


class Writer:
    def __init__(self, plan, s, only, ledger):
        self.plan, self.s, self.only, self.path = plan, s, only, ledger
        self.live = ledger is not None  # False: print what would be done, ask GitHub nothing
        self.done, self.started, self.errors, self.count = {}, set(), [], 0
        self.created, self.ids = {}, {}
        self.milestones = {(r, t): m["number"] for r, v in s.repos.items()
                           for t, m in v["milestones"].items() if m["state"] == "open"}
        if self.live and ledger.exists():
            for line in ledger.read_text().splitlines():
                e = json.loads(line)
                if "result" in e:
                    self.done[e["op"]] = e["result"]
                else:
                    self.started.add(e["op"])

    def log(self, **entry):
        with open(self.path, "a") as f:
            f.write(json.dumps(entry) + "\n")
            f.flush()
            os.fsync(f.fileno())

    def do(self, op, write, find=None):
        """One write, once. `find` looks for its result on GitHub when an earlier run started it and
        never heard back; only a write that would leave a second copy needs one."""
        if op in self.done:
            return self.done[op]
        self.count += 1
        print(("APPLY " if self.live else "WOULD ") + op, flush=True)
        if not self.live:
            return None
        try:
            result = find() if find and op in self.started else None
            if result is None:
                if find:
                    self.log(op=op)
                    self.started.add(op)
                result = write()
                time.sleep(PAUSE)
        except Limited:
            raise
        except Exception as e:
            self.errors.append(f"{op}: {e}")
            print("  ERROR", e)
            return None
        result = True if result is None else result
        self.log(op=op, result=result)
        self.done[op] = result
        return result

    def where(self, ref):
        """(repo, number), or None for a new issue that doesn't exist."""
        if ref.startswith("new:"):
            return self.created.get(ref[4:])
        repo, num = ref.split("#")
        return repo, int(num)

    def issue_id(self, target):
        if target not in self.ids:
            got = send(f"repos/{target[0]}/issues/{target[1]}")
            if got.get("pull_request"):
                raise Failed(f"{target[0]}#{target[1]} is a pull request")
            self.ids[target] = got["id"]
        return self.ids[target]

    def relate(self, me, x):
        cur = self.s.issues.get(me)

        def link(op, target, path, field, other, extra=None):
            t, o = self.where(target), self.where(other)
            if self.live and not (t and o):
                print(f"  skip {op}: its new issue doesn't exist")
                return
            self.do(op, lambda: send(f"repos/{t[0]}/issues/{t[1]}/{path}", "POST",
                                     {field: self.issue_id(o), **(extra or {})}) and None)

        if x.get("parent") and not (cur and cur["parent"] == x["parent"]):
            link(f"{me} parent {x['parent']}", x["parent"], "sub_issues", "sub_issue_id", me,
                 {"replace_parent": True} if x.get("move") else None)
        for child, blocker in [(me, b) for b in x["blocked_by"]] + [(b, me) for b in x["blocks"]]:
            if blocker not in self.s.issues.get(child, {}).get("blocked_by", {}):
                link(f"{child} blocked by {blocker}", child, "dependencies/blocked_by", "issue_id", blocker)

    def comment(self, ref, path, text):
        mark = hashlib.sha256(text.encode()).hexdigest()[:8]
        return self.do(f"{ref} comment {mark}: {' '.join(text.split())[:60]}",
                       lambda: send(f"{path}/comments", "POST", {"body": text})["html_url"],
                       lambda: next((c["html_url"] for c in pages(f"{path}/comments?per_page=100")
                                     if c["body"].replace("\r\n", "\n").strip() == text.strip()), None))

    def new_issue(self, x):
        repo, op = x["repo"], f"new issue {x['key']} in {x['repo']}: {x['title']}"
        if "new" not in self.only and op not in self.done:
            return
        body = {"title": x["title"], "body": x["body"], "labels": x.get("labels", [])}
        if x.get("milestone"):
            if self.live and (repo, x["milestone"]) not in self.milestones:
                raise Failed(f"milestone {x['milestone']!r} doesn't exist in {repo}")
            body["milestone"] = self.milestones.get((repo, x["milestone"]))
        num = self.do(
            op,
            lambda: send(f"repos/{repo}/issues", "POST", body)["number"],
            lambda: next((i["number"] for i in send(f"repos/{repo}/issues?state=all&sort=created&per_page=100")
                          if i["title"] == x["title"] and not i.get("pull_request")), None))
        if num:
            self.created[x["key"]] = (repo, num)

    def issue(self, x):
        ref = x["ref"]
        repo, num = self.where(ref)
        path, cur = f"repos/{repo}/issues/{num}", self.s.issues[ref]
        have, milestone = set(cur["labels"]), cur["milestone"]
        if self.live:
            now_ = send(path)
            if now_["state"] != "open":
                print(f"  skip {ref}: closed since the snapshot")
                return
            have, milestone = {n["name"] for n in now_["labels"]}, (now_["milestone"] or {}).get("title")
        if "issues" in self.only:
            add = sorted(set(x.get("add_labels", [])) - have)
            if add:
                self.do(f"{ref} +{', '.join(add)}", lambda: send(f"{path}/labels", "POST", {"labels": add}) and None)
            for name in sorted(set(x.get("remove_labels", [])) & have):
                self.do(f"{ref} -{name}",
                        lambda name=name: send(f"{path}/labels/{urllib.parse.quote(name, safe='')}", "DELETE") and None)
            want = x.get("milestone")
            if want and milestone != want:
                if milestone and milestone != cur["milestone"]:
                    print(f"  skip {ref} milestone: set to {milestone!r} since the snapshot")
                else:
                    self.do(f"{ref} milestone {want}",
                            lambda: send(path, "PATCH", {"milestone": self.milestones[(repo, want)]}) and None)
            self.relate(ref, x)
        if "comments" in self.only and x.get("comment"):
            self.comment(ref, path, x["comment"])
        c = x.get("close")
        if not c or "closes" not in self.only:
            return
        if c["as"] == "not_planned":
            if self.comment(ref, path, c["evidence"]) or not self.live:
                self.do(f"{ref} close as not_planned",
                        lambda: send(path, "PATCH", {"state": "closed", "state_reason": "not_planned"}) and None)
            return
        args = [str(ORCHESTRATE / "issue-close.sh"), "--repo", repo, "--issue", str(num), "--as", c["as"],
                "--evidence", c["evidence"]]
        for k in ("pr", "of", "platforms"):
            if c.get(k):
                args += [f"--{k}", str(c[k])]
        for d in c.get("devices", []):
            args += ["--device", d]
        self.do(f"{ref} close as {c['as']}", lambda: run(args).strip())

    def all(self):
        for x in self.plan["labels"] if "labels" in self.only else []:
            for repo in x["repos"]:
                if x["name"] not in self.s.repos[repo]["labels"]:
                    body = {k: x[k] for k in ("name", "color", "description")}
                    self.do(f"label {x['name']} in {repo}", lambda b=body, r=repo: send(f"repos/{r}/labels", "POST", b) and None)
        for x in self.plan["milestones"]:
            repo, op = x["repo"], f"milestone {x['title']} in {x['repo']}"
            if (repo, x["title"]) in self.milestones or ("milestones" not in self.only and op not in self.done):
                continue
            body = {"title": x["title"], "description": x.get("description", "")}
            num = self.do(op, lambda: send(f"repos/{repo}/milestones", "POST", body)["number"])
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
                    self.errors.append(f"{x.get('ref') or x['key']}: {e!r}")
                    print("  ERROR", repr(e))


def apply(a):
    only = [p for p in a.only.split(",") if p]
    if not only or set(only) - set(PARTS):
        stop(2, f"--only takes some of {','.join(PARTS)}")
    only = [p for p in PARTS if p in only]
    s = Snap(a.snapshot)
    text = pathlib.Path(a.plan).read_bytes()
    plan = json.loads(text)
    bad, notes = check(plan, s)
    if bad:
        stop(3, f"{len(bad)} problem(s), nothing applied:", *bad)
    # With every part chosen the id is the plan's alone; a smaller choice has an id of its own.
    plan_id = hashlib.sha256(text + (b"" if only == PARTS else ",".join(only).encode())).hexdigest()[:12]
    if a.yes and a.yes != plan_id:
        stop(3, f"--yes {a.yes} is for another plan or another --only; this one is {plan_id}. Show it and ask again.")
    if a.yes and now() - s.taken > datetime.timedelta(hours=MAX_AGE_HOURS):
        stop(3, f"the snapshot is older than {MAX_AGE_HOURS} hours; take a new one and check the plan again")
    for n in notes:
        print("NOTE  ", n)
    w = Writer(plan, s, only, pathlib.Path(a.plan + ".applied.jsonl") if a.yes else None)
    code = 0
    try:
        w.all()
    except Limited as e:
        print(f"\nRate limit, stopped: {e}\nRun the same command later; finished writes aren't repeated.")
        code = 75
    print(f"\n{w.count} action(s)" + ("" if a.yes else f"; nothing written. Plan id: {plan_id}"))
    if w.errors:
        print(f"{len(w.errors)} error(s):", *w.errors, sep="\n  ")
        code = code or 1
    sys.exit(code)


def main():
    if sys.argv[1:] in (["-h"], ["--help"]):
        print(__doc__.strip())
        return
    p = argparse.ArgumentParser(prog="triage.py", usage="triage.py snapshot|audit|merge|apply ... (--help)", add_help=False)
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
    a = p.parse_args()
    if a.cmd == "audit" and a.shard_size < 1:
        stop(2, "--shard-size takes a number above 0")
    # Every gh call goes through the shared pacer, as the scripts beside this one do.
    if (ORCHESTRATE / "gh-shim").is_dir() and os.environ.get("TRIAGE_PACER") != "off":
        os.environ["PATH"] = f"{ORCHESTRATE / 'gh-shim'}:{os.environ['PATH']}"
    try:
        {"snapshot": snapshot, "audit": audit, "merge": merge, "apply": apply}[a.cmd](a)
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
