// tcp-probe 客户端守护进程
//
// 每个 (链路 × 服务器) 建立一条持久 TCP 连接（绑定链路设备/源地址/mark，
// 路由由 gen-config.sh 通过独立策略路由表保证），通过固定帧心跳测量：
//   - 连接状态、建连耗时
//   - 应用层 RTT / EWMA / 抖动 / 滑动窗口丢包
//   - 内核 TCP_INFO（rttvar、重传、未确认、RTO）
// 并按 failure/recovery 阈值输出链路状态 JSONL，供 omr-tracker / mqtt-client 使用。

#define _GNU_SOURCE

#include "proto.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/tcp.h>
#include <netinet/in.h>
#include <signal.h>
#include <sqlite3.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/timerfd.h>
#include <time.h>
#include <unistd.h>

#ifndef SO_BINDTODEVICE
#define SO_BINDTODEVICE 25
#endif
#ifndef SO_MARK
#define SO_MARK 36
#endif

#define MAX_LINKS 16
#define MAX_SERVERS 8
#define MAX_CONNS (MAX_LINKS * MAX_SERVERS)
#define MAX_SN 32
#define MAX_LINK_NAME 16
#define MAX_DEV_NAME 16
#define MAX_ERROR 96
#define IN_BUF_CAP 256
#define OUT_BUF_CAP 256
#define LOSS_WINDOW 16
#define TICK_MS 100
#define STATUS_INTERVAL_MS 1000
#define BACKOFF_INIT_MS 500
#define BACKOFF_MAX_MS 5000

struct link_cfg {
	char name[MAX_LINK_NAME + 1];
	char dev[MAX_DEV_NAME + 1];
	char ip[INET_ADDRSTRLEN];
	char gw[INET_ADDRSTRLEN];
	uint32_t mark;
};

struct probe_cfg {
	int port;
	char sn[MAX_SN + 1];
	int heartbeat_ms;
	int reply_timeout_ms;
	int connect_timeout_ms;
	int failure_tries;
	int recovery_tries;
	int failure_latency_ms;
	int recovery_latency_ms;
	int failure_loss_pct;
	int recovery_loss_pct;
	char status_file[256];
	char db_dir[256];
	int sample_interval_ms;
	int sample_max;
	char servers[MAX_SERVERS][INET_ADDRSTRLEN];
	int server_count;
	struct link_cfg links[MAX_LINKS];
	int link_count;
};

enum conn_phase {
	PHASE_BACKOFF = 0,
	PHASE_CONNECTING,
	PHASE_WAIT_HELLO,
	PHASE_UP,
};

enum link_state {
	LSTATE_DOWN = 0,
	LSTATE_DEGRADED,
	LSTATE_UP,
};

struct probe_conn {
	int link_idx;
	int server_idx;
	int fd;
	enum conn_phase phase;
	int64_t backoff_until_ms;
	int backoff_ms;
	int64_t connect_start_ms;
	int64_t connect_deadline_ms;
	int64_t next_ping_ms;
	int64_t ping_deadline_ms;
	int64_t ping_sent_us;
	int64_t connected_since_s;
	int64_t last_ok_s;
	uint32_t seq;
	int awaiting_pong;

	uint32_t connect_ms;
	int has_rtt;
	double rtt_ms;
	double rtt_ewma_ms;
	double rttvar_ms;
	double jitter_ms;
	uint32_t loss_win;
	int loss_len;
	int consecutive_ok;
	int consecutive_fail;
	/* 握手阶段失败说明对端端口可达但不是 tcp-probe 服务(旧版服务器无探测模块) */
	int probe_unavailable;
	int quality_bad_count;
	int quality_good_count;
	uint32_t retrans;
	uint32_t unacked;
	uint32_t rto_ms;
	/* 拥塞控制 / 发送状态（来自 TCP_INFO） */
	uint32_t cwnd;
	uint32_t ssthresh;
	uint32_t mss;
	uint32_t lost;
	uint32_t sacked;
	uint32_t notsent;
	uint32_t data_segs_out;
	uint32_t delivered;
	uint64_t bytes_acked;
	uint64_t bytes_sent;
	uint32_t busy_ms;
	uint32_t rwnd_limited_ms;
	uint32_t sndbuf_limited_ms;
	int has_pacing;
	double pacing_mbps;
	int has_delivery;
	double delivery_mbps;

	enum link_state state;
	char error[MAX_ERROR];

	uint8_t in_buf[IN_BUF_CAP];
	size_t in_len;
	uint8_t out_buf[OUT_BUF_CAP];
	size_t out_off;
	size_t out_len;
	bool epoll_out;
};

static struct probe_cfg g_cfg;
static struct probe_conn g_conns[MAX_CONNS];
static int g_conn_count;
static int g_epoll_fd = -1;
static int g_timer_fd = -1;
static volatile sig_atomic_t g_stop;
static char g_tag_timer;
static int64_t g_last_status_ms;
static int64_t g_last_sample_ms;
static int g_status_write_failed_logged;
static sqlite3 *g_dbs[MAX_LINKS];
static int g_db_pending[MAX_LINKS];

static int64_t now_ms(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static int64_t now_us(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (int64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}

static void log_msg(const char *level, const char *fmt, ...)
{
	va_list ap;
	time_t now = time(NULL);
	struct tm tmv;
	char tbuf[32];

	localtime_r(&now, &tmv);
	strftime(tbuf, sizeof(tbuf), "%Y-%m-%d %H:%M:%S", &tmv);
	fprintf(stderr, "%s [%s] %s: ", tbuf, level, "tcp-probe");
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
}

static const char *state_name(enum link_state s)
{
	switch (s) {
	case LSTATE_UP:
		return "up";
	case LSTATE_DEGRADED:
		return "degraded";
	default:
		return "down";
	}
}

static const char *phase_name(enum conn_phase p)
{
	switch (p) {
	case PHASE_CONNECTING:
		return "connecting";
	case PHASE_WAIT_HELLO:
		return "hello";
	case PHASE_UP:
		return "established";
	default:
		return "backoff";
	}
}

/* 汇总某条链路下所有服务器连接，选出用于展示/入库的最优连接 */
static struct probe_conn *pick_link_best(int link_idx,
					 enum link_state *lstate_out,
					 int *unprobeable_out)
{
	struct probe_conn *best = NULL;
	int has_up = 0;
	int has_degraded = 0;
	int has_conn = 0;
	int all_unavailable = 1;
	int j;

	for (j = 0; j < g_conn_count; ++j) {
		struct probe_conn *c = &g_conns[j];

		if (c->link_idx != link_idx)
			continue;
		has_conn = 1;
		if (!c->probe_unavailable)
			all_unavailable = 0;
		if (c->state == LSTATE_UP) {
			has_up = 1;
			if (best == NULL || best->state != LSTATE_UP ||
			    (c->has_rtt && best->has_rtt &&
			     c->rtt_ewma_ms < best->rtt_ewma_ms))
				best = c;
		} else if (c->state == LSTATE_DEGRADED) {
			has_degraded = 1;
			if (best == NULL)
				best = c;
		} else if (best == NULL) {
			best = c;
		}
	}
	if (lstate_out != NULL) {
		*lstate_out = has_up
				      ? LSTATE_UP
				      : (has_degraded ? LSTATE_DEGRADED
						      : LSTATE_DOWN);
	}
	if (unprobeable_out != NULL)
		*unprobeable_out = (has_conn && !has_up && !has_degraded &&
				    all_unavailable);
	return best;
}

static void set_state(struct probe_conn *c, enum link_state ns,
		      const char *reason)
{
	const struct link_cfg *l = &g_cfg.links[c->link_idx];
	const char *srv = g_cfg.servers[c->server_idx];

	if (c->state == ns)
		return;
	log_msg("info", "link=%s server=%s state %s -> %s (%s)", l->name, srv,
		state_name(c->state), state_name(ns),
		reason != NULL ? reason : "");
	c->state = ns;
}

static double conn_loss_pct(const struct probe_conn *c)
{
	uint32_t mask;
	uint32_t w;
	int ones = 0;

	if (c->loss_len <= 0)
		return 0.0;
	mask = (c->loss_len >= LOSS_WINDOW)
		       ? 0xffffu
		       : ((1u << c->loss_len) - 1u);
	w = c->loss_win & mask;
	while (w != 0) {
		ones += (int)(w & 1u);
		w >>= 1;
	}
	return 100.0 * (double)(c->loss_len - ones) / (double)c->loss_len;
}

static void loss_window_add(struct probe_conn *c, int ok)
{
	c->loss_win = ((c->loss_win << 1) | (ok ? 1u : 0u)) & 0xffffu;
	if (c->loss_len < LOSS_WINDOW)
		c->loss_len++;
}

/* ---------------- 历史采样数据库（每个链路一个 SQLite 文件） ---------------- */

static void history_prepare_link(int idx)
{
	char path[320];
	sqlite3 *db = NULL;
	int rc;

	if (g_dbs[idx] != NULL || g_cfg.db_dir[0] == '\0')
		return;
	mkdir(g_cfg.db_dir, 0755);
	snprintf(path, sizeof(path), "%s/%s.db", g_cfg.db_dir,
		 g_cfg.links[idx].name);
	rc = sqlite3_open_v2(path, &db,
			     SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, NULL);
	if (rc != SQLITE_OK) {
		log_msg("warn", "open history db %s failed: %s", path,
			db != NULL ? sqlite3_errmsg(db) : "unknown");
		if (db != NULL)
			sqlite3_close(db);
		return;
	}
	sqlite3_busy_timeout(db, 1500);
	sqlite3_exec(db, "PRAGMA journal_mode=WAL;", NULL, NULL, NULL);
	sqlite3_exec(db, "PRAGMA synchronous=NORMAL;", NULL, NULL, NULL);
	rc = sqlite3_exec(
		db,
		"CREATE TABLE IF NOT EXISTS samples ("
		"id INTEGER PRIMARY KEY AUTOINCREMENT,"
		"ts INTEGER NOT NULL,"
		"state TEXT NOT NULL,"
		"rtt_ms REAL,"
		"rtt_ewma_ms REAL,"
		"jitter_ms REAL,"
		"loss_pct REAL,"
		"retrans INTEGER NOT NULL DEFAULT 0,"
		"unacked INTEGER NOT NULL DEFAULT 0,"
		"rto_ms INTEGER NOT NULL DEFAULT 0,"
		"connect_ms INTEGER NOT NULL DEFAULT 0,"
		"server TEXT NOT NULL DEFAULT '',"
		"cwnd INTEGER,"
		"ssthresh INTEGER,"
		"mss INTEGER,"
		"pacing_mbps REAL,"
		"delivery_mbps REAL,"
		"lost INTEGER,"
		"sacked INTEGER,"
		"notsent INTEGER,"
		"bytes_acked INTEGER,"
		"bytes_sent INTEGER,"
		"data_segs_out INTEGER,"
		"delivered INTEGER,"
		"busy_ms INTEGER,"
		"rwnd_limited_ms INTEGER,"
		"sndbuf_limited_ms INTEGER"
		");"
		"CREATE INDEX IF NOT EXISTS idx_samples_ts ON samples(ts);",
		NULL, NULL, NULL);
	if (rc != SQLITE_OK) {
		log_msg("warn", "init history db %s failed: %s", path,
			sqlite3_errmsg(db));
		sqlite3_close(db);
		return;
	}

	/* 旧库平滑升级：补充拥塞控制 / pacing 等新列（已存在则忽略错误） */
	{
		static const char *const migrate_sql[] = {
			"ALTER TABLE samples ADD COLUMN cwnd INTEGER;",
			"ALTER TABLE samples ADD COLUMN ssthresh INTEGER;",
			"ALTER TABLE samples ADD COLUMN mss INTEGER;",
			"ALTER TABLE samples ADD COLUMN pacing_mbps REAL;",
			"ALTER TABLE samples ADD COLUMN delivery_mbps REAL;",
			"ALTER TABLE samples ADD COLUMN lost INTEGER;",
			"ALTER TABLE samples ADD COLUMN sacked INTEGER;",
			"ALTER TABLE samples ADD COLUMN notsent INTEGER;",
			"ALTER TABLE samples ADD COLUMN bytes_acked INTEGER;",
			"ALTER TABLE samples ADD COLUMN bytes_sent INTEGER;",
			"ALTER TABLE samples ADD COLUMN data_segs_out INTEGER;",
			"ALTER TABLE samples ADD COLUMN delivered INTEGER;",
			"ALTER TABLE samples ADD COLUMN busy_ms INTEGER;",
			"ALTER TABLE samples ADD COLUMN rwnd_limited_ms INTEGER;",
			"ALTER TABLE samples ADD COLUMN sndbuf_limited_ms INTEGER;",
		};
		size_t mi;

		for (mi = 0; mi < sizeof(migrate_sql) / sizeof(migrate_sql[0]);
		     ++mi)
			sqlite3_exec(db, migrate_sql[mi], NULL, NULL, NULL);
	}

	g_dbs[idx] = db;
	log_msg("info", "history db ready: %s", path);
}

static void history_init_all(void)
{
	int i;

	for (i = 0; i < MAX_LINKS; ++i) {
		g_dbs[i] = NULL;
		g_db_pending[i] = 0;
	}
	for (i = 0; i < g_cfg.link_count; ++i)
		history_prepare_link(i);
}

static void history_insert_sample(int link_idx, const struct probe_conn *best,
				  enum link_state lstate, time_t now)
{
	sqlite3 *db = g_dbs[link_idx];
	sqlite3_stmt *st = NULL;
	int rc;

	if (db == NULL || best == NULL)
		return;
	rc = sqlite3_prepare_v2(
		db,
		"INSERT INTO samples(ts,state,rtt_ms,rtt_ewma_ms,jitter_ms,"
		"loss_pct,retrans,unacked,rto_ms,connect_ms,server,"
		"cwnd,ssthresh,mss,pacing_mbps,delivery_mbps,"
		"lost,sacked,notsent,bytes_acked,bytes_sent,data_segs_out,"
		"delivered,busy_ms,rwnd_limited_ms,sndbuf_limited_ms)"
		" VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);",
		-1, &st, NULL);
	if (rc != SQLITE_OK)
		return;
	sqlite3_bind_int64(st, 1, (sqlite3_int64)now);
	sqlite3_bind_text(st, 2, state_name(lstate), -1, SQLITE_STATIC);
	if (best->has_rtt) {
		sqlite3_bind_double(st, 3, best->rtt_ms);
		sqlite3_bind_double(st, 4, best->rtt_ewma_ms);
		sqlite3_bind_double(st, 5, best->jitter_ms);
	} else {
		sqlite3_bind_null(st, 3);
		sqlite3_bind_null(st, 4);
		sqlite3_bind_null(st, 5);
	}
	sqlite3_bind_double(st, 6, conn_loss_pct(best));
	sqlite3_bind_int(st, 7, (int)best->retrans);
	sqlite3_bind_int(st, 8, (int)best->unacked);
	sqlite3_bind_int(st, 9, (int)best->rto_ms);
	sqlite3_bind_int(st, 10, (int)best->connect_ms);
	sqlite3_bind_text(st, 11, g_cfg.servers[best->server_idx], -1,
			  SQLITE_STATIC);
	sqlite3_bind_int(st, 12, (int)best->cwnd);
	sqlite3_bind_int(st, 13, (int)best->ssthresh);
	sqlite3_bind_int(st, 14, (int)best->mss);
	if (best->has_pacing)
		sqlite3_bind_double(st, 15, best->pacing_mbps);
	else
		sqlite3_bind_null(st, 15);
	if (best->has_delivery)
		sqlite3_bind_double(st, 16, best->delivery_mbps);
	else
		sqlite3_bind_null(st, 16);
	sqlite3_bind_int(st, 17, (int)best->lost);
	sqlite3_bind_int(st, 18, (int)best->sacked);
	sqlite3_bind_int(st, 19, (int)best->notsent);
	sqlite3_bind_int64(st, 20, (sqlite3_int64)best->bytes_acked);
	sqlite3_bind_int64(st, 21, (sqlite3_int64)best->bytes_sent);
	sqlite3_bind_int(st, 22, (int)best->data_segs_out);
	sqlite3_bind_int(st, 23, (int)best->delivered);
	sqlite3_bind_int(st, 24, (int)best->busy_ms);
	sqlite3_bind_int(st, 25, (int)best->rwnd_limited_ms);
	sqlite3_bind_int(st, 26, (int)best->sndbuf_limited_ms);
	sqlite3_step(st);
	sqlite3_finalize(st);

	/*
	 * 不每秒做全表裁剪（Router CPU 较弱）：每累计 5 条采样执行一次轻量裁剪，
	 * 只删除超出 sample_max 之外的旧记录，保留最近约 1 小时数据。
	 */
	if (g_cfg.sample_max > 0 && ++g_db_pending[link_idx] >= 5) {
		char sql[192];

		g_db_pending[link_idx] = 0;
		snprintf(sql, sizeof(sql),
			 "DELETE FROM samples WHERE id <= (SELECT id FROM samples ORDER BY id DESC LIMIT 1 OFFSET %d);",
			 g_cfg.sample_max);
		sqlite3_exec(db, sql, NULL, NULL, NULL);
	}
}

static void history_sample_all(void)
{
	time_t now = time(NULL);
	int i;

	for (i = 0; i < g_cfg.link_count; ++i) {
		enum link_state lstate = LSTATE_DOWN;
		struct probe_conn *best = pick_link_best(i, &lstate, NULL);

		history_insert_sample(i, best, lstate, now);
	}
}

static void history_close_all(void)
{
	int i;

	for (i = 0; i < MAX_LINKS; ++i) {
		if (g_dbs[i] != NULL) {
			sqlite3_close(g_dbs[i]);
			g_dbs[i] = NULL;
		}
	}
}

static void epoll_update(struct probe_conn *c, bool want_out)
{
	uint32_t events;
	struct epoll_event ev;

	if (c->fd < 0)
		return;
	if (c->epoll_out == want_out)
		return;
	events = EPOLLIN | EPOLLRDHUP | (want_out ? EPOLLOUT : 0);
	memset(&ev, 0, sizeof(ev));
	ev.events = events;
	ev.data.ptr = c;
	if (epoll_ctl(g_epoll_fd, EPOLL_CTL_MOD, c->fd, &ev) == 0)
		c->epoll_out = want_out;
}

static void conn_close_fd(struct probe_conn *c)
{
	if (c->fd >= 0) {
		epoll_ctl(g_epoll_fd, EPOLL_CTL_DEL, c->fd, NULL);
		close(c->fd);
		c->fd = -1;
	}
	c->epoll_out = false;
	c->in_len = 0;
	c->out_off = 0;
	c->out_len = 0;
	c->awaiting_pong = 0;
}

static void conn_fail(struct probe_conn *c, const char *fmt, ...)
{
	va_list ap;
	char reason[MAX_ERROR];
	enum conn_phase phase_before = c->phase;
	int next_backoff;
	int64_t now = now_ms();

	va_start(ap, fmt);
	vsnprintf(reason, sizeof(reason), fmt, ap);
	va_end(ap);

	/*
	 * 区分“链路离线”和“服务器无法探测”：
	 * - 建连被拒绝(端口有响应但无服务)或进入 HELLO 阶段后握手失败,
	 *   说明对端可达但不是 tcp-probe 服务(常见于旧版本服务器没有探测模块);
	 * - 建连超时/网络不可达等按普通离线处理。
	 */
	if (phase_before == PHASE_WAIT_HELLO) {
		c->probe_unavailable = 1;
	} else if (phase_before == PHASE_CONNECTING &&
		   strstr(reason, "Connection refused") != NULL) {
		c->probe_unavailable = 1;
	} else if (phase_before == PHASE_CONNECTING ||
		   phase_before == PHASE_UP) {
		c->probe_unavailable = 0;
	}

	conn_close_fd(c);
	c->phase = PHASE_BACKOFF;
	c->consecutive_fail++;
	c->consecutive_ok = 0;
	c->quality_bad_count = 0;
	c->quality_good_count = 0;
	snprintf(c->error, sizeof(c->error), "%s", reason);

	if (c->state != LSTATE_DOWN &&
	    c->consecutive_fail >= g_cfg.failure_tries) {
		set_state(c, LSTATE_DOWN, reason);
	} else {
		log_msg("debug", "link=%s server=%s attempt failed: %s",
			g_cfg.links[c->link_idx].name,
			g_cfg.servers[c->server_idx], reason);
	}

	if (c->backoff_ms <= 0)
		next_backoff = BACKOFF_INIT_MS;
	else
		next_backoff = c->backoff_ms * 2;
	if (next_backoff > BACKOFF_MAX_MS)
		next_backoff = BACKOFF_MAX_MS;
	c->backoff_ms = next_backoff;
	c->backoff_until_ms = now + c->backoff_ms;
}

static bool flush_output(struct probe_conn *c)
{
	while (c->out_off < c->out_len) {
		ssize_t n = send(c->fd, c->out_buf + c->out_off,
				 c->out_len - c->out_off, MSG_NOSIGNAL);
		if (n > 0) {
			c->out_off += (size_t)n;
			continue;
		}
		if (n < 0 && errno == EINTR)
			continue;
		if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
			break;
		conn_fail(c, "send: %s", strerror(errno));
		return false;
	}
	if (c->out_off < c->out_len) {
		epoll_update(c, true);
	} else {
		c->out_off = 0;
		c->out_len = 0;
		epoll_update(c, false);
	}
	return true;
}

static bool send_frame(struct probe_conn *c, uint8_t type, uint32_t seq,
		       const uint8_t *payload, uint16_t payload_len)
{
	uint8_t frame[TP_HEADER_SIZE + TP_MAX_PAYLOAD];
	size_t n;
	size_t pending;

	n = tp_encode(type, seq, payload, payload_len, frame, sizeof(frame));
	if (n == 0) {
		conn_fail(c, "encode frame failed");
		return false;
	}
	if (c->out_off > 0) {
		if (c->out_off >= c->out_len) {
			c->out_off = 0;
			c->out_len = 0;
		} else {
			memmove(c->out_buf, c->out_buf + c->out_off,
				c->out_len - c->out_off);
			c->out_len -= c->out_off;
			c->out_off = 0;
		}
	}
	pending = c->out_len;
	if (pending + n > sizeof(c->out_buf)) {
		conn_fail(c, "output buffer overflow");
		return false;
	}
	memcpy(c->out_buf + c->out_len, frame, n);
	c->out_len += n;
	return flush_output(c);
}

static void sample_tcp_info(struct probe_conn *c)
{
	struct tcp_info ti;
	socklen_t len = sizeof(ti);

	memset(&ti, 0, sizeof(ti));
	if (getsockopt(c->fd, IPPROTO_TCP, TCP_INFO, &ti, &len) != 0)
		return;
	c->rttvar_ms = (double)ti.tcpi_rttvar / 1000.0;
	c->retrans = ti.tcpi_total_retrans;
	c->unacked = ti.tcpi_unacked;
	c->rto_ms = ti.tcpi_rto / 1000;

	/* 拥塞窗口 / 慢启动阈值（单位: MSS 段数）与重传细项 */
	c->cwnd = ti.tcpi_snd_cwnd;
	/* 0x7fffffff(TCP_INFINITE_SSTHRESH) 表示仍处于慢启动、无阈值，统一记为 0 */
	c->ssthresh = ti.tcpi_snd_ssthresh >= 0x7fffffffU ? 0 : ti.tcpi_snd_ssthresh;
	c->mss = ti.tcpi_snd_mss;
	c->lost = ti.tcpi_lost;
	c->sacked = ti.tcpi_sacked;
	c->notsent = ti.tcpi_notsent_bytes;
	c->data_segs_out = ti.tcpi_data_segs_out;
	c->delivered = ti.tcpi_delivered;
	c->bytes_acked = ti.tcpi_bytes_acked;
	c->bytes_sent = ti.tcpi_bytes_sent;
	c->busy_ms = (uint32_t)(ti.tcpi_busy_time / 1000);
	c->rwnd_limited_ms = (uint32_t)(ti.tcpi_rwnd_limited / 1000);
	c->sndbuf_limited_ms = (uint32_t)(ti.tcpi_sndbuf_limited / 1000);

	/*
	 * tcpi_pacing_rate / tcpi_delivery_rate 单位为字节/秒。
	 * 内核未启用 pacing 时通常为哨兵值（接近 ~0U），此时不参与展示，
	 * 避免图表出现 34Gbps 之类的异常尖峰。
	 */
	if (ti.tcpi_pacing_rate > 0 && ti.tcpi_pacing_rate < 0xfffffffeULL) {
		c->has_pacing = 1;
		c->pacing_mbps = (double)ti.tcpi_pacing_rate * 8.0 / 1000000.0;
	} else {
		c->has_pacing = 0;
		c->pacing_mbps = 0;
	}
	if (ti.tcpi_delivery_rate > 0 && ti.tcpi_delivery_rate < 0xfffffffeULL) {
		c->has_delivery = 1;
		c->delivery_mbps = (double)ti.tcpi_delivery_rate * 8.0 / 1000000.0;
	} else {
		c->has_delivery = 0;
		c->delivery_mbps = 0;
	}
}

static bool on_connect_success(struct probe_conn *c)
{
	uint8_t payload[2 + MAX_SN + MAX_LINK_NAME];
	const struct link_cfg *l = &g_cfg.links[c->link_idx];
	size_t sn_len = strlen(g_cfg.sn);
	size_t link_len = strlen(l->name);
	int64_t now = now_ms();

	if (sn_len > MAX_SN)
		sn_len = MAX_SN;
	if (link_len > MAX_LINK_NAME)
		link_len = MAX_LINK_NAME;

	c->connect_ms = (uint32_t)(now - c->connect_start_ms);
	c->phase = PHASE_WAIT_HELLO;
	c->in_len = 0;
	c->out_off = 0;
	c->out_len = 0;
	c->backoff_ms = 0;

	/* 建连完成后只关注可读，后续有未发完数据时由 flush_output 再打开 EPOLLOUT */
	{
		struct epoll_event ev;

		memset(&ev, 0, sizeof(ev));
		ev.events = EPOLLIN | EPOLLRDHUP;
		ev.data.ptr = c;
		if (epoll_ctl(g_epoll_fd, EPOLL_CTL_MOD, c->fd, &ev) != 0) {
			conn_fail(c, "epoll_ctl(mod): %s", strerror(errno));
			return false;
		}
		c->epoll_out = false;
	}

	payload[0] = (uint8_t)sn_len;
	payload[1] = (uint8_t)link_len;
	memcpy(payload + 2, g_cfg.sn, sn_len);
	memcpy(payload + 2 + sn_len, l->name, link_len);

	c->seq++;
	c->ping_deadline_ms = now + g_cfg.reply_timeout_ms;
	log_msg("debug", "link=%s server=%s tcp connected in %ums",
		l->name, g_cfg.servers[c->server_idx], c->connect_ms);
	return send_frame(c, TP_FRAME_HELLO, c->seq, payload,
			  (uint16_t)(2 + sn_len + link_len));
}

static void conn_start_connect(struct probe_conn *c)
{
	const struct link_cfg *l = &g_cfg.links[c->link_idx];
	const char *srv = g_cfg.servers[c->server_idx];
	struct sockaddr_in local;
	struct sockaddr_in dst;
	int fd;
	int one = 1;
	int idle = 5;
	int intvl = 2;
	int cnt = 2;
	int uto;
	int rc;

	fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
	if (fd < 0) {
		conn_fail(c, "socket: %s", strerror(errno));
		return;
	}

	setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
	setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
	setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &idle, sizeof(idle));
	setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &intvl, sizeof(intvl));
	setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &cnt, sizeof(cnt));
	uto = g_cfg.reply_timeout_ms * 3;
	if (uto < 3000)
		uto = 3000;
	setsockopt(fd, IPPROTO_TCP, TCP_USER_TIMEOUT, &uto, sizeof(uto));

	/* 绑定到被测链路：设备 + 源地址 + fwmark（策略路由在 gen-config.sh 中建立） */
	if (l->dev[0] != '\0') {
		if (setsockopt(fd, SOL_SOCKET, SO_BINDTODEVICE, l->dev,
			       strlen(l->dev) + 1) != 0) {
			log_msg("warn", "link=%s SO_BINDTODEVICE(%s) failed: %s",
				l->name, l->dev, strerror(errno));
		}
	}
	if (l->mark != 0) {
		if (setsockopt(fd, SOL_SOCKET, SO_MARK, &l->mark,
			       sizeof(l->mark)) != 0) {
			log_msg("warn", "link=%s SO_MARK failed: %s", l->name,
				strerror(errno));
		}
	}

	memset(&local, 0, sizeof(local));
	local.sin_family = AF_INET;
	local.sin_port = 0;
	if (inet_pton(AF_INET, l->ip, &local.sin_addr) != 1) {
		close(fd);
		conn_fail(c, "invalid local ip %s", l->ip);
		return;
	}
	if (bind(fd, (struct sockaddr *)&local, sizeof(local)) != 0) {
		close(fd);
		conn_fail(c, "bind %s: %s", l->ip, strerror(errno));
		return;
	}

	memset(&dst, 0, sizeof(dst));
	dst.sin_family = AF_INET;
	dst.sin_port = htons((uint16_t)g_cfg.port);
	if (inet_pton(AF_INET, srv, &dst.sin_addr) != 1) {
		close(fd);
		conn_fail(c, "invalid server ip %s", srv);
		return;
	}

	c->fd = fd;
	c->epoll_out = false;
	c->in_len = 0;
	c->out_off = 0;
	c->out_len = 0;
	c->phase = PHASE_CONNECTING;
	c->connect_start_ms = now_ms();
	c->connect_deadline_ms = c->connect_start_ms + g_cfg.connect_timeout_ms;

	rc = connect(fd, (struct sockaddr *)&dst, sizeof(dst));
	if (rc == 0) {
		struct epoll_event ev;

		memset(&ev, 0, sizeof(ev));
		ev.events = EPOLLIN | EPOLLRDHUP;
		ev.data.ptr = c;
		if (epoll_ctl(g_epoll_fd, EPOLL_CTL_ADD, fd, &ev) != 0) {
			conn_fail(c, "epoll_ctl(add): %s", strerror(errno));
			return;
		}
		if (!on_connect_success(c))
			return;
		return;
	}
	if (errno != EINPROGRESS) {
		conn_fail(c, "connect: %s", strerror(errno));
		return;
	}
	{
		struct epoll_event ev;

		memset(&ev, 0, sizeof(ev));
		ev.events = EPOLLIN | EPOLLOUT | EPOLLRDHUP;
		ev.data.ptr = c;
		if (epoll_ctl(g_epoll_fd, EPOLL_CTL_ADD, fd, &ev) != 0) {
			conn_fail(c, "epoll_ctl(add): %s", strerror(errno));
			return;
		}
		c->epoll_out = true;
	}
}

static bool handle_hello_ack(struct probe_conn *c)
{
	int64_t now = now_ms();

	c->phase = PHASE_UP;
	c->awaiting_pong = 0;
	c->backoff_ms = 0;
	c->probe_unavailable = 0;
	c->consecutive_fail = 0;
	c->consecutive_ok++;
	c->quality_bad_count = 0;
	c->quality_good_count = 0;
	c->connected_since_s = time(NULL);
	c->last_ok_s = time(NULL);
	c->error[0] = '\0';
	c->next_ping_ms = now;

	if (c->state == LSTATE_DOWN &&
	    c->consecutive_ok >= g_cfg.recovery_tries) {
		set_state(c, LSTATE_UP, "recovered");
	} else {
		log_msg("debug", "link=%s server=%s hello ack",
			g_cfg.links[c->link_idx].name,
			g_cfg.servers[c->server_idx]);
	}
	return true;
}

static bool handle_pong(struct probe_conn *c, const struct tp_header *hdr)
{
	double rtt;
	double diff;
	double loss_pct;
	int bad;
	int within_recovery;
	int64_t now_us_val = now_us();

	if (!c->awaiting_pong || hdr->seq != c->seq)
		return true;
	c->awaiting_pong = 0;

	rtt = (double)(now_us_val - c->ping_sent_us) / 1000.0;
	if (rtt < 0)
		rtt = 0;
	if (!c->has_rtt) {
		c->has_rtt = 1;
		c->rtt_ewma_ms = rtt;
		c->rttvar_ms = rtt / 2.0;
		c->jitter_ms = 0.0;
	} else {
		diff = c->rtt_ewma_ms > rtt ? c->rtt_ewma_ms - rtt
					    : rtt - c->rtt_ewma_ms;
		c->rttvar_ms = 0.75 * c->rttvar_ms + 0.25 * diff;
		c->rtt_ewma_ms = 0.75 * c->rtt_ewma_ms + 0.25 * rtt;
		c->jitter_ms = 0.75 * c->jitter_ms + 0.25 * diff;
	}
	c->rtt_ms = rtt;

	sample_tcp_info(c);
	loss_window_add(c, 1);
	c->consecutive_ok++;
	c->consecutive_fail = 0;
	c->last_ok_s = time(NULL);
	c->error[0] = '\0';

	loss_pct = conn_loss_pct(c);
	bad = (c->rtt_ewma_ms >= (double)g_cfg.failure_latency_ms) ||
	      (c->loss_len >= 4 &&
	       loss_pct >= (double)g_cfg.failure_loss_pct);
	/* 严格恢复阈值：链路刚从 DOWN 恢复时优先达到该阈值才直接判定 UP */
	within_recovery = (c->rtt_ewma_ms <= (double)g_cfg.recovery_latency_ms) &&
			  (c->loss_len < 4 ||
			   loss_pct <= (double)g_cfg.recovery_loss_pct);

	if (bad) {
		c->quality_bad_count++;
		c->quality_good_count = 0;
	} else {
		c->quality_good_count++;
		c->quality_bad_count = 0;
	}

	if (c->state == LSTATE_DOWN) {
		if (c->consecutive_ok >= g_cfg.recovery_tries) {
			if (bad) {
				set_state(c, LSTATE_DEGRADED,
					  "recovered but quality still bad");
			} else if (within_recovery) {
				set_state(c, LSTATE_UP, "recovered");
			} else {
				set_state(c, LSTATE_DEGRADED,
					  "recovered, waiting quality hysteresis");
			}
		}
	} else if (c->state == LSTATE_UP) {
		if (bad && c->quality_bad_count >= 2)
			set_state(c, LSTATE_DEGRADED,
				  "latency/loss above failure threshold");
	} else if (c->state == LSTATE_DEGRADED) {
		if (!bad && c->quality_good_count >= g_cfg.recovery_tries)
			set_state(c, LSTATE_UP, "quality recovered");
	}
	return true;
}

static bool process_input(struct probe_conn *c)
{
	while (c->in_len >= TP_HEADER_SIZE) {
		struct tp_header hdr;
		size_t total;
		size_t remain;
		const uint8_t *payload;
		bool alive = true;

		if (tp_parse_header(c->in_buf, &hdr) != 0) {
			conn_fail(c, "invalid frame header");
			return false;
		}
		total = TP_HEADER_SIZE + hdr.payload_len;
		if (c->in_len < total)
			break;
		payload = c->in_buf + TP_HEADER_SIZE;

		if (c->phase == PHASE_WAIT_HELLO) {
			if (hdr.type == TP_FRAME_HELLO_ACK) {
				alive = handle_hello_ack(c);
			} else {
				conn_fail(c, "expected HELLO_ACK, got type %u",
					  hdr.type);
				return false;
			}
		} else if (c->phase == PHASE_UP) {
			if (hdr.type == TP_FRAME_PONG) {
				alive = handle_pong(c, &hdr);
			}
			/* 其它类型忽略，保持前向兼容 */
		}

		if (!alive)
			return false;
		remain = c->in_len - total;
		if (remain > 0)
			memmove(c->in_buf, c->in_buf + total, remain);
		c->in_len = remain;
		(void)payload;
	}
	return true;
}

static bool conn_read(struct probe_conn *c)
{
	for (;;) {
		ssize_t n;

		if (c->in_len >= sizeof(c->in_buf)) {
			conn_fail(c, "input buffer overflow");
			return false;
		}
		n = recv(c->fd, c->in_buf + c->in_len,
			 sizeof(c->in_buf) - c->in_len, 0);
		if (n > 0) {
			c->in_len += (size_t)n;
			if (!process_input(c))
				return false;
			continue;
		}
		if (n == 0) {
			conn_fail(c, "peer closed");
			return false;
		}
		if (errno == EINTR)
			continue;
		if (errno == EAGAIN || errno == EWOULDBLOCK)
			return true;
		conn_fail(c, "recv: %s", strerror(errno));
		return false;
	}
}

static void handle_conn_event(struct probe_conn *c, uint32_t events)
{
	if (c->phase == PHASE_CONNECTING) {
		if (events & (EPOLLOUT | EPOLLERR | EPOLLHUP)) {
			int err = 0;
			socklen_t len = sizeof(err);

			if (getsockopt(c->fd, SOL_SOCKET, SO_ERROR, &err,
				       &len) != 0)
				err = errno;
			if (err != 0) {
				conn_fail(c, "connect: %s", strerror(err));
				return;
			}
			if (!on_connect_success(c))
				return;
		} else {
			return;
		}
	}

	if (events & EPOLLIN) {
		if (!conn_read(c))
			return;
	}
	if (events & EPOLLOUT) {
		if (!flush_output(c))
			return;
	}
	if (events & (EPOLLERR | EPOLLHUP | EPOLLRDHUP)) {
		conn_fail(c, "connection closed");
	}
}

static void tick_conn(struct probe_conn *c, int64_t now)
{
	switch (c->phase) {
	case PHASE_BACKOFF:
		if (now >= c->backoff_until_ms)
			conn_start_connect(c);
		break;
	case PHASE_CONNECTING:
		if (now >= c->connect_deadline_ms)
			conn_fail(c, "connect timeout");
		break;
	case PHASE_WAIT_HELLO:
		if (now >= c->ping_deadline_ms)
			conn_fail(c, "hello timeout");
		break;
	case PHASE_UP:
		if (c->awaiting_pong) {
			if (now >= c->ping_deadline_ms) {
				loss_window_add(c, 0);
				conn_fail(c, "pong timeout");
			}
		} else if (now >= c->next_ping_ms) {
			c->seq++;
			c->ping_sent_us = now_us();
			c->ping_deadline_ms = now + g_cfg.reply_timeout_ms;
			c->next_ping_ms = now + g_cfg.heartbeat_ms;
			c->awaiting_pong = 1;
			if (!send_frame(c, TP_FRAME_PING, c->seq, NULL, 0))
				return;
		}
		break;
	}
}

static void json_string(FILE *fp, const char *s)
{
	fputc('"', fp);
	for (; s != NULL && *s != '\0'; ++s) {
		unsigned char ch = (unsigned char)*s;

		switch (ch) {
		case '"':
			fputs("\\\"", fp);
			break;
		case '\\':
			fputs("\\\\", fp);
			break;
		case '\n':
			fputs("\\n", fp);
			break;
		case '\r':
			fputs("\\r", fp);
			break;
		case '\t':
			fputs("\\t", fp);
			break;
		default:
			if (ch < 0x20)
				fprintf(fp, "\\u%04x", ch);
			else
				fputc(ch, fp);
			break;
		}
	}
	fputc('"', fp);
}

static void fprint_double_or_null(FILE *fp, int has, double v)
{
	if (has)
		fprintf(fp, "%.1f", v);
	else
		fputs("null", fp);
}

static void write_status(void)
{
	char tmp_path[300];
	FILE *fp;
	int i, j;
	time_t now = time(NULL);
	int total;

	if (g_cfg.status_file[0] == '\0')
		return;
	snprintf(tmp_path, sizeof(tmp_path), "%s.tmp.%d",
		 g_cfg.status_file, (int)getpid());
	fp = fopen(tmp_path, "w");
	if (fp == NULL) {
		if (!g_status_write_failed_logged) {
			log_msg("warn", "open status file %s failed: %s",
				tmp_path, strerror(errno));
			g_status_write_failed_logged = 1;
		}
		return;
	}
	g_status_write_failed_logged = 0;

	for (i = 0; i < g_cfg.link_count; ++i) {
		const struct link_cfg *l = &g_cfg.links[i];
		enum link_state lstate = LSTATE_DOWN;
		int unprobeable = 0;
		struct probe_conn *best = pick_link_best(i, &lstate, &unprobeable);

		if (best == NULL)
			continue;

		fputs("{\"name\":", fp);
		json_string(fp, l->name);
		fputs(",\"iface\":", fp);
		json_string(fp, l->name);
		fputs(",\"device\":", fp);
		json_string(fp, l->dev);
		fputs(",\"family\":\"ipv4\",\"state\":", fp);
		json_string(fp, state_name(lstate));
		fputs(",\"rtt_ms\":", fp);
		fprint_double_or_null(fp, best->has_rtt, best->rtt_ms);
		fputs(",\"rtt_ewma_ms\":", fp);
		fprint_double_or_null(fp, best->has_rtt, best->rtt_ewma_ms);
		fputs(",\"jitter_ms\":", fp);
		fprint_double_or_null(fp, best->has_rtt, best->jitter_ms);
		fprintf(fp, ",\"loss_pct\":%.1f,\"servers\":[",
			conn_loss_pct(best));

		total = 0;
		for (j = 0; j < g_conn_count; ++j) {
			struct probe_conn *c = &g_conns[j];

			if (c->link_idx != i)
				continue;
			if (total++ > 0)
				fputc(',', fp);
			fputs("{\"server\":", fp);
			json_string(fp, g_cfg.servers[c->server_idx]);
			fprintf(fp,
				",\"port\":%d,\"state\":\"%s\",\"tcp_state\":\"%s\",\"connect_ms\":%u",
				g_cfg.port, state_name(c->state),
				phase_name(c->phase), c->connect_ms);
			fputs(",\"rtt_ms\":", fp);
			fprint_double_or_null(fp, c->has_rtt, c->rtt_ms);
			fputs(",\"rtt_ewma_ms\":", fp);
			fprint_double_or_null(fp, c->has_rtt, c->rtt_ewma_ms);
			fputs(",\"pacing_mbps\":", fp);
			fprint_double_or_null(fp, c->has_pacing, c->pacing_mbps);
			fputs(",\"delivery_mbps\":", fp);
			fprint_double_or_null(fp, c->has_delivery,
					      c->delivery_mbps);
			fprintf(fp,
				",\"rttvar_ms\":%.2f,\"jitter_ms\":%.2f,\"loss_pct\":%.1f,\"retrans\":%u,\"unacked\":%u,\"rto_ms\":%u,"
				"\"cwnd\":%u,\"ssthresh\":%u,\"mss\":%u,\"lost\":%u,\"sacked\":%u,\"notsent\":%u,\"data_segs_out\":%u,\"delivered\":%u,"
				"\"bytes_acked\":%llu,\"bytes_sent\":%llu,\"busy_ms\":%u,\"rwnd_limited_ms\":%u,\"sndbuf_limited_ms\":%u,"
				"\"consecutive_ok\":%d,\"consecutive_fail\":%d,\"connected_since\":%lld,\"last_ok\":%lld,\"error\":",
				c->rttvar_ms, c->jitter_ms, conn_loss_pct(c),
				c->retrans, c->unacked, c->rto_ms, c->cwnd,
				c->ssthresh, c->mss, c->lost, c->sacked,
				c->notsent, c->data_segs_out, c->delivered,
				(unsigned long long)c->bytes_acked,
				(unsigned long long)c->bytes_sent, c->busy_ms,
				c->rwnd_limited_ms, c->sndbuf_limited_ms,
				c->consecutive_ok, c->consecutive_fail,
				(long long)c->connected_since_s,
				(long long)c->last_ok_s);
			json_string(fp, c->error);
			fputc('}', fp);
		}
		fputs("]", fp);
		if (unprobeable)
			fputs(",\"unprobeable\":true", fp);
		fprintf(fp, ",\"ts\":%lld}\n", (long long)now);
	}

	if (fclose(fp) != 0) {
		log_msg("warn", "close status file failed: %s", strerror(errno));
		unlink(tmp_path);
		return;
	}
	if (rename(tmp_path, g_cfg.status_file) != 0) {
		log_msg("warn", "rename status file %s failed: %s",
			g_cfg.status_file, strerror(errno));
		unlink(tmp_path);
	}
}

static int parse_int_value(const char *key, const char *val, int *out,
			   int min_v, int max_v)
{
	char *end = NULL;
	long v;

	errno = 0;
	v = strtol(val, &end, 10);
	if (errno != 0 || end == val || *end != '\0' || v < min_v ||
	    v > max_v) {
		log_msg("error", "invalid config %s=%s", key, val);
		return -1;
	}
	*out = (int)v;
	return 0;
}

static char *trim(char *s)
{
	char *end;

	while (*s == ' ' || *s == '\t' || *s == '\r' || *s == '\n')
		s++;
	end = s + strlen(s);
	while (end > s &&
	       (end[-1] == ' ' || end[-1] == '\t' || end[-1] == '\r' ||
		end[-1] == '\n'))
		end--;
	*end = '\0';
	return s;
}

static void cfg_defaults(void)
{
	memset(&g_cfg, 0, sizeof(g_cfg));
	g_cfg.port = 65501;
	snprintf(g_cfg.sn, sizeof(g_cfg.sn), "%s", "unknown");
	g_cfg.heartbeat_ms = 1000;
	g_cfg.reply_timeout_ms = 1000;
	g_cfg.connect_timeout_ms = 1500;
	g_cfg.failure_tries = 3;
	g_cfg.recovery_tries = 3;
	g_cfg.failure_latency_ms = 1000;
	g_cfg.recovery_latency_ms = 500;
	g_cfg.failure_loss_pct = 40;
	g_cfg.recovery_loss_pct = 10;
	snprintf(g_cfg.status_file, sizeof(g_cfg.status_file), "%s",
		 "/var/run/tcp-probe/status.jsonl");
	snprintf(g_cfg.db_dir, sizeof(g_cfg.db_dir), "%s",
		 "/opt/db/tcp-probe");
	g_cfg.sample_interval_ms = 1000;
	g_cfg.sample_max = 3600;
}

static int add_server_ip(const char *ip)
{
	struct in_addr addr;
	int i;

	if (inet_pton(AF_INET, ip, &addr) != 1)
		return -1;
	for (i = 0; i < g_cfg.server_count; ++i) {
		if (strcmp(g_cfg.servers[i], ip) == 0)
			return 0;
	}
	if (g_cfg.server_count >= MAX_SERVERS) {
		log_msg("warn", "too many servers, ignore %s", ip);
		return 0;
	}
	snprintf(g_cfg.servers[g_cfg.server_count],
		 sizeof(g_cfg.servers[g_cfg.server_count]), "%s", ip);
	g_cfg.server_count++;
	return 0;
}

static int add_link_line(const char *val)
{
	char buf[256];
	char *parts[5];
	char *p;
	int n = 0;
	struct link_cfg *l;

	snprintf(buf, sizeof(buf), "%s", val);
	p = buf;
	while (n < 5) {
		char *semi = strchr(p, ';');

		parts[n++] = p;
		if (semi == NULL)
			break;
		*semi = '\0';
		p = semi + 1;
	}
	if (n != 5 || g_cfg.link_count >= MAX_LINKS) {
		log_msg("error", "invalid link config: %s", val);
		return -1;
	}
	l = &g_cfg.links[g_cfg.link_count];
	memset(l, 0, sizeof(*l));
	snprintf(l->name, sizeof(l->name), "%s", parts[0]);
	snprintf(l->dev, sizeof(l->dev), "%s", parts[1]);
	snprintf(l->ip, sizeof(l->ip), "%s", parts[2]);
	if (strcmp(parts[3], "-") != 0)
		snprintf(l->gw, sizeof(l->gw), "%s", parts[3]);
	l->mark = (uint32_t)strtoul(parts[4], NULL, 0);
	if (l->name[0] == '\0' || l->dev[0] == '\0' || l->ip[0] == '\0') {
		log_msg("error", "incomplete link config: %s", val);
		return -1;
	}
	g_cfg.link_count++;
	return 0;
}

static int load_config(const char *path)
{
	FILE *fp;
	char line[512];
	int line_no = 0;

	cfg_defaults();
	fp = fopen(path, "r");
	if (fp == NULL) {
		log_msg("error", "open config %s failed: %s", path,
			strerror(errno));
		return -1;
	}
	while (fgets(line, sizeof(line), fp) != NULL) {
		char *hash;
		char *eq;
		char *key;
		char *val;

		line_no++;
		hash = strchr(line, '#');
		if (hash != NULL)
			*hash = '\0';
		key = trim(line);
		if (*key == '\0')
			continue;
		eq = strchr(key, '=');
		if (eq == NULL) {
			log_msg("error", "config line %d invalid", line_no);
			fclose(fp);
			return -1;
		}
		*eq = '\0';
		val = trim(eq + 1);
		key = trim(key);

		if (strcmp(key, "port") == 0) {
			if (parse_int_value(key, val, &g_cfg.port, 1, 65535) != 0) {
				fclose(fp);
				return -1;
			}
		} else if (strcmp(key, "sn") == 0) {
			snprintf(g_cfg.sn, sizeof(g_cfg.sn), "%s", val);
		} else if (strcmp(key, "heartbeat_ms") == 0) {
			if (parse_int_value(key, val, &g_cfg.heartbeat_ms, 100,
					    60000) != 0) {
				fclose(fp);
				return -1;
			}
		} else if (strcmp(key, "reply_timeout_ms") == 0) {
			if (parse_int_value(key, val, &g_cfg.reply_timeout_ms,
					    100, 60000) != 0) {
				fclose(fp);
				return -1;
			}
		} else if (strcmp(key, "connect_timeout_ms") == 0) {
			if (parse_int_value(key, val, &g_cfg.connect_timeout_ms,
					    100, 60000) != 0) {
				fclose(fp);
				return -1;
			}
		} else if (strcmp(key, "failure_tries") == 0) {
			if (parse_int_value(key, val, &g_cfg.failure_tries, 1,
					    100) != 0) {
				fclose(fp);
				return -1;
			}
		} else if (strcmp(key, "recovery_tries") == 0) {
			if (parse_int_value(key, val, &g_cfg.recovery_tries, 1,
					    100) != 0) {
				fclose(fp);
				return -1;
			}
		} else if (strcmp(key, "failure_latency_ms") == 0) {
			if (parse_int_value(key, val,
					    &g_cfg.failure_latency_ms, 1,
					    600000) != 0) {
				fclose(fp);
				return -1;
			}
		} else if (strcmp(key, "recovery_latency_ms") == 0) {
			if (parse_int_value(key, val,
					    &g_cfg.recovery_latency_ms, 1,
					    600000) != 0) {
				fclose(fp);
				return -1;
			}
		} else if (strcmp(key, "failure_loss_pct") == 0) {
			if (parse_int_value(key, val,
					    &g_cfg.failure_loss_pct, 1, 100) !=
			    0) {
				fclose(fp);
				return -1;
			}
		} else if (strcmp(key, "recovery_loss_pct") == 0) {
			if (parse_int_value(key, val,
					    &g_cfg.recovery_loss_pct, 0, 100) !=
			    0) {
				fclose(fp);
				return -1;
			}
		} else if (strcmp(key, "status_file") == 0) {
			snprintf(g_cfg.status_file, sizeof(g_cfg.status_file),
				 "%s", val);
		} else if (strcmp(key, "db_dir") == 0) {
			snprintf(g_cfg.db_dir, sizeof(g_cfg.db_dir), "%s", val);
		} else if (strcmp(key, "sample_interval_ms") == 0) {
			if (parse_int_value(key, val, &g_cfg.sample_interval_ms,
					    100, 3600000) != 0) {
				fclose(fp);
				return -1;
			}
		} else if (strcmp(key, "sample_max") == 0) {
			if (parse_int_value(key, val, &g_cfg.sample_max, 10,
					    1000000) != 0) {
				fclose(fp);
				return -1;
			}
		} else if (strcmp(key, "server") == 0) {
			if (add_server_ip(val) != 0) {
				log_msg("warn", "skip invalid server ip: %s",
					val);
			}
		} else if (strcmp(key, "link") == 0) {
			if (add_link_line(val) != 0) {
				fclose(fp);
				return -1;
			}
		}
	}
	fclose(fp);

	if (g_cfg.server_count == 0) {
		log_msg("error", "no server configured in %s", path);
		return -1;
	}
	if (g_cfg.link_count == 0) {
		log_msg("error", "no link configured in %s", path);
		return -1;
	}
	return 0;
}

static void ensure_parent_dir(const char *path)
{
	char dir[256];
	char *slash;

	snprintf(dir, sizeof(dir), "%s", path);
	slash = strrchr(dir, '/');
	if (slash == NULL || slash == dir)
		return;
	*slash = '\0';
	mkdir(dir, 0755);
}

static void on_signal(int signo)
{
	(void)signo;
	g_stop = 1;
}

static void install_signals(void)
{
	struct sigaction sa;

	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = on_signal;
	sigemptyset(&sa.sa_mask);
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGINT, &sa, NULL);
	signal(SIGPIPE, SIG_IGN);
}

static void init_conns(void)
{
	int i, j;

	g_conn_count = 0;
	for (i = 0; i < g_cfg.link_count; ++i) {
		for (j = 0; j < g_cfg.server_count; ++j) {
			struct probe_conn *c = &g_conns[g_conn_count++];

			memset(c, 0, sizeof(*c));
			c->link_idx = i;
			c->server_idx = j;
			c->fd = -1;
			c->phase = PHASE_BACKOFF;
			c->backoff_ms = 0;
			c->backoff_until_ms = 0;
			c->state = LSTATE_DOWN;
			snprintf(c->error, sizeof(c->error), "initializing");
			c->next_ping_ms = 0;
		}
	}
}

static void cleanup(void)
{
	int i;

	for (i = 0; i < g_conn_count; ++i)
		conn_close_fd(&g_conns[i]);
	if (g_timer_fd >= 0) {
		close(g_timer_fd);
		g_timer_fd = -1;
	}
	if (g_epoll_fd >= 0) {
		close(g_epoll_fd);
		g_epoll_fd = -1;
	}
	if (g_cfg.status_file[0] != '\0')
		unlink(g_cfg.status_file);
	history_close_all();
}

static void usage(const char *argv0)
{
	fprintf(stderr,
		"Usage: %s [-c|--config PATH] [-h|--help] [-V|--version]\n",
		argv0);
}

int main(int argc, char **argv)
{
	const char *config_path = "/var/etc/tcp-probe.conf";
	int config_explicit = 0;
	int i;
	struct epoll_event ev;
	struct itimerspec its;
	struct epoll_event events[64];
	int64_t last_tick_ms;

	for (i = 1; i < argc; ++i) {
		if (strcmp(argv[i], "-c") == 0 ||
		    strcmp(argv[i], "--config") == 0) {
			if (i + 1 >= argc) {
				usage(argv[0]);
				return 2;
			}
			config_path = argv[++i];
			config_explicit = 1;
		} else if (strcmp(argv[i], "-h") == 0 ||
			   strcmp(argv[i], "--help") == 0) {
			usage(argv[0]);
			return 0;
		} else if (strcmp(argv[i], "-V") == 0 ||
			   strcmp(argv[i], "--version") == 0) {
			printf("tcp-probe client 1.0.0\n");
			return 0;
		} else {
			fprintf(stderr, "unknown argument: %s\n", argv[i]);
			usage(argv[0]);
			return 2;
		}
	}
	(void)config_explicit;

	if (load_config(config_path) != 0)
		return 1;
	install_signals();
	ensure_parent_dir(g_cfg.status_file);
	init_conns();
	history_init_all();

	g_epoll_fd = epoll_create1(EPOLL_CLOEXEC);
	if (g_epoll_fd < 0) {
		log_msg("error", "epoll_create1 failed: %s", strerror(errno));
		return 1;
	}
	g_timer_fd = timerfd_create(CLOCK_MONOTONIC,
				    TFD_NONBLOCK | TFD_CLOEXEC);
	if (g_timer_fd < 0) {
		log_msg("error", "timerfd_create failed: %s", strerror(errno));
		cleanup();
		return 1;
	}
	memset(&its, 0, sizeof(its));
	its.it_interval.tv_sec = 0;
	its.it_interval.tv_nsec = TICK_MS * 1000000L;
	its.it_value.tv_sec = 0;
	its.it_value.tv_nsec = TICK_MS * 1000000L;
	if (timerfd_settime(g_timer_fd, 0, &its, NULL) != 0) {
		log_msg("error", "timerfd_settime failed: %s", strerror(errno));
		cleanup();
		return 1;
	}
	memset(&ev, 0, sizeof(ev));
	ev.events = EPOLLIN;
	ev.data.ptr = &g_tag_timer;
	if (epoll_ctl(g_epoll_fd, EPOLL_CTL_ADD, g_timer_fd, &ev) != 0) {
		log_msg("error", "epoll_ctl(timer) failed: %s", strerror(errno));
		cleanup();
		return 1;
	}

	log_msg("info",
		"started: links=%d servers=%d port=%d sn=%s heartbeat=%dms timeout=%dms",
		g_cfg.link_count, g_cfg.server_count, g_cfg.port, g_cfg.sn,
		g_cfg.heartbeat_ms, g_cfg.reply_timeout_ms);

	last_tick_ms = now_ms();
	g_last_status_ms = 0;
	g_last_sample_ms = 0;

	while (!g_stop) {
		int n = epoll_wait(g_epoll_fd, events, 64, 200);

		if (n < 0) {
			if (errno == EINTR)
				continue;
			log_msg("error", "epoll_wait failed: %s", strerror(errno));
			break;
		}
		for (i = 0; i < n; ++i) {
			void *ptr = events[i].data.ptr;

			if (ptr == &g_tag_timer) {
				uint64_t exp = 0;

				while (read(g_timer_fd, &exp, sizeof(exp)) > 0) {
				}
				continue;
			}
			handle_conn_event((struct probe_conn *)ptr,
					  events[i].events);
		}
		if (!g_stop) {
			int64_t now = now_ms();

			if (now - last_tick_ms >= TICK_MS / 2) {
				int j;

				last_tick_ms = now;
				for (j = 0; j < g_conn_count; ++j)
					tick_conn(&g_conns[j], now);
				if (now - g_last_sample_ms >=
				    g_cfg.sample_interval_ms) {
					g_last_sample_ms = now;
					history_sample_all();
				}
				if (now - g_last_status_ms >=
				    STATUS_INTERVAL_MS) {
					g_last_status_ms = now;
					write_status();
				}
			}
		}
	}

	cleanup();
	log_msg("info", "stopped");
	return 0;
}
