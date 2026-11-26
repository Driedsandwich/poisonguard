# Static analysis

Slither 0.11.6 analyzed the Foundry compilation with 102 detectors. The report filtered dependency, test and script paths and produced two findings in the application contracts. Slither returned 255 for the reported findings.

```sh
slither . --foundry-compile-all --filter-paths 'lib/|test/|script/'
```

| Detector | Location | Interpretation |
| --- | --- | --- |
| `timestamp` | `PoisonGuardVault.lift` | Release depends on the destination chain's timestamp so that the delay is measured in elapsed time. The timestamp carries the usual chain-clock tolerance. |
| `low-level-calls` | `PoisonGuardVault.send` | The call accepts both a true ERC-20 return and the empty return used by some tokens. The vault checks the target for code, enforces owner and denial checks before calling it, and reverts on failure or an unexpected return. |

The scan was run in an activated workspace virtual environment because solc-select stores its cache in the active environment. The application uses the workspace compiler from `foundry.toml`.
