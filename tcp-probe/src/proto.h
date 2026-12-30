#ifndef TCP_PROBE_PROTO_H
#define TCP_PROBE_PROTO_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

/*
 * tcp-probe 协议（客户端侧，与服务端 src/tcp-probe/src/protocol.h 保持一致）
 *
 * 帧格式（网络字节序，固定 16 字节头）：
 *   0  4  magic       "OMP1"
 *   4  1  version     1
 *   5  1  type        1=HELLO 2=HELLO_ACK 3=PING 4=PONG 5=BYE
 *   6  2  flags       保留
 *   8  4  seq         连接内单调递增
 *   12 4  payload_len 0..64
 *   16 N  payload
 *
 * HELLO payload: [1B sn_len][1B link_len][sn][link]
 * PING/PONG payload: 0..8 字节
 */

#define TP_HEADER_SIZE 16
#define TP_MAX_PAYLOAD 64
#define TP_MAX_PING_PAYLOAD 8
#define TP_VERSION 1

enum tp_frame_type {
	TP_FRAME_HELLO = 1,
	TP_FRAME_HELLO_ACK = 2,
	TP_FRAME_PING = 3,
	TP_FRAME_PONG = 4,
	TP_FRAME_BYE = 5,
};

struct tp_header {
	uint8_t type;
	uint16_t flags;
	uint32_t seq;
	uint32_t payload_len;
};

static inline uint16_t tp_read_be16(const uint8_t *p)
{
	return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static inline uint32_t tp_read_be32(const uint8_t *p)
{
	return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
	       ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static inline void tp_write_be16(uint8_t *p, uint16_t v)
{
	p[0] = (uint8_t)((v >> 8) & 0xff);
	p[1] = (uint8_t)(v & 0xff);
}

static inline void tp_write_be32(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)((v >> 24) & 0xff);
	p[1] = (uint8_t)((v >> 16) & 0xff);
	p[2] = (uint8_t)((v >> 8) & 0xff);
	p[3] = (uint8_t)(v & 0xff);
}

static inline size_t tp_encode(uint8_t type, uint32_t seq,
			       const uint8_t *payload, uint16_t payload_len,
			       uint8_t *out, size_t out_cap)
{
	size_t total;

	if (payload_len > TP_MAX_PAYLOAD)
		return 0;
	total = TP_HEADER_SIZE + payload_len;
	if (out_cap < total)
		return 0;
	memcpy(out, "OMP1", 4);
	out[4] = TP_VERSION;
	out[5] = type;
	tp_write_be16(out + 6, 0);
	tp_write_be32(out + 8, seq);
	tp_write_be32(out + 12, payload_len);
	if (payload_len > 0 && payload != NULL)
		memcpy(out + TP_HEADER_SIZE, payload, payload_len);
	return total;
}

static inline int tp_parse_header(const uint8_t *buf, struct tp_header *hdr)
{
	if (memcmp(buf, "OMP1", 4) != 0)
		return -1;
	if (buf[4] != TP_VERSION)
		return -1;
	hdr->type = buf[5];
	hdr->flags = tp_read_be16(buf + 6);
	hdr->seq = tp_read_be32(buf + 8);
	hdr->payload_len = tp_read_be32(buf + 12);
	if (hdr->payload_len > TP_MAX_PAYLOAD)
		return -1;
	return 0;
}

#endif /* TCP_PROBE_PROTO_H */
