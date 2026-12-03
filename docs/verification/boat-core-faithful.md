# Boat core comparison

The operator supplied these telos64 measurements on 2026-12-03 for core main `d1c44c159`, using the `large` Boat type and the `.github/scripts` suite.
They are reported observations, not measurements repeated during this review.

| Adapter mode | Total failures | Real failures | False failures | Boat wall time | Suite time |
| --- | ---: | ---: | ---: | ---: | ---: |
| Before, direct without selected history | 51 | 26 | 25 | 235 s | 152 s |
| Before, wrapper synthetic repository | 26 | 26 | 0 | 236 s | 151 s |
| After, direct synthetic repository | 26 | 26 | 0 | 251 s | 150 s |
| After, wrapper synthetic repository | 26 | 26 | 0 | 340 s | 264 s |

The operator reports that the two after failure lists are identical.
Their supplied locations are `data/boat-core-faithful/after/after-direct.failures` and `data/boat-core-faithful/after/after-wrapper.failures`.
The change's commit message attributes the 25 false failures to direct commands receiving no Git repository, while the wrapper previously created a synthetic repository.
The individual false-failure names and causes cannot be independently established from the supplied counts.

## Evidence limitations

The required adapter revision for the after comparison is `78bf4b4f5bd90fa4826e82bfca4830f4af7f994c`.
The supplied measurements do not identify their adapter revision, so they do not yet establish acceptance at that revision.
This review connected with `ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=10 telos64`.
The supplied evidence directory was absent under the SSH login directory `/Users/max`, and under its visible `firstmate` and `.firstmate` directories.
No failure lists or run manifest were available in this worktree either.
The exact remote evidence directory has been requested; no host-wide search or remote file changes were performed.
Revision confirmation and the individual failure inventory remain unresolved.
If the after run used another adapter revision, the comparison must be repeated on telos64 before claiming acceptance for this change.

The adapter help in [`bin/fm-boat-run.sh`](../../bin/fm-boat-run.sh) owns source screening and Git mode behavior.
These measurements do not authorize weakening screening or sending real core history.
