package handler

import (
	"log/slog"

	"github.com/gofiber/fiber/v2"
)

func Hello(c *fiber.Ctx) error {
	name := c.Query("name", "World")

	slog.InfoContext(c.UserContext(), "hello_request",
		slog.String("name", name),
		slog.Any("request_id", c.Locals("request_id")),
	)

	return c.JSON(fiber.Map{
		"message": "Hello, " + name + "!",
	})
}

func Healthz(c *fiber.Ctx) error {
	return c.JSON(fiber.Map{"status": "ok"})
}
