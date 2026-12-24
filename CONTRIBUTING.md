# Contributing

Issues and pull requests are welcome. For a larger change, open an issue first so we can agree on the approach.

## Layout

| Path               | Contents                                                                                                                                                   |
| ------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `repository.yaml`  | Makes this repository a Home Assistant app repository.                                                                                                     |
| `lan_dhcp/`        | The app: `config.yaml`, its documentation, changelog, AppArmor profile, icon and logo, option translations, and the image (`Dockerfile`, `entrypoint.sh`). |
| `lan_dhcp/status/` | The read-only Ingress page and its Go tests.                                                                                                               |
| `tests/`           | The image tests (`run.sh`, `ingress.sh`), the release script test (`record-release.sh`), and fixtures.                                                     |
| `.github/`         | CI workflows, the release scripts, Renovate configuration, templates.                                                                                      |

## Develop and test

You need Docker, Node.js (the version in `.nvmrc`) and [ShellCheck](https://www.shellcheck.net/). Use Go (the version in `lan_dhcp/status/go.mod`) to work on the Ingress page.

```sh
npm ci
npx biome ci                                    # formatting and lint
shellcheck lan_dhcp/entrypoint.sh tests/*.sh .github/scripts/*.sh
.github/scripts/check-release.sh                # app version and changelog
tests/record-release.sh                         # the release script, in a throwaway repository
(cd lan_dhcp/status && go vet ./... && go test ./...)
docker build -t lan-dhcp:test lan_dhcp
tests/run.sh lan-dhcp:test
```

`tests/run.sh` runs the entrypoint through its failure cases, then starts the image on a temporary Docker network
and leases addresses to test clients. It removes the network when it finishes. `tests/config/` is a fixture on a
private test subnet. CI loads the AppArmor profile under a Supervisor-style app name and reruns the suite with
it enforced. The Ingress test uses an isolated bridge that mimics Supervisor networking.

Pull requests run the same checks, plus the [Home Assistant app linter](https://github.com/frenck/action-addon-linter).
The `CI result` job must pass before a merge.

## Releases

Every merge to `main` that changes the app (anything in `lan_dhcp/` apart from its changelog) releases it.
Don't bump the version or write a changelog entry in the pull request.
A pull request that changes the app needs exactly one label, or CI fails:

| Label           | Use it for                                                                           | Release           |
| --------------- | ------------------------------------------------------------------------------------ | ----------------- |
| `release:patch` | A compatible fix or maintenance                                                      | `1.4.2` → `1.4.3` |
| `release:minor` | A compatible feature                                                                 | `1.4.2` → `1.5.0` |
| `release:major` | A change that makes users change their configuration, or a title with `!` (`feat!:`) | `1.4.2` → `2.0.0` |

Renovate labels its own updates, and uses `release:review` for one that needs you to pick a level.
After you change a label, rerun the failed jobs.
Changes outside `lan_dhcp/`, such as tests, CI or the README, need no label and don't release.

After the merge, CI on `main`:

1. builds and tests the image, tags the merge commit `v<version>`, and publishes `ghcr.io/lipkau/lan-dhcp:<version>` and a GitHub release, with [gh-tools' release workflow](https://github.com/lipkau/gh-tools#automatic-container-releases);
2. then commits `chore(release): <version>` to `main` (the **Record release** job), which sets `version` in `lan_dhcp/config.yaml` and adds a changelog entry that links to the GitHub release.
   Home Assistant offers the update from this moment.

So `lan_dhcp/config.yaml` at a release tag still names the version before it.
The release notes list pull request titles, so write yours for the person who updates the app.

Use squash or merge commits, so CI can find the pull request of each change.
If a merged pull request blocks the release, correct its label and rerun the newest failed `main` run.
If only **Record release** failed, rerun it; the next push to `main` also catches up.

**Record release** pushes with the `RELEASE_DEPLOY_KEY` secret of the `release` environment, which only `main` may use.
The secret is the private half of a deploy key with write access, and the `main` ruleset lists that key as a bypass actor.

## Update dnsmasq

Renovate opens a pull request for each new release on <https://thekelleys.org.uk/dnsmasq/>, including security fixes such as `2.92rel2`.
It never merges one on its own:

1. Read the [changelog](https://thekelleys.org.uk/dnsmasq/CHANGELOG), above all for changes to DHCP and to options you use.
2. If users have to change their configuration, replace the `release:patch` label with `release:major`.
3. Merge it once CI passes. The merge releases it.

The image build checks the tarball's signature against `lan_dhcp/dnsmasq-signing-key.asc`, Simon Kelley's key (`D6EA CBD6 EE46 B834 248D 1112 15CD DA6A E191 35A2`), and fails if another key signed it.
Replace that file only after you confirm a new key through a source other than the download site.

## Icon and logo

`lan_dhcp/icon.png` is 128 × 128 pixels and `lan_dhcp/logo.png` 250 × 100, as Home Assistant expects. Keep them as
PNGs with a transparent background, and check the logo on a light and a dark background.
