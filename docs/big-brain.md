# Big Brain: repo memory for Talos

Status: research done, slice 1 pending results (December 2026). Live tracking is in the [#111](https://github.com/paulbalaji/talos/issues/111).

Big Brain lets Talos remember what happened to its past findings, so it stops raising points that were already answered and starts a review of a file knowing that file's history.

## What we measured

Read-only pass over Talos's own threads, Nov 21 to Dec 8 2026: 600 threads on 74 PRs, across the watched repos.

| Signal | Count | Denominator |
|---|---:|---|
| Talos threads with a human reply | 221 | 600 threads |
| Fixed | 134 | 221 replies |
| Declined or deferred | 70 | 221 replies |
| Re-raise of an answered point, same PR | 15 | 3 PRs |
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

**Slice 0: measure first (in progress).**
- Re-count same-PR re-raises after #103 (rereview scoping) and #108 (thread IDs in `existing_open_findings`). Before #108, 670 of 1981 open-repeat references were prose that never matched a thread, which plausibly caused some re-raises.
- Exp 0: cross-PR repeat rate and hit rate from GitHub history, hand-labelled. Kill cross-PR retrieval if repeats are under ~2% of findings and fewer than ~5% of PRs would get a hit.

**Slice 1: finding ledger.** Only if same-PR re-raises survive #103 and #108.
- One durable `finding` table: stable id, repo, PR, head, path, line plus hunk hash, severity, the body Talos wrote, published or kept local, and an outcome with timestamps.
- Written in `finish`, read on rereview, so an answered finding is never raised again on the same PR.
- Added with `CREATE TABLE IF NOT EXISTS`; schema version unchanged so rollback binaries still load.

**Slice 2: cross-PR knowledge in shadow mode.** Only if Exp 0 passes.
- Retrieval by exact changed path, scoped to the repo, with a blob-unchanged check. No embeddings.
- Hits are recorded on the verdict. Nothing goes into prompts.

**Slice 3: prompt injection behind a backtest.**
- At send time, in leftover space only, capped at 4 KiB and 8 entries. Never displaces source.
- 3-arm backtest (control, control rerun for noise, knowledge). Ship gate: zero verified material findings lost, repeats down at least 50%, input tokens up at most 10%.

## Rules that hold in every slice

- **Leads, not verdicts.** A remembered outcome never clears a thread, never counts toward approval and never suppresses a finding on its own. The main risk is a reviewer dropping a real defect because a similar finding was declined before.
- **Only text Talos wrote.** Entries hold Talos's finding and its assessment, not author replies. A declined entry needs a reply from the operator or an OWNER, MEMBER or COLLABORATOR. Fork PRs never write. Entries go live only after their source PR merges.
- **Repo-scoped.** Knowledge from a repo only reaches reviews of that repo, so it only reaches providers already trusted with that source. Private repos stay private: their entries never leave the local database.
- **Shadow before effect.** Every slice that could change a review runs in shadow first, with the same rollout and live-verification steps as the rest of Talos.
