FROM docker.io/hexpm/elixir:1.18.3-erlang-27.3-debian-bookworm-20250317-slim AS builder

RUN apt-get update -y && \
    apt-get install -y --no-install-recommends build-essential cmake git && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /app

RUN mix local.hex --force && \
    mix local.rebar --force

ENV MIX_ENV=prod

COPY mix.exs mix.lock ./
RUN mix deps.get --only prod && \
    mix deps.compile

COPY config config
COPY priv priv
COPY lib lib

RUN mix compile && \
    mix release

FROM docker.io/library/debian:bookworm-20250317-slim AS runtime

RUN apt-get update -y && \
    apt-get install -y --no-install-recommends libstdc++6 openssl libncurses5 locales ca-certificates && \
    rm -rf /var/lib/apt/lists/* && \
    sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && \
    locale-gen

ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8
ENV MIX_ENV=prod

WORKDIR /app

RUN groupadd --gid 10001 waarn && \
    useradd --uid 10001 --gid waarn --home /app --no-create-home --shell /usr/sbin/nologin waarn

COPY --from=builder --chown=waarn:waarn /app/_build/prod/rel/waarn ./
COPY --chown=waarn:waarn waarn.yaml ./waarn.yaml

USER 10001:10001

EXPOSE 4000 4001

CMD ["/app/bin/waarn", "start"]
