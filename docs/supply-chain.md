# Supply-chain policy

**A new release of a tool or dependency is adopted only after it has been public for seven
days. A release that fixes a security vulnerability is adopted immediately.**

The delay gives registries, maintainers and scanners time to catch a compromised or broken
release before it reaches this repository, its CI or the toolchains the language packs install
for users. Everything the project downloads is also pinned to an exact version and, where the
project downloads it itself, to a SHA-256.

## Where the rule is enforced

| What | How | Security exception |
|---|---|---|
| Version bumps: Zig in `mise.toml`, GitHub Actions, Cargo dependencies of the examples | Renovate (`renovate.json`): `minimumReleaseAge: "7 days"`; with `internalChecksFilter: "strict"` no PR is opened before then | `vulnerabilityAlerts` has `minimumReleaseAge: null`: a fix for a known advisory (GitHub alerts or OSV, `osvVulnerabilityAlerts`) gets a PR at once, labelled `security`. For a fix without an advisory, force the pending update from Renovate's Dependency Dashboard. |
| The mise binary in CI | `jdx/mise-action` input `minimum_release_age: 7d` | Set the action's `version:` to the fixed release; an explicit version takes precedence. |
| Tools mise resolves in CI (`latest`, `0.16`, …) | `MISE_MINIMUM_RELEASE_AGE=7d` in the workflow. Exact pins such as `zig = "0.16.0"` are not filtered; the bump that introduced them was. | `mise use <tool>@<version> --minimum-release-age 0s`, or an exact pin. |
| Toolchains the language packs install (`wasdon language setup`) | Exact version and SHA-256 per platform in the pack manifest, plus the date the version was released; `wasdon language validate` rejects a pin released less than seven days ago (`docs/language-pack-manifest.md`, `[[tools]]`) | `security = "<advisory URL>"` on the tool skips the age check. |

Contributors who use mise for other projects can apply the same rule locally:
`mise settings minimum_release_age=7d` (global). It is not set in this repository's
`mise.toml` because project settings make mise ask every contributor to trust the file, and the
only tool there is pinned exactly.

## Bumping a pinned toolchain by hand

1. Pick a release at least seven days old, unless it fixes a vulnerability (then link the
   advisory in the commit message and, for a pack, in `security`).
2. Take the download URLs and SHA-256 sums from the project's own release index (for Zig,
   `https://ziglang.org/download/index.json`; for Rust, the `channel-rust-<version>.toml`
   manifest), never from a mirror.
3. Run the pack's conformance suite (`wasdon language conformance <pack> --coverage all`) and
   record any change in instruction counts in `docs/benchmarks.md`.
