FROM golang:1.25-alpine AS build-stage
WORKDIR /app

COPY go.mod go.sum ./
RUN go mod download

COPY . .
RUN CGO_ENABLED=0 GOOS=linux go build -ldflags="-s -w" -trimpath -o /app/app ./cmd/main.go

FROM alpine:3.21 AS build-release-stage
RUN addgroup -g 65532 nonroot && adduser -u 65532 -G nonroot -D nonroot
WORKDIR /
COPY --from=build-stage /app/app /app

EXPOSE 8080
USER nonroot:nonroot
ENTRYPOINT ["/app"]
