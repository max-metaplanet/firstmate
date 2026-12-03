# Boat core comparison

The operator supplied these telos64 measurements on 2026-12-03 for core main `d1c44c159`, using the `large` Boat type and the `.github/scripts` suite.
They are reported observations, not measurements repeated during this review.

| Adapter mode | Total failures | Real failures | False failures | Boat wall time | Suite time |
| --- | ---: | ---: | ---: | ---: | ---: |
| Before, direct without selected history | 51 | 26 | 25 | 235 s | 152 s |
| Before, wrapper synthetic repository | 26 | 26 | 0 | 236 s | 151 s |
| After, direct synthetic repository | 26 | 26 | 0 | 251 s | 150 s |
| After, wrapper synthetic repository | 26 | 26 | 0 | 340 s | 264 s |

The operator reports that the two after failure lists are identical to each other and to `data/boat-core-faithful/before/ref-faithful.failures`, containing 26 real failures and no false failures.
Their supplied locations are `data/boat-core-faithful/after/after-direct.failures` and `data/boat-core-faithful/after/after-wrapper.failures`.
The change's commit message attributes the 25 false failures to direct commands receiving no Git repository, while the wrapper previously created a synthetic repository.

The adapter help in [`bin/fm-boat-run.sh`](../../bin/fm-boat-run.sh) owns source screening and Git mode behavior.
These measurements do not authorize weakening screening or sending real core history.
