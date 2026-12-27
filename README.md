# Hot Dish

Hot Dish is a single-binary (Crystal and SQLite) all-in-one thingie for managing KVM-based virtual machines on your own hardware: a web panel and an agent. Think of it as the golden age of managing VMs from one of the major providers who have succumbed to chasing enterprise contracts because that $5 for 512MB is just not that cool anymore.

Hot Dish does everything 99% of developers actually need (see: not K8S). The most lovely of flows:

1. Add a host and it'll provision and lock down the server for you,
2. Click "New VM", set your vCPU/RAM/disk, and then "Create"
3. Login.

Out of the box: support for SSH keys, different ISOs, backups to rsync.net, SFTP and S3, snapshots, restore, Tailscale, logs, web-based SSH/noVNC, basic monitoring and alerts via Slack-compatible endpoints and email, IP pools, private networks, firewalls, a good-enough API.

What it doesn't support: users with different permissions (you can make more than one account, but every account can do everything), or anything that a web hosting company would want.

It's one static Crystal binary. The web UI, the migrations and the install files are baked in, and the panel keeps everything in one SQLite file. No Postgres, no Redis, no Node to babysit. The same binary is the panel, the agent on each host and the command-line client. Your hosts still need libvirt and QEMU (the installer puts them on for you).

## Where are the docs?

I haven't had time to write them yet. This README is the whole manual for now, so it covers getting from nothing to a running VM and stops there. Everything past that, you'll have to poke at the panel (it's pretty chatty about what each button does) or open an issue and ask me.

## At one point you may have done this

If you've ever made a VM on a bare host, it probably went something like this:

```bash
qemu-img create -f qcow2 -F qcow2 -b noble-server-cloudimg-amd64.img web01.qcow2 40G
cloud-localds web01-seed.iso user-data.yaml network-config.yaml
virt-install --name web01 --memory 4096 --vcpus 2 --import \
  --disk web01.qcow2 --disk web01-seed.iso,device=cdrom \
  --network bridge=br0 --os-variant ubuntu24.04 --noautoconsole
```

### But that's annoying

It's fine the first time. But then:

* You have to remember which IP you gave `web01`, and the answer lives in a text file somewhere (if you're lucky)
* You write `network-config.yaml` again for `web02`, and again for `web03`
* Backups are a thing you'll "get to"
* You find out a VM died when somebody else notices

You may use an LLM to rip a script to manage it. But then that evolves, which evolves, and then that also evolves. Sooner or later you're on V3 of a dinosaur. 

## Do this all better-ish according to one person in about half an hour

And most of that half hour is the host installing packages while you contemplate last night's mac and cheese.

### What you need

* A machine running Ubuntu 24.04 or newer, amd64 or arm64, with root. I like PureVoltage; they don't even know I exist. You may like them too! 
  - if you're wondering my opinions on dedicated server companies, you can view them in [DEDICATED_SERVER_PROVDERS.md](DEDICATED_SERVER_PROVDERS.md)
* `/dev/kvm` on any machine that'll run VMs (most dedicated servers have it; a lot of cheap cloud VMs don't)
* A network bridge on that machine for the VMs to sit on, like `br0`. Note: the installer won't make one for you because changing a host's networking over SSH is how people lose hosts. Adding a host from the panel can make one, with an undo timer.
* Tailscale is ideal if you're a spaz like me. It's optional, but it's the easy safe setup: the panel and SSH never face the internet and it's one less thing that you're responsible for being vulnerable to in this era of internet.

### Install it

Grab `install.sh` from the latest release and run it:

```bash
curl -fsSLO https://github.com/joshmn/hotdish/releases/latest/download/install.sh
sudo bash install.sh --role all
```

It checks the release's checksum and minisign signature before it installs anything, and running it again later is how you upgrade.

`--role all` puts the panel and the hypervisor on the same machine which is the easiest way to start. `--role panel` is the panel by itself (no `/dev/kvm` or bridge needed), and `--role agent` is a host that runs VMs and dials out to a panel somewhere else.

I run my panel on my Unraid, which then talks to my PureVoltage servers.

Toward the end it offers to lock the machine down: SSH keys only, SSH over Tailscale only, and a firewall. It'll only do that after you confirm you've got another way in (IPMI or your provider's rescue console), and it goes on as a trial. You open a fresh SSH session over Tailscale and touch a file to say it worked; if you don't within about two and a half minutes, everything goes back how it was. Pass `--no-harden` to skip all of it, or `--no-tailscale` if you're not using Tailscale.

A few other flags you might want:

```
--bridge br0           skip the bridge question
--confirm-oob          you have IPMI or a rescue console, don't ask
--listen address       the address the panel listens on, default 127.0.0.1
--port number          the port the panel listens on, default 8040
--zfs pool|dataset     put VM storage on ZFS
--version v0.1.0       install a specific release instead of the latest
```

### Open the web UI (herein, and previously `panel`)

The panel listens on `127.0.0.1:8040`, so it's probably not on the internet. Get to it with `tailscale serve`, or an SSH tunnel from your netbook:

```bash
ssh -L 8040:127.0.0.1:8040 you@your-host
```

Then open `http://localhost:8040`. The first visit asks you to make an account and sets up two-factor. Until that account exists, whoever gets to the panel first owns it, so do this before you expose it anywhere. I should probably add some sort of Tailscale auth now that I'm writing this.

If you use Tailscale, give Hot Dish an OAuth client (Settings, then Integrations, then Tailscale) and the panel gets its own address, like `https://hotdish.your-tailnet.ts.net`.

### Add a host

If you installed with `--role all`, the machine you're on is already a host and you can skip this. Woohoo!

But you may have not.

For another machine, press Add a host on the Hosts page and give it the host's address and an SSH login (root or a sudo user, with a password or a key). Hot Dish logs in over SSH, installs the agent and locks the host down. After that the agent dials in to the panel, so a host behind NAT is fine as long as it can reach the panel.

Then paste in the IPs your provider gave you, and Hot Dish hands them out to VMs from there. If you need justification for more IPs to your host, just tell them you don't use Docker because you're a 90s kid who grew up using cPanel.

### Make a VM

Press New VM, pick a name, a size and an OS, and press Create VM. You'll get a live setup log while it boots.

Or do it from your terminal. Make an API token in the panel under Settings, then API tokens, and:

```bash
hotdish login https://panel.your-tailnet.ts.net
hotdish vm create web01 --cpu 2 --ram 4G --disk 40G --ip auto --os ubuntu-24.04 --wait
hotdish vm ssh web01
```

But you probably are reading this because you don't want to chill in your terminal. That's fine.

### Go crash production

You're done. That's a VM with your key on it, an address Hot Dish will remember for you, and backups you can set up under [Settings → Integrations → Backup destinations](docs/features/backups.md#backup-destinations).

## You can, if you want, run the panel in Docker

If you'd rather keep the panel off your hosts, it runs fine in a container. 

```bash
docker run -d --name hotdish --init \
  -v hotdish-data:/var/lib/hotdish/controller \
  -p 127.0.0.1:8040:8040 \
  -p 100.x.y.z:8041:8041 \
  ghcr.io/joshmn/hotdish:latest serve --role controller
```

Port 8040 is the panel and on loopback only. Port 8041 is where your hosts' agents connect; swap `100.x.y.z` for the Docker machine's Tailscale address (`tailscale ip -4` prints it). Everything lives in that volume, keys included, so back it up.

Your hosts then get installed with `--role agent`. On the panel's Hosts page, Add a host has a Paste a command on the host tab that hands you the exact command to run.

For rsync.net and SFTP, the panel runs destination checks and speed tests, and each VM host uploads its own backups. Both need `rclone`. On an older Ubuntu host you can check with `sudo -u hotdish rclone version` and install it with `sudo apt install rclone` if it's missing.

## Some more exhaustive things that I have added because I have needed them once and was like oh you might need them too

Hot Dish also...

* Encrypts VM disks on the host and backs them up to one or more rsync.net accounts, SFTP servers or S3-compatible buckets. You can tune concurrency, cap upload and download speeds, and run a speed test from the panel for each destination. Between full copies it only uploads what changed, and you can turn on restore drills for a VM so you find out a backup is bad before you need it. Under the covers it's libvirt's own backup API (`virsh backup-begin` with checkpoints, so QEMU tracks which blocks changed), compressed with zstd and encrypted with age before anything leaves the host.
* Restores as a new VM or over the old one, on the same host or a different one
* Takes snapshots, by click or on a schedule, for a quick rollback on the same host
* Moves VMs between your hosts, snapshots and all
* Installs Windows, FreeBSD or anything else with an ISO. Hot Dish makes the VM and you click through the installer on the VNC console. I have not tested this a lot and Debian has its own quirks so these may also have some quirks
* Does IPv6, one address per VM, next to IPv4 or on its own
* Adds extra disks, and puts speed limits on a VM's disk and network so one noisy VM can't drag the rest down
* Keeps 90 days of CPU, memory, disk and network charts (hourly points past the first week), plus daily and monthly bandwidth per VM
* Alerts you when a host goes quiet, a disk fills up or a backup fails, by email, Slack, Discord, ntfy or a plain JSON webhook
* Runs per-VM firewalls on the host, so nothing inside the VM can switch them off, plus private networks between VMs and VLANs if your provider gives you one
* Has a terminal and a VNC console in the browser for the day SSH stops answering, and a rescue mode for the day the VM won't boot at all
* Ships logs and metrics from Ubuntu VMs to SigNoz with SigNoz just a single-click away
* Has an API, a CLI, and an audit log that can tell that, yes, you did do that then

## Checking a host

Open **Hosts**, pick a host and go to **Health**. You can see available RAM, disk space by mount, drive health, RAID, CPU load and temperature. Press **Run health check** to save the readings, or set **Routine checks** to hourly, every 6 hours or daily. The schedule starts off for each host.

The panel uses the readings it already collects. A check won't start a memory test, scan a disk or run commands on a VM. Expand a saved check to see what happened, or compare RAM and disk use across the last 90 days.

## Custom metrics

Go to **Monitoring → Custom metrics**, choose a VM or host and create a reporting key. Save the key when it appears. You can also start from the machine’s Monitoring tab. The panel supplies curl, Python and Ruby examples and a button to send a real test report.

Send JSON to `POST /api/v1/metrics/push` over HTTPS with `Authorization: Bearer <reporting key>` and `Content-Type: application/json`. The key determines the destination and can only submit readings. To rotate it, create a replacement, check the last report time, then revoke the original.

```json
{"queue_depth": 12, "duration_ms": 47.5}
```

For timestamps, metric types and dimensions, send a batch. Omit `at` to use the panel time. An optional `at` on a reading overrides the batch time. Both use Unix seconds.

```json
{"readings":[{"metric":"queue_depth","value":12,"dimensions":{"queue":"billing"}},{"metric":"jobs_processed","value":57,"type":"counter"}]}
```

Send up to 24 distinct series per report. Names use lowercase letters, digits and underscores and start with a letter. Each unique set of up to three dimensions creates a series. The panel accepts gauges, cumulative counters (displayed as a rate), increments, durations, booleans (0 or 1) and event timestamps (displayed as age). A later report for the same series and second replaces that sample. Invalid batches are rejected in full. See **Report log** for errors and **Settings** for limits and retention.

New series get charts automatically. Edit a chart to combine series, change its display or pin it to the machine overview or dashboard. Drag a title to move a chart or pull its bottom-right corner to resize it. **Save layout** stores positions in this browser, separately for mobile and desktop. Chart settings and readings live on the panel.

On remote hosts, a process running as `hotdish` or root can also post the same body and headers to `http://localhost/report` through the agent’s Unix socket at `/var/lib/hotdish/host/metrics/report.sock`. The agent must be connected and the key must belong to that host or one of its current VMs. A VM keeps its history and keys across moves. A restored copy has a separate identity. Remove any reporting key copied inside the guest before connecting the copy to the network.

## Command line

The binary is the client too. A taste:

```bash
hotdish vm list
hotdish vm start|stop|reboot|delete web01
hotdish vm resize web01 --cpu 4 --ram 8G --disk 80G --restart
hotdish vm exec web01 -- uptime
hotdish vm console web01
hotdish vm move web01 --to rack
hotdish backup now web01 --wait
hotdish backup restore 12 --as web02 --wait
hotdish host list
hotdish host check rack
hotdish audit --since 24h
```

Every command takes `--help`. Add `--json` for the raw API response, and `--wait` to stick around and watch a job finish.

On a host itself, `hotdish doctor` tells you if anything looks off, and `hotdish upgrade` grabs the latest signed release.

## HTTP API

The CLI uses `/api/v1` on the same server as the panel. Make a token under Settings, then API tokens, and send it as `Authorization: Bearer <token>`.

Open **Settings > API tokens > API reference** to search by path, method or action, copy examples in curl, Python, Ruby or JavaScript (Node.js), and download the OpenAPI JSON document. The reference uses sample data and requires a signed-in browser session.

To generate `openapi.yaml` from the registered routes, run these commands from the repo root. The panel can stay stopped.

```sh
shards install
crystal run script/openapi.cr
```

You can choose the output path with `crystal run script/openapi.cr -- /path/to/api.yaml`. The document covers the v1 HTTP routes, authentication, parameters, success codes and common JSON fields. Some nested objects and optional fields are left open.

The [web app](src/hotdish/web/app.cr) registers both panel and API routes on Amber's `:web` router. They share [controllers](src/hotdish/web/controllers) under `Hotdish::Web::Controllers`. For example, [VMsController](src/hotdish/web/controllers/vms_controller.cr) handles both `GET /vms` and `GET /api/v1/vms`. [Hotdish::Web::Api](src/hotdish/web/api.cr) handles JSON responses and errors.

When adding an API action, describe it in [operations.cr](src/hotdish/web/api/operations.cr) using the controller and action, such as `VMs.api_index`. Run `crystal spec spec/web/openapi_spec.cr` to check coverage.

## Alternatives

Hot Dish is small on purpose. If it doesn't fit, one of these might:

* [Proxmox VE](https://www.proxmox.com/en/proxmox-virtual-environment), a whole Debian-based distribution with clustering, live migration and containers
* [Incus](https://linuxcontainers.org/incus/), for containers and VMs side by side, with clustering
* [Cockpit](https://cockpit-project.org/) with its virtual machines page, if you just want a web UI over libvirt on one box
* [Virtualizor](https://www.virtualizor.com/) caters to web hosting companies and does a whole lot but it hijacks your node.
* [SolusVM](https://www.solus.io/) see above.

## Feedback

If something's broken, confusing or missing, open an issue. I'd love to hear what you're running on it. :)

## License

MIT.
