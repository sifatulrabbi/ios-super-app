FROM golang:1.27-bookworm AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=1 go build -o /out/api ./cmd/api && CGO_ENABLED=1 go build -o /out/migrate ./cmd/migrate && CGO_ENABLED=1 go build -o /out/admin ./cmd/admin

FROM debian:bookworm-slim
RUN apt-get update && apt-get install --no-install-recommends -y ca-certificates && rm -rf /var/lib/apt/lists/*
RUN useradd --system --uid 10001 app && mkdir /data && chown app:app /data
COPY --from=build /out/api /usr/local/bin/api
COPY --from=build /out/migrate /usr/local/bin/migrate
COPY --from=build /out/admin /usr/local/bin/admin
USER app
ENV DATABASE_PATH=/data/app.sqlite LISTEN_ADDR=0.0.0.0:8435
EXPOSE 8435
ENTRYPOINT ["/usr/local/bin/api"]
# Last, so a new revision reuses every cached layer above. `make status` reads it back from each tag.
ARG REVISION=unknown
LABEL org.opencontainers.image.revision=$REVISION
