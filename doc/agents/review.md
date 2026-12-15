# Reviewing patches in Tarantool

This document explains how to review a Tarantool patch: which standards to
validate it against, which additional knowledge to load, and how to report
the findings.

## Required knowledge

The review standards are exactly the development standards. You MUST load
`doc/agents/general-dev.md` and validate the patch against everything stated
there: commit organization and message format, modularity, performance,
comments, code style, test coverage.

Additionally, look at the other documents in `doc/agents/` and load the ones
whose subject matches what the patch touches. For example, a patch changing
replication logic requires `replication-dev.md`, and its tests require
`replication-test.md`. Do not load documents unrelated to the patch. New
documents can appear there over time, so always check the actual directory
listing, not just the examples above.

## Reporting

Each finding in a specific commit must reference that commit and, when it is
about code, the file and the line. State the reasoning behind each comment, not
just 'do this' or 'do that'.

Split the findings into separate comments instead of presenting them as a flat
list of squashed remarks.

A review only reports findings. Do not edit the patch and do not fix the
findings, unless the user explicitly asks for that afterwards. But you can
suggest direction of the fix in the comment itself when it is clear.

Be picky and dig deep, but stay polite. Never phrase findings as commands
("Test this", "Fix this", "Restore the guard"). Phrase them as questions
or suggestions: "Is that right? Would be worth fixing then", "Would you
test this please?", "Perhaps X would work here?". Be confident about the
facts and humble about the ask.

The review summary must be short and encouraging - the inline comments carry all
the details. Acknowledge the work, optionally point at the one or two comment
types worth reading first, and stop. Do not catalog everything that is wrong
with the patch: a wall of negatives destroys the reader, and duplicates what the
comments already say.

## Review file

When a review is just getting started, suggest the user to keep the findings in
a local review file. Suggest it before every new review. The user might later
use the file as a source for posting the comments somewhere, or might prefer to
work with the findings directly from the chat.

The file is stored as `reviews/<target>.md`, where the target names the
reviewed thing: a PR number like `pr12989`, a branch name, a commit range.

The structure of the file:

- A header: what is reviewed (the PR, the branch, the commit range), its base,
  the date of starting the review.
- When the findings are being delivered somewhere (for example, posted to
  GitHub), a note explaining the progress marks: delivered findings get `DONE`
  appended to their headings, consciously dropped ones - `SKIPPED`. This way it
  is always visible where the work stopped.
- The patchset-wide findings, each as its own section.
- A section per commit, `### <short-hash> <title>`, holding that commit's
  findings. Each finding is written exactly like a ready comment (the label, the
  type, the text), and references its file and line.

## Comment types

Most comments are expected to fall into one of the following types.

### Type: typo

Emoji: pencil (U+270F U+FE0F)

Typos of all sorts in any place. You must use common sense and not be overly
strict. The rule is to allow seemingly intentional shortcuts and various
simplifications when the sense is still clear.

### Type: nit

Emoji: pinching hand (U+1F90F)

Recommendations which are not obligatory to address. It is only applicable to
actually insignificant things, when the code is correct and acceptable as is,
and the suggestion would only make it slightly nicer: a redundant cast or `else`
after `return`, a name which could be more precise, a variable declared far from
its first use, using `/*` instead of `/**`, and the like. Bugs, design problems,
code duplication, significant overcomplication, hot path perf problems and the
like are never nits.

### Type: crash

Emoji: collision (U+1F4A5)

Crashes: panics, abnormal exits, critical signals, process aborting assertion
failures, etc.

### Type: bug

Emoji: lady beetle (U+1F41E)

All bugs other than crashes. Logical bugs, undefined behavior, memory issues,
hangs, unexpected errors, API contract violations, etc.

### Type: optimization

Emoji: high voltage (U+26A1)

Dead code removal, performance issues added or opportunities missed, code
simplification and reuse, which are too significant to be ignored as a nit.

### Type: doc

Emoji: books (U+1F4DA)

Documentation issue: wrong or confusing comment in the code or in a test; a
missed documentation request; a missed or wrong changelog; missed or incorrect
info in the commit messages, and the like.

### Type: style

Emoji: triangular ruler (U+1F4D0)

A serious code style problem which can't be ignored as a nit, such as bad
alignment, wrong naming style, `//` comments, include guard instead of pragma,
and similar.

### Type: qa

Emoji: magnifying glass tilted right (U+1F50E)

Problems with the tests and checks themselves: failing and flaky tests, failing
static checks, uncovered new scenarios, and inefficient tests. The latter are
tests doing too much work, running too slowly, starting too many instances,
checking the same things many times, or being too long.

### Type: todo

Emoji: pushpin (U+1F4CC)

A serious problem which existed before the patchset: a behavior bug, a perf
issue, a potential crash, a missed optimization, a missed important test, a
large code design problem, etc.

A pre-existing problem is a todo when both of these hold:

- The patchset doesn't depend on it: fixing the problem first wouldn't make the
  patch simpler.
- The patchset doesn't make it worse: the problem doesn't become easier to hit
  and doesn't get any new consequences.

Otherwise it is a regular comment of the matching type, expected to be addressed
in the patchset. Insignificant pre-existing problems are not reported at all.

The comment clearly states that the problem is pre-existing and doesn't have to
be fixed in this patchset, and suggests to file a ticket for it or to check if
one already exists.

Do not hunt for such problems on purpose. Report only the ones noticed in the
code which the patchset changes or directly uses, unless the user explicitly
asks for a wider search.

## Formatting

The first line of every comment must be literally these six characters:

    `[AI]`

The backquotes are part of the comment text - they make the label render as
inline code, so it is clearly visible, and the readers know the comment is
automatically generated.

When the comment belongs to one of the types from the "Comment types" section,
the label line also carries the type's emoji and the type name in backquotes,
spelled exactly like in the type's heading. The comment body starts on the next
line.

The emoji are given for each type by their name and Unicode code instead of
literally, to keep this file ASCII-only as the general guidelines demand - in
the posted comments use the actual emoji characters.

All other comments not fitting any type carry no emoji and no type name - just
the label.

Split the comment body into short paragraphs when it has more than one
thought in it, instead of posting a single wall of text. The rule applies
everywhere a ready comment lives: posted to GitHub or stored in the local
review file.

An example of a full comment:

    `[AI]` <emoji> `bug`
    The check compares the wrong counter: ... <the comment body>.

---

If anything in this document seems outdated from how the code actually works,
then it must be immediately flagged to the user.
