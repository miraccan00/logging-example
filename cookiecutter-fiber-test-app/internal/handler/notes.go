package handler

import (
	"errors"
	"log/slog"
	"strconv"
	"time"

	"github.com/gofiber/fiber/v2"
	"github.com/jackc/pgx/v5"

	appdb "github.com/miraccan00/hellofiber/internal/db"
)

type NoteHandler struct {
	db *appdb.DB
}

func NewNoteHandler(d *appdb.DB) *NoteHandler {
	return &NoteHandler{db: d}
}

func (h *NoteHandler) Create(c *fiber.Ctx) error {
	start := time.Now()
	var req struct {
		Title string `json:"title"`
		Body  string `json:"body"`
	}
	if err := c.BodyParser(&req); err != nil {
		slog.WarnContext(c.UserContext(), "notes_create_bad_request",
			slog.String("error", err.Error()),
		)
		return c.Status(fiber.StatusBadRequest).JSON(fiber.Map{"error": "invalid json body"})
	}
	if req.Title == "" {
		slog.WarnContext(c.UserContext(), "notes_create_validation_failed",
			slog.String("reason", "title required"),
		)
		return c.Status(fiber.StatusUnprocessableEntity).JSON(fiber.Map{"error": "title is required"})
	}

	note, err := h.db.CreateNote(c.UserContext(), req.Title, req.Body)
	if err != nil {
		slog.ErrorContext(c.UserContext(), "notes_create_db_error",
			slog.String("error", err.Error()),
			slog.Int64("duration_ms", time.Since(start).Milliseconds()),
		)
		return c.Status(fiber.StatusInternalServerError).JSON(fiber.Map{"error": "database error"})
	}

	slog.InfoContext(c.UserContext(), "notes_created",
		slog.Int("note_id", note.ID),
		slog.String("title", note.Title),
		slog.Int64("duration_ms", time.Since(start).Milliseconds()),
	)
	return c.Status(fiber.StatusCreated).JSON(note)
}

func (h *NoteHandler) List(c *fiber.Ctx) error {
	start := time.Now()
	notes, err := h.db.ListNotes(c.UserContext())
	if err != nil {
		slog.ErrorContext(c.UserContext(), "notes_list_db_error",
			slog.String("error", err.Error()),
		)
		return c.Status(fiber.StatusInternalServerError).JSON(fiber.Map{"error": "database error"})
	}
	if notes == nil {
		notes = []appdb.Note{}
	}

	slog.InfoContext(c.UserContext(), "notes_listed",
		slog.Int("count", len(notes)),
		slog.Int64("duration_ms", time.Since(start).Milliseconds()),
	)
	return c.JSON(notes)
}

func (h *NoteHandler) Get(c *fiber.Ctx) error {
	start := time.Now()
	id, err := strconv.Atoi(c.Params("id"))
	if err != nil {
		return c.Status(fiber.StatusBadRequest).JSON(fiber.Map{"error": "id must be an integer"})
	}

	note, err := h.db.GetNote(c.UserContext(), id)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			slog.WarnContext(c.UserContext(), "notes_get_not_found",
				slog.Int("note_id", id),
			)
			return c.Status(fiber.StatusNotFound).JSON(fiber.Map{"error": "note not found"})
		}
		slog.ErrorContext(c.UserContext(), "notes_get_db_error",
			slog.String("error", err.Error()),
			slog.Int("note_id", id),
		)
		return c.Status(fiber.StatusInternalServerError).JSON(fiber.Map{"error": "database error"})
	}

	slog.InfoContext(c.UserContext(), "notes_fetched",
		slog.Int("note_id", note.ID),
		slog.Int64("duration_ms", time.Since(start).Milliseconds()),
	)
	return c.JSON(note)
}

func (h *NoteHandler) Delete(c *fiber.Ctx) error {
	start := time.Now()
	id, err := strconv.Atoi(c.Params("id"))
	if err != nil {
		return c.Status(fiber.StatusBadRequest).JSON(fiber.Map{"error": "id must be an integer"})
	}

	deleted, err := h.db.DeleteNote(c.UserContext(), id)
	if err != nil {
		slog.ErrorContext(c.UserContext(), "notes_delete_db_error",
			slog.String("error", err.Error()),
			slog.Int("note_id", id),
		)
		return c.Status(fiber.StatusInternalServerError).JSON(fiber.Map{"error": "database error"})
	}
	if !deleted {
		slog.WarnContext(c.UserContext(), "notes_delete_not_found",
			slog.Int("note_id", id),
		)
		return c.Status(fiber.StatusNotFound).JSON(fiber.Map{"error": "note not found"})
	}

	slog.InfoContext(c.UserContext(), "notes_deleted",
		slog.Int("note_id", id),
		slog.Int64("duration_ms", time.Since(start).Milliseconds()),
	)
	return c.SendStatus(fiber.StatusNoContent)
}
