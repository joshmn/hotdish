FROM crystallang/crystal:1.4.1-alpine AS build
RUN apk add --no-cache sqlite-static openssl-dev openssl-libs-static zlib-static yaml-static
WORKDIR /src
COPY shard.yml shard.lock ./
RUN shards install --production
COPY . .
RUN shards build hotdish --production --release --static --no-debug

FROM alpine:3.16 AS runtime-base
RUN apk add --no-cache openssh-client openssh-keygen openssl tar zstd age ca-certificates tzdata \
  && addgroup -S hotdish \
  && adduser -S -G hotdish -h /var/lib/hotdish hotdish \
  && mkdir -p /var/lib/hotdish/controller \
  && chown -R hotdish:hotdish /var/lib/hotdish
ENV HOTDISH_ETC=/var/lib/hotdish/controller/config
ENV HOTDISH_LISTEN=0.0.0.0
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
