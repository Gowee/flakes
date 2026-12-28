// SPDX-License-Identifier: GPL-2.0
// Tiny non-resident loader & ensure CLI for ftcp_tcx_bpf.o.
// Usage:
//   ftcp_tcx_ctl load   <obj.o> <ifname> <local_port> <max_mtu> <pin_dir> [--ppp] [--tcx-ingress] [--strict-ingress] [--track-ack]
//   ftcp_tcx_ctl unload <pin_dir>
//   ftcp_tcx_ctl add    <pin_dir> <peer_ip> <peer_port>
//   ftcp_tcx_ctl del    <pin_dir> <peer_ip> <peer_port>
//   ftcp_tcx_ctl status <pin_dir>
//   ftcp_tcx_ctl ensure <pin_dir> <ifname|-> <src_ip4|-> <src_ip6|-> <local_port> <tick> <keepalive_every> [state_file]
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <bpf/bpf.h>
#include <bpf/libbpf.h>
#include <errno.h>
#include <linux/if_link.h>
#include <net/if.h>
#include <netinet/in.h>
#include <netinet/ip.h>
#include <netinet/ip6.h>
#include <netinet/tcp.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "ftcp_tcx_common.h"

static uint16_t csum16(const void *buf, int len)
{
	const uint16_t *p = buf;
	uint32_t s = 0;
	while (len > 1) {
		s += *p++;
		len -= 2;
	}
	if (len)
		s += *(const uint8_t *)p;
	while (s >> 16)
		s = (s & 0xffff) + (s >> 16);
	return (uint16_t)~s;
}

static uint16_t tcp_csum4(uint32_t saddr, uint32_t daddr, const void *tcp, int tlen)
{
	uint32_t s = 0;
	s += (saddr & 0xffffu) + (saddr >> 16);
	s += (daddr & 0xffffu) + (daddr >> 16);
	s += htons(IPPROTO_TCP);
	s += htons((uint16_t)tlen);
	const uint16_t *p = (const uint16_t *)tcp;
	int n = tlen;
	while (n > 1) {
		s += *p++;
		n -= 2;
	}
	if (n)
		s += *(const uint8_t *)p;
	while (s >> 16)
		s = (s & 0xffff) + (s >> 16);
	return (uint16_t)~s;
}

static uint16_t tcp_csum6(const struct in6_addr *saddr, const struct in6_addr *daddr,
			  const void *tcp, int tlen)
{
	uint32_t s = 0;
	const uint16_t *sa = (const uint16_t *)saddr;
	const uint16_t *da = (const uint16_t *)daddr;
	for (int i = 0; i < 8; i++)
		s += sa[i] + da[i];
	s += htons(IPPROTO_TCP);
	s += htons((uint16_t)tlen);
	const uint16_t *p = (const uint16_t *)tcp;
	int n = tlen;
	while (n > 1) {
		s += *p++;
		n -= 2;
	}
	if (n)
		s += *(const uint8_t *)p;
	while (s >> 16)
		s = (s & 0xffff) + (s >> 16);
	return (uint16_t)~s;
}

static void fill_syn_opts(uint8_t opts[20])
{
	struct timespec ts = {0};
	clock_gettime(CLOCK_MONOTONIC, &ts);
	uint32_t tsval_h = (uint32_t)((uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u);
	uint32_t tsval = htonl(tsval_h);
	opts[0] = 2; opts[1] = 4; opts[2] = 0x05; opts[3] = 0x74; /* MSS 1396 */
	opts[4] = 4; opts[5] = 2;                                 /* SACK permitted */
	opts[6] = 8; opts[7] = 10;                                /* Timestamps */
	memcpy(opts + 8, &tsval, 4);
	memset(opts + 12, 0, 4);
	opts[16] = 1; opts[17] = 3; opts[18] = 3; opts[19] = 10;  /* NOP, WScale 10 (64 MiB win) */
}

static int parse_u16_range(const char *s, uint16_t min_v, uint16_t max_v, uint16_t *out)
{
	char *end = NULL;
	errno = 0;
	long v = strtol(s, &end, 10);
	if (errno || !end || *end != '\0' || v < min_v || v > max_v)
		return -1;
	*out = (uint16_t)v;
	return 0;
}

static int bind_raw_if(int fd, const char *ifname)
{
	if (!ifname || !strcmp(ifname, "-"))
		return 0;
	if (setsockopt(fd, SOL_SOCKET, SO_BINDTODEVICE, ifname, (socklen_t)(strlen(ifname) + 1)) < 0) {
		perror("SO_BINDTODEVICE");
		return -1;
	}
	return 0;
}

static int send_raw_tcp4(const char *ifname, const char *src_ip, const uint8_t dst_addr[4],
			 uint16_t sport, uint16_t dport_n,
			 uint8_t flags, uint32_t seq, uint32_t ack)
{
	uint32_t dst_ip_n = 0;
	memcpy(&dst_ip_n, dst_addr, 4);
	int fd = socket(AF_INET, SOCK_RAW, IPPROTO_RAW);
	if (fd < 0) {
		perror("socket raw v4");
		return -1;
	}
	if (bind_raw_if(fd, ifname) < 0) {
		close(fd);
		return -1;
	}
	int one = 1;
	if (setsockopt(fd, IPPROTO_IP, IP_HDRINCL, &one, sizeof(one)) < 0) {
		perror("IP_HDRINCL");
		close(fd);
		return -1;
	}

	int use_opts = (flags == 0x02);
	int thlen = use_opts ? 40 : 20;
	int tot = 20 + thlen;
	_Alignas(4) uint8_t pkt[60] = {0};
	struct iphdr *ip = (struct iphdr *)pkt;
	struct tcphdr *tcp = (struct tcphdr *)(pkt + 20);

	ip->ihl = 5;
	ip->version = 4;
	ip->tot_len = htons((uint16_t)tot);
	ip->frag_off = htons(0x4000); /* DF=1 */
	ip->ttl = 64;
	ip->protocol = IPPROTO_TCP;
	if (inet_pton(AF_INET, src_ip, &ip->saddr) != 1) {
		fprintf(stderr, "invalid src_ip4: %s\n", src_ip);
		close(fd);
		return -1;
	}
	ip->daddr = dst_ip_n;
	ip->check = csum16(ip, 20);

	tcp->source = htons(sport);
	tcp->dest = dport_n;
	tcp->seq = htonl(seq);
	tcp->ack_seq = htonl(ack);
	pkt[20 + 12] = use_opts ? 0xa0 : 0x50;
	pkt[20 + 13] = flags;
	tcp->window = htons(65535);
	if (use_opts)
		fill_syn_opts(pkt + 40);
	tcp->check = tcp_csum4(ip->saddr, ip->daddr, tcp, thlen);

	struct sockaddr_in to = {
		.sin_family = AF_INET,
		.sin_addr.s_addr = dst_ip_n,
		.sin_port = dport_n,
	};
	ssize_t r = sendto(fd, pkt, (size_t)tot, 0, (struct sockaddr *)&to, sizeof(to));
	if (r != tot)
		perror("sendto v4");
	close(fd);
	return r == tot ? 0 : -1;
}

static int send_raw_tcp6(const char *ifname, const char *src_ip, const uint8_t dst_addr[16],
			 uint16_t sport, uint16_t dport_n,
			 uint8_t flags, uint32_t seq, uint32_t ack)
{
	int fd = socket(AF_INET6, SOCK_RAW, IPPROTO_RAW);
	if (fd < 0) {
		perror("socket raw v6");
		return -1;
	}
	if (bind_raw_if(fd, ifname) < 0) {
		close(fd);
		return -1;
	}
	int one = 1;
	if (setsockopt(fd, IPPROTO_IPV6, IPV6_HDRINCL, &one, sizeof(one)) < 0) {
		perror("IPV6_HDRINCL");
		close(fd);
		return -1;
	}

	int use_opts = (flags == 0x02);
	int thlen = use_opts ? 40 : 20;
	int tot = 40 + thlen;
	_Alignas(4) uint8_t pkt[80] = {0};
	struct ip6_hdr *ip6 = (struct ip6_hdr *)pkt;
	struct tcphdr *tcp = (struct tcphdr *)(pkt + 40);

	ip6->ip6_flow = htonl(0x60000000u);
	ip6->ip6_plen = htons((uint16_t)thlen);
	ip6->ip6_nxt = IPPROTO_TCP;
	ip6->ip6_hlim = 64;
	if (inet_pton(AF_INET6, src_ip, &ip6->ip6_src) != 1) {
		fprintf(stderr, "invalid src_ip6: %s\n", src_ip);
		close(fd);
		return -1;
	}
	memcpy(&ip6->ip6_dst, dst_addr, 16);

	tcp->source = htons(sport);
	tcp->dest = dport_n;
	tcp->seq = htonl(seq);
	tcp->ack_seq = htonl(ack);
	pkt[40 + 12] = use_opts ? 0xa0 : 0x50;
	pkt[40 + 13] = flags;
	tcp->window = htons(65535);
	if (use_opts)
		fill_syn_opts(pkt + 60);
	tcp->check = tcp_csum6(&ip6->ip6_src, &ip6->ip6_dst, tcp, thlen);

	/* IPv6 raw sockets require sin6_port == 0. */
	struct sockaddr_in6 to = { .sin6_family = AF_INET6 };
	memcpy(&to.sin6_addr, dst_addr, 16);
	ssize_t r = sendto(fd, pkt, (size_t)tot, 0, (struct sockaddr *)&to, sizeof(to));
	if (r != tot)
		perror("sendto v6");
	close(fd);
	return r == tot ? 0 : -1;
}

static int parse_peer_key(const char *ip_str, const char *port_str, struct peer_key *k)
{
	memset(k, 0, sizeof(*k));
	char *end = NULL;
	errno = 0;
	long port = strtol(port_str, &end, 10);
	if (errno || !end || *end != '\0' || port <= 0 || port > 65535) {
		fprintf(stderr, "invalid port: %s\n", port_str);
		return -1;
	}
	k->port = htons((uint16_t)port);
	if (inet_pton(AF_INET, ip_str, k->addr) == 1) {
		k->family = FTCP_AF_INET;
		return 0;
	}
	if (inet_pton(AF_INET6, ip_str, k->addr) == 1) {
		k->family = FTCP_AF_INET6;
		return 0;
	}
	fprintf(stderr, "invalid peer IP: %s\n", ip_str);
	return -1;
}

static void fmt_peer_ip(const struct peer_key *k, char *buf, size_t len)
{
	int af = (k->family == FTCP_AF_INET6) ? AF_INET6 : AF_INET;
	if (!inet_ntop(af, k->addr, buf, (socklen_t)len))
		snprintf(buf, len, "?");
}

static int pin_link(int fd, const char *path)
{
	unlink(path);
	if (bpf_obj_pin(fd, path) < 0) {
		fprintf(stderr, "pin %s failed: %s\n", path, strerror(errno));
		return -1;
	}
	return 0;
}

static int unpin_all(const char *pin_dir)
{
	static const char *const names[] = {
		"link_tcx_egress", "link_xdp_ingress", "link_tcx_ingress",
		"ftcp_cfg", "ftcp_peers", "ftcp_stats"
	};
	char path[256];
	for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
		snprintf(path, sizeof(path), "%s/%s", pin_dir, names[i]);
		unlink(path);
	}
	if (rmdir(pin_dir) < 0 && errno != ENOENT) {
		fprintf(stderr, "rmdir %s failed: %s\n", pin_dir, strerror(errno));
		return -1;
	}
	return 0;
}

static int cmd_load(const char *obj_path, const char *ifname, uint16_t port,
		    uint16_t mtu, const char *pin_dir, int is_ppp,
		    int use_tcx_ingress, int strict_ingress, int track_ack)
{
	unsigned int ifindex = if_nametoindex(ifname);
	if (!ifindex) {
		fprintf(stderr, "bad ifname %s\n", ifname);
		return 1;
	}
	if (mtu > FTCP_MAX_OUTER_MTU)
		mtu = FTCP_MAX_OUTER_MTU;
	if (is_ppp)
		use_tcx_ingress = 1;
	if (mkdir(pin_dir, 0700) < 0 && errno != EEXIST) {
		perror("mkdir");
		return 1;
	}

	struct bpf_object_open_opts opts = { .sz = sizeof(opts), .pin_root_path = pin_dir };
	struct bpf_object *obj = bpf_object__open_file(obj_path, &opts);
	if (!obj) {
		fprintf(stderr, "open_file %s failed: %s\n", obj_path, strerror(errno));
		return 1;
	}
	struct bpf_program *p_tcx_eg = bpf_object__find_program_by_name(obj, "ftcp_tcx_egress");
	struct bpf_program *p_tcx_in = bpf_object__find_program_by_name(obj, "ftcp_tcx_ingress");
	struct bpf_program *p_xdp_in = bpf_object__find_program_by_name(obj, "ftcp_xdp_ingress");
	int fd = -1;
	if (!p_tcx_eg || !p_tcx_in || (!use_tcx_ingress && !p_xdp_in)) {
		fprintf(stderr, "missing programs in %s\n", obj_path);
		goto fail;
	}
	if (use_tcx_ingress && p_xdp_in)
		bpf_program__set_autoload(p_xdp_in, false);

	if (bpf_object__load(obj) < 0) {
		fprintf(stderr, "load failed: %s\n", strerror(errno));
		goto fail;
	}

	struct bpf_map *cfg_m = bpf_object__find_map_by_name(obj, "ftcp_cfg");
	if (!cfg_m) {
		fprintf(stderr, "no ftcp_cfg map\n");
		goto fail;
	}
	uint32_t k0 = 0;
	struct ftcp_cfg_val cfg = {
		.local_port = port,
		.max_outer_mtu = mtu,
		.is_ppp = (uint8_t)(is_ppp ? 1 : 0),
		.strict_ingress = (uint8_t)(strict_ingress ? 1 : 0),
		.track_ack = (uint8_t)(track_ack ? 1 : 0),
	};
	if (bpf_map_update_elem(bpf_map__fd(cfg_m), &k0, &cfg, BPF_ANY) < 0) {
		perror("update ftcp_cfg");
		goto fail;
	}

	char path[256];
	fd = bpf_link_create(bpf_program__fd(p_tcx_eg), (int)ifindex, BPF_TCX_EGRESS, NULL);
	if (fd < 0) {
		fprintf(stderr, "TCX egress attach failed: %s\n", strerror(errno));
		goto fail;
	}
	snprintf(path, sizeof(path), "%s/link_tcx_egress", pin_dir);
	if (pin_link(fd, path) < 0)
		goto fail;
	close(fd);
	fd = -1;

	const char *mode = NULL;
	if (!use_tcx_ingress) {
		/* Prefer native XDP-DRV; fall back directly to TCX-L2 rather than XDP-SKB. */
		LIBBPF_OPTS(bpf_link_create_opts, xdp_opts, .flags = XDP_FLAGS_DRV_MODE);
		fd = bpf_link_create(bpf_program__fd(p_xdp_in), (int)ifindex, BPF_XDP, &xdp_opts);
		if (fd >= 0) {
			mode = "XDP-DRV";
			snprintf(path, sizeof(path), "%s/link_xdp_ingress", pin_dir);
			if (pin_link(fd, path) < 0)
				goto fail;
			close(fd);
			fd = -1;
		} else if (errno == EOPNOTSUPP || errno == EINVAL) {
			fprintf(stderr, "XDP-DRV unavailable (%s), falling back to TCX-L2\n", strerror(errno));
			use_tcx_ingress = 1;
		} else {
			fprintf(stderr, "XDP-DRV attach failed: %s\n", strerror(errno));
			goto fail;
		}
	}
	if (use_tcx_ingress) {
		fd = bpf_link_create(bpf_program__fd(p_tcx_in), (int)ifindex, BPF_TCX_INGRESS, NULL);
		if (fd < 0) {
			fprintf(stderr, "TCX ingress attach failed: %s\n", strerror(errno));
			goto fail;
		}
		snprintf(path, sizeof(path), "%s/link_tcx_ingress", pin_dir);
		if (pin_link(fd, path) < 0)
			goto fail;
		close(fd);
		fd = -1;
		mode = is_ppp ? "TCX-L3" : "TCX-L2";
	}

	bpf_object__close(obj);
	printf("LOADED if=%s(%u) port=%u mtu=%u ppp=%d strict=%d track_ack=%d ingress=%s pin=%s\n",
	       ifname, ifindex, port, mtu, is_ppp, strict_ingress, track_ack, mode, pin_dir);
	return 0;

fail:
	if (fd >= 0)
		close(fd);
	bpf_object__close(obj);
	unpin_all(pin_dir);
	return 1;
}

static int cmd_unload(const char *pin_dir)
{
	if (unpin_all(pin_dir) < 0)
		return 1;
	printf("UNLOADED %s\n", pin_dir);
	return 0;
}

static int open_map(const char *pin_dir, const char *name)
{
	char path[256];
	snprintf(path, sizeof(path), "%s/%s", pin_dir, name);
	int fd = bpf_obj_get(path);
	if (fd < 0)
		fprintf(stderr, "bpf_obj_get %s failed: %s\n", path, strerror(errno));
	return fd;
}

int main(int argc, char **argv)
{
	if (argc < 3) {
		fprintf(stderr, "usage: %s load|unload|add|del|status|ensure ...\n", argv[0]);
		return 2;
	}
	if (!strcmp(argv[1], "load")) {
		if (argc < 7) {
			fprintf(stderr, "load obj if port mtu pin_dir [--ppp] [--tcx-ingress] [--strict-ingress] [--track-ack]\n");
			return 2;
		}
		uint16_t port = 0, mtu = 0;
		if (parse_u16_range(argv[4], 1, 65535, &port) < 0) {
			fprintf(stderr, "invalid port: %s\n", argv[4]);
			return 2;
		}
		if (parse_u16_range(argv[5], 576, 65535, &mtu) < 0) {
			fprintf(stderr, "invalid mtu: %s\n", argv[5]);
			return 2;
		}
		int is_ppp = 0, use_tcx_in = 0, strict_in = 0, track_ack = 0;
		for (int i = 7; i < argc; i++) {
			if (!strcmp(argv[i], "--ppp"))
				is_ppp = 1;
			else if (!strcmp(argv[i], "--tcx-ingress"))
				use_tcx_in = 1;
			else if (!strcmp(argv[i], "--strict-ingress"))
				strict_in = 1;
			else if (!strcmp(argv[i], "--track-ack"))
				track_ack = 1;
			else {
				fprintf(stderr, "unknown flag: %s\n", argv[i]);
				return 2;
			}
		}
		return cmd_load(argv[2], argv[3], port, mtu, argv[6], is_ppp, use_tcx_in, strict_in, track_ack);
	}
	if (!strcmp(argv[1], "unload"))
		return cmd_unload(argv[2]);

	if (!strcmp(argv[1], "add")) {
		if (argc < 5)
			return 2;
		int fd = open_map(argv[2], "ftcp_peers");
		if (fd < 0)
			return 1;
		struct peer_key k;
		if (parse_peer_key(argv[3], argv[4], &k) < 0) {
			close(fd);
			return 2;
		}
		struct peer_val v = {0};
		if (bpf_map_update_elem(fd, &k, &v, BPF_NOEXIST) < 0 && errno != EEXIST) {
			perror("map_update");
			close(fd);
			return 1;
		}
		close(fd);
		printf("ADDED %s %s\n", argv[3], argv[4]);
		return 0;
	}
	if (!strcmp(argv[1], "del")) {
		if (argc < 5)
			return 2;
		int fd = open_map(argv[2], "ftcp_peers");
		if (fd < 0)
			return 1;
		struct peer_key k;
		if (parse_peer_key(argv[3], argv[4], &k) < 0) {
			close(fd);
			return 2;
		}
		if (bpf_map_delete_elem(fd, &k) < 0 && errno != ENOENT) {
			perror("map_delete");
			close(fd);
			return 1;
		}
		close(fd);
		printf("DELETED %s %s\n", argv[3], argv[4]);
		return 0;
	}
	if (!strcmp(argv[1], "status")) {
		int pfd = open_map(argv[2], "ftcp_peers");
		int sfd = open_map(argv[2], "ftcp_stats");
		if (pfd < 0 || sfd < 0) {
			if (pfd >= 0) close(pfd);
			if (sfd >= 0) close(sfd);
			return 1;
		}
		int ncpus = libbpf_num_possible_cpus();
		if (ncpus > 0) {
			struct global_stats *vals = calloc((size_t)ncpus, sizeof(*vals));
			uint32_t k0 = 0;
			uint64_t rx_rw = 0, csum_err = 0, csum_incr = 0, csum_full = 0;
			uint64_t gso = 0, mtu = 0, frag = 0;
			if (vals && bpf_map_lookup_elem(sfd, &k0, vals) == 0) {
				for (int i = 0; i < ncpus; i++) {
					rx_rw += vals[i].rx_data_rewritten;
					csum_err += vals[i].tx_csum_err;
					csum_incr += vals[i].tx_csum_incr;
					csum_full += vals[i].tx_csum_full;
					gso += vals[i].tx_gso_skip;
					mtu += vals[i].tx_mtu_skip;
					frag += vals[i].tx_frag_skip;
				}
			}
			free(vals);
			printf("GLOBAL rx_rw=%llu tx_csum_incr=%llu tx_csum_full=%llu tx_csum_err=%llu "
			       "tx_gso_skip=%llu tx_mtu_skip=%llu tx_frag_skip=%llu\n",
			       (unsigned long long)rx_rw, (unsigned long long)csum_incr,
			       (unsigned long long)csum_full, (unsigned long long)csum_err,
			       (unsigned long long)gso, (unsigned long long)mtu,
			       (unsigned long long)frag);
		}
		struct peer_key key = {0}, next = {0};
		int has_prev = 0;
		while (bpf_map_get_next_key(pfd, has_prev ? &key : NULL, &next) == 0) {
			struct peer_val v = {0};
			char ipbuf[INET6_ADDRSTRLEN] = "";
			fmt_peer_ip(&next, ipbuf, sizeof(ipbuf));
			if (bpf_map_lookup_elem(pfd, &next, &v) == 0) {
				printf("PEER %s[%s]:%u state=%s tx=%llu partial_skip=%llu "
				       "state_skip=%llu failopen=%llu ctrl_rx=%llu ctrl_tx=%llu "
				       "seq_ctr=%u peer_seq=0x%08x win_primed=%u\n",
				       next.family == FTCP_AF_INET6 ? "v6" : "v4",
				       ipbuf, ntohs(next.port),
				       v.state == FTCP_STATE_EST ? "EST" : "NONE",
				       (unsigned long long)v.tx_pkts,
				       (unsigned long long)v.tx_partial_skip,
				       (unsigned long long)v.tx_state_skip,
				       (unsigned long long)v.tx_failopen,
				       (unsigned long long)v.ctrl_rx,
				       (unsigned long long)v.ctrl_tx,
				       v.seq_ctr,
				       v.peer_seq,
				       v.win_primed);
			}
			key = next;
			has_prev = 1;
		}
		close(pfd);
		close(sfd);
		return 0;
	}
	if (!strcmp(argv[1], "ensure")) {
		if (argc < 8) {
			fprintf(stderr, "ensure pin_dir ifname|- src_ip4|- src_ip6|- local_port tick [keepalive_every] [state_file]\n");
			return 2;
		}
		const char *ifname = argv[3];
		const char *src_ip4 = argv[4];
		const char *src_ip6 = argv[5];
		uint16_t sport = 0;
		if (parse_u16_range(argv[6], 1, 65535, &sport) < 0) {
			fprintf(stderr, "invalid local_port: %s\n", argv[6]);
			return 2;
		}
		int tick = atoi(argv[7]);
		int keepalive_every = (argc >= 9) ? atoi(argv[8]) : 5;
		if (keepalive_every <= 0)
			keepalive_every = 5;
		const char *state_file = (argc >= 10 && strcmp(argv[9], "-") != 0) ? argv[9] : NULL;

		int pfd = open_map(argv[2], "ftcp_peers");
		if (pfd < 0)
			return 1;

		/* Read track_ack from ftcp_cfg so fake-EST self-heal only runs when peer_seq is tracked. */
		int track_ack = 0;
		int cfd = open_map(argv[2], "ftcp_cfg");
		if (cfd >= 0) {
			uint32_t k0 = 0;
			struct ftcp_cfg_val cfg = {0};
			if (bpf_map_lookup_elem(cfd, &k0, &cfg) == 0)
				track_ack = (cfg.track_ack != 0);
			close(cfd);
		}

		struct ensure_hist {
			struct peer_key key;
			uint64_t tx_pkts;
			uint32_t peer_seq;
			uint64_t ctrl_rx;
			int stale_ticks;
		};
		const int max_hist = 128;
		const int stale_limit = 6; /* 6 * 5s = 30s (> 25s peer keepalive) */
		struct ensure_hist prev_hist[128];
		struct ensure_hist next_hist[128];
		int n_prev = 0, n_next = 0;
		if (state_file && track_ack) {
			FILE *fp = fopen(state_file, "r");
			if (fp) {
				int fam = 0, stale = 0;
				unsigned int pport = 0, pseq = 0;
				unsigned long long txp = 0, crx = 0;
				char ipbuf[INET6_ADDRSTRLEN];
				while (n_prev < max_hist &&
				       fscanf(fp, "%d %63s %u %llu %x %llu %d",
					      &fam, ipbuf, &pport, &txp, &pseq, &crx, &stale) == 7) {
					struct ensure_hist *h = &prev_hist[n_prev];
					memset(h, 0, sizeof(*h));
					h->key.family = (uint8_t)fam;
					h->key.port = htons((uint16_t)pport);
					int af = (fam == FTCP_AF_INET6) ? AF_INET6 : AF_INET;
					if (inet_pton(af, ipbuf, h->key.addr) == 1) {
						h->tx_pkts = (uint64_t)txp;
						h->peer_seq = (uint32_t)pseq;
						h->ctrl_rx = (uint64_t)crx;
						h->stale_ticks = stale;
						n_prev++;
					}
				}
				fclose(fp);
			}
		}

		int rc = 0;
		struct peer_key key = {0}, next = {0};
		int has_prev = 0;
		while (bpf_map_get_next_key(pfd, has_prev ? &key : NULL, &next) == 0) {
			struct peer_val v = {0};
			if (bpf_map_lookup_elem(pfd, &next, &v) == 0) {
				char ipbuf[INET6_ADDRSTRLEN] = "";
				fmt_peer_ip(&next, ipbuf, sizeof(ipbuf));

				int new_stale = 0;
				if (state_file && track_ack && v.state == FTCP_STATE_EST) {
					for (int i = 0; i < n_prev; i++) {
						if (memcmp(&prev_hist[i].key, &next, sizeof(next)) == 0) {
							if (v.tx_pkts > prev_hist[i].tx_pkts &&
							    v.peer_seq == prev_hist[i].peer_seq &&
							    v.ctrl_rx == prev_hist[i].ctrl_rx)
								new_stale = prev_hist[i].stale_ticks + 1;
							break;
						}
					}
					if (new_stale >= stale_limit) {
						/* Re-lookup immediately to shrink race with egress atomics / ingress tracking. */
						struct peer_val fresh = {0};
						if (bpf_map_lookup_elem(pfd, &next, &fresh) == 0 &&
						    fresh.state == FTCP_STATE_EST &&
						    fresh.peer_seq == v.peer_seq &&
						    fresh.ctrl_rx == v.ctrl_rx) {
							fresh.state = FTCP_STATE_NONE;
							if (bpf_map_update_elem(pfd, &next, &fresh, BPF_EXIST) == 0) {
								v = fresh;
								new_stale = 0;
								printf("STALE_DOWNGRADE %s %s:%u tx=%llu peer_seq=0x%08x ctrl_rx=%llu\n",
								       next.family == FTCP_AF_INET6 ? "v6" : "v4",
								       ipbuf, ntohs(next.port),
								       (unsigned long long)v.tx_pkts,
								       v.peer_seq,
								       (unsigned long long)v.ctrl_rx);
							} else {
								perror("stale downgrade map_update");
							}
						} else {
							new_stale = 0;
						}
					}
				}
				if (state_file && track_ack && n_next < max_hist) {
					next_hist[n_next].key = next;
					next_hist[n_next].tx_pkts = v.tx_pkts;
					next_hist[n_next].peer_seq = v.peer_seq;
					next_hist[n_next].ctrl_rx = v.ctrl_rx;
					next_hist[n_next].stale_ticks = new_stale;
					n_next++;
				}

				int need_syn = (v.state != FTCP_STATE_EST);
				int need_ack = (!need_syn && (tick % keepalive_every == 0));
				if (need_syn || need_ack) {
					uint8_t fl = need_syn ? 0x02 : 0x10;
					uint32_t seq = need_syn ? (FTCP_BASE_SEQ + v.seq_ctr - 1u) : (FTCP_BASE_SEQ + v.seq_ctr);
					uint32_t ack = need_syn ? 0u : (v.peer_seq ? v.peer_seq : FTCP_BASE_ACK);
					const char *kind = need_syn ? "SYN" : "ACK";
					if (next.family == FTCP_AF_INET && strcmp(src_ip4, "-") != 0) {
						if (send_raw_tcp4(ifname, src_ip4, next.addr, sport, next.port, fl, seq, ack) == 0)
							printf("ENSURE %s v4 %s:%u\n", kind, ipbuf, ntohs(next.port));
						else
							rc = 1;
					} else if (next.family == FTCP_AF_INET6 && strcmp(src_ip6, "-") != 0) {
						if (send_raw_tcp6(ifname, src_ip6, next.addr, sport, next.port, fl, seq, ack) == 0)
							printf("ENSURE %s v6 [%s]:%u\n", kind, ipbuf, ntohs(next.port));
						else
							rc = 1;
					}
				}
			}
			key = next;
			has_prev = 1;
		}
		if (state_file && track_ack) {
			char tmp[512];
			if (snprintf(tmp, sizeof(tmp), "%s.tmp", state_file) < (int)sizeof(tmp)) {
				FILE *fp = fopen(tmp, "w");
				if (fp) {
					for (int i = 0; i < n_next; i++) {
						char ipbuf[INET6_ADDRSTRLEN] = "";
						fmt_peer_ip(&next_hist[i].key, ipbuf, sizeof(ipbuf));
						fprintf(fp, "%d %s %u %llu %x %llu %d\n",
							next_hist[i].key.family, ipbuf,
							ntohs(next_hist[i].key.port),
							(unsigned long long)next_hist[i].tx_pkts,
							next_hist[i].peer_seq,
							(unsigned long long)next_hist[i].ctrl_rx,
							next_hist[i].stale_ticks);
					}
					if (fclose(fp) == 0)
						rename(tmp, state_file);
					else
						unlink(tmp);
				}
			}
		}
		close(pfd);
		return rc;
	}
	return 2;
}
