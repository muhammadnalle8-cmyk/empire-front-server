FROM dart:stable AS build
WORKDIR /app
COPY bin/empire_front_server.dart bin/empire_front_server.dart
RUN dart compile exe bin/empire_front_server.dart -o /app/empire_front_server

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y ca-certificates && rm -rf /var/lib/apt/lists/*
WORKDIR /app
RUN mkdir -p /app/data
COPY --from=build /app/empire_front_server /app/empire_front_server
ENV PORT=8080
ENV DATA_PATH=/app/data/store.json
EXPOSE 8080
ENTRYPOINT ["/app/empire_front_server"]
