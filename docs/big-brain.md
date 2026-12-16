# Big Brain: repo memory for Talos

Slice 1 deployed in December 2026 and is collecting data. Follow [#111](https://github.com/paulbalaji/talos/issues/111) for rollout updates.

Big Brain lets Talos remember what happened to its past findings, so it stops raising points that were already answered and starts a review of a file knowing that file's history.

## What we measured

Read-only pass over Talos's own threads, Nov 21 to Dec 8 2026: 600 threads on 74 PRs, across the watched repos.

| Signal | Count | Denominator |
|---|---:|---|
| Talos threads with a human reply | 221 | 600 threads |
| Fixed | 134 | 221 replies |
| Declined or deferred | 70 | 221 replies |
| Re-raise of an answered point, same PR | 17 | 4 PRs, 144 rereview rounds |
| Declined finding raised again on a later PR | 1 | 23 accepted pushbacks |

Two things follow:

1. **Most repeats are within one PR, not across PRs.** That's a rereview problem, not a knowledge-base problem.
2. **Cross-PR memory has thin evidence so far.** One repeat across PRs in 17 days. It might still pay off on files with a history of failures, but we need a measurement before building retrieval.

Caveats: 17 days, mostly one repo, and most replies come from one author. Outcomes also flip: a "declined" finding was later fixed after merge in at least 3 cases, so declined doesn't mean false positive.

## Why outcomes are lost today

- Raw reviewer passes are cached for 7 days with no repo or PR column.
- `recordReview` collapses `fixed`, `rebutted` and `nit` into one `non_blocking` note.
- Job rows and their notes go when the PR closes.

GitHub is the only lasting record of findings and what happened to them.

## Slices

**Slice 0: measure first (done, Dec 9).**
- #103 and #108 don't address same-PR re-raises. #103 would have scoped none of the 17, and the thread IDs #108 fixed don't feed the inline fold. In 10 of the 17, an answered thread sat on the same path and line and the finding still posted.
- Exp 0: cross-PR repeats were 0.5% of 622 findings (threshold 2%), and 6.3% of 126 PRs would have had a hit (threshold 5%). Only 1 of those 8 PRs saw an actual repeat. Cross-PR retrieval is deferred, with a re-run on the finding log around Jan 20.

**Slice 1: fold fix and finding log (deployed Dec 9: #112, #113).**
- 1a. A finding on the same line as an answered open thread folds into it only when reviewers agreed the author's decline stands, the wording overlaps, and the finding doesn't cite the thread. A fixed or unassessed prior thread never absorbs a new finding, since a repeat there may be a regression. Offline replay over 22 past cases: 17 of 17 re-raises folded and 0 of 4 new triggers, in-sample and leave-one-PR-out. Live recall will be lower until reviewers agree on prior outcomes more often. Folded findings stay local with a counter on the verdict, never dropped.
- 1b. Append-only `finding` log: repo, PR, head, path, line, severity, the body Talos wrote, published or kept local, and an outcome stored as text. Write-only, no prompt effect. Added with `CREATE TABLE IF NOT EXISTS`, schema version unchanged so rollback binaries still load. The hunk hash waits for slice 2.

**Slice 2: cross-PR knowledge in shadow mode.** Deferred until Exp 0 re-runs on the finding log.
- Retrieval by exact changed path, scoped to the repo, with a blob-unchanged check. No embeddings.
- Hits are recorded on the verdict. Nothing goes into prompts.

**Slice 3: prompt injection behind a backtest.**
- At send time, in leftover space only, capped at 4 KiB and 8 entries. Never displaces source.
- 3-arm backtest (control, control rerun for noise, knowledge). Ship gate: zero verified material findings lost, repeats down at least 50%, input tokens up at most 10%.

## Measuring local findings

A local finding with a thread ID can be a resolved-thread hold or a repeat of an open thread. Only the original inline finding receives the thread outcome and supplies the queue's comment text.

Use `review_verdict.payload.folds` to count unique findings per verdict. Exclude verdicts without this field from the breakdown. Earlier reviews only recorded the combined total in saved coverage.

| Field | What matched |
|---|---|
| `open_repeat` | An existing opening or paraphrase rule for an open thread |
| `declined_overlap` | The slice 1 overlap rule for an accepted decline |
| `resolved_hold` | A resolved thread requiring fresh evidence |

These counts describe which rule matched first. They do not establish how many comments would otherwise have posted.

## Rules that hold in every slice

- **Leads, not verdicts.** A remembered outcome never clears a thread, never counts toward approval and never suppresses a finding on its own. The main risk is a reviewer dropping a real defect because a similar finding was declined before.
- **Only text Talos wrote.** Entries hold Talos's finding and its assessment, not author replies. The local finding log records every PR, forks included. Cross-PR retrieval will only use entries from non-fork PRs, where a declined outcome comes from a reply by the operator or an OWNER, MEMBER or COLLABORATOR, and only after the source PR merges.
- **Repo-scoped.** Knowledge from a repo only reaches reviews of that repo, so it only reaches providers already trusted with that source. Private repos stay private: their entries never leave the local database.
- **Shadow before effect.** Every slice that could change a review runs in shadow first, with the same rollout and live-verification steps as the rest of Talos.
