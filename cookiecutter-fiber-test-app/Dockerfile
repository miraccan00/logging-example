# syntax=docker/dockerfile:1

FROM golang:1.23-alpine AS build-stage
WORKDIR /app

COPY go.mod go.sum ./
RUN go mod download

COPY . .
RUN CGO_ENABLED=0 GOOS=linux go build -ldflags="-s -w" -trimpath -o /app/app ./cmd/main.go

FROM gcr.io/distroless/static-debian12:nonroot AS build-release-stage
WORKDIR /
COPY --from=build-stage /app/app /app

EXPOSE 8080
USER nonroot:nonroot
ENTRYPOINT ["/app"]
