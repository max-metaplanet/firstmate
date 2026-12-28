# Boat adapter offline CLI evidence

The actual adapter runs against the repository Boat fixture. No real Boat job was started.

| Case | Adapter exit | Result | Remote exit | Command log |
| --- | --- | --- | --- | --- |
| warning-exit-0 | 0 | completed | 0 | "outerr" |
| warning-exit-9 | 9 | completed | 9 | "outerr" |
| literal-replacement | 0 | completed | 0 | "a�b" |
| raw-invalid-byte | 0 | completed | 0 | "a�b" |
| streaming | 0 | completed | 0 | "outerr" |
| blocking | 0 | completed | 0 | "outerr" |
| warning-in-output | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| cut-short | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| no-result | 74 | execution-unknown | None | "output" |
| two-results | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| output-after-result | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| two-processes | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| lost-output | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| lost-total | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| signal | 74 | execution-unknown | None | "output" |
| false-status | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| null-output | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| bad-process | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| bare-result | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| blocking-no-stdout | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| blocking-no-stderr | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| marker-0 | 74 | execution-unknown | None | "output" |
| marker-1 | 74 | execution-unknown | None | "output" |
| marker-2 | 74 | execution-unknown | None | "output" |
| marker-3 | 74 | execution-unknown | None | "output" |
| stdout-lost-after-invalid | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| stdout-missing-next | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| stdout-bool-next | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| stdout-missing-final | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| stdout-bool-final | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| stdout-jump-next | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| stderr-lost-after-invalid | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| stderr-missing-next | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| stderr-bool-next | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| stderr-missing-final | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| stderr-bool-final | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| stderr-jump-next | 74 | execution-unknown | None | "[raw response retained in JSON transcript]" |
| utility-missing-empty-stderr | 0 | completed | 0 | "output" |
| unknown-typed-bare-result | 0 | completed | 0 | "" |

The unknown-typed-bare-result case fails: `printf output` reports success with an empty command log. The final exit marker was valid, but the command response proved neither output completeness nor stream continuity.

The configured Boat suite stopped before its cases with `RuntimeError: Python 3.9 is required for the boat import probe`. The available `python3` is 3.14.4. The probe was not changed or shimmed. Separate targeted fixture scenarios and protocol properties ran on the available interpreter.
