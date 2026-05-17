package main

import (
	"context"
	"log/slog"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/gofiber/fiber/v2"
	"github.com/gofiber/fiber/v2/middleware/recover"

	appdb "github.com/miraccan00/hellofiber/internal/db"
	"github.com/miraccan00/hellofiber/internal/handler"
	"github.com/miraccan00/hellofiber/internal/logger"
	"github.com/miraccan00/hellofiber/internal/middleware"
)

func main() {
	log := logger.New()

	appCtx, appCancel := context.WithCancel(context.Background())
	defer appCancel()

	// ── Database ────────────────────────────────────────────────────────────────
	var db *appdb.DB
	if dsn := os.Getenv("DATABASE_URL"); dsn != "" {
		connCtx, connCancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer connCancel()

		var err error
		db, err = appdb.New(connCtx, dsn)
		if err != nil {
			log.Error("db_connect_failed", slog.String("error", err.Error()))
			os.Exit(1)
		}
		defer db.Close()

		if err := db.InitSchema(context.Background()); err != nil {
			log.Error("db_schema_failed", slog.String("error", err.Error()))
			os.Exit(1)
		}
		if err := db.InitProbeSchema(context.Background()); err != nil {
			log.Error("db_probe_schema_failed", slog.String("error", err.Error()))
			os.Exit(1)
		}
		log.Info("db_connected")

		go dbProbe(appCtx, db, log, parseInterval(os.Getenv("PROBE_INTERVAL"), 30*time.Second))
	} else {
		log.Warn("db_not_configured", slog.String("hint", "set DATABASE_URL to enable /api/v1/notes and db probe"))
	}

	// ── Heartbeat ───────────────────────────────────────────────────────────────
	go heartbeat(appCtx, log, parseInterval(os.Getenv("HEARTBEAT_INTERVAL"), 5*time.Second))

	// ── Fiber ───────────────────────────────────────────────────────────────────
	app := fiber.New(fiber.Config{
		DisableStartupMessage: true,
		ReadTimeout:           10 * time.Second,
		WriteTimeout:          10 * time.Second,
	})

	app.Use(recover.New())
	app.Use(middleware.RequestLogger(log))

	app.Get("/healthz", handler.Healthz)
	app.Get("/hello", handler.Hello)
	app.Get("/log", handler.LogHandler)

	api := app.Group("/api/v1")
	if db != nil {
		notes := handler.NewNoteHandler(db)
		api.Post("/notes", notes.Create)
		api.Get("/notes", notes.List)
		api.Get("/notes/:id", notes.Get)
		api.Delete("/notes/:id", notes.Delete)
	} else {
		api.All("/notes*", func(c *fiber.Ctx) error {
			return c.Status(fiber.StatusServiceUnavailable).JSON(fiber.Map{
				"error": "database not configured",
			})
		})
	}

	addr := ":" + envOr("PORT", "8080")
	go func() {
		log.Info("server_starting", slog.String("addr", addr))
		if err := app.Listen(addr); err != nil {
			log.Error("server_listen_failed", slog.String("error", err.Error()))
			os.Exit(1)
		}
	}()

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGINT, syscall.SIGTERM)
	<-stop

	appCancel()

	log.Info("server_shutting_down")
	shutdownCtx, shutdownCancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer shutdownCancel()
	if err := app.ShutdownWithContext(shutdownCtx); err != nil {
		log.Error("server_shutdown_failed", slog.String("error", err.Error()))
	}
	log.Info("server_stopped")
}

func heartbeat(ctx context.Context, log *slog.Logger, interval time.Duration) {
	t := time.NewTicker(interval)
	defer t.Stop()
	count := 0
	for {
		select {
		case <-ctx.Done():
			return
		case now := <-t.C:
			count++
			log.Info("heartbeat",
				slog.Int("count", count),
				slog.String("emitted_at", now.UTC().Format(time.RFC3339Nano)),
			)
		}
	}
}

func dbProbe(ctx context.Context, d *appdb.DB, log *slog.Logger, interval time.Duration) {
	t := time.NewTicker(interval)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			log.Info("db_probe_start")
			d.ProbeRound(ctx, log)
			log.Info("db_probe_done")
		}
	}
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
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
