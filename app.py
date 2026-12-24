"""
Warabandi web app  -  Flask + MySQL 8.

The database (warabandi.sql) already contains every business rule (triggers,
stored procedures, views).  This app is only a thin UI layer: it never
re-implements a rule, it just calls the database and shows what the database says.

Environment variables (all optional):
  DB_HOST (127.0.0.1)  DB_PORT (3306)  DB_USER (root)  DB_PASSWORD ("")  DB_NAME (warabandi)
  DB_SSL=1             use TLS to reach the database (hosted MySQL)
  READ_ONLY=1          block every write from the UI (SQL console stays read-only anyway)
  ALLOW_RESET=0        hide / block the "reset demo data" button
"""
import datetime
import decimal
import os
import re
import ssl
import time
import json

import pymysql
import pymysql.cursors
from flask import Flask, jsonify, request, send_from_directory, session, redirect

BASE = os.path.dirname(os.path.abspath(__file__))
SQL_FILE = os.path.join(BASE, "db", "warabandi.sql")
LOCAL_DB_FILE = os.path.join(os.getenv("LOCALAPPDATA", os.path.expanduser("~/.local/share")), "Warabandi", "database.json")
LOCAL_DB = {}
if not os.getenv("VERCEL") and os.path.isfile(LOCAL_DB_FILE):
    with open(LOCAL_DB_FILE, encoding="utf-8") as config_file:
        LOCAL_DB = json.load(config_file)

DB = dict(
    host=os.getenv("DB_HOST", LOCAL_DB.get("host", "127.0.0.1")),
    port=int(os.getenv("DB_PORT", LOCAL_DB.get("port", 3306))),
    user=os.getenv("DB_USER", LOCAL_DB.get("user", "root")),
    password=os.getenv("DB_PASSWORD", LOCAL_DB.get("password", "")),
    name=os.getenv("DB_NAME", LOCAL_DB.get("name", "warabandi")),
)
READ_ONLY = os.getenv("READ_ONLY", "0") == "1"
ALLOW_RESET = os.getenv("ALLOW_RESET", "0") == "1"

app = Flask(__name__, static_folder="web", static_url_path="")


# --------------------------------------------------------------------------
# connection helpers
# --------------------------------------------------------------------------
def connect(with_db=True):
    kw = dict(
        host=DB["host"], port=DB["port"], user=DB["user"], password=DB["password"],
        charset="utf8mb4", autocommit=True, cursorclass=pymysql.cursors.DictCursor,
        # the database triggers refuse to run unless the session is READ COMMITTED
        init_command="SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED",
        connect_timeout=10,
    )
    if with_db:
        kw["database"] = DB["name"]
    if os.getenv("DB_SSL") == "1":
        ctx = ssl.create_default_context(cafile=os.getenv("DB_SSL_CA") or None)
        kw["ssl"] = ctx
    return pymysql.connect(**kw)


def query(sql, args=None, one=False):
    con = connect()
    try:
        with con.cursor() as cur:
            cur.execute(sql, args)
            rows = cur.fetchall()
        return (rows[0] if rows else None) if one else rows
    finally:
        con.close()


def execute(sql, args=None):
    con = connect()
    try:
        with con.cursor() as cur:
            cur.execute(sql, args)
            return cur.lastrowid, cur.rowcount
    finally:
        con.close()


# --------------------------------------------------------------------------
# loading warabandi.sql  (the single source of truth for schema, data, reports)
# --------------------------------------------------------------------------
def split_statements(text):
    """Split a mysql-client style script (with DELIMITER lines) into statements."""
    delim, buf, out = ";", [], []
    for raw in text.splitlines():
        line = raw.strip()
        if not buf and (not line or line.startswith("--")):
            continue
        if line.startswith("--") and buf:
            continue  # full-line comment inside a trigger/procedure body
        if line.upper().startswith("DELIMITER "):
            delim = line.split(None, 1)[1].strip()
            continue
        buf.append(raw)
        if line.endswith(delim):
            stmt = "\n".join(buf).rstrip()
            out.append(stmt[: -len(delim)].rstrip())
            buf = []
    return out


def seed_statements():
    text = open(SQL_FILE, encoding="utf-8").read()
    head = text.split("--  03. REPORTS")[0]          # schema + sample data only
    skip = re.compile(r"^\s*(DROP\s+DATABASE|CREATE\s+DATABASE|USE\s)", re.I)
    return [s for s in split_statements(head) if not skip.match(s)]


def load_reports():
    """Read the 12 report queries (title, description, SQL) from the SQL file."""
    text = open(SQL_FILE, encoding="utf-8").read()
    body = text.split("--  03. REPORTS")[1]
    body = body.split("\n", 2)[2] if body.count("\n") > 2 else body
    reports, cur = [], None
    for line in body.splitlines():
        m = re.match(r"^--\s+(\d+)\.\s+([A-Z][A-Z \-/']+):\s*(.*)$", line)
        if m:
            cur = dict(id=int(m.group(1)), title=m.group(2).title(), desc=m.group(3), sql=[])
            reports.append(cur)
            continue
        if cur is None:
            continue
        s = line.strip()
        if s.startswith("--"):
            if not cur["sql"]:
                cur["desc"] += " " + s.lstrip("- ").strip()
        elif s:
            cur["sql"].append(line)
    for r in reports:
        sql = "\n".join(r["sql"]).strip()
        r["param"] = None
        if "@balance_threshold" in sql:                # report 4: threshold is user-editable
            sql = re.sub(r"SET @balance_threshold = \d+;\s*", "", sql)
            sql = sql.replace("@balance_threshold", "%s")
            r["param"] = dict(name="threshold", label="Minimum balance (Rs)", default=500)
        r["sql"] = sql.rstrip(";").strip()
        r["desc"] = re.sub(r"\s*\(change 500[^)]*\)", "", re.sub(r"\s+", " ", r["desc"])).strip()
    return reports


REPORTS = load_reports()


def seed_database(con):
    with con.cursor() as cur:
        for stmt in seed_statements():
            cur.execute(stmt)


def wipe_database(con):
    with con.cursor() as cur:
        cur.execute("SET FOREIGN_KEY_CHECKS=0")
        cur.execute("SELECT table_name n FROM information_schema.views WHERE table_schema=DATABASE()")
        for r in cur.fetchall():
            cur.execute("DROP VIEW IF EXISTS `%s`" % r["n"])
        cur.execute("SELECT routine_name n FROM information_schema.routines WHERE routine_schema=DATABASE()")
        for r in cur.fetchall():
            cur.execute("DROP PROCEDURE IF EXISTS `%s`" % r["n"])
        cur.execute("SELECT table_name n FROM information_schema.tables "
                    "WHERE table_schema=DATABASE() AND table_type='BASE TABLE'")
        for r in cur.fetchall():
            cur.execute("DROP TABLE IF EXISTS `%s`" % r["n"])
        cur.execute("SET FOREIGN_KEY_CHECKS=1")


def ensure_schema():
    """Create the database + load sample data the first time the app starts."""
    last = None
    for _ in range(60):                                # wait for MySQL to come up
        try:
            root = connect(with_db=False)
            break
        except pymysql.MySQLError as e:
            last = e
            time.sleep(2)
    else:
        raise RuntimeError("MySQL not reachable: %s" % last)
    try:
        with root.cursor() as cur:
            try:
                cur.execute("CREATE DATABASE IF NOT EXISTS `%s` CHARACTER SET utf8mb4" % DB["name"])
            except pymysql.MySQLError:
                pass                                   # hosted DBs may not allow it; DB already exists
            cur.execute("SELECT GET_LOCK('warabandi.init', 60) l")
        con = connect()
        try:
            with con.cursor() as cur:
                cur.execute("SHOW TABLES LIKE 'tehsil'")
                if not cur.fetchone():
                    print("[init] empty database -> loading warabandi.sql ...", flush=True)
                    seed_database(con)
                    print("[init] done", flush=True)
        finally:
            con.close()
    finally:
        root.close()


# --------------------------------------------------------------------------
# JSON + error handling
# --------------------------------------------------------------------------
def clean(v):
    if isinstance(v, decimal.Decimal):
        f = float(v)
        return int(f) if f == int(f) and abs(f) < 1e15 else round(f, 2)
    if isinstance(v, datetime.datetime):
        return v.strftime("%Y-%m-%d %H:%M")
    if isinstance(v, (datetime.date,)):
        return v.isoformat()
    if isinstance(v, (bytes, bytearray)):
        return v.decode("utf-8", "replace")
    return v


def rows_json(rows):
    return [{k: clean(v) for k, v in r.items()} for r in rows]


@app.errorhandler(pymysql.MySQLError)
def db_error(e):
    code = e.args[0] if e.args else 0
    msg = e.args[1] if len(e.args) > 1 else str(e)
    kind = "rule" if code == 1644 else "constraint" if code in (3819, 1062, 1452, 1451, 4025) else "error"
    if code == 3819 and "water_log_chk" in msg:
        msg = "week_start must be a Monday, and actual_end must be after actual_start. (" + msg + ")"
    if code == 1062:
        msg = "Duplicate value: " + msg
    return jsonify(error=msg, kind=kind, code=code), 400


@app.errorhandler(ValueError)
def value_error(e):
    return jsonify(error=str(e), kind="input"), 400


@app.before_request
def guard_writes():
    if READ_ONLY and request.method != "GET" and request.path not in ("/api/sql", "/login"):
        return jsonify(error="This deployment is read-only.", kind="input"), 403


def body():
    return request.get_json(silent=True) or {}


def need(d, *keys):
    miss = [k for k in keys if d.get(k) in (None, "")]
    if miss:
        raise ValueError("Missing: " + ", ".join(miss))
    return [d[k] for k in keys]


def as_int(v, name):
    try:
        return int(v)
    except (TypeError, ValueError):
        raise ValueError("%s must be a whole number" % name)


# --------------------------------------------------------------------------
# pages + meta
# --------------------------------------------------------------------------
@app.route("/")
def index():
    return send_from_directory(app.static_folder, "index.html")


@app.route("/api/meta")
def meta():
    v = query("SELECT VERSION() v, CURRENT_DATE d, @@transaction_isolation iso", one=True)
    return jsonify(db_version=v["v"], today=clean(v["d"]), read_only=READ_ONLY, allow_reset=ALLOW_RESET,
                   db_name=DB["name"])


@app.route("/api/summary")
def summary():
    s = query("""SELECT
      (SELECT COUNT(*) FROM tehsil) tehsils, (SELECT COUNT(*) FROM village) villages,
      (SELECT COUNT(*) FROM watercourse) watercourses, (SELECT COUNT(*) FROM outlet) outlets,
      (SELECT COUNT(*) FROM farmer) farmers, (SELECT COALESCE(SUM(acres),0) FROM land_holding) acres,
      (SELECT COUNT(*) FROM turn_slot) turns, (SELECT COUNT(*) FROM violation) violations,
      (SELECT COALESCE(SUM(penalty_amount),0) FROM violation) fines,
      (SELECT COALESCE(SUM(base_amount+penalty_amount),0) FROM abiana_bill) billed,
      (SELECT COALESCE(SUM(amount),0) FROM payment) collected,
      (SELECT COUNT(*) FROM swap_request WHERE status='pending') pending_swaps,
      (SELECT COUNT(*) FROM v_defaulters) defaulters""", one=True)
    return jsonify(
        totals={k: clean(v) for k, v in s.items()},
        recovery=rows_json(query("SELECT tehsil, bills, billed, collected, recovery_pct FROM v_recovery_by_tehsil ORDER BY tehsil_id")),
        monthly=rows_json(query("""SELECT DATE_FORMAT(paid_on,'%Y-%m') month, SUM(amount) collected
                                   FROM payment GROUP BY month ORDER BY month""")),
        shortfall=rows_json(query("SELECT * FROM v_entitled_vs_allotted ORDER BY shortfall_hours DESC, farmer_id LIMIT 6")),
    )


# --------------------------------------------------------------------------
# hierarchy / schedule / farmers
# --------------------------------------------------------------------------
@app.route("/api/hierarchy")
def hierarchy():
    rows = query("""
      SELECT t.id tid, t.name tehsil, v.id vid, v.name village, w.id wid, w.code watercourse,
             o.id oid, o.code outlet,
             (SELECT COUNT(*) FROM land_holding h WHERE h.outlet_id=o.id) farmers,
             (SELECT COALESCE(SUM(h.acres),0) FROM land_holding h WHERE h.outlet_id=o.id) acres,
             (SELECT COALESCE(SUM(s.end_minute-s.start_minute),0)/60 FROM turn_slot s WHERE s.outlet_id=o.id) booked_hours
      FROM tehsil t JOIN village v ON v.tehsil_id=t.id JOIN watercourse w ON w.village_id=v.id
      JOIN outlet o ON o.watercourse_id=w.id ORDER BY t.id, v.id, w.id, o.id""")
    tree = {}
    for r in rows:
        t = tree.setdefault(r["tid"], dict(id=r["tid"], name=r["tehsil"], villages={}))
        v = t["villages"].setdefault(r["vid"], dict(id=r["vid"], name=r["village"], watercourses={}))
        w = v["watercourses"].setdefault(r["wid"], dict(id=r["wid"], code=r["watercourse"], outlets=[]))
        w["outlets"].append(dict(id=r["oid"], code=r["outlet"], farmers=clean(r["farmers"]),
                                 acres=clean(r["acres"]), booked_hours=clean(r["booked_hours"])))
    out = []
    for t in tree.values():
        t["villages"] = list(t["villages"].values())
        for v in t["villages"]:
            v["watercourses"] = list(v["watercourses"].values())
        out.append(t)
    return jsonify(out)


@app.route("/api/outlet/<int:oid>")
def outlet(oid):
    o = query("""SELECT o.id, o.code, w.id watercourse_id, w.code watercourse, v.name village, t.name tehsil
                 FROM outlet o JOIN watercourse w ON w.id=o.watercourse_id JOIN village v ON v.id=w.village_id
                 JOIN tehsil t ON t.id=v.tehsil_id WHERE o.id=%s""", (oid,), one=True)
    if not o:
        return jsonify(error="Outlet not found"), 404
    slots = query("""SELECT s.id, s.weekday_no, s.start_minute, s.end_minute, f.id farmer_id, f.full_name,
                            f.registration_no, h.acres
                     FROM turn_slot s JOIN farmer f ON f.id=s.farmer_id
                     LEFT JOIN land_holding h ON h.farmer_id=f.id AND h.outlet_id=s.outlet_id
                     WHERE s.outlet_id=%s ORDER BY s.weekday_no, s.start_minute""", (oid,))
    holders = query("""SELECT f.id, f.registration_no, f.full_name, h.acres,
                         (SELECT COUNT(*) FROM turn_slot s WHERE s.farmer_id=f.id AND s.outlet_id=h.outlet_id) turns
                       FROM land_holding h JOIN farmer f ON f.id=h.farmer_id WHERE h.outlet_id=%s ORDER BY f.id""", (oid,))
    eligible = query("""SELECT DISTINCT f.id, f.registration_no, f.full_name FROM farmer f
                        JOIN land_holding h ON h.farmer_id=f.id JOIN outlet o2 ON o2.id=h.outlet_id
                        WHERE o2.watercourse_id=%s ORDER BY f.id""", (o["watercourse_id"],))
    return jsonify(outlet=rows_json([o])[0], slots=rows_json(slots), holders=rows_json(holders),
                   eligible=rows_json(eligible))


@app.route("/api/slots", methods=["GET", "POST"])
def slots():
    if request.method == "POST":
        d = body()
        oid, fid, wd, st, en = need(d, "outlet_id", "farmer_id", "weekday_no", "start_minute", "end_minute")
        sid, _ = execute("INSERT INTO turn_slot (outlet_id, farmer_id, weekday_no, start_minute, end_minute) "
                         "VALUES (%s,%s,%s,%s,%s)",
                         (as_int(oid, "outlet"), as_int(fid, "farmer"), as_int(wd, "weekday"),
                          as_int(st, "start"), as_int(en, "end")))
        return jsonify(ok=True, id=sid)
    rows = query("""SELECT s.id, o.code outlet, s.outlet_id, s.weekday_no, s.start_minute, s.end_minute,
                           f.id farmer_id, f.full_name FROM turn_slot s JOIN outlet o ON o.id=s.outlet_id
                    JOIN farmer f ON f.id=s.farmer_id ORDER BY s.outlet_id, s.weekday_no, s.start_minute""")
    return jsonify(rows_json(rows))


@app.route("/api/database")
def database_structure():
    tables = query("SELECT TABLE_NAME name, TABLE_TYPE type FROM information_schema.TABLES WHERE TABLE_SCHEMA=%s ORDER BY TABLE_NAME", (DB["name"],))
    columns = query("SELECT TABLE_NAME table_name,COLUMN_NAME name,COLUMN_TYPE type,IS_NULLABLE nullable,COLUMN_KEY column_key,EXTRA extra,COLUMN_DEFAULT default_value FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=%s ORDER BY TABLE_NAME,ORDINAL_POSITION", (DB["name"],))
    relations = query("SELECT TABLE_NAME source,COLUMN_NAME source_column,REFERENCED_TABLE_NAME target,REFERENCED_COLUMN_NAME target_column FROM information_schema.KEY_COLUMN_USAGE WHERE TABLE_SCHEMA=%s AND REFERENCED_TABLE_NAME IS NOT NULL", (DB["name"],))
    triggers=query("SELECT TRIGGER_NAME name,EVENT_OBJECT_TABLE table_name,EVENT_MANIPULATION event,ACTION_TIMING timing,ACTION_STATEMENT definition FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA=%s",(DB["name"],))
    routines=query("SELECT ROUTINE_NAME name,ROUTINE_TYPE type,ROUTINE_DEFINITION definition FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA=%s",(DB["name"],))
    indexes=query("SELECT TABLE_NAME table_name,INDEX_NAME name,COLUMN_NAME column_name,NON_UNIQUE non_unique FROM information_schema.STATISTICS WHERE TABLE_SCHEMA=%s ORDER BY TABLE_NAME,INDEX_NAME,SEQ_IN_INDEX",(DB["name"],))
    constraints=query("SELECT TABLE_NAME table_name,CONSTRAINT_NAME name,CONSTRAINT_TYPE type FROM information_schema.TABLE_CONSTRAINTS WHERE TABLE_SCHEMA=%s ORDER BY TABLE_NAME",(DB["name"],))
    return jsonify(tables=tables, columns=columns, relations=relations,triggers=triggers,routines=routines,indexes=indexes,constraints=constraints)

@app.route("/api/database/<name>")
def database_records(name):
    allowed = query("SELECT TABLE_NAME name FROM information_schema.TABLES WHERE TABLE_SCHEMA=%s", (DB["name"],))
    if name not in [r["name"] for r in allowed]:
        return jsonify(error="Table not found"),404
    return jsonify(rows_json(query("SELECT * FROM `"+name.replace("`","")+"` LIMIT 200")))

@app.route("/api/database/<name>", methods=["POST", "PATCH", "DELETE"])
def change_database_record(name):
    valid = query("SELECT TABLE_NAME name FROM information_schema.TABLES WHERE TABLE_SCHEMA=%s AND TABLE_TYPE='BASE TABLE'", (DB["name"],))
    if name not in [t["name"] for t in valid]:
        raise ValueError("Choose a base table to change records.")
    columns = query("SELECT COLUMN_NAME name,COLUMN_KEY column_key,EXTRA extra FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=%s AND TABLE_NAME=%s",(DB["name"],name))
    names = {c["name"] for c in columns if "GENERATED" not in c["extra"]}
    quote = lambda x: "`"+x.replace("`","")+"`"
    d=body()
    values=d.get("values",{})
    if not isinstance(values,dict) or any(k not in names for k in values):
        raise ValueError("Unknown column.")
    if request.method=="POST":
        if not values:
            raise ValueError("Enter the new record.")
        cols=list(values)
        fid,count=execute("INSERT INTO "+quote(name)+" ("+",".join(map(quote,cols))+") VALUES ("+",".join(["%s"]*len(cols))+")",tuple(values.values()))
    else:
        keys=d.get("keys",{})
        primary=[c["name"] for c in columns if c["column_key"]=="PRI"]
        if not primary or set(keys)!=set(primary) or any(keys[k] is None for k in primary):
            raise ValueError("All primary key values are required.")
        where=" AND ".join(quote(k)+"=%s" for k in primary)
        if request.method=="DELETE":
            fid,count=execute("DELETE FROM "+quote(name)+" WHERE "+where,tuple(keys[k] for k in primary))
        else:
            if not values:
                raise ValueError("Enter values to update.")
            fid,count=execute("UPDATE "+quote(name)+" SET "+",".join(quote(k)+"=%s" for k in values)+" WHERE "+where,tuple(values.values())+tuple(keys[k] for k in primary))
    return jsonify(ok=True,affected=count)

@app.route("/api/database/<name>/import", methods=["POST"])
def import_records(name):
    import csv
    import io
    valid=query("SELECT TABLE_NAME name FROM information_schema.TABLES WHERE TABLE_SCHEMA=%s AND TABLE_TYPE='BASE TABLE'",(DB["name"],))
    if name not in [t["name"] for t in valid]:
        raise ValueError("Choose a base table.")
    text=body().get("csv","")
    if len(text)>1000000:
        raise ValueError("CSV must be smaller than 1 MB.")
    reader=csv.DictReader(io.StringIO(text.lstrip("\ufeff")))
    cols=reader.fieldnames
    allowed={c["name"] for c in query("SELECT COLUMN_NAME name FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=%s AND TABLE_NAME=%s AND EXTRA NOT LIKE '%%GENERATED%%'",(DB["name"],name))}
    if not cols or len(set(cols))!=len(cols) or any(c not in allowed for c in cols):
        raise ValueError("CSV headers must be unique SQL column names from this table.")
    records=list(reader)
    if not records or len(records)>1000 or any(None in r or None in r.values() for r in records):
        raise ValueError("Import 1 to 1000 rows with matching columns.")
    quote=lambda n:"`"+n.replace("`","")+"`"
    sql="INSERT INTO "+quote(name)+" ("+",".join(map(quote,cols))+") VALUES ("+",".join(["%s"]*len(cols))+")"
    con=connect()
    try:
        con.begin()
        with con.cursor() as cur:
            for row in records:
                cur.execute(sql,tuple(None if row[c]=="" else row[c] for c in cols))
        con.commit()
    except Exception:
        con.rollback()
        raise
    finally:
        con.close()
    return jsonify(ok=True,imported=len(records))

@app.route("/api/farmer-options")
def farmer_options():
    return jsonify(villages=query("SELECT id,name FROM village ORDER BY name"),
        outlets=query("SELECT id,code FROM outlet ORDER BY code"))

@app.route("/api/farmers", methods=["POST"])
def add_farmer():
    d=body()
    registration, name, village, outlet, acres=need(d,"registration_no","full_name","village_id","outlet_id","acres")
    if not str(name).strip() or len(str(name).strip())>100 or not str(registration).strip() or len(str(registration).strip())>30:
        raise ValueError("Enter a name and registration number within the allowed length.")
    if decimal.Decimal(str(acres)) <= 0:
        raise ValueError("Acres must be greater than zero.")
    con=connect()
    try:
        con.begin()
        with con.cursor() as cur:
            cur.execute("INSERT INTO farmer(village_id,registration_no,full_name) VALUES(%s,%s,%s)",(village,str(registration).strip(),str(name).strip()))
            fid=cur.lastrowid
            cur.execute("INSERT INTO land_holding(farmer_id,outlet_id,acres) VALUES(%s,%s,%s)",(fid,outlet,acres))
        con.commit()
        return jsonify(id=fid),201
    except Exception:
        con.rollback()
        raise
    finally:
        con.close()

@app.route("/api/farmers")
def farmers():
    q = "%" + (request.args.get("q") or "") + "%"
    rows = query("""SELECT f.id, f.registration_no, f.full_name, v.name village, t.name tehsil,
                      (SELECT COALESCE(SUM(acres),0) FROM land_holding WHERE farmer_id=f.id) acres,
                      e.entitled_hours, e.allotted_hours, e.shortfall_hours,
                      (SELECT COALESCE(SUM(base_amount+penalty_amount),0) FROM abiana_bill WHERE farmer_id=f.id) billed,
                      (SELECT COALESCE(SUM(p.amount),0) FROM payment p JOIN abiana_bill b ON b.id=p.bill_id WHERE b.farmer_id=f.id) paid
                    FROM farmer f JOIN village v ON v.id=f.village_id JOIN tehsil t ON t.id=v.tehsil_id
                    JOIN v_entitled_vs_allotted e ON e.farmer_id=f.id
                    WHERE f.full_name LIKE %s OR f.registration_no LIKE %s ORDER BY f.id""", (q, q))
    return jsonify(rows_json(rows))


@app.route("/api/farmers/<int:fid>")
def farmer(fid):
    f = query("""SELECT f.id, f.registration_no, f.full_name, v.name village, t.name tehsil
                 FROM farmer f JOIN village v ON v.id=f.village_id JOIN tehsil t ON t.id=v.tehsil_id
                 WHERE f.id=%s""", (fid,), one=True)
    if not f:
        return jsonify(error="Farmer not found"), 404
    land = query("SELECT o.code outlet, h.acres FROM land_holding h JOIN outlet o ON o.id=h.outlet_id WHERE h.farmer_id=%s", (fid,))
    turns = query("""SELECT s.id, o.code outlet, s.weekday_no, s.start_minute, s.end_minute FROM turn_slot s
                     JOIN outlet o ON o.id=s.outlet_id WHERE s.farmer_id=%s ORDER BY s.weekday_no""", (fid,))
    ent = query("SELECT entitled_hours, allotted_hours, shortfall_hours FROM v_entitled_vs_allotted WHERE farmer_id=%s", (fid,), one=True)
    bills = query("""SELECT b.id, r.season_year, r.season, b.billed_acres, b.base_amount, b.penalty_amount,
                       b.base_amount+b.penalty_amount billed, COALESCE(SUM(p.amount),0) paid,
                       b.base_amount+b.penalty_amount-COALESCE(SUM(p.amount),0) outstanding, b.issued_on, b.due_on
                     FROM abiana_bill b JOIN abiana_rate r ON r.id=b.rate_id LEFT JOIN payment p ON p.bill_id=b.id
                     WHERE b.farmer_id=%s GROUP BY b.id, r.season_year, r.season ORDER BY b.id""", (fid,))
    viol = query("""SELECT v.id, l.week_start, v.excess_minutes, v.penalty_amount, v.bill_id FROM violation v
                    JOIN water_log l ON l.id=v.water_log_id WHERE l.farmer_id=%s ORDER BY l.week_start""", (fid,))
    return jsonify(farmer=rows_json([f])[0], land=rows_json(land), turns=rows_json(turns),
                   entitlement=rows_json([ent])[0], bills=rows_json(bills), violations=rows_json(viol))


# --------------------------------------------------------------------------
# swap requests
# --------------------------------------------------------------------------
SWAP_SQL = """
  SELECT r.id, r.status, r.requested_at, r.decided_at, st.full_name officer, r.officer_id,
         r.slot_a, r.slot_b, fa.full_name farmer_a, fb.full_name farmer_b,
         oa.code outlet_a, ob.code outlet_b, sa.weekday_no day_a, sa.start_minute start_a, sa.end_minute end_a,
         sb.weekday_no day_b, sb.start_minute start_b, sb.end_minute end_b,
         (oa.watercourse_id = ob.watercourse_id) same_watercourse,
         (sa.farmer_id = r.farmer_a AND sb.farmer_id = r.farmer_b) owners_unchanged
  FROM swap_request r JOIN turn_slot sa ON sa.id=r.slot_a JOIN turn_slot sb ON sb.id=r.slot_b
  JOIN outlet oa ON oa.id=sa.outlet_id JOIN outlet ob ON ob.id=sb.outlet_id
  JOIN farmer fa ON fa.id=r.farmer_a JOIN farmer fb ON fb.id=r.farmer_b
  LEFT JOIN staff st ON st.id=r.officer_id ORDER BY r.id"""


@app.route("/api/staff")
def staff():
    return jsonify(rows_json(query("SELECT s.id, s.full_name, t.name tehsil FROM staff s JOIN tehsil t ON t.id=s.tehsil_id ORDER BY s.id")))


@app.route("/api/swaps", methods=["GET", "POST"])
def swaps():
    if request.method == "POST":
        a, b = need(body(), "slot_a", "slot_b")
        a, b = as_int(a, "slot_a"), as_int(b, "slot_b")
        ra = query("SELECT farmer_id FROM turn_slot WHERE id=%s", (a,), one=True)
        rb = query("SELECT farmer_id FROM turn_slot WHERE id=%s", (b,), one=True)
        if not ra or not rb:
            raise ValueError("Both turn slots must exist")
        sid, _ = execute("INSERT INTO swap_request (slot_a, slot_b, farmer_a, farmer_b) VALUES (%s,%s,%s,%s)",
                         (a, b, ra["farmer_id"], rb["farmer_id"]))
        return jsonify(ok=True, id=sid)
    return jsonify(rows_json(query(SWAP_SQL)))


@app.route("/api/swaps/<int:rid>/approve", methods=["POST"])
def swap_approve(rid):
    (officer,) = need(body(), "officer_id")
    execute("CALL sp_approve_swap(%s,%s)", (rid, as_int(officer, "officer_id")))
    return jsonify(ok=True)


@app.route("/api/swaps/<int:rid>/reject", methods=["POST"])
def swap_reject(rid):
    (officer,) = need(body(), "officer_id")
    officer = as_int(officer, "officer_id")
    ok = query("""SELECT 1 x FROM swap_request r JOIN turn_slot s ON s.id=r.slot_a JOIN outlet o ON o.id=s.outlet_id
                  JOIN watercourse w ON w.id=o.watercourse_id JOIN village v ON v.id=w.village_id
                  JOIN staff st ON st.tehsil_id=v.tehsil_id AND st.id=%s WHERE r.id=%s""", (officer, rid), one=True)
    if not ok:
        raise ValueError("Officer must serve the watercourse tehsil (or request does not exist)")
    _, n = execute("UPDATE swap_request SET status='rejected', officer_id=%s, decided_at=CURRENT_TIMESTAMP "
                   "WHERE id=%s AND status='pending'", (officer, rid))
    if not n:
        raise ValueError("Swap request must exist and be pending")
    return jsonify(ok=True)


# --------------------------------------------------------------------------
# water logs  (trigger turns excess usage into a violation by itself)
# --------------------------------------------------------------------------
@app.route("/api/waterlogs", methods=["GET", "POST"])
def waterlogs():
    if request.method == "POST":
        d = body()
        slot, week, a_start, a_end = need(d, "slot_id", "week_start", "actual_start", "actual_end")
        try:
            wk = datetime.date.fromisoformat(str(week)[:10])
        except ValueError:
            raise ValueError("week_start must be a date (YYYY-MM-DD)")
        if wk.weekday() != 0:
            raise ValueError("week_start must be a Monday")
        a_start, a_end = str(a_start).replace("T", " "), str(a_end).replace("T", " ")
        lid, n = execute("""INSERT INTO water_log (slot_id, week_start, farmer_id, scheduled_start, scheduled_end,
                                                   actual_start, actual_end)
              SELECT id, %s, farmer_id,
                     TIMESTAMPADD(MINUTE,(weekday_no-1)*1440+start_minute,%s),
                     TIMESTAMPADD(MINUTE,(weekday_no-1)*1440+end_minute,%s), %s, %s
              FROM turn_slot WHERE id=%s""", (wk, wk, wk, a_start, a_end, as_int(slot, "slot_id")))
        if not n:
            raise ValueError("Turn slot not found")
        v = query("SELECT excess_minutes, penalty_amount FROM violation WHERE water_log_id=%s", (lid,), one=True)
        return jsonify(ok=True, id=lid, violation=rows_json([v])[0] if v else None)
    rows = query("""SELECT l.id, l.week_start, o.code outlet, f.full_name, s.weekday_no, s.start_minute, s.end_minute,
                           l.actual_start, l.actual_end, v.excess_minutes, v.penalty_amount, v.bill_id
                    FROM water_log l JOIN turn_slot s ON s.id=l.slot_id JOIN outlet o ON o.id=s.outlet_id
                    JOIN farmer f ON f.id=l.farmer_id LEFT JOIN violation v ON v.water_log_id=l.id
                    ORDER BY l.week_start DESC, l.id DESC LIMIT 300""")
    return jsonify(rows_json(rows))


# --------------------------------------------------------------------------
# billing
# --------------------------------------------------------------------------
@app.route("/api/rates", methods=["GET", "POST"])
def rates():
    if request.method == "POST":
        y, s, r = need(body(), "season_year", "season", "rate_per_acre")
        rid, _ = execute("INSERT INTO abiana_rate (season_year, season, rate_per_acre) VALUES (%s,%s,%s)",
                         (as_int(y, "season_year"), s, r))
        return jsonify(ok=True, id=rid)
    return jsonify(rows_json(query("""SELECT r.id, r.season_year, r.season, r.rate_per_acre, COUNT(b.id) bills,
                                      MIN(b.issued_on) issued_on FROM abiana_rate r
                                      LEFT JOIN abiana_bill b ON b.rate_id=r.id GROUP BY r.id ORDER BY r.id""")))


@app.route("/api/bills/generate", methods=["POST"])
def bills_generate():
    rid, issue, due = need(body(), "rate_id", "issue_date", "due_date")
    before = query("SELECT COUNT(*) n FROM abiana_bill", one=True)["n"]
    execute("CALL sp_generate_bills(%s,%s,%s)", (as_int(rid, "rate_id"), issue, due))
    after = query("SELECT COUNT(*) n FROM abiana_bill", one=True)["n"]
    return jsonify(ok=True, created=after - before)


@app.route("/api/bills")
def bills():
    where, args = ["1=1"], []
    if request.args.get("rate_id"):
        where.append("b.rate_id=%s"); args.append(as_int(request.args["rate_id"], "rate_id"))
    if request.args.get("q"):
        where.append("(f.full_name LIKE %s OR f.registration_no LIKE %s)")
        args += ["%" + request.args["q"] + "%"] * 2
    having = {"unpaid": "outstanding > 0", "paid": "outstanding <= 0"}.get(request.args.get("status"), "1=1")
    rows = query(f"""SELECT b.id, f.full_name, f.registration_no, r.season_year, r.season, b.billed_acres,
                       b.base_amount, b.penalty_amount, b.base_amount+b.penalty_amount billed,
                       COALESCE(SUM(p.amount),0) paid,
                       b.base_amount+b.penalty_amount-COALESCE(SUM(p.amount),0) outstanding, b.issued_on, b.due_on
                     FROM abiana_bill b JOIN farmer f ON f.id=b.farmer_id JOIN abiana_rate r ON r.id=b.rate_id
                     LEFT JOIN payment p ON p.bill_id=b.id WHERE {' AND '.join(where)}
                     GROUP BY b.id, f.full_name, f.registration_no, r.season_year, r.season
                     HAVING {having} ORDER BY b.id DESC LIMIT 400""", args)
    return jsonify(rows_json(rows))


@app.route("/api/payments", methods=["GET", "POST"])
def payments():
    if request.method == "POST":
        bid, rec, amt, paid = need(body(), "bill_id", "receipt_no", "amount", "paid_on")
        pid, _ = execute("INSERT INTO payment (bill_id, receipt_no, amount, paid_on) VALUES (%s,%s,%s,%s)",
                         (as_int(bid, "bill_id"), rec, amt, paid))
        return jsonify(ok=True, id=pid)
    return jsonify(rows_json(query("""SELECT p.id, p.receipt_no, p.amount, p.paid_on, p.bill_id, f.full_name
                                      FROM payment p JOIN abiana_bill b ON b.id=p.bill_id
                                      JOIN farmer f ON f.id=b.farmer_id ORDER BY p.id DESC LIMIT 300""")))


# --------------------------------------------------------------------------
# reports (read straight from the .sql file) + read-only SQL console
# --------------------------------------------------------------------------
@app.route("/api/reports")
def reports_list():
    return jsonify([{k: r[k] for k in ("id", "title", "desc", "sql", "param")} for r in REPORTS])


@app.route("/api/reports/<int:rid>")
def report_run(rid):
    r = next((x for x in REPORTS if x["id"] == rid), None)
    if not r:
        return jsonify(error="No such report"), 404
    args = None
    if r["param"]:
        try:
            args = (float(request.args.get(r["param"]["name"], r["param"]["default"])),)
        except ValueError:
            raise ValueError("Threshold must be a number")
    rows = query(r["sql"], args)
    cols = list(rows[0].keys()) if rows else []
    return jsonify(columns=cols, rows=rows_json(rows))


BAD_SQL = re.compile(r"\b(insert|update|delete|drop|alter|create|truncate|grant|revoke|call|set|replace|rename|lock|"
                     r"load|handler|prepare|execute|outfile|dumpfile|load_file|sleep|benchmark|get_lock|release_lock)\b", re.I)


@app.route("/api/sql", methods=["POST"])
def sql_console():
    sql = (body().get("sql") or "").strip().rstrip(";").strip()
    if not sql:
        raise ValueError("Write a query first")
    if ";" in sql:
        raise ValueError("One statement at a time")
    operation = re.match(r"([a-z]+)",sql,re.I)
    operation = operation.group(1).lower() if operation else ""
    allowed={"select","show","describe","desc","explain","with","insert","update","delete","replace","create","alter","drop","truncate","call","rename"}
    if operation not in allowed:
        raise ValueError("Use a table, view, query or stored procedure operation.")
    if READ_ONLY and operation not in {"select","show","describe","desc","explain","with"}:
        raise ValueError("This deployment is read only.")
    if re.search(r"\b(schema|user|grant|revoke|outfile|dumpfile|load_file|mysql|information_schema|performance_schema|sys)\b|\bdatabase\b(?!\s*\()",sql,re.I) or "`" in sql:
        raise ValueError("Run operations inside the current project database only. Avoid schema prefixes.")
    schemas=query("SELECT SCHEMA_NAME name FROM information_schema.SCHEMATA")
    if any(r["name"]!=DB["name"] and re.search(r"\b"+re.escape(r["name"])+r"\s*\.",sql,re.I) for r in schemas):
        raise ValueError("Use the current project database only.")
    if operation in {"insert","update","delete","replace","create","alter","drop","truncate","call","rename"} and not body().get("confirm"):
        return jsonify(error="Confirm this statement before changing the database.",kind="confirmation"),409
    con=connect()
    try:
        with con.cursor() as cur:
            cur.execute(sql)
            affected=cur.rowcount
            cols=[c[0] for c in cur.description] if cur.description else []
            rows=cur.fetchmany(500) if cur.description else []
            while cur.nextset():
                pass
        return jsonify(columns=cols,rows=rows_json(rows),affected=affected,truncated=len(rows)==500)
    finally:
        con.close()



# --------------------------------------------------------------------------
# "try to break the rules" demos + reset
# --------------------------------------------------------------------------
# {unpaid} / {anybill} are filled in with real bill ids when the demo runs
DEMOS = {
    "overlap": ("Add a turn that overlaps an existing one",
                "INSERT INTO turn_slot (outlet_id, farmer_id, weekday_no, start_minute, end_minute) VALUES (1, 5, 1, 400, 500)"),
    "noland": ("Give a turn to a farmer with no land on that watercourse",
               "INSERT INTO turn_slot (outlet_id, farmer_id, weekday_no, start_minute, end_minute) VALUES (1, 40, 5, 600, 700)"),
    "overpay": ("Pay more than the bill balance",
                "INSERT INTO payment (bill_id, receipt_no, amount, paid_on) VALUES ({anybill}, 'DEMO-OVER', 999999999, CURRENT_DATE)"),
    "futurepay": ("Record a payment dated in the future",
                  "INSERT INTO payment (bill_id, receipt_no, amount, paid_on) VALUES ({unpaid}, 'DEMO-FUT', 1, CURRENT_DATE + INTERVAL 30 DAY)"),
    "badweek": ("Log water for a week that does not start on Monday",
                "INSERT INTO water_log (slot_id, week_start, farmer_id, scheduled_start, scheduled_end, actual_start, actual_end) "
                "VALUES (1, '2026-01-06', 1, NOW(), NOW(), NOW(), NOW() + INTERVAL 1 HOUR)"),
    "billorder": ("Generate bills with an issue date older than existing bills",
                  "CALL sp_generate_bills(1, '2000-01-01', '2000-02-01')"),
    "crossswap": ("Approve a swap between two different watercourses (request #2)",
                  "CALL sp_approve_swap(2, 1)"),
    "noofficer": ("Mark a swap as approved without naming an officer",
                  "INSERT INTO swap_request (slot_a, slot_b, farmer_a, farmer_b, status) VALUES (3, 4, 3, 4, 'approved')"),
}


@app.route("/api/demo")
def demo_list():
    return jsonify([dict(key=k, title=v[0], sql=v[1].replace("{anybill}", "1").replace("{unpaid}", "5")) for k, v in DEMOS.items()])


@app.route("/api/demo/<key>", methods=["POST"])
def demo_run(key):
    if key not in DEMOS:
        return jsonify(error="Unknown demo"), 404
    title, sql = DEMOS[key]
    ids = query("""SELECT (SELECT MIN(id) FROM abiana_bill) anybill,
                          (SELECT MIN(b.id) FROM abiana_bill b WHERE b.base_amount+b.penalty_amount >
                              (SELECT COALESCE(SUM(amount),0) FROM payment p WHERE p.bill_id=b.id)) unpaid""", one=True)
    sql = sql.replace("{anybill}", str(ids["anybill"] or 0)).replace("{unpaid}", str(ids["unpaid"] or ids["anybill"] or 0))
    con = connect()
    try:
        with con.cursor() as cur:
            cur.execute("START TRANSACTION")
            try:
                cur.execute(sql)
            except pymysql.MySQLError as e:
                cur.execute("ROLLBACK")
                return jsonify(blocked=True, code=e.args[0], message=e.args[1] if len(e.args) > 1 else str(e),
                               sql=sql, title=title)
            cur.execute("ROLLBACK")
        return jsonify(blocked=False, message="The database allowed it (rolled back, nothing saved).", sql=sql, title=title)
    finally:
        con.close()


@app.route("/api/admin/reset", methods=["POST"])
def reset():
    if not ALLOW_RESET or READ_ONLY:
        return jsonify(error="Reset is disabled on this deployment."), 403
    con = connect()
    try:
        wipe_database(con)
        seed_database(con)
    finally:
        con.close()
    return jsonify(ok=True)


# Windows launcher. Keep the demo separate from the user's MySQL service.
from pathlib import Path
import secrets
import subprocess
import shutil
import webbrowser
import sys
import threading
from waitress import create_server

def start_demo():
    folder = Path(os.environ["LOCALAPPDATA"]) / "Warabandi"
    folder.mkdir(parents=True, exist_ok=True)
    data = folder / "data"
    mysql = Path(os.environ["ProgramFiles"]) / "MySQL/MySQL Server 8.4/bin/mysqld.exe"
    command = [str(mysql), "--no-defaults", f"--datadir={data}", "--console"]
    key = folder / "mysql.key"
    if not data.exists():
        key.write_text(secrets.token_hex(24))
        subprocess.run(command + ["--initialize-insecure"], check=True)

    DB.update(port=3386, password=key.read_text().strip())
    # Reuse our private database if it survived an app restart.
    try:
        existing = connect(with_db=False)
        existing.close()
        return None
    except pymysql.err.OperationalError as error:
        if error.args[0] != 2003:
            raise
    init = folder / "startup.sql"
    init.write_text("ALTER USER 'root'@'localhost' IDENTIFIED BY '" + DB["password"] + "';")
    return subprocess.Popen(command + ["--bind-address=127.0.0.1", "--port=3386",
                                       "--mysqlx=OFF", f"--init-file={init}"],
                            creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0)

# Cloudflare forwards the public hostname. Only direct local requests bypass login.
if os.getenv("VERCEL") and not os.getenv("APP_PASSWORD"):
    raise RuntimeError("Set APP_PASSWORD in Vercel environment variables.")
password = os.getenv("APP_PASSWORD", "1234@")
username = os.getenv("APP_USERNAME", "faizan")

if os.getenv("SECRET_KEY"):
    app.secret_key = os.environ["SECRET_KEY"]
elif os.getenv("VERCEL"):
    raise RuntimeError("Set SECRET_KEY in Vercel environment variables.")
else:
    app_data = Path(os.getenv("LOCALAPPDATA", str(Path.home() / ".local" / "share"))) / "Warabandi"
    app_data.mkdir(parents=True, exist_ok=True)
    session_key_file = app_data / "session.key"
    if not session_key_file.exists():
        session_key_file.write_text(secrets.token_hex(32), encoding="utf-8")
    app.secret_key = session_key_file.read_text(encoding="utf-8").strip()
app.config.update(SESSION_COOKIE_HTTPONLY=True, SESSION_COOKIE_SAMESITE="Lax",
                  SESSION_COOKIE_SECURE=bool(os.getenv("VERCEL")))

@app.route("/online.js")
def open_live_app():
    return "location.replace('http://localhost:8000/'+location.hash)", 200, {"Content-Type":"application/javascript","Access-Control-Allow-Origin":"*"}

@app.route("/login", methods=["GET", "POST"])
def login():
    error = ""
    if request.method == "POST":
        if request.form.get("username", "").strip().casefold() == username.casefold() and secrets.compare_digest(request.form.get("password", ""), password):
            session.clear()
            session["logged_in"] = True
            session.permanent = True
            return redirect("/")
        error = "Username ya password sahi nahi hai."
    return """<!doctype html><html lang="en"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>Sign in · Warabandi</title><style>
    *{box-sizing:border-box}body{margin:0;background:#f4f7f5;color:#243d30;font:15px 'Segoe UI',sans-serif;display:grid;place-items:center;min-height:100vh;padding:20px}
    form{background:white;border:1px solid #e1e8e2;border-radius:16px;padding:36px;width:100%;max-width:380px;box-shadow:0 12px 40px #15382208}
    h1{margin:0 0 6px;font-size:28px}p{color:#768278;margin:0 0 28px}label{display:block;margin:16px 0 6px;font-size:13px}
    input,button{width:100%;padding:12px;border-radius:8px;border:1px solid #d6e0d8;font:inherit}button{background:#28745b;color:white;border:0;margin-top:24px;cursor:pointer}
    input:focus{outline:2px solid #78af92}.error{color:#a13535;font-size:13px;margin-top:16px}
    </style><form method="post"><h1>Warabandi</h1><p>Sign in to your workspace</p>
    <label for="username">Username</label><input id="username" name="username" autocomplete="username" value="faizan" autocapitalize="none" spellcheck="false" required>
    <label for="password">Password</label><input id="password" name="password" type="password" autocomplete="current-password" required>
    <label style="display:flex;align-items:center;gap:8px"><input type="checkbox" style="width:auto" onchange="document.getElementById('password').type=this.checked?'text':'password'">Show password</label><button>Sign in</button><div class="error">""" + error + """</div></form></html>"""

@app.after_request
def prevent_cached_login(response):
    response.headers["Cache-Control"] = "no-store, max-age=0"
    return response

@app.before_request
def require_login():
    if request.endpoint == "login":
        return
    if not os.getenv("VERCEL") and request.host in ("localhost:8000", "127.0.0.1:8000") and "CF-Ray" not in request.headers:
        return
    if session.get("logged_in"):
        if os.getenv("VERCEL") and not os.getenv("DB_HOST") and request.path.startswith("/api/"):
            return jsonify(error="Hosted MySQL is not configured. Contact the project owner.", kind="configuration"), 503
        return
    if request.path.startswith("/api/"):
        return jsonify(error="Please sign in again."), 401
    return redirect("/login")

def save_public_link(log_file, link_file):
    """Cloudflare prints the temporary address to its log after connecting."""
    for _ in range(120):
        text = log_file.read_text(encoding="utf-8", errors="replace")
        match = re.search(r"https://[a-z0-9-]+\.trycloudflare\.com", text)
        if match:
            link_file.write_text(match.group(0) + "\n", encoding="utf-8")
            print("Public link:", match.group(0), flush=True)
            return
        time.sleep(1)
    link_file.write_text("Tunnel could not connect. Check tunnel.log and your internet connection.\n", encoding="utf-8")


def main():
    url = "http://localhost:8000"
    server = create_server(app, host="127.0.0.1", port=8000)
    database = None
    tunnel = None
    tunnel_log = None
    try:
        if "DB_HOST" not in os.environ and not LOCAL_DB:
            database = start_demo()
        ensure_schema()
        print("Local:", url)
        if not os.getenv("NO_BROWSER"):
            webbrowser.open(url)
        cloudflared = shutil.which("cloudflared")
        if not cloudflared and os.name == "nt":
            for directory in (Path(os.environ["ProgramFiles"]) / "cloudflared",
                              Path(os.environ.get("ProgramFiles(x86)", os.environ["ProgramFiles"])) / "cloudflared"):
                candidate = directory / "cloudflared.exe"
                if candidate.exists():
                    cloudflared = str(candidate)
                    break
        if cloudflared:
            print("Public login:", username)
            folder = Path(os.getenv("LOCALAPPDATA", str(Path.home() / ".local" / "share"))) / "Warabandi"
            folder.mkdir(parents=True, exist_ok=True)
            log_file = folder / "tunnel.log"
            link_file = folder / "public-link.txt"
            link_file.write_text("Tunnel is starting. Check this file again in a minute.\n", encoding="utf-8")
            tunnel_log = log_file.open("w", encoding="utf-8")
            tunnel = subprocess.Popen([cloudflared, "tunnel", "--url", url],
                                      stdout=tunnel_log, stderr=subprocess.STDOUT,
                                      creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0)
            threading.Thread(target=save_public_link, args=(log_file, link_file), daemon=True).start()
        else:
            print("Local only. Install tunnel with: winget install Cloudflare.cloudflared")
        server.run()
    finally:
        if tunnel:
            tunnel.terminate()
            tunnel.wait(timeout=15)
        if tunnel_log:
            tunnel_log.close()
        if database and database.poll() is None:
            with connect(False).cursor() as cursor:
                cursor.execute("SHUTDOWN")
            database.wait(timeout=20)

if __name__ == "__main__":
    # pythonw.exe starts without a terminal when Windows signs in.
    if sys.stdout is None or sys.stderr is None:
        folder = Path(os.environ["LOCALAPPDATA"]) / "Warabandi"
        folder.mkdir(parents=True, exist_ok=True)
        sys.stdout = sys.stderr = (folder / "app.log").open("a", encoding="utf-8", buffering=1)
    main()
