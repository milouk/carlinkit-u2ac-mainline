// SPDX-License-Identifier: GPL-3.0-or-later
// u2ac-pan: the dongle as a Bluetooth PAN client (PANU) of a phone's Bluetooth tethering (NAP), without
// bluetoothd's Network1 (no D-Bus client on the dongle). Carlinkit U2AC, milouk 2026-12-10.
//   u2ac-pan up BDADDR [IFACE] [TIMEOUT_S]   L2CAP PSM 15 to the phone (encrypted, the bond's link key), the BNEP
//                                           setup PANU -> NAP, then the kernel's bnep module takes the link over
//                                           as IFACE (default bnep0). Prints the interface name. Exit 0 = up
//   u2ac-pan down BDADDR                     ends it (the phone's tethering notification goes away)
//   u2ac-pan list                            "BDADDR IFACE ROLE STATE" per link
// Exit codes: 0 ok, 1 usage, 2 no bnep module/socket, 3 L2CAP connect failed (tethering off, phone away),
// 4 setup refused or timed out, 5 the kernel refused the link.
// The protocol is the BNEP spec's connection setup, as BlueZ's profiles/network/bnep.c does it; the ioctl
// structures are the kernel's (net/bluetooth/bnep/bnep.h), which userspace headers here do not carry.
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define AF_BT 31
#define BTPROTO_L2CAP 0
#define BTPROTO_BNEP 4
#define SOL_L2CAP 6
#define L2CAP_OPTIONS 0x01
#define SOL_BLUETOOTH 274
#define BT_SECURITY 4
#define BT_SECURITY_MEDIUM 2

#define BNEP_PSM 0x0f
#define BNEP_MTU 1691
#define BNEP_CONTROL 0x01
#define BNEP_CMD_NOT_UNDERSTOOD 0x00
#define BNEP_SETUP_CONN_REQ 0x01
#define BNEP_SETUP_CONN_RSP 0x02
#define BNEP_SVC_PANU 0x1115
#define BNEP_SVC_NAP 0x1116

#define BNEPCONNADD _IOW('B', 200, int)
#define BNEPCONNDEL _IOW('B', 201, int)
#define BNEPGETCONNLIST _IOR('B', 210, int)

typedef struct { uint8_t b[6]; } __attribute__((packed)) bdaddr_t;
struct sockaddr_l2 {
    unsigned short l2_family;
    uint16_t l2_psm;
    bdaddr_t l2_bdaddr;
    uint16_t l2_cid;
    uint8_t l2_bdaddr_type;
};
struct l2cap_options {
    uint16_t omtu, imtu, flush_to;
    uint8_t mode, fcs, max_tx;
    uint16_t txwin_size;
};
struct bt_security { uint8_t level, key_size; };
struct bnep_connadd_req { int sock; uint32_t flags; uint16_t role; char device[16]; };
struct bnep_conndel_req { uint32_t flags; uint8_t dst[6]; };
struct bnep_conninfo { uint32_t flags; uint16_t role, state; uint8_t dst[6]; char device[16]; };
struct bnep_connlist_req { uint32_t cnum; struct bnep_conninfo *ci; };

static int usage(void) {
    fprintf(stderr, "usage: u2ac-pan up BDADDR [IFACE] [TIMEOUT_S] | down BDADDR | list\n");
    return 1;
}

// "AA:BB:CC:DD:EE:FF" -> mac[0..5] in written order; 0 = ok
static int parse_mac(const char *s, uint8_t mac[6]) {
    unsigned v[6];
    char end;
    if (strlen(s) != 17 || sscanf(s, "%2x:%2x:%2x:%2x:%2x:%2x%c", &v[0], &v[1], &v[2], &v[3], &v[4], &v[5], &end) != 6)
        return -1;
    for (int i = 0; i < 6; i++) mac[i] = (uint8_t)v[i];
    return 0;
}

static long ms_left(const struct timespec *end) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    long ms = (end->tv_sec - now.tv_sec) * 1000 + (end->tv_nsec - now.tv_nsec) / 1000000;
    return ms > 0 ? ms : 0;
}

static int ctl_socket(void) {
    int c = socket(AF_BT, SOCK_RAW, BTPROTO_BNEP);
    if (c < 0) fprintf(stderr, "u2ac-pan: no BNEP socket (%s): is the bnep module loaded?\n", strerror(errno));
    return c;
}

static int up(const char *addr, const char *ifname, int timeout_s) {
    uint8_t mac[6];
    if (parse_mac(addr, mac) || strlen(ifname) >= 16) return usage();
    struct timespec end;
    clock_gettime(CLOCK_MONOTONIC, &end);
    end.tv_sec += timeout_s;

    int ctl = ctl_socket();
    if (ctl < 0) return 2;
    int sk = socket(AF_BT, SOCK_SEQPACKET, BTPROTO_L2CAP);
    if (sk < 0) { fprintf(stderr, "u2ac-pan: L2CAP socket: %s\n", strerror(errno)); return 2; }
    // BNEP needs an L2CAP MTU of at least 1691 both ways; encryption with the bond's key (the phone asks for it)
    struct l2cap_options lo;
    socklen_t ol = sizeof(lo);
    if (getsockopt(sk, SOL_L2CAP, L2CAP_OPTIONS, &lo, &ol) == 0) {
        lo.imtu = lo.omtu = BNEP_MTU;
        setsockopt(sk, SOL_L2CAP, L2CAP_OPTIONS, &lo, sizeof(lo));
    }
    struct bt_security sec = { BT_SECURITY_MEDIUM, 0 };
    if (setsockopt(sk, SOL_BLUETOOTH, BT_SECURITY, &sec, sizeof(sec)) < 0)
        fprintf(stderr, "u2ac-pan: BT_SECURITY: %s (going on)\n", strerror(errno));
    struct sockaddr_l2 a;
    memset(&a, 0, sizeof(a));
    a.l2_family = AF_BT;
    if (bind(sk, (struct sockaddr *)&a, sizeof(a)) < 0) { fprintf(stderr, "u2ac-pan: bind: %s\n", strerror(errno)); return 2; }
    a.l2_psm = BNEP_PSM;   // little-endian on the wire = host order on ARM/x86
    for (int i = 0; i < 6; i++) a.l2_bdaddr.b[i] = mac[5 - i];   // bdaddr_t is the address reversed
    fcntl(sk, F_SETFL, fcntl(sk, F_GETFL) | O_NONBLOCK);
    if (connect(sk, (struct sockaddr *)&a, sizeof(a)) < 0 && errno != EINPROGRESS) {
        fprintf(stderr, "u2ac-pan: connect %s: %s\n", addr, strerror(errno));
        return 3;
    }
    struct pollfd p = { sk, POLLOUT, 0 };
    int err = 0;
    socklen_t el = sizeof(err);
    if (poll(&p, 1, (int)ms_left(&end)) != 1 || getsockopt(sk, SOL_SOCKET, SO_ERROR, &err, &el) < 0 || err) {
        fprintf(stderr, "u2ac-pan: connect %s: %s\n", addr, err ? strerror(err) : "timed out");
        return 3;
    }
    // the setup: PANU (us) -> NAP (the phone), 16-bit UUIDs; up to 3 tries within the time box
    uint8_t req[7] = { BNEP_CONTROL, BNEP_SETUP_CONN_REQ, 2, BNEP_SVC_NAP >> 8, BNEP_SVC_NAP & 0xff,
                       BNEP_SVC_PANU >> 8, BNEP_SVC_PANU & 0xff };
    int ok = 0;
    for (int tries = 0; tries < 3 && !ok && ms_left(&end) > 0; tries++) {
        if (send(sk, req, sizeof(req), 0) != (ssize_t)sizeof(req)) {
            fprintf(stderr, "u2ac-pan: send setup: %s\n", strerror(errno));
            return 4;
        }
        long per = ms_left(&end) / (3 - tries);
        struct timespec tend;
        clock_gettime(CLOCK_MONOTONIC, &tend);
        tend.tv_sec += per / 1000;
        tend.tv_nsec += (per % 1000) * 1000000;
        if (tend.tv_nsec >= 1000000000) { tend.tv_sec++; tend.tv_nsec -= 1000000000; }
        while (!ok) {
            struct pollfd q = { sk, POLLIN, 0 };
            if (poll(&q, 1, (int)ms_left(&tend)) != 1) break;   // no answer: send the request again
            uint8_t rsp[64];
            ssize_t n = recv(sk, rsp, sizeof(rsp), 0);
            if (n <= 0) { fprintf(stderr, "u2ac-pan: the phone closed the link during setup\n"); return 4; }
            // other control messages (filters, a not-understood) can come first: wait for the setup answer
            if (n >= 4 && rsp[0] == BNEP_CONTROL && rsp[1] == BNEP_SETUP_CONN_RSP) {
                unsigned code = (unsigned)rsp[2] << 8 | rsp[3];
                if (code) { fprintf(stderr, "u2ac-pan: the phone refused the setup (code 0x%04x)\n", code); return 4; }
                ok = 1;
            }
        }
    }
    if (!ok) { fprintf(stderr, "u2ac-pan: no setup answer from %s\n", addr); return 4; }
    fcntl(sk, F_SETFL, fcntl(sk, F_GETFL) & ~O_NONBLOCK);
    struct bnep_connadd_req ca;
    memset(&ca, 0, sizeof(ca));
    ca.sock = sk;
    ca.role = BNEP_SVC_PANU;
    strcpy(ca.device, ifname);
    if (ioctl(ctl, BNEPCONNADD, &ca) < 0) { fprintf(stderr, "u2ac-pan: BNEPCONNADD: %s\n", strerror(errno)); return 5; }
    printf("%s\n", ca.device);
    // the kernel holds its own reference to the L2CAP socket now
    close(sk);
    close(ctl);
    return 0;
}

static int down(const char *addr) {
    uint8_t mac[6];
    if (parse_mac(addr, mac)) return usage();
    int ctl = ctl_socket();
    if (ctl < 0) return 2;
    struct bnep_conndel_req d;
    memset(&d, 0, sizeof(d));
    memcpy(d.dst, mac, 6);
    if (ioctl(ctl, BNEPCONNDEL, &d) < 0) {
        if (errno == ENOENT) return 0;   // not up: nothing to end
        fprintf(stderr, "u2ac-pan: BNEPCONNDEL: %s\n", strerror(errno));
        return 5;
    }
    return 0;
}

static int list(void) {
    int ctl = ctl_socket();
    if (ctl < 0) return 2;
    struct bnep_conninfo ci[8];
    struct bnep_connlist_req cl = { 8, ci };
    if (ioctl(ctl, BNEPGETCONNLIST, &cl) < 0) { fprintf(stderr, "u2ac-pan: BNEPGETCONNLIST: %s\n", strerror(errno)); return 5; }
    for (uint32_t i = 0; i < cl.cnum && i < 8; i++)
        printf("%02X:%02X:%02X:%02X:%02X:%02X %s 0x%04x %u\n", ci[i].dst[0], ci[i].dst[1], ci[i].dst[2], ci[i].dst[3],
               ci[i].dst[4], ci[i].dst[5], ci[i].device, ci[i].role, ci[i].state);
    return 0;
}

int main(int argc, char **argv) {
    if (argc >= 3 && !strcmp(argv[1], "up")) {
        int t = argc >= 5 ? atoi(argv[4]) : 10;
        return up(argv[2], argc >= 4 ? argv[3] : "bnep0", t > 0 && t <= 120 ? t : 10);
    }
    if (argc == 3 && !strcmp(argv[1], "down")) return down(argv[2]);
    if (argc == 2 && !strcmp(argv[1], "list")) return list();
    return usage();
}
