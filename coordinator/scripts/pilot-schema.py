"""Generate a strictly additive upgrade from D1 sqlite_master metadata. No user rows required."""
import json
import sqlite3
import sys
from pathlib import Path

source = Path(__file__).resolve().parents[1]
metadata = json.loads(Path(sys.argv[1]).read_text())[0]["results"]
db = sqlite3.connect(":memory:")
db.execute("PRAGMA foreign_keys=ON")
for kind in ("table", "index", "view", "trigger"):
    for record in metadata:
        if record["type"] == kind and record["sql"]:
            db.execute(record["sql"])

def columns(table):
    return {row[1] for row in db.execute(f"PRAGMA table_info({table})")}

def plan():
    statements = []
    for table, additions in {
        "imba_project_memberships": {"grant_id": "TEXT"},
        "imba_project_invitations": {
            "retry_key": "TEXT", "issued_by_user_id": "TEXT", "issuer_grant_id": "TEXT",
            "issuer_grant_revision": "INTEGER", "rotation_id": "TEXT",
            "invited_by_user_id": "TEXT", "invited_by_email": "TEXT",
        },
        "imba_project_auto_share": {"sharing_since": "TEXT"},
    }.items():
        existing = columns(table)
        if not existing:
            raise ValueError("Missing baseline table " + table)
        for name, datatype in additions.items():
            if name not in existing:
                statements.append(f"ALTER TABLE {table} ADD COLUMN {name} {datatype};")
    schema = sqlite3.connect(":memory:")
    for path in sorted(source.glob("account-*.sql")):
        schema.executescript(path.read_text())
    for name, kind, sql in schema.execute("SELECT name,type,sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'"):
        if db.execute("SELECT 1 FROM sqlite_master WHERE name=? AND type=?", (name,kind)).fetchone():
            continue
        if name not in ("account_display_names", "imba_shared_meetings", "idx_imba_invitations_target_email") and not name.startswith("imba_shared_meetings_"):
            raise ValueError("Unexpected missing object " + name)
        statements.append(sql + ";")
    if not db.execute("SELECT 1 FROM sqlite_master WHERE name='idx_imba_invitation_retry'").fetchone():
        statements.append("CREATE INDEX IF NOT EXISTS idx_imba_invitation_retry ON imba_project_invitations(retry_key);")
    for statement in statements:
        if not statement.startswith(("CREATE ", "ALTER TABLE ")):
            raise ValueError("Non-additive operation")
        db.execute(statement)
    for (table,) in schema.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'"):
        required = {row[1] for row in schema.execute(f"PRAGMA table_info({table})")}
        if not required.issubset(columns(table)):
            raise ValueError("Incomplete migration for " + table)
    return statements

migration = plan()
if plan() or db.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
    raise ValueError("Schema replay failed")
print("\n".join(migration))
