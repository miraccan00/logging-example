package middleware

import (
	"log/slog"
	"time"

	"github.com/gofiber/fiber/v2"
	"github.com/google/uuid"
)

const maxBodyLogSize = 512

func RequestLogger(logger *slog.Logger) fiber.Handler {
	return func(c *fiber.Ctx) error {
		start := time.Now()

		requestID := c.Get("X-Request-ID")
		if requestID == "" {
			requestID = uuid.NewString()
		}
		c.Set("X-Request-ID", requestID)
		c.Locals("request_id", requestID)

		// capture body before Next() consumes it
		method := c.Method()
		var bodySnippet string
		if method == fiber.MethodPost || method == fiber.MethodPut || method == fiber.MethodPatch {
			b := c.Body()
			if len(b) > maxBodyLogSize {
				b = b[:maxBodyLogSize]
			}
			bodySnippet = string(b)
		}

		err := c.Next()

		latencyMs := float64(time.Since(start).Microseconds()) / 1000.0
		status := c.Response().StatusCode()

		attrs := []slog.Attr{
			slog.String("request_id", requestID),
			slog.String("method", method),
			slog.String("path", c.Path()),
			slog.Int("status", status),
			slog.Float64("latency_ms", latencyMs),
			slog.String("remote_ip", c.IP()),
			slog.String("user_agent", string(c.Request().Header.UserAgent())),
		}

		if bodySnippet != "" {
			attrs = append(attrs, slog.String("request_body", bodySnippet))
		}

		level := slog.LevelInfo
		switch {
		case status >= 500:
			level = slog.LevelError
		case status >= 400:
			level = slog.LevelWarn
		}

		if err != nil {
			attrs = append(attrs, slog.String("error", err.Error()))
		}

		logger.LogAttrs(c.UserContext(), level, "http_request", attrs...)
		return err
	}
}
