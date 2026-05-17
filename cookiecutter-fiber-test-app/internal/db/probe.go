package db

import (
	"context"
	"fmt"
	"log/slog"
	"math/rand"
)

var probeEventTypes = []string{"login", "logout", "purchase", "view", "error_event", "checkout", "refund"}

func (d *DB) InitProbeSchema(ctx context.Context) error {
	_, err := d.pool.Exec(ctx, `
		CREATE TABLE IF NOT EXISTS probe_events (
			id         SERIAL PRIMARY KEY,
			event_type TEXT        NOT NULL,
			payload    TEXT,
			created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
		)
	`)
	return err
}

// ProbeRound inserts sample rows, runs a SELECT, then fires intentional SQL errors
// to exercise the full PostgreSQL log pipeline (LOG → ERROR level entries).
func (d *DB) ProbeRound(ctx context.Context, logger *slog.Logger) {
	for i := 0; i < 3; i++ {
		et := probeEventTypes[rand.Intn(len(probeEventTypes))]
		payload := fmt.Sprintf(`{"user_id":%d,"session":"%x"}`, rand.Intn(10000), rand.Int31())
		var id int
		err := d.pool.QueryRow(ctx,
			`INSERT INTO probe_events (event_type, payload) VALUES ($1, $2) RETURNING id`,
			et, payload,
		).Scan(&id)
		if err != nil {
			logger.Error("probe_insert_failed", slog.String("error", err.Error()))
		} else {
			logger.Info("probe_inserted", slog.Int("id", id), slog.String("event_type", et))
		}
	}

	rows, err := d.pool.Query(ctx, `SELECT id, event_type, created_at FROM probe_events ORDER BY id DESC LIMIT 3`)
	if err != nil {
		logger.Error("probe_select_failed", slog.String("error", err.Error()))
	} else {
		count := 0
		for rows.Next() {
			count++
		}
		rows.Close()
		logger.Info("probe_selected", slog.Int("rows", count))
	}

	// Intentional errors produce ERROR-level entries in PostgreSQL server logs.
	if _, err = d.pool.Exec(ctx, `SELECT * FROM nonexistent_table_xyz_abc`); err != nil {
		logger.Warn("probe_expected_error", slog.String("error", err.Error()))
	}
	if _, err = d.pool.Exec(ctx, `SELECT 1/0`); err != nil {
		logger.Warn("probe_expected_error", slog.String("error", err.Error()))
	}
}
