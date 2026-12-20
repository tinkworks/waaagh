# Plan format

One JSON object. A fragment has the same shape, and leaves out what it doesn't use.

An issue is `owner/repo#N`. `repo#N` works when only one repository in the snapshot has that name. `#N`
means the same repository as the item it stands in; as an item's own `ref` it works only with one
repository. `new:<key>` is an issue this plan creates.

Every issue and new issue has a `why`: one sentence that a reader can check against the issue.

```json
{
  "labels": [
    {"repos": ["*"], "name": "needs-evidence", "color": "e99695", "description": "Needs a measurement, repro or log"}
  ],
  "milestones": [
    {"repo": "owner/api", "title": "Backlog", "description": "Read, and not planned", "why": "Nine issues fit no milestone"}
  ],
  "issues": [
    {
      "ref": "owner/api#12",
      "add_labels": ["bug", "priority:p2"],
      "remove_labels": ["blocked"],
      "milestone": "Backlog",
      "parent": "#7",
      "blocked_by": ["owner/web#31"],
      "comment": "Optional. Public.",
      "why": "The body has a repro, and #11, which blocked it, is closed"
    }
  ],
  "new_issues": [
    {
      "key": "decide-format",
      "repo": "owner/api",
      "title": "decision: which format the export uses",
      "body": "## What\n…",
      "labels": ["needs-decision"],
      "milestone": "Backlog",
      "parent": "owner/api#7",
      "blocked_by": [],
      "blocks": ["owner/api#12"],
      "why": "#12 offers two formats and chooses none"
    }
  ]
}
```

- `repos: ["*"]` is every repository in the snapshot. A label that a repository already has is left as
  it is.
- `milestone` and `parent` fill a gap. To replace one, name it, `"move": ["parent"]`, and say why.
- `repo` of a new issue can be left out when the snapshot has one repository.
- `parent` and `blocks` change the other issue, so it must be in a repository of the snapshot.
- `close` needs evidence of 20 characters or more, which is posted. Pull request and issue numbers are
  in the same repository:
  - `{"as": "fixed", "pr": 45, "evidence": "src/x.rs:120 now …"}`
  - `{"as": "duplicate", "of": 41, "evidence": "the sentence in each that shows the same defect"}`
  - `{"as": "completed", "pr": 45, "platforms": "none", "evidence": "…"}`; `devices` is a list of
    `platform=evidence`
  - `{"as": "not_planned", "evidence": "the reason"}`. Also for a duplicate of an issue in another
    repository: link it here.
