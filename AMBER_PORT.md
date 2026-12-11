# Amber migration workspace

The migration starts on `amber-port` from `c7ae1ff`. The separate local worktree is `~/code/crystal/hotdish-amber`; the main checkout remains on `main`. The web adapter now uses Amber 2.0.0-beta.19 with Crystal 1.22.3. The domain engine, SQLite migrations, jobs, agent protocol, CLI behavior and embedded frontend remain the compatibility target.

The local `CONVENTIONS.md` and `docs/architecture.md` were copied into this worktree because Git excludes those paths. Implementation agents must read them. Agent worktrees need their own copies of these local instructions.

## Tower sandbox

| Resource | Live instance | Migration sandbox |
| --- | --- | --- |
| Container | `hotdish` | `hotdish-amber` |
| Local image tag | `hotdish:dev` | `hotdish:amber-dev` |
| Panel port on tower's Tailscale IP | 8040 | 8140 |
| Agent port on tower's Tailscale IP | 8041 | 8141 |
| Controller data | `/mnt/user/appdata/hotdish` | `/mnt/user/appdata/hotdish-amber` |
| Build source | `/mnt/user/appdata/hotdish-dev-src` | `/mnt/user/appdata/hotdish-amber-src` |
| Sandbox backups | Not used by this script | `/mnt/user/appdata/hotdish-amber-backups` |

Prepare or deploy from the migration branch:

```sh
~/.config/hotdish-release/dev-deploy-amber.sh --dry-run
~/.config/hotdish-release/dev-deploy-amber.sh
~/.config/hotdish-release/dev-deploy-amber.sh --release
~/.config/hotdish-release/dev-deploy-amber.sh --no-build
~/.config/hotdish-release/dev-deploy-amber.sh --stop
```

The wrapper runs [script/dev-deploy-amber](script/dev-deploy-amber). It builds the current worktree, including uncommitted changes, and refuses other branches. `--dry-run` does not connect or mutate anything. `--stop` retains the sandbox's data. The existing `dev-deploy.sh` still replaces the live instance and must not be used for this branch.

The sandbox starts with a fresh database, fresh keys and no hosts or integration credentials. Create its first account over Tailscale and enroll a dedicated test agent at `https://100.84.181.55:8141`. Panel pages are at `http://100.84.181.55:8140`. Check that generated enrollment instructions include port 8141; set the sandbox's agent public address explicitly if needed.

Do not mount or copy the live controller directory into a running sandbox. A copied controller contains identity, schedules, host records and integration secrets that could perform real work. Testing a production-shaped dataset requires a separately prepared sanitized fixture and dedicated test resources. Tests using a real hypervisor must use dedicated test VMs and storage.

Use the existing DNS name for the live panel and the Tailscale IP for the sandbox. Browser cookies are scoped by hostname, not port; if accessing both by the same hostname or IP, use separate browser profiles. The script does not alter the existing HTTPS proxy or Tailscale Serve configuration.

Before replacing an existing sandbox container, the script stops it and backs up its entire controller directory, including configuration and keys. It records the preceding image ID when available. A failed health check returns failure; it does not automatically roll back a potentially migrated database. A rollback restores a matched sandbox image and sandbox data backup while the sandbox is stopped. Backups are retained for deliberate cleanup. The script never prunes tower's shared Docker images.

## Migration checkpoints

1. Establish test and build baselines on the pinned starting state.
2. Prove Amber boot, authentication, assets, request tests and raw websockets.
3. Port feature groups in isolated agent worktrees, with shared files owned by the integration lead.
4. Verify API, browser, streaming and agent compatibility before each integration batch.
5. Build and test on tower's sandbox, then verify portable Linux amd64 and arm64 artifacts.

Database/ORM replacement, compiler-fork adoption and domain behavior changes have their own changesets. The sandbox deployment is independent of the live service. See the verification record below for the current state.

## Implemented boundaries

`Hotdish::Web::Controllers` contains native Amber controllers and explicit HTTP route declarations. Convenience verb macros are deliberately avoided because this Amber beta also registers OPTIONS against the same action. GET endpoints have explicit HEAD companions. Generic VM and host tab routes are registered after specific feature routes because Amber matches in declaration order.

`Web::RequestData` owns bounded JSON and form parsing. It preserves repeated multipart fields, caches parsed bodies for CSRF and actions, and leaves binary ISO chunks streaming. `Web::PageContext` owns page asset metadata. `Web::Forms` and `Web::Presenters` own form and rendering data; shared identities live in `Auth::Identity`. Architecture specs prohibit framework imports and web references from domain features.

Authentication, CSRF, errors and request limits wrap the native Amber pipeline, including raw WebSocket handshakes. Parameterized socket URLs resolve through native controller routes before upgrading, since beta 19's raw socket registry only matches literal paths. HTTP/2 is disabled for this migration; it needs a separate transport/authentication verification pass.

The compiler stays on standard Crystal. A response stream is bound before the retry read loop in `S3::UrlReader`; this avoids a Crystal 1.22.3 code-generation failure exposed by Amber's HTTP response subclass while keeping the same download stream and retry behavior. Compiler-fork adoption is still separate work.

## Verification record

The baseline suite on `c7ae1ff` built with Crystal 1.22.3 and had one existing intermittent failure: `LocalHost::SerialSession reports EOF when the process exits` received no `bye` output. Other runs also expose timing-sensitive PTY output assertions and background test fibers that access already-closed fixture databases. These are recorded separately from HTTP migration failures.

The route-contract fixture records all 349 declared baseline HTTP and WebSocket routes, including expanded path constants. It checks each route resolves to its intended pattern, catching generic-route shadowing. Additional regressions cover OPTIONS write prevention, bounded request bodies and queries, JSON reuse after CSRF, repeated multipart fields, URL identifier isolation, binary ISO chunks, and real TCP WebSocket authentication/origin/path handling.

Final `script/check` on December 9, 2026: **3,585 examples, zero failures, zero errors, 16 pending**. Formatting and CSS checks pass. The EOF fixture now waits until the parent has consumed its output before exiting; this test-only synchronization passed 100 repeated checks and leaves production code unchanged. Scoped Ameba checks retain inherited complexity/style findings; lint remains advisory in CI.

Local production code generation and CLI version/help checks pass. Tower built and runs the static Linux amd64 image `hotdish:amber-dev`, build `2db3c33-amber1209090539`. This was the initial migration image; the architecture cleanup deployment below supersedes it. The container is `hotdish-amber`, with only `/mnt/user/appdata/hotdish-amber` mounted as its controller data.

Verified on the running sandbox: health JSON reports database and hosts healthy; login redirects to the first-account setup page, which returns 200; baked CSS returns 200; anonymous API and WebSocket requests return 401. Create the sandbox's first account at **http://100.84.181.55:8140/login/setup**. Its agent public URL is configured as `https://100.84.181.55:8141`. No live hosts, credentials or controller data were imported. The live container's ID, image and start time were identical before and after the initial sandbox deployment.

Native Linux arm64 release-build and startup verification is recorded below; real hypervisor and backup-data validation remain separate from those checks. The isolated sandbox remains a development preview; the supervised live trial below is a separate deployment.

## Supervised live trial

The user approved a live cutover on December 9, 2026. The initial live trial ran Amber image `sha256:65dfc9f24637b4aa86ece9d5d1b2571ea1016685414d585808dc8b17df8f58db` against the existing `/mnt/user/appdata/hotdish` controller directory on ports **8040/8041**. Its environment, entrypoint, arguments, user, working directory, mounts, port bindings, restart policy, network mode and init setting match the previous container. The current panel URL is **http://100.84.181.55:8040/**. At the user's request, the Tailscale HTTPS 443 forwarding was removed on December 9, 2026; `tailscale serve status` reports no serve configuration. The unrelated Nginx 443 listener on the tower was left in place. Both dedicated panel ports, 8040 and 8140, still pass health checks. Do not recreate 443 forwarding for Hotdish.

There were no queued, waiting or running jobs at cutover. The previous controller exited cleanly with status 0. Before starting Amber, its entire data directory was copied to `/mnt/user/appdata/hotdish-amber-trials/20261209-072028/controller`; SQLite `PRAGMA quick_check` on that backup returned `ok`. Container configuration snapshots are stored alongside it, in a private backup directory.

The original container is retained as `hotdish-before-amber-20261209-072028`, stopped with automatic restart disabled. The existing user and four VM records remain present. Both remote hosts, `pv-dallas` and `p12-ru35-36`, reconnected and are sending fresh heartbeats. HTTPS health, login-page and embedded-asset checks pass. No VM power or disk mutations were performed as part of these deployment checks; authenticated browser and VM workflow trials remain operator validation.

To return to the preceding binary from this workstation:

```sh
~/.config/hotdish-release/amber-trial-rollback.sh
```

The helper verifies the candidate image, refuses active jobs, stops Amber before starting the old container, restores its restart policy, and checks health. It retains current controller data and preserves the ended Amber container for inspection. Restoring the historical data snapshot is a separate recovery decision, because it would discard writes made during the trial. The unrelated `dev-deploy.sh --rollback` selects the published image and is not this trial's rollback command.

## Architecture cleanup

Presentation types live under `Hotdish::Web::Presenters`; form values and parsers live under `Hotdish::Web::Forms`. Templates receive prepared data, including application/public layout state. Templates do not read requests, query repositories/settings, execute commands or mutate page assets. Test-only SQL statement tracking checks rendering separately from preparation, including helpers whose database errors would otherwise be rescued. Architecture specs enforce the namespace and template dependency boundaries.

VM and host controllers are divided by feature: access, power, configuration, networking, guest operations, moves, enrollment and maintenance. Their public method/path contract is unchanged. Host backup credentials and address ownership checks belong to feature operations rather than controllers.

`LocalHost` composes state-owning inventory, disk storage, networking, console, administration, image, resource and provisioning objects. They receive specific dependencies, not the entire host. `Remote::Connection` owns transport, pending requests and reconnect/recovery state. Restore downloading/chain reconstruction lives in `Backups::RestoreDownloader`; backup schedules own their validation and persistence separately from backup execution. `VMs::Placement` owns placement eligibility/ranking with typed requirements and capacity inputs; creation retains its reservation lock.

Generated artifacts have feature-owned builders: VM guest disk scripts, guest SSH/network-migration scripts, SigNoz configuration/install scripts, installer network scripts/netplan, and libvirt network XML. Fixed scripts remain constants. Builders produce bytes; the existing operations execute them through their established command boundaries.

Standard Crystal 1.22.3 remains in use. Final combined `script/check` on December 9, 2026 passed: **3,623 examples, zero failures, zero errors, 17 pending**. Formatting, CSS budget and changed-line whitespace checks pass. Local production CLI code generation and version/help checks pass. The suite still emits background transfer/heartbeat teardown exceptions recorded in earlier focused runs; these do not fail its assertions.

Independent installer artifact review passed 101 comparisons covering byte-identical shell/YAML output, quoting, rollback behavior and input validation; generated shell scripts also passed `sh -n`. The earlier 3,585-example result applies to the deployed Amber migration. The architecture cleanup was subsequently deployed to sandbox and live as recorded below.


## Architecture cleanup deployment

On December 9, 2026, source `502e65d` was built on tower as `502e65d-amber1209101020`, image `sha256:974a7f0065316eaf6769576d2c90111ff40d49cb70e57fd021533f4a1f9c1263`. Sandbox `hotdish-amber` runs it on 8140/8141. Its prior data was backed up under `/mnt/user/appdata/hotdish-amber-backups/20261209-081318-nhFE7O` before replacement. Login, two-factor enrollment, 25 authenticated/read-only routes and logout passed against the deployed sandbox.

The same image was promoted to live `hotdish` on 8040/8041 after verifying configuration equivalence and no active jobs. The existing controller directory, environment, user, command, mounts and published ports were preserved. The stopped controller directory was backed up to `/mnt/user/appdata/hotdish-amber-trials/20261209-101626-464241-cleanup/controller`; its SQLite `quick_check` returned `ok`. The preceding Amber container is retained as `hotdish-before-cleanup-20261209-101626-464241`, stopped with restart disabled. The replacement has `unless-stopped` restart policy.

Live verification passed login, two-factor enrollment, 69 authenticated/read-only routes covering all four VMs, hosts, jobs, settings, backup pages and embedded assets, plus logout. Temporary verification accounts and their sessions/recovery codes were removed. Both remote hosts reconnected with fresh heartbeats. Health reports database and hosts healthy. No Hotdish 443 forwarding was recreated; `tailscale serve status` still reports no serve configuration.

Separate isolated actual-server verification passed 46 HTTP/WebSocket checks, including VM creation and settled power states, configuration, jobs, raw serial WebSocket I/O, backup schedule persistence/validation, CSRF rejection, token scopes and revocation. These use the fake host driver. Backup-without-S3 and missing-restore validation passed; real libvirt operations, successful S3 transfer, and restored-data integrity remain unverified by this deployment exercise.

The reviewed promotion procedure is stored in [script/promote-amber](script/promote-amber). Run `python3 script/promote-amber` for preflight or add `--apply` to promote the currently running sandbox image. It stages an inert container, compares configuration, prepares recovery before stopping live, and recovers by container ID on cutover failure. It refuses promotion when live already runs that image.

To return to the preceding Amber image while retaining current controller data:

```sh
~/.config/hotdish-release/amber-cleanup-rollback.sh
```

This helper targets the immediately preceding Amber container. The earlier `amber-trial-rollback.sh` applies only after returning to that initial Amber image. Restoring historical controller data is a separate operation.

Deployment and workflow verification logs and reusable smoke harnesses are retained locally under `~/.config/hotdish-release/verification/502e65d/`.


Native Linux arm64 verification also passed for source `502e65d`, using Crystal 1.22.3 on Alpine with the release CI flags `shards build hotdish --production -O3 --static --no-debug`. The static aarch64 executable ran in a separate source-free Alpine container. Eleven HTTP checks covered health GET/HEAD, first-account setup, embedded CSS GET/HEAD, anonymous API rejection, OPTIONS rejection, and the login state after account creation. This certifies build/startup behavior, not real hypervisor support or backup data integrity.

The arm64 binary, SHA256SUMS, build/runtime logs and HTTP results are retained at `/Users/joshmn/code/crystal/hotdish-arm64-artifacts/502e65d/`. Binary SHA256: `d3b42c0303c1aef14218b83746bf159520ffadce2f8459b902f0278c441ed8c7`. No release was published. The user elected to perform real backup/restore testing personally.


## New VM field order

Source `08a9927`, build `08a9927-amber1209121639`, moved the existing Host selector between Name and System, ahead of Size. The template change has no net line increase. All 10 existing new-VM form examples passed. The image `sha256:fea584678228aa8ce7f8da41169290364054d53c227870fc45e73ba5914d6969` was deployed to sandbox and live, preserving their existing ports and controller data. The previous live container is `hotdish-before-cleanup-20261209-122053-261536`; its controller backup is `/mnt/user/appdata/hotdish-amber-trials/20261209-122053-261536-cleanup/controller`. The current `amber-cleanup-rollback.sh` helper now returns to that preceding cleanup build.

Authenticated live verification confirmed Name, Host, System, then Size in the rendered form. Login, two-factor enrollment and logout passed; temporary verification accounts and sessions were removed.
