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

	"github.com/yourname/hellofiber/internal/handler"
	"github.com/yourname/hellofiber/internal/logger"
	"github.com/yourname/hellofiber/internal/middleware"
)

func main() {
	log := logger.New()

	app := fiber.New(fiber.Config{
		DisableStartupMessage: true,
		ReadTimeout:           10 * time.Second,
		WriteTimeout:          10 * time.Second,
	})

	app.Use(recover.New())
	app.Use(middleware.RequestLogger(log))

	app.Get("/healthz", handler.Healthz)
	app.Get("/hello", handler.Hello)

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
