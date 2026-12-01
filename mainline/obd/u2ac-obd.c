// SPDX-License-Identifier: GPL-3.0-or-later
/*
 * u2ac-obd: read-only OBD-II over an SLCAN USB-CAN adapter on the U2AC's USB host port.
 * Target adapter: WeAct USB2CANFD V2 (STM32G431 + CA-IS2062A, WeAct SLCAN firmware, USB CDC-ACM, so the
 * dongle needs only the cdc-acm driver, no kernel CAN stack). Plain Lawicel / CANable slcan replies are
 * tolerated too: z/Z transmit acks are ignored, a 4-hex timestamp after the data is ignored.
 *
 *   u2ac-obd listen DEV SECONDS [--bitrate 500|125]
 *       silent mode (M1 = the controller's bus monitoring mode: no ACK, no error frames, cannot transmit);
 *       counts frames per CAN id: does the OBD port see the car's own traffic?
 *   u2ac-obd query DEV [--bitrate 500|125]
 *       one shot: answering ECUs, supported PIDs, MIL + DTC count, VIN, stored and pending DTCs, live values
 *   u2ac-obd log DEV --out FILE [--interval-ms N] [--state FILE] [--bitrate 500|125]
 *       polls the live values until SIGTERM/SIGINT or the adapter disappears; FILE is a per-drive summary
 *       rewritten atomically every ~30 s and at exit; --state FILE holds the latest live values
 *   u2ac-obd selftest-send [--listen] [--id HEX] [--expect 7E8..7EF] HEX...|fc
 *       test hook: runs one frame through the transmit gate and prints allowed/refused, sends nothing
 * Output is key=value lines (shell and Prometheus friendly). Exit: 0 ok, 1 usage, 2 adapter or device
 * error, 3 the car does not answer, 4 refused by the transmit gate (selftest-send).
 *
 * SLCAN conventions of the WeAct firmware (github.com/WeActStudio/WeActStudio.USB2CANFDV2.SLCAN_Firmware
 * at 8faae2c0d8d6): command OK = CR, error = BEL (Source/App/slcan.h:28-29, sent by
 * Source/USB_Device/App/usbd_cdc_if.c:539-546). A transmit 't...' gets no reply when it is queued
 * (can.c:518 SLCAN_OK_NOT_RESPONSE), then CR when the frame has left (can.c:677) or BEL on a protocol
 * error such as no ACK (can.c:665), a full queue or bus off (can.c:508/550/567). Received frames are
 * "tIIILDD..CR" without a timestamp (slcan.c:35-140). M0/M1 (normal / bus monitoring, can.c:444-458) and
 * A0/A1 (auto-retransmit, default off, can.c:21) are refused unless the channel is closed
 * (slcan.c:321/350). S4 = 125 kbit/s, S6 = 500 kbit/s (Bsp/can.h enum can_bitrate). The firmware's parser
 * takes the first byte after a command as the next command byte even when it is a CR
 * (usbd_cdc_if.c:516-530), so this program never sends a bare CR.
 *
 * Safety, enforced in tx_gate (the only way to a 't' frame): single-frame requests of OBD modes 01, 03,
 * 07 and 09 only, to 0x7DF or 0x7E0-0x7E7, zero padding; plus the ISO-TP flow control 30 00 00 to an
 * ECU whose first frame was just received. Nothing else: never mode 04 (clear codes), never UDS. At
 * least 50 ms between requests; auto-retransmit off (A0); listen mode cannot transmit at all; repeated
 * silence or transmit errors -> back off, then stop polling; the channel is closed (C) on exit.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#define MIN_GAP_MS 50     /* hard floor between two requests */
#define NECU 8            /* 0x7E8..0x7EF */
#define TP_MAX 64         /* longest ISO-TP reply kept (VIN = 20, 03 with 31 codes = 64) */
#define MAX_PENDING 10    /* 0x7F xx 0x78 "response pending" accepted per request */
#define HARD_MS 5000      /* never wait longer than this for one request */
#define MAX_PROBES 10     /* log: failed discovery probes before polling stops for good */

static uint64_t now_ms(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return (uint64_t)t.tv_sec * 1000u + (uint64_t)t.tv_nsec / 1000000u;
}

static int g_fd = -1;
static int g_listen;              /* listen mode: tx_gate refuses every frame */
static int g_gone;                /* the device vanished (unplugged, power cut) */
static int g_closing;             /* ignore g_stop while closing the channel */
static volatile sig_atomic_t g_stop;
static unsigned g_timeout_ms = 200, g_gap_ms = MIN_GAP_MS;
static uint64_t g_last_req;
static unsigned g_fc_expect;      /* bit k: a first frame from 0x7E8+k awaits our flow control */
static unsigned long g_requests, g_noreply, g_txerr, g_bad_lines, g_text_lines;
static unsigned g_consec_noreply, g_consec_txerr, g_late_bel;

/* ------------------------------------------------------------------------------------- output */
static char g_out[4096];
static int g_on;

static void out(const char *fmt, ...)
{
	va_list a;
	int n;

	if (g_on >= (int)sizeof g_out - 1)
		return;
	va_start(a, fmt);
	n = vsnprintf(g_out + g_on, sizeof g_out - g_on, fmt, a);
	va_end(a);
	if (n > 0)
		g_on += n;
	if (g_on > (int)sizeof g_out - 1)
		g_on = sizeof g_out - 1;
}

/* g_out -> path, atomically (path.tmp, fsync, rename) */
static int out_file(const char *path)
{
	char tmp[512];
	int fd, ok;

	if (snprintf(tmp, sizeof tmp, "%s.tmp", path) >= (int)sizeof tmp)
		return -1;
	fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
	if (fd < 0)
		return -1;
	ok = write(fd, g_out, g_on) == g_on && fsync(fd) == 0;
	close(fd);
	if (!ok || rename(tmp, path)) {
		unlink(tmp);
		return -1;
	}
	return 0;
}

/* ------------------------------------------------------------------------------------- input */
enum { EV_OK = 1, EV_BEL, EV_FRAME, EV_TEXT };
struct ev {
	int type;
	uint32_t id;
	uint8_t ext, fd, rtr, len;
	uint8_t d[64];
};

static uint8_t g_rb[512];
static int g_rlen, g_rpos;
static char g_line[192];
static int g_ll, g_ldiscard;

static int hexv(int c)
{
	if (c >= '0' && c <= '9')
		return c - '0';
	if (c >= 'A' && c <= 'F')
		return c - 'A' + 10;
	if (c >= 'a' && c <= 'f')
		return c - 'a' + 10;
	return -1;
}

static int hexn(const char *s, int n, uint32_t *v)
{
	uint32_t x = 0;
	int i, h;

	for (i = 0; i < n; i++) {
		h = hexv((unsigned char)s[i]);
		if (h < 0)
			return -1;
		x = x << 4 | (uint32_t)h;
	}
	*v = x;
	return 0;
}

static const uint8_t FD_LEN[16] = { 0, 1, 2, 3, 4, 5, 6, 7, 8, 12, 16, 20, 24, 32, 48, 64 };

static void parse_line(const char *s, int n, struct ev *e)
{
	uint32_t v;
	int idl, i, bytes, k;
	char c = s[0];

	memset(e, 0, offsetof(struct ev, d));
	e->type = EV_TEXT;
	switch (c) {
	case 't': case 'r': case 'd': case 'b':
		idl = 3;
		break;
	case 'T': case 'R': case 'D': case 'B':
		idl = 8;
		e->ext = 1;
		break;
	default: /* z/Z acks, version text, anything else */
		g_text_lines++;
		return;
	}
	if (n < 2 + idl || hexn(s + 1, idl, &v) || (idl == 3 ? v > 0x7FF : v > 0x1FFFFFFF))
		goto bad;
	e->id = v;
	i = hexv((unsigned char)s[1 + idl]);
	if (i < 0)
		goto bad;
	if (c == 'r' || c == 'R') {
		e->rtr = 1;
		e->type = EV_FRAME;
		return;
	}
	if (c == 'd' || c == 'b' || c == 'D' || c == 'B') {
		e->fd = 1;
		bytes = FD_LEN[i];
	} else {
		if (i > 8)
			goto bad;
		bytes = i;
	}
	if (n < 2 + idl + 2 * bytes)
		goto bad;
	for (k = 0; k < bytes; k++) {
		if (hexn(s + 2 + idl + 2 * k, 2, &v))
			goto bad;
		e->d[k] = (uint8_t)v;
	}
	e->len = (uint8_t)bytes;
	e->type = EV_FRAME; /* trailing characters (a Lawicel timestamp) are ignored */
	return;
bad:
	g_bad_lines++;
	e->type = EV_TEXT;
}

/* next event from the adapter; 1 = got one, 0 = deadline (or stop requested), -1 = device gone */
static int next_event(struct ev *e, uint64_t deadline)
{
	struct pollfd p;
	uint64_t now;
	ssize_t k;
	int r, ms;
	uint8_t c;

	for (;;) {
		while (g_rpos < g_rlen) {
			c = g_rb[g_rpos++];
			if (c == 0x07) {
				e->type = EV_BEL;
				return 1;
			}
			if (c == '\r' || c == '\n') {
				if (c == '\n' && !g_ll && !g_ldiscard)
					continue;
				if (g_ldiscard) {
					g_ldiscard = 0;
					g_ll = 0;
					g_bad_lines++;
					continue;
				}
				if (!g_ll) {
					e->type = EV_OK;
					return 1;
				}
				g_line[g_ll] = 0;
				parse_line(g_line, g_ll, e);
				g_ll = 0;
				return 1;
			}
			if (g_ldiscard)
				continue;
			if (g_ll >= (int)sizeof g_line - 1) {
				g_ldiscard = 1;
				continue;
			}
			g_line[g_ll++] = (char)c;
		}
		if (g_gone)
			return -1;
		now = now_ms();
		if (now >= deadline || (g_stop && !g_closing))
			return 0;
		ms = (int)(deadline - now);
		if (ms > 100)
			ms = 100;
		p.fd = g_fd;
		p.events = POLLIN;
		p.revents = 0;
		r = poll(&p, 1, ms);
		if (r < 0) {
			if (errno == EINTR)
				continue;
			g_gone = 1;
			return -1;
		}
		if (!r)
			continue;
		if (p.revents & (POLLERR | POLLNVAL)) {
			g_gone = 1;
			return -1;
		}
		k = read(g_fd, g_rb, sizeof g_rb);
		if (k > 0) {
			g_rlen = (int)k;
			g_rpos = 0;
			continue;
		}
		if (k < 0 && (errno == EAGAIN || errno == EINTR) && !(p.revents & POLLHUP))
			continue;
		g_gone = 1; /* EOF, EIO or hangup: unplugged */
		return -1;
	}
}

static int write_all(const char *s, int n)
{
	struct pollfd p;
	uint64_t dl = now_ms() + 1000;
	ssize_t k;

	while (n > 0) {
		k = write(g_fd, s, n);
		if (k > 0) {
			s += k;
			n -= (int)k;
			continue;
		}
		if (k < 0 && (errno == EAGAIN || errno == EINTR) && now_ms() < dl) {
			p.fd = g_fd;
			p.events = POLLOUT;
			p.revents = 0;
			poll(&p, 1, 50);
			if (!(p.revents & (POLLERR | POLLHUP | POLLNVAL)))
				continue;
		}
		g_gone = 1;
		return -1;
	}
	return 0;
}

/* ------------------------------------------------------------------------------------- adapter */
/* one adapter command: 0 when it answers OK (CR), -1 on BEL, silence or a vanished device */
static int cmd(const char *c, unsigned wait_ms)
{
	struct ev e;
	uint64_t dl;
	char b[16];
	int n, r;

	n = snprintf(b, sizeof b, "%s\r", c);
	if (write_all(b, n))
		return -1;
	dl = now_ms() + wait_ms;
	for (;;) {
		r = next_event(&e, dl);
		if (r <= 0)
			return -1;
		if (e.type == EV_OK)
			return 0;
		if (e.type == EV_BEL)
			return -1;
	}
}

static int adapter_open(const char *dev)
{
	struct termios t;

	g_fd = open(dev, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC);
	if (g_fd < 0)
		return -1;
	if (!tcgetattr(g_fd, &t)) {
		cfmakeraw(&t);
		t.c_cflag |= CLOCAL | CREAD;
		t.c_cc[VMIN] = 0;
		t.c_cc[VTIME] = 0;
		cfsetispeed(&t, B115200);
		cfsetospeed(&t, B115200);
		tcsetattr(g_fd, TCSANOW, &t);
		tcflush(g_fd, TCIOFLUSH);
	}
	return 0;
}

static int adapter_start(int bitrate)
{
	const char *e = NULL;

	cmd("C", 300); /* resync: a previous run may have left the channel open or half a command parsed */
	if (cmd("C", 500))
		e = "the adapter does not answer";
	else if (cmd(bitrate == 125 ? "S4" : "S6", 500))
		e = "bitrate refused";
	else if (cmd(g_listen ? "M1" : "M0", 500))
		e = g_listen ? "silent mode (M1) refused, not going on the bus" : "normal mode (M0) refused";
	else if (cmd("A0", 500))
		e = "auto-retransmit off (A0) refused";
	else if (cmd("O", 500))
		e = "open refused";
	if (e) {
		fprintf(stderr, "u2ac-obd: %s\n", g_gone ? "the adapter vanished" : e);
		return -1;
	}
	return 0;
}

static void adapter_stop(void)
{
	if (g_fd < 0)
		return;
	g_closing = 1;
	if (!g_gone)
		cmd("C", 300);
	close(g_fd);
	g_fd = -1;
}

/* ------------------------------------------------------------------------------------- transmit */
enum { TX_REQ = 1, TX_FC };

/* the safety rules; returns TX_REQ / TX_FC, or -1 with the reason in why */
static int tx_gate(uint32_t id, const uint8_t d[8], char *why, size_t wn)
{
	int n, mode, k;

	if (g_listen) {
		snprintf(why, wn, "listen mode never transmits");
		return -1;
	}
	if (d[0] == 0x30) {
		if (id < 0x7E0 || id > 0x7E7) {
			snprintf(why, wn, "flow control goes only to 0x7E0-0x7E7");
			return -1;
		}
		if (!(g_fc_expect & 1u << (id - 0x7E0))) {
			snprintf(why, wn, "flow control without a multi-frame reply from 0x%03X in progress",
				 (unsigned)id + 8);
			return -1;
		}
		for (k = 1; k < 8; k++)
			if (d[k]) {
				snprintf(why, wn, "flow control must be 30 00 00");
				return -1;
			}
		return TX_FC;
	}
	if (id != 0x7DF && (id < 0x7E0 || id > 0x7E7)) {
		snprintf(why, wn, "id 0x%03X is not an OBD request id", (unsigned)id);
		return -1;
	}
	n = d[0];
	if (n < 1 || n > 7) {
		snprintf(why, wn, "only single-frame requests");
		return -1;
	}
	mode = d[1];
	if (mode != 0x01 && mode != 0x03 && mode != 0x07 && mode != 0x09) {
		snprintf(why, wn, "mode %02X is not read-only OBD (01 03 07 09 only)", mode);
		return -1;
	}
	if ((mode == 0x03 || mode == 0x07) ? n != 1 : n != 2) {
		snprintf(why, wn, "mode %02X takes %s", mode,
			 (mode == 0x03 || mode == 0x07) ? "no PID" : "exactly one PID");
		return -1;
	}
	for (k = n + 1; k < 8; k++)
		if (d[k]) {
			snprintf(why, wn, "padding must be 00");
			return -1;
		}
	return TX_REQ;
}

/* the only place a CAN frame leaves this program; -2 = refused by the gate, -1 = device trouble */
static int tx_frame(uint32_t id, const uint8_t d[8])
{
	struct ev e;
	uint64_t due;
	char why[96], b[32];
	int kind, n, r;

	kind = tx_gate(id, d, why, sizeof why);
	if (kind < 0) {
		fprintf(stderr, "u2ac-obd: refused: %s\n", why);
		return -2;
	}
	if (kind == TX_REQ) {
		due = g_last_req + (g_gap_ms < MIN_GAP_MS ? MIN_GAP_MS : g_gap_ms);
		while (now_ms() < due) { /* keep draining the port while waiting */
			r = next_event(&e, due);
			if (r < 0)
				return -1;
			if (!r && g_stop)
				return -1;
			if (r > 0 && e.type == EV_BEL)
				g_late_bel++;
		}
	}
	n = snprintf(b, sizeof b, "t%03X8%02X%02X%02X%02X%02X%02X%02X%02X\r", (unsigned)id, d[0], d[1], d[2],
		     d[3], d[4], d[5], d[6], d[7]);
	if (write_all(b, n))
		return -1;
	if (kind == TX_REQ) {
		g_last_req = now_ms();
		g_requests++;
	}
	return 0;
}

/* ------------------------------------------------------------------------------------- OBD */
struct reply {
	uint8_t have, neg, nrc, len;
	uint8_t d[TP_MAX];
};
static struct reply R[NECU];
static struct {
	uint8_t on, seq;
	uint16_t exp, got;
	uint64_t last;
	uint8_t b[TP_MAX];
} TP[NECU];
static int g_req_mode, g_req_pid;

/* one complete payload from ECU k: 1 = settles that ECU, 2 = response pending, 0 = not ours */
static int got_payload(int k, const uint8_t *p, int n)
{
	if (n >= 3 && p[0] == 0x7F && p[1] == g_req_mode) {
		if (p[2] == 0x78)
			return 2;
		R[k].neg = 1;
		R[k].nrc = p[2];
		return 1;
	}
	if (n < 1 || p[0] != (uint8_t)(g_req_mode + 0x40))
		return 0;
	if (g_req_pid >= 0 && (n < 2 || p[1] != g_req_pid))
		return 0;
	if (n > TP_MAX)
		n = TP_MAX;
	memcpy(R[k].d, p, n);
	R[k].len = (uint8_t)n;
	R[k].have = 1;
	return 1;
}

/*
 * One OBD request (id 0x7DF functional or 0x7E0+k physical) and the replies of every ECU, single and
 * multi-frame. want = ECUs expected to answer (0 = unknown: wait the whole window). Returns the number of
 * positive replies, -1 on device trouble, -2 when the gate refused.
 */
static int obd_request(uint32_t id, int mode, int pid, unsigned want)
{
	uint8_t d[8] = { 0 }, fc[8] = { 0x30, 0, 0, 0, 0, 0, 0, 0 };
	uint64_t t0, dl, hard, now, pend_until = 0;
	unsigned settled = 0, pend_mask = 0;
	int pending = 0, bel, frames = 0, pos = 0, neg = 0, busy, k, r, n, c, s;
	struct ev e;

	memset(R, 0, sizeof R);
	for (k = 0; k < NECU; k++)
		TP[k].on = 0;
	g_fc_expect = 0;
	g_req_mode = mode;
	g_req_pid = pid;
	d[0] = pid >= 0 ? 2 : 1;
	d[1] = (uint8_t)mode;
	if (pid >= 0)
		d[2] = (uint8_t)pid;
	r = tx_frame(id, d);
	if (r)
		return r;
	bel = (int)g_late_bel;
	g_late_bel = 0;
	t0 = now_ms();
	hard = t0 + HARD_MS;
	for (;;) {
		busy = 0;
		dl = t0 + g_timeout_ms;
		for (k = 0; k < NECU; k++)
			if (TP[k].on) {
				busy = 1;
				if (TP[k].last + 1000 > dl)
					dl = TP[k].last + 1000;
			}
		if (pend_mask && pend_until > dl)
			dl = pend_until;
		if (dl > hard)
			dl = hard;
		if (want && (settled & want) == want && !busy && !pend_mask)
			break;
		r = next_event(&e, dl);
		if (r < 0)
			return -1;
		if (!r)
			break;
		if (e.type == EV_BEL) {
			bel++;
			continue;
		}
		if (e.type != EV_FRAME || e.ext || e.fd || e.rtr || e.len < 2 || e.id < 0x7E8 || e.id > 0x7EF)
			continue;
		k = (int)e.id - 0x7E8;
		now = now_ms();
		s = 0;
		switch (e.d[0] >> 4) {
		case 0: /* single frame */
			n = e.d[0] & 0x0F;
			if (n < 1 || n > e.len - 1)
				break;
			frames++;
			s = got_payload(k, e.d + 1, n);
			break;
		case 1: /* first frame: answer with flow control to the ECU's physical id */
			if (e.len < 8)
				break;
			n = (e.d[0] & 0x0F) << 8 | e.d[1];
			frames++;
			if (n < 8 || n > TP_MAX)
				break;
			TP[k].on = 1;
			TP[k].exp = (uint16_t)n;
			TP[k].got = 6;
			TP[k].seq = 1;
			TP[k].last = now;
			memcpy(TP[k].b, e.d + 2, 6);
			g_fc_expect |= 1u << k;
			r = tx_frame(0x7E0 + (uint32_t)k, fc);
			g_fc_expect &= ~(1u << k);
			if (r == -1)
				return -1;
			if (r)
				TP[k].on = 0;
			break;
		case 2: /* consecutive frame */
			if (!TP[k].on)
				break;
			if ((e.d[0] & 0x0F) != TP[k].seq) {
				TP[k].on = 0;
				break;
			}
			frames++;
			c = TP[k].exp - TP[k].got;
			if (c > 7)
				c = 7;
			if (c > e.len - 1)
				c = e.len - 1;
			memcpy(TP[k].b + TP[k].got, e.d + 1, c);
			TP[k].got += c;
			TP[k].seq = (TP[k].seq + 1) & 0x0F;
			TP[k].last = now;
			if (TP[k].got >= TP[k].exp) {
				TP[k].on = 0;
				s = got_payload(k, TP[k].b, TP[k].exp);
			}
			break;
		}
		if (s == 1) {
			settled |= 1u << k;
			pend_mask &= ~(1u << k);
		} else if (s == 2) {
			if (++pending > MAX_PENDING) {
				R[k].neg = 1;
				R[k].nrc = 0x78;
				settled |= 1u << k;
				pend_mask &= ~(1u << k);
			} else {
				pend_mask |= 1u << k;
				pend_until = now + 2000;
			}
		}
	}
	for (k = 0; k < NECU; k++) {
		pos += R[k].have;
		neg += R[k].neg;
	}
	if (bel) {
		g_txerr += (unsigned long)bel;
		g_consec_txerr++;
	} else
		g_consec_txerr = 0;
	if (!pos && !neg && !frames) {
		g_noreply++;
		g_consec_noreply++;
	} else
		g_consec_noreply = 0;
	return pos;
}

static uint32_t SUP[NECU][4];   /* mode 01 PID bitmaps 00/20/40/60 per ECU */
static unsigned g_ecus;         /* bit k: 0x7E8+k answered 01 00 */

static uint32_t be32(const uint8_t *p)
{
	return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

static int pid_sup(int k, int pid)
{
	if (pid < 1 || pid > 0x80)
		return 0;
	return SUP[k][(pid - 1) / 32] >> (31 - (pid - 1) % 32) & 1;
}

static unsigned pid_mask(int pid)
{
	unsigned m = 0;
	int k;

	for (k = 0; k < NECU; k++)
		if ((g_ecus >> k & 1) && pid_sup(k, pid))
			m |= 1u << k;
	return m;
}

/* 01 00 (+ 20/40/60 as advertised): 1 = at least one ECU, 0 = silence, <0 = trouble */
static int discover(void)
{
	unsigned m;
	int r, b, k;

	memset(SUP, 0, sizeof SUP);
	g_ecus = 0;
	r = obd_request(0x7DF, 0x01, 0x00, 0);
	if (r <= 0)
		return r;
	for (k = 0; k < NECU; k++)
		if (R[k].have && R[k].len >= 6) {
			SUP[k][0] = be32(R[k].d + 2);
			g_ecus |= 1u << k;
		}
	for (b = 1; b < 4 && g_ecus; b++) {
		m = pid_mask(b * 32);
		if (!m)
			break;
		r = obd_request(0x7DF, 0x01, b * 32, m);
		if (r < 0)
			return r;
		for (k = 0; k < NECU; k++)
			if ((m >> k & 1) && R[k].have && R[k].len >= 6)
				SUP[k][b] = be32(R[k].d + 2);
	}
	return g_ecus ? 1 : 0;
}

static int g_mil = -1, g_dtc_count = -1, g_have_stored, g_have_pending;
static char g_stored[256], g_pend[256], g_vin[18];

static void dtc_add(char *list, size_t ln, uint8_t a, uint8_t b)
{
	static const char L[4] = { 'P', 'C', 'B', 'U' };
	char c[8];

	if (!a && !b)
		return;
	snprintf(c, sizeof c, "%c%u%X%X%X", L[a >> 6], (unsigned)(a >> 4 & 3), (unsigned)(a & 15),
		 (unsigned)(b >> 4), (unsigned)(b & 15));
	if (strstr(list, c) || strlen(list) + 7 > ln)
		return;
	if (*list)
		strcat(list, " ");
	strcat(list, c);
}

/* mode 03 or 07 from every ECU; the list is replaced only when someone answered */
static int read_dtcs(int mode, char *list, size_t ln, int *have)
{
	char t[256] = "";
	int r, k, i, cnt;

	r = obd_request(0x7DF, mode, -1, g_ecus);
	if (r <= 0)
		return r;
	for (k = 0; k < NECU; k++) {
		if (!R[k].have || R[k].len < 2)
			continue;
		cnt = R[k].d[1];
		for (i = 0; i < cnt && 3 + 2 * i < R[k].len; i++)
			dtc_add(t, sizeof t, R[k].d[2 + 2 * i], R[k].d[3 + 2 * i]);
	}
	snprintf(list, ln, "%s", t);
	*have = 1;
	return r;
}

static int read_mil(void)
{
	unsigned m = pid_mask(0x01);
	int r, k, mil = 0, cnt = 0;

	if (!m)
		return 0;
	r = obd_request(0x7DF, 0x01, 0x01, m);
	if (r <= 0)
		return r;
	for (k = 0; k < NECU; k++)
		if (R[k].have && R[k].len >= 3) {
			if (R[k].d[2] & 0x80)
				mil = 1;
			cnt += R[k].d[2] & 0x7F;
		}
	g_mil = mil;
	g_dtc_count = cnt;
	return r;
}

static int read_vin(void)
{
	int r, k, i, n;
	uint8_t c;

	r = obd_request(0x7DF, 0x09, 0x02, g_ecus);
	if (r <= 0)
		return r;
	for (k = 0; k < NECU; k++) {
		if (!R[k].have || R[k].len < 4)
			continue;
		n = 0;
		for (i = R[k].len >= 20 ? 3 : 2; i < R[k].len && n < 17; i++) {
			c = R[k].d[i];
			if ((c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z'))
				g_vin[n++] = (char)c;
		}
		g_vin[n] = 0;
		if (n)
			break;
	}
	return r;
}

enum { K_A40, K_A, K_RPM, K_MAF, K_PCT, K_MV };
static const struct {
	uint8_t pid, nb, kind;
	const char *key;
} LIVE[] = {
	{ 0x05, 1, K_A40, "obd_coolant_c" },
	{ 0x0C, 2, K_RPM, "obd_rpm" },
	{ 0x0D, 1, K_A, "obd_speed_kmh" },
	{ 0x0F, 1, K_A40, "obd_intake_c" },
	{ 0x10, 2, K_MAF, "obd_maf_gs" },
	{ 0x2F, 1, K_PCT, "obd_fuel_pct" },
	{ 0x42, 2, K_MV, "obd_voltage_v" },
	{ 0x46, 1, K_A40, "obd_ambient_c" },
	{ 0x5C, 1, K_A40, "obd_oil_c" },
};
#define NLIVE ((int)(sizeof LIVE / sizeof LIVE[0]))
enum { L_COOL, L_RPM, L_SPEED, L_INTAKE, L_MAF, L_FUEL, L_VOLT, L_AMB, L_OIL };
static double g_val[NLIVE];
static uint8_t g_valok[NLIVE];

/* one live PID from the first ECU that supports it, by physical request: 1 = value, 0 = none, <0 trouble */
static int read_live(int i)
{
	unsigned m = pid_mask(LIVE[i].pid);
	const uint8_t *p;
	int k, r;
	double v;

	if (!m)
		return 0;
	for (k = 0; !(m >> k & 1); k++)
		;
	r = obd_request(0x7E0 + (uint32_t)k, 0x01, LIVE[i].pid, 1u << k);
	if (r < 0)
		return r;
	if (!R[k].have || R[k].len < 2 + LIVE[i].nb)
		return 0;
	p = R[k].d + 2;
	switch (LIVE[i].kind) {
	case K_A40: v = p[0] - 40.0; break;
	case K_A: v = p[0]; break;
	case K_RPM: v = (p[0] * 256 + p[1]) / 4.0; break;
	case K_MAF: v = (p[0] * 256 + p[1]) / 100.0; break;
	case K_PCT: v = p[0] * 100.0 / 255.0; break;
	default: v = (p[0] * 256 + p[1]) / 1000.0; break;
	}
	g_val[i] = v;
	g_valok[i] = 1;
	return 1;
}

static const char *fmt_val(int i, double v)
{
	static char b[24];

	switch (LIVE[i].kind) {
	case K_MAF: case K_MV: snprintf(b, sizeof b, "%.2f", v); break;
	case K_PCT: snprintf(b, sizeof b, "%.1f", v); break;
	default: snprintf(b, sizeof b, "%.0f", v); break;
	}
	return b;
}

static void out_ecus(void)
{
	int k, first = 1;

	out("obd_ecus=");
	for (k = 0; k < NECU; k++)
		if (g_ecus >> k & 1) {
			out("%s%03X", first ? "" : ",", 0x7E8 + k);
			first = 0;
		}
	out("\n");
}

static void out_dtcs(void)
{
	if (g_mil >= 0)
		out("obd_mil=%d\nobd_dtc_count=%d\n", g_mil, g_dtc_count);
	if (g_vin[0])
		out("obd_vin=%s\n", g_vin);
	if (g_have_stored)
		out("obd_dtc_stored=\"%s\"\n", g_stored);
	if (g_have_pending)
		out("obd_dtc_pending=\"%s\"\n", g_pend);
}

static void out_counters(void)
{
	out("obd_requests=%lu\nobd_noreply=%lu\nobd_txerr=%lu\nobd_bad_lines=%lu\n", g_requests, g_noreply,
	    g_txerr, g_bad_lines);
}

/* stop asking: the bus refuses our frames or the car went silent */
static int trouble(void)
{
	return g_gone || g_stop || g_consec_txerr >= 3 || g_consec_noreply >= 3;
}

static int do_query(void)
{
	int r = 0, i, try, pid, k, first = 1;

	for (try = 0; try < 2; try++) {
		r = discover();
		if (r != 0 || g_gone || g_stop)
			break;
	}
	if (r < 0 || g_gone) {
		fprintf(stderr, "u2ac-obd: %s\n", g_gone ? "the adapter vanished" : "transmit refused");
		return 2;
	}
	if (!r) {
		g_on = 0;
		out_ecus();
		out_counters();
		fwrite(g_out, 1, g_on, stdout);
		if (g_txerr) {
			fprintf(stderr, "u2ac-obd: the adapter reports transmit errors (no ACK on the bus? wrong bitrate?)\n");
			return 2;
		}
		fprintf(stderr, "u2ac-obd: no reply from the car (ignition on? right bitrate?)\n");
		return 3;
	}
	if (!trouble())
		read_mil();
	if (!trouble())
		read_vin();
	if (!trouble())
		read_dtcs(0x03, g_stored, sizeof g_stored, &g_have_stored);
	if (!trouble())
		read_dtcs(0x07, g_pend, sizeof g_pend, &g_have_pending);
	for (i = 0; i < NLIVE && !trouble(); i++)
		read_live(i);
	g_on = 0;
	out_ecus();
	out("obd_supported=\"");
	for (pid = 1; pid <= 0x80; pid++)
		for (k = 0; k < NECU; k++)
			if ((g_ecus >> k & 1) && pid_sup(k, pid)) {
				out("%s%02X", first ? "" : " ", pid);
				first = 0;
				break;
			}
	out("\"\n");
	out_dtcs();
	for (i = 0; i < NLIVE; i++)
		if (g_valok[i])
			out("%s=%s\n", LIVE[i].key, fmt_val(i, g_val[i]));
	out_counters();
	fwrite(g_out, 1, g_on, stdout);
	if (g_gone) {
		fprintf(stderr, "u2ac-obd: the adapter vanished\n");
		return 2;
	}
	if (g_consec_txerr >= 3) {
		fprintf(stderr, "u2ac-obd: the adapter reports transmit errors\n");
		return 2;
	}
	return 0;
}

/* ------------------------------------------------------------------------------------- log */
enum { ST_INIT, ST_OK, ST_BACKOFF, ST_STOPPED };
static const char *const ST_NAME[] = { "init", "ok", "backoff", "stopped" };
static struct {
	uint64_t t0;
	unsigned long samples, cool_n;
	double fuel_start, fuel_end, cool_min, cool_max, cool_sum, rpm_max, spd_max, v_min, v_max;
	uint8_t have_fuel, have_v, have_rpm, have_spd;
} S;

static void stats_add(int i)
{
	double v = g_val[i];

	switch (i) {
	case L_FUEL:
		if (!S.have_fuel)
			S.fuel_start = v;
		S.fuel_end = v;
		S.have_fuel = 1;
		break;
	case L_COOL:
		if (!S.cool_n || v < S.cool_min)
			S.cool_min = v;
		if (!S.cool_n || v > S.cool_max)
			S.cool_max = v;
		S.cool_sum += v;
		S.cool_n++;
		break;
	case L_RPM:
		if (!S.have_rpm || v > S.rpm_max)
			S.rpm_max = v;
		S.have_rpm = 1;
		break;
	case L_SPEED:
		if (!S.have_spd || v > S.spd_max)
			S.spd_max = v;
		S.have_spd = 1;
		break;
	case L_VOLT:
		if (!S.have_v || v < S.v_min)
			S.v_min = v;
		if (!S.have_v || v > S.v_max)
			S.v_max = v;
		S.have_v = 1;
		break;
	}
}

static void summary(const char *path, const char *end, int st)
{
	static int warned;

	g_on = 0;
	out("obd_end=%s\nobd_state=%s\nobd_seconds=%llu\nobd_samples=%lu\n", end, ST_NAME[st],
	    (unsigned long long)((now_ms() - S.t0) / 1000), S.samples);
	out_ecus();
	out_dtcs();
	if (S.have_fuel)
		out("obd_fuel_start_pct=%.1f\nobd_fuel_end_pct=%.1f\n", S.fuel_start, S.fuel_end);
	if (S.cool_n)
		out("obd_coolant_min_c=%.0f\nobd_coolant_max_c=%.0f\nobd_coolant_avg_c=%.1f\n", S.cool_min,
		    S.cool_max, S.cool_sum / S.cool_n);
	if (S.have_rpm)
		out("obd_rpm_max=%.0f\n", S.rpm_max);
	if (S.have_spd)
		out("obd_speed_max_kmh=%.0f\n", S.spd_max);
	if (S.have_v)
		out("obd_voltage_min_v=%.2f\nobd_voltage_max_v=%.2f\n", S.v_min, S.v_max);
	out_counters();
	out("obd_complete=1\n");
	if (out_file(path) && !warned++)
		fprintf(stderr, "u2ac-obd: cannot write %s\n", path);
}

static void state_file(const char *path, int st)
{
	int i;

	g_on = 0;
	out("obd_state=%s\n", ST_NAME[st]);
	for (i = 0; i < NLIVE; i++)
		if (g_valok[i])
			out("%s=%s\n", LIVE[i].key, fmt_val(i, g_val[i]));
	out_dtcs();
	out("obd_complete=1\n");
	out_file(path);
}

static void idle_wait(uint64_t dl)
{
	struct ev e;
	int r;

	for (;;) {
		r = next_event(&e, dl);
		if (r <= 0)
			return;
		if (e.type == EV_BEL)
			g_late_bel++;
	}
}

static uint64_t min3(uint64_t a, uint64_t b, uint64_t c)
{
	uint64_t m = a < b ? a : b;

	return m < c ? m : c;
}

static int do_log(const char *outp, const char *statep, unsigned interval, unsigned summary_s, unsigned dtc_s)
{
	uint64_t now, next_cycle = 0, next_dtc = 0, next_sum, next_probe = 0;
	unsigned backoff = 5000, probes = 0;
	int st = ST_INIT, r, i, got;

	S.t0 = now_ms();
	next_sum = S.t0 + summary_s * 1000ull;
	while (!g_stop && !g_gone) {
		now = now_ms();
		if (now >= next_sum) {
			summary(outp, "running", st);
			next_sum = now + summary_s * 1000ull;
		}
		if (st == ST_STOPPED) {
			idle_wait(next_sum);
			continue;
		}
		if (st == ST_INIT || st == ST_BACKOFF) {
			if (now < next_probe) {
				idle_wait(next_probe < next_sum ? next_probe : next_sum);
				continue;
			}
			r = discover();
			if (g_gone || g_stop)
				break;
			if (r > 0) {
				st = ST_OK;
				backoff = 5000;
				probes = 0;
				g_consec_noreply = g_consec_txerr = 0;
				if (!g_vin[0])
					read_vin();
				next_cycle = next_dtc = now_ms();
				continue;
			}
			if (++probes >= MAX_PROBES) {
				st = ST_STOPPED;
				fprintf(stderr, "u2ac-obd: no answer after %u probes, polling stopped\n", probes);
			} else {
				st = ST_BACKOFF;
				next_probe = now_ms() + backoff;
				backoff = backoff * 2 > 60000 ? 60000 : backoff * 2;
			}
			continue;
		}
		if (now >= next_dtc) {
			if (!trouble())
				read_mil();
			if (!trouble())
				read_dtcs(0x03, g_stored, sizeof g_stored, &g_have_stored);
			if (!trouble())
				read_dtcs(0x07, g_pend, sizeof g_pend, &g_have_pending);
			next_dtc = now_ms() + dtc_s * 1000ull;
		}
		if (now >= next_cycle && !trouble()) {
			got = 0;
			for (i = 0; i < NLIVE && !trouble(); i++)
				if (read_live(i) > 0) {
					got++;
					stats_add(i);
				}
			if (got) {
				S.samples++;
				if (statep)
					state_file(statep, st);
			}
			next_cycle += interval;
			if (next_cycle < now_ms())
				next_cycle = now_ms() + interval;
		}
		if (g_gone || g_stop)
			break;
		if (g_consec_noreply >= 3 || g_consec_txerr >= 3) {
			st = ST_BACKOFF;
			g_consec_noreply = g_consec_txerr = 0;
			next_probe = now_ms() + backoff;
			backoff = backoff * 2 > 60000 ? 60000 : backoff * 2;
			continue;
		}
		idle_wait(min3(next_cycle, next_dtc, next_sum));
	}
	summary(outp, g_gone ? "device_gone" : g_stop ? "signal" : "stopped", st);
	return 0;
}

/* ------------------------------------------------------------------------------------- listen */
static struct {
	uint32_t key, n;
} IDS[1024];

static int do_listen(unsigned seconds, int bitrate)
{
	unsigned long frames = 0, bel = 0, overflow = 0;
	unsigned nids = 0, i, j, h, best;
	uint64_t t0 = now_ms(), end = t0 + seconds * 1000ull, el;
	uint32_t key;
	struct ev e;
	int r, first = 1;
	uint8_t used[1024] = { 0 };

	memset(IDS, 0, sizeof IDS);
	for (;;) {
		r = next_event(&e, end);
		if (r <= 0)
			break;
		if (e.type == EV_BEL) {
			bel++;
			continue;
		}
		if (e.type != EV_FRAME)
			continue;
		frames++;
		key = e.id | (e.ext ? 0x80000000u : 0);
		h = (key * 2654435761u) >> 22;
		for (i = 0; i < 1024; i++, h = (h + 1) & 1023) {
			if (IDS[h].n && IDS[h].key == key) {
				IDS[h].n++;
				break;
			}
			if (!IDS[h].n) {
				IDS[h].key = key;
				IDS[h].n = 1;
				nids++;
				break;
			}
		}
		if (i == 1024)
			overflow++;
	}
	el = now_ms() - t0;
	if (!el)
		el = 1;
	g_on = 0;
	out("listen_bitrate=%d\nlisten_seconds=%.1f\nlisten_frames=%lu\nlisten_fps=%.1f\nlisten_ids=%u\n",
	    bitrate, el / 1000.0, frames, frames * 1000.0 / el, nids);
	out("listen_top=\"");
	for (j = 0; j < 8; j++) {
		best = 1024;
		for (i = 0; i < 1024; i++)
			if (IDS[i].n && !used[i] && (best == 1024 || IDS[i].n > IDS[best].n))
				best = i;
		if (best == 1024)
			break;
		used[best] = 1;
		if (IDS[best].key & 0x80000000u)
			out("%s%08X:%u", first ? "" : " ", IDS[best].key & 0x1FFFFFFF, IDS[best].n);
		else
			out("%s%03X:%u", first ? "" : " ", IDS[best].key, IDS[best].n);
		first = 0;
	}
	out("\"\nlisten_errors=%lu\nlisten_bad_lines=%lu\nlisten_ids_overflow=%lu\n", bel, g_bad_lines, overflow);
	fwrite(g_out, 1, g_on, stdout);
	if (g_gone) {
		fprintf(stderr, "u2ac-obd: the adapter vanished\n");
		return 2;
	}
	return 0;
}

/* ------------------------------------------------------------------------------------- main */
static void usage(void)
{
	fputs("usage: u2ac-obd listen DEV SECONDS [--bitrate 500|125]\n"
	      "       u2ac-obd query DEV [--bitrate 500|125]\n"
	      "       u2ac-obd log DEV --out FILE [--interval-ms N] [--state FILE] [--bitrate 500|125]\n",
	      stderr);
}

static int num(const char *s, long lo, long hi, long *v)
{
	char *e;
	long x;

	if (!s || !*s)
		return -1;
	errno = 0;
	x = strtol(s, &e, 10);
	if (errno || *e || x < lo || x > hi)
		return -1;
	*v = x;
	return 0;
}

static void on_signal(int s)
{
	(void)s;
	g_stop = 1;
}

/* selftest-send [--listen] [--id HEX] [--expect 7E8..7EF] HEX...|fc */
static int selftest_send(int argc, char **argv)
{
	uint8_t d[8] = { 0 };
	uint32_t id = 0x7DF, v;
	char why[96];
	int i = 2, n = 0, kind;

	for (; i < argc; i++) {
		if (!strcmp(argv[i], "--listen"))
			g_listen = 1;
		else if (!strcmp(argv[i], "--id") && i + 1 < argc && !hexn(argv[i + 1], (int)strlen(argv[i + 1]), &v))
			id = v, i++;
		else if (!strcmp(argv[i], "--expect") && i + 1 < argc && !hexn(argv[i + 1], 3, &v) &&
			 v >= 0x7E8 && v <= 0x7EF)
			g_fc_expect |= 1u << (v - 0x7E8), i++;
		else
			break;
	}
	if (i < argc && !strcmp(argv[i], "fc")) {
		d[0] = 0x30;
		if (id == 0x7DF)
			id = 0x7E0;
	} else {
		for (; i < argc; i++) {
			if (n >= 7 || strlen(argv[i]) != 2 || hexn(argv[i], 2, &v)) {
				usage();
				return 1;
			}
			d[1 + n++] = (uint8_t)v;
		}
		if (!n) {
			usage();
			return 1;
		}
		d[0] = (uint8_t)n;
	}
	kind = tx_gate(id, d, why, sizeof why);
	if (kind < 0) {
		printf("refused: %s\n", why);
		return 4;
	}
	printf("allowed t%03X8%02X%02X%02X%02X%02X%02X%02X%02X\n", (unsigned)id, d[0], d[1], d[2], d[3], d[4],
	       d[5], d[6], d[7]);
	return 0;
}

int main(int argc, char **argv)
{
	const char *mode, *dev, *outp = NULL, *statep = NULL;
	long bitrate = 500, seconds = 0, interval = 2000, summary_s = 30, dtc_s = 60, v;
	struct sigaction sa;
	int i, rc;

	if (argc >= 2 && !strcmp(argv[1], "selftest-send"))
		return selftest_send(argc, argv);
	if (argc < 3) {
		usage();
		return 1;
	}
	mode = argv[1];
	dev = argv[2];
	i = 3;
	if (!strcmp(mode, "listen")) {
		if (argc < 4 || num(argv[3], 1, 3600, &seconds)) {
			usage();
			return 1;
		}
		i = 4;
		g_listen = 1;
	} else if (!strcmp(mode, "log")) {
		g_gap_ms = 100;
	} else if (strcmp(mode, "query")) {
		usage();
		return 1;
	}
	for (; i < argc; i += 2) {
		const char *a = argv[i], *b = i + 1 < argc ? argv[i + 1] : NULL;

		if (!strcmp(a, "--bitrate") && !num(b, 125, 500, &v) && (v == 125 || v == 500))
			bitrate = v;
		else if (!strcmp(a, "--out") && b && *mode == 'l' && mode[1] == 'o')
			outp = b;
		else if (!strcmp(a, "--state") && b && *mode == 'l' && mode[1] == 'o')
			statep = b;
		else if (!strcmp(a, "--interval-ms") && !num(b, 100, 600000, &v))
			interval = v;
		else if (!strcmp(a, "--summary-s") && !num(b, 1, 3600, &v))
			summary_s = v;
		else if (!strcmp(a, "--dtc-s") && !num(b, 1, 3600, &v))
			dtc_s = v;
		else if (!strcmp(a, "--gap-ms") && !num(b, MIN_GAP_MS, 10000, &v))
			g_gap_ms = (unsigned)v;
		else if (!strcmp(a, "--timeout-ms") && !num(b, 50, 2000, &v))
			g_timeout_ms = (unsigned)v;
		else {
			usage();
			return 1;
		}
	}
	if (!strcmp(mode, "log") && !outp) {
		usage();
		return 1;
	}
	memset(&sa, 0, sizeof sa);
	sa.sa_handler = on_signal; /* no SA_RESTART: poll returns EINTR */
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGINT, &sa, NULL);
	sigaction(SIGHUP, &sa, NULL);
	signal(SIGPIPE, SIG_IGN);
	if (adapter_open(dev)) {
		fprintf(stderr, "u2ac-obd: cannot open %s: %s\n", dev, strerror(errno));
		return 2;
	}
	if (adapter_start((int)bitrate)) {
		if (outp) {
			S.t0 = now_ms();
			summary(outp, g_gone ? "device_gone" : "adapter_error", ST_INIT);
		}
		adapter_stop();
		return 2;
	}
	if (g_listen)
		rc = do_listen((unsigned)seconds, (int)bitrate);
	else if (outp)
		rc = do_log(outp, statep, (unsigned)interval, (unsigned)summary_s, (unsigned)dtc_s);
	else
		rc = do_query();
	adapter_stop();
	return rc;
}
