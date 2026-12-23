#!/bin/sh
#
# SIM 相邻小区采样数据库
# 每个 SIM 一个独立 SQLite 库: /tmp/tracker-sim/<sim>/neighbors.db
# 由 tracker-sim 每轮 AT^MONNC 查询成功后调用 sim_db_record 写入
#
# 表结构:
#   rounds(ts, cells)    每轮一条, cells=0 表示本轮无邻区(NONE)
#   cells(ts, rat, arfcn, cell_id, rsrp, rsrq, sinr, rxlev, rscp, ecno)
#     rat: NR/LTE/WCDMA/GSM
#     cell_id: NR/LTE 为十进制 PCI, WCDMA 为 PSC, GSM 为 BSIC
#
# 依赖 atcmd_get_sim_monnc_realtime 解析后保留在进程内的全局变量:
#   NC_GSM / NC_WCDMA / NC_LTE / NC_NR
#
# UCI 配置(位于 sim.<sim>):
#   pciAutoSelect      1/true 开启自动优选小区时才启用本数据库, 默认关闭
#   neighborMaxRounds  最多保留轮数, 默认 360, 范围 10~10000
#
# 性能约定: 每轮只启动一次 awk(生成 SQL)和一次 sqlite3(执行事务),
# 配置直接读该进程已 config_load 的 UCI 变量, 不再额外 fork uci/jq/date。
#
# 查询函数(只读, 输出制表符分隔的 TSV):
#   sim_db_top_stable_nr  <sim> <limit>
#   sim_db_top_stable_lte <sim> <limit>
#   sim_db_top_rsrp_nr    <sim> <limit>
#   sim_db_top_rsrp_lte   <sim> <limit>

SIM_DB_MAX_DEFAULT=360
SIM_DB_MIN_LIMIT=10
SIM_DB_MAX_LIMIT=10000
SIM_DB_READY_DB=""
SIM_DB_ENABLE=0
SIM_DB_MAX_ROUNDS="${SIM_DB_MAX_DEFAULT}"
SIM_DB_QUERY_LIMIT=5
SIM_DB_QUERY_LIMIT_MAX=50
SIM_DB_TAB=$(printf '\t')

function _sim_db_log()
{
    if command -v _log >/dev/null 2>&1; then
        _log "neighbor_db: $*"
    else
        echo "neighbor_db: $*" >&2
    fi
}

# 读取当前 SIM 的入库配置到 SIM_DB_ENABLE / SIM_DB_MAX_ROUNDS
# tracker-sim 每轮在 check_base 中已 config_load sim, 这里直接读内存变量, 不再 fork uci
function sim_db_config()
{
    local sim="$1"
    local auto_select="" max=""

    if command -v config_get >/dev/null 2>&1; then
        config_get auto_select "$sim" pciAutoSelect
        config_get max "$sim" neighborMaxRounds
    else
        auto_select=$(uci -q get "sim.${sim}.pciAutoSelect" 2>/dev/null)
        max=$(uci -q get "sim.${sim}.neighborMaxRounds" 2>/dev/null)
    fi

    # 只有开启自动优选小区(pciAutoSelect=1/true)时才允许入库
    case "$auto_select" in
        1|true) SIM_DB_ENABLE=1 ;;
        *) SIM_DB_ENABLE=0; return 0 ;;
    esac

    case "$max" in
        ''|*[!0-9]*) max="${SIM_DB_MAX_DEFAULT}" ;;
    esac
    [ "$max" -lt "${SIM_DB_MIN_LIMIT}" ] && max="${SIM_DB_MIN_LIMIT}"
    [ "$max" -gt "${SIM_DB_MAX_LIMIT}" ] && max="${SIM_DB_MAX_LIMIT}"
    SIM_DB_MAX_ROUNDS="$max"
}

# 建库建表, 幂等
function sim_db_init()
{
    local sim="$1"
    local db

    [ -n "$sim" ] || return 1
    command -v sqlite3 >/dev/null 2>&1 || {
        _sim_db_log "sqlite3 not found"
        return 1
    }

    db="/tmp/tracker-sim/${sim}/neighbors.db"
    mkdir -p "/tmp/tracker-sim/${sim}" || {
        _sim_db_log "cannot create dir for ${sim}"
        return 1
    }

    sqlite3 -bail "$db" >/dev/null 2>&1 <<'EOF'
PRAGMA busy_timeout=500;
PRAGMA journal_mode=WAL;
PRAGMA synchronous=OFF;
PRAGMA temp_store=MEMORY;
PRAGMA max_page_count=4096;
CREATE TABLE IF NOT EXISTS rounds (
    ts    INTEGER PRIMARY KEY,
    cells INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS cells (
    ts      INTEGER NOT NULL,
    rat     TEXT NOT NULL,
    arfcn   INTEGER NOT NULL,
    cell_id INTEGER NOT NULL,
    rsrp    INTEGER,
    rsrq    INTEGER,
    sinr    INTEGER,
    rxlev   INTEGER,
    rscp    INTEGER,
    ecno    INTEGER,
    PRIMARY KEY (ts, rat, arfcn, cell_id)
);
EOF
    if [ $? -ne 0 ]; then
        _sim_db_log "init failed: ${db}"
        return 1
    fi

    SIM_DB_READY_DB="$db"
    return 0
}

# 写入一轮相邻小区数据: sim_db_record <sim>
# 读取全局 NC_GSM/NC_WCDMA/NC_LTE/NC_NR, 同一轮按 rat+arfcn+cell_id 去重, 保留信号最强的一条
function sim_db_record()
{
    local sim="$1"
    local db max_rounds

    [ -n "$sim" ] || return 1
    sim_db_config "$sim"
    [ "${SIM_DB_ENABLE}" = "1" ] || return 0

    command -v sqlite3 >/dev/null 2>&1 || {
        _sim_db_log "sqlite3 not found"
        return 1
    }
    command -v awk >/dev/null 2>&1 || {
        _sim_db_log "awk not found"
        return 1
    }

    db="/tmp/tracker-sim/${sim}/neighbors.db"
    if [ "${SIM_DB_READY_DB}" != "${db}" ] || [ ! -f "${db}" ]; then
        sim_db_init "$sim" || return 1
    fi

    max_rounds="${SIM_DB_MAX_ROUNDS}"

    # 通过环境变量把本轮四类邻区传给 awk(避免管道/临时文件再 fork 进程);
    # awk 负责 hex PCI 转十进制、数值校验、轮内去重并拼出完整事务 SQL;
    # 时间戳由 SQLite 的 strftime('now') 计算, 保持 ts 单调递增。
    SIM_DB_NC_GSM="${NC_GSM}" \
    SIM_DB_NC_WCDMA="${NC_WCDMA}" \
    SIM_DB_NC_LTE="${NC_LTE}" \
    SIM_DB_NC_NR="${NC_NR}" \
    awk -v maxr="${max_rounds}" '
        function hexval(c) {
            return index("0123456789abcdef", tolower(c)) - 1
        }

        function num(s) {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", s)
            if (s ~ /^-?[0-9]+$/) return sprintf("%.0f", s + 0)
            return "NULL"
        }

        function idval(s,    n, i) {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", s)
            if (s == "" || s !~ /^[0-9A-Fa-f]+$/) return "NULL"
            n = 0
            for (i = 1; i <= length(s); i++)
                n = n * 16 + hexval(substr(s, i, 1))
            return sprintf("%.0f", n)
        }

        function add(rat, arfcn, id, rsrp, rsrq, sinr, rxlev, rscp, ecno,    key, str) {
            if (arfcn == "NULL" || id == "NULL") return
            key = rat SUBSEP arfcn SUBSEP id
            if (rsrp != "NULL") str = rsrp + 0
            else if (rscp != "NULL") str = rscp + 0
            else if (rxlev != "NULL") str = rxlev + 0
            else str = -999
            if (key in seen) {
                if (str <= best[key]) return
            } else {
                seen[key] = 1
                n++
                order[n] = key
            }
            best[key] = str
            vals[key] = q rat q ", " arfcn ", " id ", " rsrp ", " rsrq ", " sinr ", " rxlev ", " rscp ", " ecno
        }

        BEGIN {
            q = sprintf("%c", 39)
            n = 0

            block = ENVIRON["SIM_DB_NC_GSM"]
            if (block != "") {
                nlines = split(block, lines, "\n")
                for (i = 1; i <= nlines; i++) {
                    line = lines[i]
                    if (line == "") continue
                    if (split(line, f, ",") < 6) continue
                    add("GSM", num(f[2]), idval(f[3]), "NULL", "NULL", "NULL", num(f[6]), "NULL", "NULL")
                }
            }

            block = ENVIRON["SIM_DB_NC_WCDMA"]
            if (block != "") {
                nlines = split(block, lines, "\n")
                for (i = 1; i <= nlines; i++) {
                    line = lines[i]
                    if (line == "") continue
                    if (split(line, f, ",") < 4) continue
                    add("WCDMA", num(f[1]), idval(f[2]), "NULL", "NULL", "NULL", "NULL", num(f[3]), num(f[4]))
                }
            }

            block = ENVIRON["SIM_DB_NC_LTE"]
            if (block != "") {
                nlines = split(block, lines, "\n")
                for (i = 1; i <= nlines; i++) {
                    line = lines[i]
                    if (line == "") continue
                    if (split(line, f, ",") < 5) continue
                    add("LTE", num(f[1]), idval(f[2]), num(f[3]), num(f[4]), "NULL", num(f[5]), "NULL", "NULL")
                }
            }

            block = ENVIRON["SIM_DB_NC_NR"]
            if (block != "") {
                nlines = split(block, lines, "\n")
                for (i = 1; i <= nlines; i++) {
                    line = lines[i]
                    if (line == "") continue
                    if (split(line, f, ",") < 5) continue
                    add("NR", num(f[1]), idval(f[2]), num(f[3]), num(f[4]), num(f[5]), "NULL", "NULL", "NULL")
                }
            }
        }

        END {
            now_sql = "CAST(strftime(" q "%s" q "," q "now" q ") AS INTEGER)"

            print "PRAGMA busy_timeout=500;"
            print "PRAGMA synchronous=OFF;"
            print "PRAGMA temp_store=MEMORY;"
            print "PRAGMA max_page_count=4096;"
            print "BEGIN IMMEDIATE;"
            printf "INSERT INTO rounds(ts, cells) SELECT CASE WHEN %s > COALESCE(MAX(ts), 0) THEN %s ELSE COALESCE(MAX(ts), 0) + 1 END, %d FROM rounds;\n", now_sql, now_sql, n
            if (n > 0) {
                print "INSERT OR REPLACE INTO cells(ts, rat, arfcn, cell_id, rsrp, rsrq, sinr, rxlev, rscp, ecno)"
                for (i = 1; i <= n; i++) {
                    if (i > 1) print "UNION ALL"
                    print "SELECT (SELECT MAX(ts) FROM rounds), " vals[order[i]]
                }
                print ";"
            }
            printf "DELETE FROM cells WHERE ts < (SELECT MIN(ts) FROM (SELECT ts FROM rounds ORDER BY ts DESC LIMIT %d));\n", maxr
            printf "DELETE FROM rounds WHERE ts < (SELECT MIN(ts) FROM (SELECT ts FROM rounds ORDER BY ts DESC LIMIT %d));\n", maxr
            print "COMMIT;"
        }
    ' </dev/null | sqlite3 -bail "$db" >/dev/null 2>&1 || {
        _sim_db_log "write failed: ${db}"
        return 1
    }

    return 0
}

# 校验并规范化 limit 到 SIM_DB_QUERY_LIMIT, 非法值回退默认 5, 范围 1~50
function _sim_db_sanitize_limit()
{
    local val="$1"

    case "$val" in
        ''|*[!0-9]*) val="5" ;;
    esac
    [ "${#val}" -gt 4 ] && val="${SIM_DB_QUERY_LIMIT_MAX}"
    [ "$val" -lt 1 ] && val=1
    [ "$val" -gt "${SIM_DB_QUERY_LIMIT_MAX}" ] && val="${SIM_DB_QUERY_LIMIT_MAX}"
    SIM_DB_QUERY_LIMIT="$val"
}

# 稳定性查询实现: sim_db_top_stable_rat <sim> <rat> <limit>
# 输出列: rat arfcn cell_id seen_rounds total_rounds stability_pct first_seen last_seen avg_rsrp avg_rsrq avg_sinr
function sim_db_top_stable_rat()
{
    local sim="$1"
    local rat="$2"
    local db

    [ -n "$sim" ] || return 1
    case "$rat" in
        NR|LTE) ;;
        *)
            _sim_db_log "invalid rat: ${rat}"
            return 1
            ;;
    esac
    _sim_db_sanitize_limit "$3"

    db="/tmp/tracker-sim/${sim}/neighbors.db"
    [ -f "$db" ] || return 0

    command -v sqlite3 >/dev/null 2>&1 || {
        _sim_db_log "sqlite3 not found"
        return 1
    }

    sqlite3 -bail -separator "${SIM_DB_TAB}" "$db" 2>/dev/null <<EOF
PRAGMA busy_timeout=1000;
PRAGMA query_only=ON;
WITH total AS (
    SELECT COUNT(*) AS total_rounds FROM rounds
),
agg AS (
    SELECT rat, arfcn, cell_id,
           COUNT(*)  AS seen_rounds,
           MIN(ts)   AS first_seen,
           MAX(ts)   AS last_seen,
           AVG(rsrp) AS avg_rsrp,
           AVG(rsrq) AS avg_rsrq,
           AVG(sinr) AS avg_sinr
    FROM cells
    WHERE rat = '${rat}'
    GROUP BY rat, arfcn, cell_id
)
SELECT agg.rat, agg.arfcn, agg.cell_id,
       agg.seen_rounds,
       total.total_rounds,
       ROUND(100.0 * agg.seen_rounds / NULLIF(total.total_rounds, 0), 1),
       agg.first_seen, agg.last_seen,
       ROUND(agg.avg_rsrp, 1),
       ROUND(agg.avg_rsrq, 1),
       ROUND(agg.avg_sinr, 1)
FROM agg, total
ORDER BY agg.seen_rounds DESC,
         agg.last_seen DESC,
         COALESCE(agg.avg_rsrp, -999) DESC,
         agg.arfcn, agg.cell_id
LIMIT ${SIM_DB_QUERY_LIMIT};
EOF
    if [ $? -ne 0 ]; then
        _sim_db_log "query failed: ${db}"
        return 1
    fi
    return 0
}

# RSRP 查询实现: sim_db_top_rsrp_rat <sim> <rat> <limit>
# 输出列: rat arfcn cell_id avg_rsrp max_rsrp min_rsrp seen_rounds last_seen avg_rsrq avg_sinr
function sim_db_top_rsrp_rat()
{
    local sim="$1"
    local rat="$2"
    local db

    [ -n "$sim" ] || return 1
    case "$rat" in
        NR|LTE) ;;
        *)
            _sim_db_log "invalid rat: ${rat}"
            return 1
            ;;
    esac
    _sim_db_sanitize_limit "$3"

    db="/tmp/tracker-sim/${sim}/neighbors.db"
    [ -f "$db" ] || return 0

    command -v sqlite3 >/dev/null 2>&1 || {
        _sim_db_log "sqlite3 not found"
        return 1
    }

    sqlite3 -bail -separator "${SIM_DB_TAB}" "$db" 2>/dev/null <<EOF
PRAGMA busy_timeout=1000;
PRAGMA query_only=ON;
SELECT rat, arfcn, cell_id,
       ROUND(AVG(rsrp), 1),
       MAX(rsrp),
       MIN(rsrp),
       COUNT(*),
       MAX(ts),
       ROUND(AVG(rsrq), 1),
       ROUND(AVG(sinr), 1)
FROM cells
WHERE rat = '${rat}'
  AND rsrp IS NOT NULL
GROUP BY rat, arfcn, cell_id
ORDER BY AVG(rsrp) DESC,
         COUNT(*) DESC,
         MAX(ts) DESC,
         arfcn, cell_id
LIMIT ${SIM_DB_QUERY_LIMIT};
EOF
    if [ $? -ne 0 ]; then
        _sim_db_log "query failed: ${db}"
        return 1
    fi
    return 0
}

function sim_db_top_stable_nr()
{
    sim_db_top_stable_rat "$1" "NR" "$2"
}

function sim_db_top_stable_lte()
{
    sim_db_top_stable_rat "$1" "LTE" "$2"
}

function sim_db_top_rsrp_nr()
{
    sim_db_top_rsrp_rat "$1" "NR" "$2"
}

function sim_db_top_rsrp_lte()
{
    sim_db_top_rsrp_rat "$1" "LTE" "$2"
}

# 清理该 SIM 的数据库文件(拔卡/卡移除时调用)
function sim_db_clear()
{
    local sim="$1"
    local db

    [ -n "$sim" ] || return 0
    db="/tmp/tracker-sim/${sim}/neighbors.db"
    rm -f "$db" "${db}-wal" "${db}-shm"
    [ "$SIM_DB_READY_DB" = "$db" ] && SIM_DB_READY_DB=""
    return 0
}
