# decisions

A decision record keeps a question that shapes the project: open, with
what an answer must weigh, or resolved, with its reasons. An accepted
record states a principle that settles many cases, not a verdict on one
item. A single call that follows from a record or from
[design.md](../design.md) needs no record. Its hint or doc says why.

Each decision has one Markdown file, named `NNNN-slug.md` with the next
number. A record has a status line, then sections headed as below:

- status: `proposed` while the question is open, `accepted`, or
  `superseded by NNNN`.
- `## context`: what forced the question.
- `## decision`: what is done, in the present tense.
- `## rejected alternatives`: each with the reason it lost.
- `## consequences`: what follows, including what gets harder.

A proposed record has `## context` and `## question`, what an answer
must weigh, in place of the last three.

When the decision changes, amend the record to say what holds now. When
a new decision replaces it, the old record's status becomes
`superseded by NNNN`. Cite a [design.md](../design.md) promise or
principle by name and number where the record rests on one.

- [0001 friction triage](0001-friction-triage.md)
- [0002 one companion file, one
  runner](0002-one-companion-one-runner.md)
- [0003 a program names its build in its database](0003-build-stamp.md)
- [0004 host language and
  toolchain](0004-host-language-and-toolchain.md) (proposed)
- [0005 a memory-safety lane](0005-memory-safety-lane.md)
- [0006 what a module tier promises](0006-module-tiers.md) (proposed)
- [0007 a relay that carries WireGuard](0007-wireguard-relay.md)
