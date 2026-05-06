FROM golang:1.23-alpine AS builder
WORKDIR /src
COPY go.mod ./
COPY main.go ./
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/log-generator .

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=builder /out/log-generator /log-generator
EXPOSE 8080
USER nonroot:nonroot
ENTRYPOINT ["/log-generator"]
