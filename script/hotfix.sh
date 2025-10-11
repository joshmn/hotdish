#!/usr/bin/env bash
set -euo pipefail

host="${HOTFIX_HOST:-root@tower.local}"
bind="${HOTFIX_BIND:-100.84.181.55}"
root="$(cd "$(dirname "$0")/.." && pwd)"
remote_dir=/tmp/hotdish-hotfix-src

echo "sending source to $host"
COPYFILE_DISABLE=1 tar -C "$root" --no-xattrs --exclude .git --exclude lib --exclude bin --exclude tmp --exclude spec --exclude docs --exclude design -czf - . \
  | ssh "$host" "rm -rf $remote_dir && mkdir -p $remote_dir && tar -xzf - -C $remote_dir"

echo "building on $host with -O1"
ssh "$host" "cd $remote_dir && DOCKER_BUILDKIT=1 docker build -q --target runtime --build-arg CRYSTAL_OPT=-O1 -t hotdish:hotfix . >/dev/null"

echo "restarting the panel on the hotfix build"
ssh "$host" "docker rm -f hotdish >/dev/null 2>&1; docker run -d --name hotdish --restart unless-stopped \
  -l net.unraid.docker.managed=dockerman -l 'net.unraid.docker.webui=http://[IP]:[PORT:8040]/' \
  -e TZ=\"\$(cat /etc/timezone 2>/dev/null || echo America/Chicago)\" -e HOTDISH_LISTEN=0.0.0.0 -e HOTDISH_LOG_LEVEL=info \
  -v /mnt/user/appdata/hotdish:/var/lib/hotdish/controller:rw \
  --user 99:100 --init -p $bind:8040:8040 -p $bind:8041:8041 \
  hotdish:hotfix serve --role controller >/dev/null && sleep 5 && docker exec hotdish hotdish version && curl -s -o /dev/null -w 'panel %{http_code}\n' http://$bind:8040/login"
echo "done. the next tagged release puts it back on the ghcr image"
