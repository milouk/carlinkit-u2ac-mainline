// SPDX-License-Identifier: GPL-3.0-or-later
/*
 * obd-fakecar: the test double for u2ac-obd (test.sh). A pty that behaves like the WeAct USB2CANFD V2
 * SLCAN firmware (WeActStudio.USB2CANFDV2.SLCAN_Firmware 8faae2c0d8d6) with a fake car behind it:
 *  - adapter: OK = CR, error = BEL; 't' when queued: no reply, then CR "transmitted"; M and A only while
 *    the channel is closed; S0..SD; V answers the version string; the first byte after a command starts
 *    the next one even if it is a CR (the firmware's parser, usbd_cdc_if.c:516-530).
 *  - car: ECU 0x7E8 (engine) and 0x7E9 (transmission, a subset). Mode 01 bitmaps 00/20/40, live values,
 *    01 01 MIL on + 3 DTCs, 03 = P0420 U0100 B1234 (a multi-frame reply), 07 from 0x7E9 = C0035, 09 02 =
 *    a 17-character VIN (multi-frame, waits for the flow control on 0x7E0). PID 0x46 is NOT supported.
 *  - bus: while the channel is open, broadcasts 0x201 (10 ms), 0x420 (20 ms), 0x4B0 (50 ms) and the
 *    extended 0x18FEF100 (100 ms), so listen mode sees traffic.
 * Every command it receives is logged as "<ms since start> <command>" (--log), for the test to assert
 * on: what was transmitted, in what order, how far apart.
 *
 * obd-fakecar --pts FILE --log FILE [--mute] [--bel] [--pending N] [--garbage] [--vary] [--vanish-after MS]
 *   --mute         frames are "transmitted" (CR) but no ECU answers
 *   --bel          every 't' is answered with BEL (a transmit error, e.g. no ACK)
 *   --pending N    the engine answers 01 0C with N x "7F 01 78" (response pending), 100 ms apart, first
 *   --garbage      junk lines every 150 ms (z, Z, short and invalid frames, a 300-byte line, a version
 *                  string) and a 4-hex Lawicel timestamp after every frame
 *   --vary         live values change with every request (for the log mode summary)
 *   --vanish-after MS  close the pty after MS (the adapter is unplugged)
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static uint64_t T0;
static uint64_t now_ms(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return (uint64_t)t.tv_sec * 1000u + (uint64_t)t.tv_nsec / 1000000u - T0;
}

static int M = -1, SL = -1;
static FILE *LOG;
static int o_mute, o_bel, o_pending, o_garbage, o_vary;
static long o_vanish = -1;
static int is_open, is_silent, live_req;
static volatile sig_atomic_t g_term;

/* ------------------------------------------------------------------ scheduled output */
#define NQ 256
static struct {
	uint64_t due;
	int len;
	char s[320];
} Q[NQ];
static int nq;

static void at(uint64_t due, const char *s, int len)
{
	if (nq >= NQ || len > (int)sizeof Q[0].s)
		return;
	Q[nq].due = due;
	Q[nq].len = len;
	memcpy(Q[nq].s, s, len);
	nq++;
}

static void flush_due(void)
{
	uint64_t now = now_ms();
	int i, best;

	for (;;) {
		best = -1;
		for (i = 0; i < nq; i++)
			if (Q[i].due <= now && (best < 0 || Q[i].due < Q[best].due))
				best = i;
		if (best < 0)
			return;
		if (write(M, Q[best].s, Q[best].len) < 0) {
			/* nobody reading: drop */
		}
		memmove(&Q[best], &Q[best + 1], (size_t)(nq - best - 1) * sizeof Q[0]);
		nq--;
	}
}

static uint64_t next_due(void)
{
	uint64_t m = UINT64_MAX;
	int i;

	for (i = 0; i < nq; i++)
		if (Q[i].due < m)
			m = Q[i].due;
	return m;
}

static void frame(uint64_t due, uint32_t id, int ext, const uint8_t *d, int n)
{
	char b[64];
	int k, i;

	k = ext ? sprintf(b, "T%08X%d", (unsigned)id, n) : sprintf(b, "t%03X%d", (unsigned)id, n);
	for (i = 0; i < n; i++)
		k += sprintf(b + k, "%02X", d[i]);
	if (o_garbage)
		k += sprintf(b + k, "%04X", (unsigned)(due % 60000));
	b[k++] = '\r';
	at(due, b, k);
}

/* ------------------------------------------------------------------ the car */
static struct {
	int wait_fc;
	uint8_t b[64];
	int len, pos, seq;
} MF[2];

static void sf(int k, uint64_t due, const uint8_t *p, int n)
{
	uint8_t d[8];
	int i;

	d[0] = (uint8_t)n;
	for (i = 0; i < 7; i++)
		d[1 + i] = i < n ? p[i] : 0xAA; /* padding a real ECU might use */
	frame(due, 0x7E8 + k, 0, d, 8);
}

static void payload(int k, uint64_t due, const uint8_t *p, int n)
{
	uint8_t d[8];

	if (n <= 7) {
		sf(k, due, p, n);
		return;
	}
	d[0] = 0x10 | (uint8_t)(n >> 8);
	d[1] = (uint8_t)n;
	memcpy(d + 2, p, 6);
	frame(due, 0x7E8 + k, 0, d, 8);
	memcpy(MF[k].b, p, n);
	MF[k].len = n;
	MF[k].pos = 6;
	MF[k].seq = 1;
	MF[k].wait_fc = 1;
}

static void flow_control(int k)
{
	uint64_t now = now_ms();
	uint8_t d[8];
	int i, j;

	if (!MF[k].wait_fc)
		return;
	MF[k].wait_fc = 0;
	for (i = 0; MF[k].pos < MF[k].len; i++) {
		d[0] = 0x20 | (uint8_t)MF[k].seq;
		for (j = 0; j < 7; j++)
			d[1 + j] = MF[k].pos + j < MF[k].len ? MF[k].b[MF[k].pos + j] : 0xAA;
		frame(now + 2 + (uint64_t)i, 0x7E8 + k, 0, d, 8);
		MF[k].pos += 7;
		MF[k].seq = (MF[k].seq + 1) & 15;
	}
}

static uint32_t bm(int base, const int *pids, int n)
{
	uint32_t v = 0;
	int i, o;

	for (i = 0; i < n; i++) {
		o = pids[i] - base - 1;
		if (o >= 0 && o < 32)
			v |= 1u << (31 - o);
	}
	return v;
}

static int coolant(void) { return o_vary ? 80 + (live_req / 3) % 15 : 88; }
static int rpm(void) { return o_vary ? 800 + (live_req * 53) % 2400 : 812; }
static int speed(void) { return o_vary ? (live_req * 7) % 120 : 0; }
static int fuel_a(void) { return o_vary ? (170 - live_req / 10 > 10 ? 170 - live_req / 10 : 10) : 161; }
static int volt_mv(void) { return o_vary ? 13800 + (live_req * 17) % 600 : 14120; }

static int answer(int k, int mode, int pid, uint8_t *p)
{
	static const int e0[] = { 0x01, 0x05, 0x0C, 0x0D, 0x0F, 0x10, 0x20 }, e1[] = { 0x2F, 0x40 },
			 e2[] = { 0x42, 0x5C }, t0[] = { 0x01, 0x0D };
	static const uint8_t dtc_e[] = { 0x43, 0x03, 0x04, 0x20, 0xC1, 0x00, 0x92, 0x34 },
			     pend_t[] = { 0x47, 0x01, 0x40, 0x35 };
	uint32_t v;
	unsigned x;

	if (mode == 0x01) {
		p[0] = 0x41;
		p[1] = (uint8_t)pid;
		if (k == 0) {
			switch (pid) {
			case 0x00: v = bm(0x00, e0, 7); goto bitmap;
			case 0x20: v = bm(0x20, e1, 2); goto bitmap;
			case 0x40: v = bm(0x40, e2, 2); goto bitmap;
			case 0x01: p[2] = 0x83; p[3] = 0x07; p[4] = 0xE5; p[5] = 0x00; return 6;
			case 0x05: live_req++; p[2] = (uint8_t)(coolant() + 40); return 3;
			case 0x0C: live_req++; x = (unsigned)rpm() * 4; p[2] = (uint8_t)(x >> 8); p[3] = (uint8_t)x; return 4;
			case 0x0D: live_req++; p[2] = (uint8_t)speed(); return 3;
			case 0x0F: p[2] = 25 + 40; return 3;
			case 0x10: x = 321; p[2] = (uint8_t)(x >> 8); p[3] = (uint8_t)x; return 4;
			case 0x2F: p[2] = (uint8_t)fuel_a(); return 3;
			case 0x42: x = (unsigned)volt_mv(); p[2] = (uint8_t)(x >> 8); p[3] = (uint8_t)x; return 4;
			case 0x5C: p[2] = 90 + 40; return 3;
			default: return 0; /* unsupported (0x46 included): silent, as on a functional request */
			}
		}
		switch (pid) {
		case 0x00: v = bm(0x00, t0, 2); goto bitmap;
		case 0x01: p[2] = p[3] = p[4] = p[5] = 0; return 6;
		case 0x0D: p[2] = (uint8_t)speed(); return 3;
		default: return 0;
		}
bitmap:
		p[2] = (uint8_t)(v >> 24);
		p[3] = (uint8_t)(v >> 16);
		p[4] = (uint8_t)(v >> 8);
		p[5] = (uint8_t)v;
		return 6;
	}
	if (mode == 0x03) {
		if (k == 0) {
			memcpy(p, dtc_e, sizeof dtc_e);
			return sizeof dtc_e;
		}
		p[0] = 0x43;
		p[1] = 0;
		return 2;
	}
	if (mode == 0x07) {
		if (k == 1) {
			memcpy(p, pend_t, sizeof pend_t);
			return sizeof pend_t;
		}
		p[0] = 0x47;
		p[1] = 0;
		return 2;
	}
	if (mode == 0x09 && pid == 0x02 && k == 0) {
		p[0] = 0x49;
		p[1] = 0x02;
		p[2] = 0x01;
		memcpy(p + 3, "1FAKEVIN123456789", 17);
		return 20;
	}
	return 0;
}

static void car(uint32_t id, const uint8_t *d, int n)
{
	static const uint8_t pend[3] = { 0x7F, 0x01, 0x78 };
	uint64_t now = now_ms(), due;
	uint8_t p[64];
	int k, len, mode, pid, pn, i;

	if (n < 1)
		return;
	if (d[0] == 0x30 && id >= 0x7E0 && id <= 0x7E1) {
		flow_control((int)id - 0x7E0);
		return;
	}
	if ((d[0] & 0xF0) || d[0] < 1 || n < 2)
		return;
	len = d[0];
	mode = d[1];
	pid = len >= 2 ? d[2] : -1;
	for (k = 0; k < 2; k++) {
		if (id != 0x7DF && id != 0x7E0 + (uint32_t)k)
			continue;
		pn = answer(k, mode, pid, p);
		if (pn <= 0)
			continue;
		due = now + 5 + 3 * (uint64_t)k;
		if (k == 0 && mode == 0x01 && pid == 0x0C && o_pending) {
			for (i = 0; i < o_pending; i++)
				sf(k, due + 100 * (uint64_t)i, pend, 3);
			due += 100 * (uint64_t)o_pending;
		}
		payload(k, due, p, pn);
	}
}

/* ------------------------------------------------------------------ the adapter */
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

static uint64_t nb[4];
static const uint64_t PERIOD[4] = { 10, 20, 50, 100 };

static void process(const char *b, int n)
{
	uint64_t now = now_ms();
	uint8_t v[160], d[8];
	char shown[200];
	uint32_t id;
	int i, h, dlc;

	for (i = 0; i < n && i < (int)sizeof shown - 1; i++)
		shown[i] = (b[i] >= 0x20 && b[i] < 0x7F) ? b[i] : '?';
	shown[i] = 0;
	fprintf(LOG, "%llu %s\n", (unsigned long long)now, shown);
	for (i = 1; i < n; i++) {
		h = hexv((unsigned char)b[i]);
		if (h < 0) {
			at(now, "\a", 1);
			return;
		}
		v[i] = (uint8_t)h;
	}
	switch (b[0]) {
	case 'O':
		if (n != 1)
			break;
		if (!is_open)
			for (i = 0; i < 4; i++)
				nb[i] = now + PERIOD[i];
		is_open = 1;
		at(now, "\r", 1);
		return;
	case 'C':
		if (n != 1)
			break;
		is_open = 0;
		at(now, "\r", 1);
		return;
	case 'S':
		if (n != 2 || v[1] > 0xD)
			break;
		at(now, "\r", 1);
		return;
	case 'M':
	case 'A':
		if (n != 2 || is_open || v[1] > 1)
			break;
		if (b[0] == 'M')
			is_silent = v[1];
		at(now, "\r", 1);
		return;
	case 'V':
		if (n != 1)
			break;
		at(now, "WeAct Studio V1.0.0.0\r", 22);
		return;
	case 't':
		if (!is_open || n < 5)
			break;
		id = (uint32_t)(v[1] << 8 | v[2] << 4 | v[3]);
		dlc = v[4];
		if (dlc > 8 || n != 5 + 2 * dlc)
			break;
		for (i = 0; i < dlc; i++)
			d[i] = (uint8_t)(v[5 + 2 * i] << 4 | v[6 + 2 * i]);
		if (is_silent || o_bel)
			break; /* bus monitoring mode cannot send; --bel: no ACK */
		at(now + 1, "\r", 1); /* the frame left */
		if (!o_mute)
			car(id, d, dlc);
		return;
	}
	at(now, "\a", 1);
}

static void feed(const uint8_t *s, int n)
{
	static char buf[160];
	static int idx, busy;
	int i;

	for (i = 0; i < n; i++) {
		if (!busy) { /* idle: this byte is a command byte, whatever it is */
			idx = 0;
			buf[idx++] = (char)s[i];
			busy = 1;
			continue;
		}
		if (s[i] == '\r') {
			process(buf, idx);
			busy = 0;
			continue;
		}
		if (idx >= 139) {
			busy = 0;
			continue;
		}
		buf[idx++] = (char)s[i];
	}
}

static void garbage(uint64_t now)
{
	static int g;
	static const char *const J[] = { "xyz\r", "z\r", "Z\r", "t12\r", "tZZZ8\r", NULL, "\n",
					 "WeAct Studio V1.0.0.0\r" };
	char b[310];

	if (J[g % 8]) {
		at(now, J[g % 8], (int)strlen(J[g % 8]));
	} else {
		memset(b, 'A', 300);
		b[300] = '\r';
		at(now, b, 301);
	}
	g++;
}

static void on_term(int s)
{
	(void)s;
	g_term = 1;
}

int main(int argc, char **argv)
{
	const char *pts_file = NULL, *log_file = NULL;
	struct termios t;
	struct pollfd p;
	uint64_t now, wake, next_g = 0, nd;
	uint8_t rb[256];
	char tmp[512], *sl;
	ssize_t k;
	int i, ms;
	FILE *f;

	{
		struct timespec ts;

		clock_gettime(CLOCK_MONOTONIC, &ts);
		T0 = (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
	}
	for (i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--pts") && i + 1 < argc)
			pts_file = argv[++i];
		else if (!strcmp(argv[i], "--log") && i + 1 < argc)
			log_file = argv[++i];
		else if (!strcmp(argv[i], "--mute"))
			o_mute = 1;
		else if (!strcmp(argv[i], "--bel"))
			o_bel = 1;
		else if (!strcmp(argv[i], "--pending") && i + 1 < argc)
			o_pending = atoi(argv[++i]);
		else if (!strcmp(argv[i], "--garbage"))
			o_garbage = 1;
		else if (!strcmp(argv[i], "--vary"))
			o_vary = 1;
		else if (!strcmp(argv[i], "--vanish-after") && i + 1 < argc)
			o_vanish = atol(argv[++i]);
		else {
			fprintf(stderr, "obd-fakecar: bad argument %s\n", argv[i]);
			return 1;
		}
	}
	if (!pts_file || !log_file) {
		fprintf(stderr, "usage: obd-fakecar --pts FILE --log FILE [options]\n");
		return 1;
	}
	LOG = fopen(log_file, "w");
	if (!LOG)
		return 1;
	setvbuf(LOG, NULL, _IOLBF, 0);
	M = posix_openpt(O_RDWR | O_NOCTTY);
	if (M < 0 || grantpt(M) || unlockpt(M) || !(sl = ptsname(M)))
		return 1;
	SL = open(sl, O_RDWR | O_NOCTTY); /* held open so the line settings stick */
	if (SL < 0 || tcgetattr(SL, &t))
		return 1;
	cfmakeraw(&t);
	tcsetattr(SL, TCSANOW, &t);
	fcntl(M, F_SETFL, fcntl(M, F_GETFL) | O_NONBLOCK);
	snprintf(tmp, sizeof tmp, "%s.tmp", pts_file);
	f = fopen(tmp, "w");
	if (!f)
		return 1;
	fprintf(f, "%s\n", sl);
	fclose(f);
	rename(tmp, pts_file);
	signal(SIGTERM, on_term);
	signal(SIGINT, on_term);
	signal(SIGPIPE, SIG_IGN);
	while (!g_term) {
		now = now_ms();
		if (o_vanish >= 0 && now >= (uint64_t)o_vanish) {
			fprintf(LOG, "%llu (vanished)\n", (unsigned long long)now);
			close(M);
			close(SL);
			return 0;
		}
		if (is_open) {
			for (i = 0; i < 4; i++)
				if (now >= nb[i]) {
					static const uint32_t ID[4] = { 0x201, 0x420, 0x4B0, 0x18FEF100 };
					uint8_t d[8] = { (uint8_t)now, (uint8_t)(now >> 8), 1, 2, 3, 4, 5, (uint8_t)i };

					frame(now, ID[i], i == 3, d, 8);
					nb[i] = now + PERIOD[i];
				}
			if (o_garbage && now >= next_g) {
				garbage(now);
				next_g = now + 150;
			}
		}
		flush_due();
		wake = now + 20;
		nd = next_due();
		if (nd < wake)
			wake = nd;
		if (is_open)
			for (i = 0; i < 4; i++)
				if (nb[i] < wake)
					wake = nb[i];
		now = now_ms();
		ms = wake > now ? (int)(wake - now) : 0;
		p.fd = M;
		p.events = POLLIN;
		p.revents = 0;
		if (poll(&p, 1, ms) > 0 && (p.revents & POLLIN)) {
			k = read(M, rb, sizeof rb);
			if (k > 0)
				feed(rb, (int)k);
		}
	}
	close(M);
	close(SL);
	return 0;
}
