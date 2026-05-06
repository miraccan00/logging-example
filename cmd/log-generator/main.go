package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"
)

func main() {
	logger := newLogger()
	slog.SetDefault(logger)

	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", healthz)
	mux.HandleFunc("/log", logHandler(logger))

	srv := &http.Server{
		Addr:              ":8080",
		Handler:           mux,
		ReadHeaderTimeout: 5 * time.Second,
	}

	ctx, cancel := context.WithCancel(context.Background())
	go heartbeat(ctx, logger, parseInterval(os.Getenv("HEARTBEAT_INTERVAL"), 5*time.Second))

	go func() {
		logger.Info("server starting", "port", 8080)
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			logger.Error("server error", "err", err.Error())
			os.Exit(1)
		}
	}()

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGINT, syscall.SIGTERM)
	<-stop

	logger.Info("shutting down")
	cancel()

	shutdownCtx, shutdownCancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer shutdownCancel()
	_ = srv.Shutdown(shutdownCtx)
}

func newLogger() *slog.Logger {
	level := parseLevel(os.Getenv("LOG_LEVEL"))
	h := slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: level})
	return slog.New(h).With(
		slog.String("service", envOr("SERVICE_NAME", "log-generator")),
		slog.String("environment", envOr("ENVIRONMENT", "dev")),
	)
}

func healthz(w http.ResponseWriter, _ *http.Request) {
	w.WriteHeader(http.StatusOK)
	_, _ = fmt.Fprint(w, "ok")
}

func logHandler(logger *slog.Logger) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		level := strings.ToLower(r.URL.Query().Get("level"))
		msg := r.URL.Query().Get("msg")
		if msg == "" {
			msg = "manual log"
		}
		switch level {
		case "warn":
			logger.Warn(msg, "source", "manual", "remote", r.RemoteAddr)
		case "error":
			logger.Error(msg, "source", "manual", "remote", r.RemoteAddr)
		case "debug":
			logger.Debug(msg, "source", "manual", "remote", r.RemoteAddr)
		default:
			logger.Info(msg, "source", "manual", "remote", r.RemoteAddr)
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusAccepted)
		_ = json.NewEncoder(w).Encode(map[string]string{
			"status": "logged",
			"level":  level,
			"msg":    msg,
		})
	}
}

func heartbeat(ctx context.Context, logger *slog.Logger, interval time.Duration) {
	t := time.NewTicker(interval)
	defer t.Stop()
	count := 0
	for {
		select {
		case <-ctx.Done():
			return
		case now := <-t.C:
			count++
			logger.Info("periodic heartbeat",
				"count", count,
				"emitted_at", now.UTC().Format(time.RFC3339Nano),
			)
		}
	}
}

func envOr(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

func parseLevel(s string) slog.Level {
	switch strings.ToLower(s) {
	case "debug":
		return slog.LevelDebug
	case "warn", "warning":
		return slog.LevelWarn
	case "error":
		return slog.LevelError
	default:
		return slog.LevelInfo
	}
}

func parseInterval(s string, def time.Duration) time.Duration {
	if s == "" {
		return def
	}
	d, err := time.ParseDuration(s)
	if err != nil || d < time.Second {
		return def
	}
	return d
}
