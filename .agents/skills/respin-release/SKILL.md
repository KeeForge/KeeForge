---
name: respin-release
description: Replace an unshipped KeeForge candidate after a fix on an existing release branch. Keep the marketing version, advance the global build number, rebuild all three channels, repeat gates, and restart soak. Use for a respin or another RC of the same version; use prepare-release for a new marketing version and ship-release for production publication.
---

# Respin a KeeForge candidate

Read [the shared release contract](../prepare-release/references/shared.md) first.
Confirm the release branch and candidate manifest, and verify that `v{version}` does not exist.
The new candidate gets its own `b{repoBuild}`
[release artifact directory](../prepare-release/references/shared.md#where-release-artifacts-live);
leave the replaced candidate's directory untouched.
A fix to a shipped version needs [prepare-release](../prepare-release/SKILL.md).

Use when a fix must land on a live release branch. Every respin produces a new build and restarts
the soak clock, so respin for problems users can hit, and batch every fix that is ready into one
respin. A fix that only matters to tests or CI rides with the next candidate built anyway.

Before respinning for a device or OS bug, find its cause on the affected device or OS (see the
[release principles](../prepare-release/references/shared.md#release-principles)); a toolchain or
configuration change that does not address the cause costs a whole candidate.

## Land the fix on the release branch

The fix goes on the release branch **first** — that is where it is needed. Contributor fixes come
in as PRs targeting `release/{major}.{minor}` and are gated by `tests.yml` and the ruleset.

Never amend or force-push an existing release commit; the fix is always a new commit.
Push the fix and merge it back promptly using
[merge-back guidance](../prepare-release/references/merge-back.md), then return to the release branch.

## Bump the build number

If Xcode Cloud never ran the replaced candidate, its counter still holds that number: the owner has to
set **Next Build Number** to the new build first.

Run the App Store Connect build-number preflight again for this respin; never reuse the observation
from the prior candidate. Then run [build-number selection](../prepare-release/references/candidate.md#set-the-candidate-build-number)'s repository-floor command and apply [build-number selection](../prepare-release/references/candidate.md#set-the-candidate-build-number)'s comparison and edit
rules. Set `repoBuild` to exactly the verified `xcodeCloudNextBuild` on
**all five** targets: `KeeForge`, `KeeForgeAutoFill`, `KeeForgeMac`, `KeeForgeMacAutoFill`, and
`KeeForgeBrowserHost`.
Never reset it; `MARKETING_VERSION` does not change. Carry both preflight values and `repoBuild`
into the manifest after [RC tag and manifest](../prepare-release/references/candidate.md#commit-push-and-tag-the-candidate) initializes it, then rebuild iOS, MAS, and direct artifacts from the new
RC commit.

If the fix warrants a user-visible changelog line, add it to the version's section in
`CHANGELOG.md` (not `## Unreleased` — this version is no longer unreleased on this branch).
Before committing changed release copy or rendering, repeat the affected
[release-content preview](../prepare-release/references/shared.md#release-content-preview-before-commit)
reviews. Reuse the previous copy approval and screenshot confirmation when that content is unchanged.

## Regenerate, gate, tag

Run [KDBX gates](../prepare-release/references/candidate.md#regenerate-and-run-the-kdbx-gates) (regenerate + KDBX gate) and the [performance gate](../prepare-release/references/candidate.md#run-the-performance-gate), then [RC tag and manifest](../prepare-release/references/candidate.md#commit-push-and-tag-the-candidate) with the new build number, then [candidate gates](../prepare-release/references/candidate.md#wait-for-all-cloud-gates-and-local-mac-smoke) and [artifact verification and beta distribution](../prepare-release/references/candidate.md#verify-all-three-artifacts-assign-the-app-store-builds-and-distribute-when-approved).

Both KDBX gates, the performance gate, the Mac smoke and the browser extension check run again for this build. They are not inherited from the previous candidate.
Run the [real-device check](../prepare-release/references/candidate.md#real-device-check) on the new build,
and carry forward [release tour](../prepare-release/references/candidate.md#automated-release-tour) results
only for items the fix cannot affect; rerun the rest.

The [test with the published browser extension](../prepare-release/references/candidate.md#test-with-the-published-browser-extension)
carries over only if the fix cannot affect the browser bridge and both stores still publish the version that was tested.

## Restart the soak

Return to [soak guidance](../prepare-release/references/soak.md#candidate-soak) with the clock reset to this build's distribution timestamp. Prior builds' soak time
does not carry over.

Merge the candidate bookkeeping back using [merge-back guidance](../prepare-release/references/merge-back.md)
without waiting for soak or shipping.
