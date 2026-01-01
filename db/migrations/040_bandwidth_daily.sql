CREATE TABLE bandwidth_daily (
  host_id INTEGER NOT NULL,
  subject TEXT NOT NULL,
  day INTEGER NOT NULL,
  rx_bytes REAL NOT NULL,
  tx_bytes REAL NOT NULL,
  PRIMARY KEY (host_id, subject, day)
) WITHOUT ROWID;

CREATE INDEX bandwidth_daily_day ON bandwidth_daily (day);
