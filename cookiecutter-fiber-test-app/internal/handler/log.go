package handler

import (
	"log/slog"
	"strings"

	"github.com/gofiber/fiber/v2"
)

// LogHandler handles GET /log?level=<level>&msg=<msg>
// Manually emits a structured log entry at the requested level.
func LogHandler(c *fiber.Ctx) error {
	level := strings.ToLower(c.Query("level"))
	msg := c.Query("msg")
	if msg == "" {
		msg = "manual log"
	}
	ctx := c.UserContext()
	switch level {
	case "warn":
		slog.WarnContext(ctx, msg, slog.String("source", "manual"), slog.String("remote", c.IP()))
	case "error":
		slog.ErrorContext(ctx, msg, slog.String("source", "manual"), slog.String("remote", c.IP()))
	case "debug":
		slog.DebugContext(ctx, msg, slog.String("source", "manual"), slog.String("remote", c.IP()))
	default:
		slog.InfoContext(ctx, msg, slog.String("source", "manual"), slog.String("remote", c.IP()))
		level = "info"
	}
	return c.Status(fiber.StatusAccepted).JSON(fiber.Map{
		"status": "logged",
		"level":  level,
		"msg":    msg,
	})
}
