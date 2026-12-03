# Boat core comparison

The operator supplied these telos64 measurements on 2026-12-03 for core main `d1c44c159`, using the `large` Boat type.
The after measurements used adapter commit `142b35c2b5bfe58bc941362f3635f61487ba48f8`.
These are operator-reported observations, not measurements repeated during this review.

| Adapter mode | Total failures | Real failures | False failures | Boat wall time | Suite time |
| --- | ---: | ---: | ---: | ---: | ---: |
| Before, direct without selected history | 51 | 26 | 25 | 235 s | 152 s |
| Before, wrapper synthetic repository | 26 | 26 | 0 | 236 s | 151 s |
| After, direct synthetic repository | 26 | 26 | 0 | 247 s | 154 s |
| After, wrapper synthetic repository | 26 | 26 | 0 | 245 s | 160 s |

Both after failure lists match each other and the reference list of 26 real failures, with no false failures.

All 25 false failures in the before direct run occurred without a Git repository.
The operator supplied the following cause breakdown.

| Cause | False failures |
| --- | ---: |
| `git ls-files` | 10 |
| `git rev-parse HEAD` | 6 |
| `git rev-parse --is-shallow-repository` | 3 |
| Another Git call inside the code under test | 4 |
| A Node subprocess that runs Git | 1 |
| An assertion over Git-derived data | 1 |
| Total | 25 |

The per-test list stays in the private task report because it identifies tests in a private repository.

The adapter help in [`bin/fm-boat-run.sh`](../../bin/fm-boat-run.sh) owns source screening and Git mode behavior.
These measurements do not authorize weakening screening or sending real core history.
