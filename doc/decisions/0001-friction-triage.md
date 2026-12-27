# 0001 friction triage

status: accepted

## context

Users and agents send friction reports, such as the notes of an app
built on cosmic. The promise of efficiency (promise 2) measures a
builder's friction, so a report is evidence. A report may also be wrong,
stale, or ask for something a promise or principle forbids.

## decision

Verify each note against the current tree, reproducing it where
possible. If a note does not reproduce, report it as fixed or stale with
the evidence and change nothing.

Classify the note and act on it:

- Bug: fix it (promise 1, no silent bugs).
- Misleading message: correct the error site so it says the fix.
- Doc gap: write the doc.
- Misunderstanding the docs invited: add the hint or doc that prevents
  it.
- Design choice: add a hint at the error site that explains it.
- Feature request: add a feature only when none of the remedies above is
  enough, and judge it against principle 5 ("the least tree that keeps
  its promises") and the promises.

Prefer a hint to a doc because principle 8 says "an error-site hint
beats a gotcha doc beats guide prose". Principle 8 orders only those
two. Promise 1 puts the fix of a bug first, and principle 5 puts a feature
last.

Friction is valid when it slows a builder. When friction cannot be met
without breaking a promise or principle, address it with a hint at the
error site saying why, not with a change.

The rules below are corollaries of the promises and principles cited,
not new principles:

- A narrowing is sound or absent (promise 1, no silent bugs). The
  checker drops it where it cannot show the variable is unchanged, and
  the hint names the rebind that is sound.
- No helper drops a failure (principle 3, honest returns). A convenience
  returns its failure or raises, and a hint shows the sanctioned form.
- Grammar grows only where it removes boilerplate without opening an
  escape hatch (principle 4, no escape hatch in the type layer). The new
  form is fully checked, never a cast, and a function never returns a
  bare tuple (principle 3).
- A guide suffices until the same code is copied into several apps. Then
  consider a module under principle 5. This threshold is this record's
  own rule.

## rejected alternatives

- Accept every note as a change request: it grows the tree against
  principle 5 and trades a promise for a convenience.
- Explain a design choice with a decision record per item: the records
  bury the few that state a principle. The hint is what the builder
  meets.

## consequences

A declined request still leaves the builder a hint at the point of
friction. A reviewer of a friction fix checks the remedy against the
list above.
