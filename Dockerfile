FROM crystallang/crystal:1.22.3-alpine AS build
RUN apk add --no-cache sqlite-static openssl-dev openssl-libs-static zlib-static yaml-static
WORKDIR /src
COPY shard.yml shard.lock ./
RUN shards install --production
COPY . .
ARG CRYSTAL_OPT=--release
ARG HOTDISH_BUILD=
RUN HOTDISH_BUILD="$HOTDISH_BUILD" shards build hotdish --production $CRYSTAL_OPT --static --no-debug

FROM alpine:3.21 AS runtime-base
RUN apk add --no-cache openssh-client openssh-keygen sshpass openssl tar zstd age rclone ca-certificates tzdata \
  && adduser -S -D -H -u 99 -G users -h /var/lib/hotdish hotdish \
  && mkdir -p /var/lib/hotdish/controller \
  && chown -R 99:100 /var/lib/hotdish
COPY --from=tailscale/tailscale:stable /usr/local/bin/tailscale /usr/local/bin/tailscaled /usr/local/bin/
ENV HOTDISH_ETC=/var/lib/hotdish/controller/config
ENV HOTDISH_LISTEN=0.0.0.0
ENV HOTDISH_AGENT_LISTEN=0.0.0.0:8041
USER hotdish
VOLUME /var/lib/hotdish/controller
EXPOSE 8040 8041
ENTRYPOINT ["hotdish"]
CMD ["serve", "--role", "controller"]

FROM runtime-base AS prebuilt
ARG TARGETARCH
COPY --chmod=0755 dist/hotdish-linux-${TARGETARCH} /usr/local/bin/hotdish

FROM runtime-base AS runtime
COPY --from=build --chmod=0755 /src/bin/hotdish /usr/local/bin/hotdish
