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

	appdb "github.com/yourname/hellofiber/internal/db"
	"github.com/yourname/hellofiber/internal/handler"
	"github.com/yourname/hellofiber/internal/logger"
	"github.com/yourname/hellofiber/internal/middleware"
)

func main() {
	log := logger.New()

	// ── Database ────────────────────────────────────────────────────────────────
	var db *appdb.DB
	if dsn := os.Getenv("DATABASE_URL"); dsn != "" {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()

		var err error
		db, err = appdb.New(ctx, dsn)
		if err != nil {
			log.Error("db_connect_failed", slog.String("error", err.Error()))
			os.Exit(1)
		}
		defer db.Close()

		if err := db.InitSchema(context.Background()); err != nil {
			log.Error("db_schema_failed", slog.String("error", err.Error()))
			os.Exit(1)
		}
		log.Info("db_connected")
	} else {
		log.Warn("db_not_configured", slog.String("hint", "set DATABASE_URL to enable /api/v1/notes"))
	}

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

	// Notes CRUD — sadece DB bağlıysa aktif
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

	log.Info("server_shutting_down")
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := app.ShutdownWithContext(ctx); err != nil {
		log.Error("server_shutdown_failed", slog.String("error", err.Error()))
	}
	log.Info("server_stopped")
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}
