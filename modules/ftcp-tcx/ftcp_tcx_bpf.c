// SPDX-License-Identifier: GPL-2.0
// Minimal zero-daemon FakeTCP data plane (BPF_TCX_EGRESS + XDP/TCX ingress).
// Principles:
//   - Dual-stack outer IPv4 + IPv6, Ethernet (L2) and PPP/L3 (is_ppp=1).
//   - Unified UDP port (IKE + keepalive + ESP); leave zero-payload UDP plain.
//   - Pure-BPF ip_summed Oracle distinguishes CHECKSUM_PARTIAL (charon/WG on
//     TX-offload NICs) from CHECKSUM_NONE (esp4, esp6, tx-offload-off hosts)
//     with zero kernel modules and zero BTF dependency.
//   - Three egress checksum paths:
//       1) CHECKSUM_NONE + non-zero udp->check (esp6, sw-csum UDP): O(1) incr.
//       2) CHECKSUM_NONE + zero udp->check (esp4): bpf_loop full checksum.
//       3) CHECKSUM_PARTIAL: restore orig_check and fail-open plain UDP
//          (or optionally normalize upstream with xt_CHECKSUM --checksum-fill).
//   - Unconditional data ACK rewrite on ingress: zero hash lookup on hot RX path.
//   - Static fixed-size BPF_MAP_TYPE_HASH (no LRU eviction) for egress/state.
//   - Per-peer atomic monotonic seq (stride payload_len+1) -> 0 GRO merges.
#include <linux/bpf.h>
#include <linux/if_ether.h>
#include <linux/in.h>
#include <linux/in6.h>
#include <linux/ip.h>
#include <linux/ipv6.h>
#include <linux/tcp.h>
#include <linux/udp.h>
#include <bpf/bpf_endian.h>
#include <bpf/bpf_helpers.h>

#include "ftcp_tcx_common.h"

#ifndef TCX_NEXT
#define TCX_NEXT (-1)
#endif
#ifndef TCX_PASS
#define TCX_PASS 0
#endif
#ifndef TCX_DROP
#define TCX_DROP 2
#endif

struct {
	__uint(type, BPF_MAP_TYPE_ARRAY);
	__uint(max_entries, 1);
	__uint(pinning, LIBBPF_PIN_BY_NAME);
	__type(key, __u32);
	__type(value, struct ftcp_cfg_val);
} ftcp_cfg SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, FTCP_MAX_PEERS);
	__uint(pinning, LIBBPF_PIN_BY_NAME);
	__type(key, struct peer_key);
	__type(value, struct peer_val);
} ftcp_peers SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_PERCPU_ARRAY);
	__uint(max_entries, 1);
	__uint(pinning, LIBBPF_PIN_BY_NAME);
	__type(key, __u32);
	__type(value, struct global_stats);
} ftcp_stats SEC(".maps");

struct csum_ctx {
	struct __sk_buff *skb;
	__u32 offset;
	__u32 len;
	__u32 sum;
	__s32 err;
};

static __always_inline struct ftcp_cfg_val *get_cfg(void)
{
	__u32 k = 0;
	return bpf_map_lookup_elem(&ftcp_cfg, &k);
}

static __always_inline struct global_stats *get_stats(void)
{
	__u32 k = 0;
	return bpf_map_lookup_elem(&ftcp_stats, &k);
}

static __always_inline __u16 fold_csum(__u32 sum)
{
	sum = (sum & 0xffff) + (sum >> 16);
	sum = (sum & 0xffff) + (sum >> 16);
	return (__u16)(~sum);
}

static __always_inline __u16 ipv4_csum(const struct iphdr *iph)
{
	const __u16 *p = (const __u16 *)iph;
	__u32 sum = 0;
#pragma unroll
	for (int i = 0; i < 10; i++)
		sum += p[i];
	return fold_csum(sum);
}

static __always_inline __u32 add_v6_addrs(const struct in6_addr *saddr,
					  const struct in6_addr *daddr)
{
	const __u16 *s = (const __u16 *)saddr;
	const __u16 *d = (const __u16 *)daddr;
	__u32 sum = 0;
#pragma unroll
	for (int i = 0; i < 8; i++)
		sum += s[i] + d[i];
	return sum;
}

static __always_inline __u16 tcp_hdr_csum_v4(__be32 saddr, __be32 daddr,
					     const struct tcphdr *tcph, const __u8 *opts)
{
	int tcp_len = opts ? 40 : 20;
	__u32 sum = 0;
	sum += (saddr & 0xffff) + (saddr >> 16);
	sum += (daddr & 0xffff) + (daddr >> 16);
	sum += bpf_htons(IPPROTO_TCP);
	sum += bpf_htons((__u16)tcp_len);
	const __u16 *p = (const __u16 *)tcph;
#pragma unroll
	for (int i = 0; i < 10; i++)
		sum += p[i];
	if (opts) {
		const __u16 *op = (const __u16 *)opts;
#pragma unroll
		for (int i = 0; i < 10; i++)
			sum += op[i];
	}
	return fold_csum(sum);
}

static __always_inline __u16 tcp_hdr_csum_v6(const struct in6_addr *saddr,
					     const struct in6_addr *daddr,
					     const struct tcphdr *tcph, const __u8 *opts)
{
	int tcp_len = opts ? 40 : 20;
	__u32 sum = add_v6_addrs(saddr, daddr);
	sum += bpf_htons(IPPROTO_TCP);
	sum += bpf_htons((__u16)tcp_len);
	const __u16 *p = (const __u16 *)tcph;
#pragma unroll
	for (int i = 0; i < 10; i++)
		sum += p[i];
	if (opts) {
		const __u16 *op = (const __u16 *)opts;
#pragma unroll
		for (int i = 0; i < 10; i++)
			sum += op[i];
	}
	return fold_csum(sum);
}

/* O(1) incremental UDP->TCP checksum for CHECKSUM_NONE packets with orig_check != 0.
 * Cancels addresses, ports, and entire payload:
 *   P_tcp - P_udp = (IPPROTO_TCP - IPPROTO_UDP) + (L_tcp - L_udp) = -11 + 12 = +1. */
static __always_inline __u16 udp_to_tcp_csum_incr(__be16 orig_udp_csum, __be16 old_udp_len,
						  __be32 tcp_seq, __be32 tcp_ack,
						  __be16 tcp_win)
{
	__u32 sum = (__u16)(~orig_udp_csum);
	sum += bpf_htons(1);
	sum += (tcp_seq & 0xffff) + (tcp_seq >> 16);
	sum += (tcp_ack & 0xffff) + (tcp_ack >> 16);
	sum += bpf_htons(0x5010); /* doff=5, flags=ACK */
	sum += tcp_win;
	sum += (__u16)(~old_udp_len);
	return fold_csum(sum);
}

/* O(1) incremental TCP->UDP checksum for ingress (non-zero for IPv6). */
static __always_inline __u16 tcp_to_udp_csum_incr(__be16 orig_tcp_csum, __be16 new_udp_len,
						  __be32 tcp_seq, __be32 tcp_ack,
						  __be16 tcp_win)
{
	__u32 sum = (__u16)(~orig_tcp_csum);
	sum += (__u16)(~bpf_htons(1));
	sum += (__u16)(~(tcp_seq & 0xffff)) + (__u16)(~(tcp_seq >> 16));
	sum += (__u16)(~(tcp_ack & 0xffff)) + (__u16)(~(tcp_ack >> 16));
	sum += (__u16)(~bpf_htons(0x5010));
	sum += (__u16)(~tcp_win);
	sum += new_udp_len;
	__u16 c = fold_csum(sum);
	return c == 0 ? 0xffff : c;
}

static long csum_chunk_cb(__u32 idx, void *data)
{
	struct csum_ctx *c = data;
	__u32 pos = idx * 64;
	if (pos >= c->len)
		return 1;
	__u32 rem = c->len - pos;
	__u8 buf[64] = {};

	if (rem >= 64) {
		if (bpf_skb_load_bytes(c->skb, c->offset + pos, buf, 64) < 0) {
			c->err = 1;
			return 1;
		}
		const __u16 *w = (const __u16 *)buf;
#pragma unroll
		for (int i = 0; i < 32; i++)
			c->sum += w[i];
		return 0;
	}
	/* Tail (< 64B): single load into zero-initialized buffer. */
	rem &= 63;
	if (rem == 0)
		return 1;
	asm volatile("" : "+r"(rem));
	if (rem == 0 || rem > 63)
		return 1;
	if (bpf_skb_load_bytes(c->skb, c->offset + pos, buf, rem) < 0) {
		c->err = 1;
		return 1;
	}
	const __u16 *w = (const __u16 *)buf;
#pragma unroll
	for (int i = 0; i < 32; i++)
		c->sum += w[i];
	return 1;
}

static __always_inline int compute_tcp_csum_skb(struct __sk_buff *skb, __u32 pseudo_sum,
						__u32 tcp_off, __u32 tcp_len, __u16 *out_csum)
{
	struct csum_ctx ctx = {
		.skb = skb,
		.offset = tcp_off,
		.len = tcp_len,
		.sum = pseudo_sum,
		.err = 0,
	};
	bpf_loop(24, csum_chunk_cb, &ctx, 0);
	if (ctx.err)
		return -1;
	*out_csum = fold_csum(ctx.sum);
	return 0;
}

static __always_inline void make_v4_key(struct peer_key *k, __be32 ip, __be16 port)
{
	__builtin_memset(k, 0, sizeof(*k));
	__builtin_memcpy(k->addr, &ip, 4);
	k->port = port;
	k->family = FTCP_AF_INET;
}

static __always_inline void make_v6_key(struct peer_key *k, const struct in6_addr *ip, __be16 port)
{
	__builtin_memset(k, 0, sizeof(*k));
	__builtin_memcpy(k->addr, ip, 16);
	k->port = port;
	k->family = FTCP_AF_INET6;
}

/* Extract peer's TCP TSval (if present in options) for echoing in TSecr. */
static __always_inline __be32 parse_tcp_tsval(const __u8 *opts, void *data_end, __u8 opt_len)
{
	if (opt_len > 40)
		opt_len = 40;
	__u32 i = 0;
	for (int iter = 0; iter < 16; iter++) {
		if (i >= opt_len || i > 39)
			break;
		const __u8 *p = opts + i;
		if ((void *)(p + 1) > data_end)
			break;
		__u8 kind = *p;
		if (kind == 0) /* EOL */
			break;
		if (kind == 1) { /* NOP */
			i++;
			continue;
		}
		if ((void *)(p + 2) > data_end)
			break;
		__u8 len = p[1];
		if (len < 2 || i + len > opt_len)
			break;
		if (kind == 8 && len == 10 && (void *)(p + 10) <= data_end) {
			__be32 tsval = 0;
			__builtin_memcpy(&tsval, p + 2, 4);
			return tsval;
		}
		i += len;
	}
	return 0;
}

static __always_inline void track_peer_seq(struct peer_val *val, __u32 end_seq, int reset)
{
	__u32 cur = val->peer_seq;
	if (reset || cur == 0 || (__s32)(end_seq - cur) > 0)
		val->peer_seq = end_seq ? end_seq : 0xffffffffu;
}

static __always_inline void build_syn_opts(__u8 opts[20], __be32 tsecr)
{
	__be32 tsval = bpf_htonl((__u32)(bpf_ktime_get_ns() >> 20)); /* ~1 ms tick */
	opts[0] = 2; opts[1] = 4; opts[2] = 0x05; opts[3] = 0x74; /* MSS 1396 */
	opts[4] = 4; opts[5] = 2;                                 /* SACK permitted */
	opts[6] = 8; opts[7] = 10;                                /* Timestamps */
	__builtin_memcpy(opts + 8, &tsval, 4);
	__builtin_memcpy(opts + 12, &tsecr, 4);
	opts[16] = 1; opts[17] = 3; opts[18] = 3; opts[19] = 10;  /* NOP, WScale 10 (64 MiB win) */
}

SEC("tc")
int ftcp_tcx_egress(struct __sk_buff *skb)
{
	struct ftcp_cfg_val *cfg = get_cfg();
	if (!cfg || !cfg->local_port)
		return TCX_NEXT;

	void *data = (void *)(long)skb->data;
	void *data_end = (void *)(long)skb->data_end;
	__u32 l2_len = 0;
	__be16 proto = 0;

	if (cfg->is_ppp) {
		proto = skb->protocol;
	} else {
		struct ethhdr *eth = data;
		if ((void *)(eth + 1) > data_end)
			return TCX_NEXT;
		l2_len = sizeof(struct ethhdr);
		proto = eth->h_proto;
	}

	__u8 family = 0;
	__u32 ip_hdr_len = 0;
	__u32 old_ip_tot = 0;
	__u16 frag = 0;
	__be32 saddr4 = 0, daddr4 = 0;
	struct in6_addr saddr6 = {}, daddr6 = {};
	struct udphdr *udp = NULL;

	if (proto == bpf_htons(ETH_P_IP)) {
		struct iphdr *ip = (void *)((__u8 *)data + l2_len);
		if ((void *)(ip + 1) > data_end)
			return TCX_NEXT;
		if (ip->ihl != 5 || ip->protocol != IPPROTO_UDP)
			return TCX_NEXT;
		family = FTCP_AF_INET;
		ip_hdr_len = sizeof(struct iphdr);
		old_ip_tot = bpf_ntohs(ip->tot_len);
		frag = ip->frag_off & bpf_htons(0x3fff);
		saddr4 = ip->saddr;
		daddr4 = ip->daddr;
		udp = (void *)(ip + 1);
	} else if (proto == bpf_htons(ETH_P_IPV6)) {
		struct ipv6hdr *ip6 = (void *)((__u8 *)data + l2_len);
		if ((void *)(ip6 + 1) > data_end)
			return TCX_NEXT;
		/* Fixed 40B IPv6 header only; extension/fragment headers fail open. */
		if (ip6->nexthdr != IPPROTO_UDP)
			return TCX_NEXT;
		family = FTCP_AF_INET6;
		ip_hdr_len = sizeof(struct ipv6hdr);
		old_ip_tot = sizeof(struct ipv6hdr) + bpf_ntohs(ip6->payload_len);
		saddr6 = ip6->saddr;
		daddr6 = ip6->daddr;
		udp = (void *)(ip6 + 1);
	} else {
		return TCX_NEXT;
	}

	if ((void *)(udp + 1) > data_end)
		return TCX_NEXT;
	if (udp->source != bpf_htons(cfg->local_port))
		return TCX_NEXT;

	struct peer_key key;
	if (family == FTCP_AF_INET)
		make_v4_key(&key, daddr4, udp->dest);
	else
		make_v6_key(&key, &daddr6, udp->dest);

	struct peer_val *val = bpf_map_lookup_elem(&ftcp_peers, &key);
	if (!val)
		return TCX_NEXT;

	if (frag) {
		struct global_stats *gs = get_stats();
		if (gs)
			gs->tx_frag_skip++;
		__sync_fetch_and_add(&val->tx_failopen, 1);
		return TCX_NEXT;
	}

	if (skb->gso_size) {
		struct global_stats *gs = get_stats();
		if (gs)
			gs->tx_gso_skip++;
		__sync_fetch_and_add(&val->tx_failopen, 1);
		return TCX_NEXT;
	}

	if (val->state != FTCP_STATE_EST) {
		__sync_fetch_and_add(&val->tx_state_skip, 1);
		__sync_fetch_and_add(&val->tx_failopen, 1);
		return TCX_NEXT;
	}

	__u32 max_mtu = cfg->max_outer_mtu ? cfg->max_outer_mtu : FTCP_MAX_OUTER_MTU;
	if (max_mtu > FTCP_MAX_OUTER_MTU)
		max_mtu = FTCP_MAX_OUTER_MTU;
	/* Leave zero-payload UDP plain so it isn't misread as an empty keepalive ACK. */
	__u32 min_tot = ip_hdr_len + sizeof(struct udphdr) + 1u;
	if (old_ip_tot < min_tot || old_ip_tot + FTCP_HDR_DIFF > max_mtu) {
		struct global_stats *gs = get_stats();
		if (gs)
			gs->tx_mtu_skip++;
		__sync_fetch_and_add(&val->tx_failopen, 1);
		return TCX_NEXT;
	}

	__be16 sport = udp->source;
	__be16 dport = udp->dest;
	__be16 old_udp_len = udp->len;
	__be16 orig_check = udp->check;
	if (bpf_ntohs(old_udp_len) != old_ip_tot - ip_hdr_len) {
		__sync_fetch_and_add(&val->tx_failopen, 1);
		return TCX_NEXT;
	}
	__u32 new_ip_tot = old_ip_tot + FTCP_HDR_DIFF;
	__u32 tcp_off = l2_len + ip_hdr_len;
	__u32 tcp_len = new_ip_tot - ip_hdr_len;
	__u32 csum_off = tcp_off + offsetof(struct udphdr, check);

	/* Pure-BPF ip_summed == CHECKSUM_PARTIAL oracle.
	 * bpf_skb_adjust_room(..., 0) resets only CHECKSUM_UNNECESSARY -> CHECKSUM_NONE;
	 * it does NOT clear CHECKSUM_PARTIAL. If we grow a partial skb, TX offload writes
	 * the completed UDP checksum into tcp->seq bytes 2-3. Detect and fail-open. */
	__be16 seed = bpf_htons(FTCP_ORACLE_SEED);
	if (bpf_skb_store_bytes(skb, csum_off, &seed, sizeof(seed), 0) < 0 ||
	    bpf_l4_csum_replace(skb, csum_off, 0, bpf_htons(FTCP_ORACLE_DIFF), BPF_F_PSEUDO_HDR) < 0) {
		if (bpf_skb_store_bytes(skb, csum_off, &orig_check, sizeof(orig_check), 0) < 0)
			return TCX_DROP;
		__sync_fetch_and_add(&val->tx_failopen, 1);
		return TCX_NEXT;
	}
	__be16 oracle_val = 0;
	if (bpf_skb_load_bytes(skb, csum_off, &oracle_val, sizeof(oracle_val)) < 0) {
		if (bpf_skb_store_bytes(skb, csum_off, &orig_check, sizeof(orig_check), 0) < 0)
			return TCX_DROP;
		__sync_fetch_and_add(&val->tx_failopen, 1);
		return TCX_NEXT;
	}
	if (bpf_ntohs(oracle_val) == FTCP_ORACLE_PARTIAL) {
		if (bpf_skb_store_bytes(skb, csum_off, &orig_check, sizeof(orig_check), 0) < 0)
			return TCX_DROP;
		__sync_fetch_and_add(&val->tx_partial_skip, 1);
		__sync_fetch_and_add(&val->tx_failopen, 1);
		return TCX_NEXT;
	}

	/* flags=0 resets CHECKSUM_UNNECESSARY -> CHECKSUM_NONE only (never NO_CSUM_RESET). */
	if (bpf_skb_adjust_room(skb, FTCP_HDR_DIFF, BPF_ADJ_ROOM_NET, 0) < 0) {
		if (bpf_skb_store_bytes(skb, csum_off, &orig_check, sizeof(orig_check), 0) < 0)
			return TCX_DROP;
		__sync_fetch_and_add(&val->tx_failopen, 1);
		return TCX_NEXT;
	}

	if (bpf_skb_pull_data(skb, tcp_off + sizeof(struct tcphdr)) < 0)
		return TCX_DROP;

	data = (void *)(long)skb->data;
	data_end = (void *)(long)skb->data_end;

	if (family == FTCP_AF_INET) {
		struct iphdr *ip = (void *)((__u8 *)data + l2_len);
		if ((void *)(ip + 1) > data_end)
			return TCX_DROP;
		ip->tot_len = bpf_htons((__u16)new_ip_tot);
		ip->protocol = IPPROTO_TCP;
		ip->check = 0;
		ip->check = ipv4_csum(ip);
	} else {
		struct ipv6hdr *ip6 = (void *)((__u8 *)data + l2_len);
		if ((void *)(ip6 + 1) > data_end)
			return TCX_DROP;
		ip6->payload_len = bpf_htons((__u16)tcp_len);
		ip6->nexthdr = IPPROTO_TCP;
	}

	struct tcphdr *tcp = (void *)((__u8 *)data + tcp_off);
	if ((void *)(tcp + 1) > data_end)
		return TCX_DROP;

	/* Stride payload_len+1 leaves a 1-byte gap between consecutive packets:
	 * prevents Linux GRO merging (exact seq == prev_end match) with minimal
	 * sequence-space consumption. */
	__u32 payload_len = tcp_len - sizeof(struct tcphdr);
	__u32 seq_host = FTCP_BASE_SEQ + __sync_fetch_and_add(&val->seq_ctr, payload_len + 1u);
	__u32 ack_host = (cfg->track_ack && val->peer_seq) ? val->peer_seq : FTCP_BASE_ACK;
	__be32 tcp_seq = bpf_htonl(seq_host);
	__be32 tcp_ack = bpf_htonl(ack_host);
	__be16 tcp_win = bpf_htons(65535);

	tcp->source = sport;
	tcp->dest = dport;
	tcp->seq = tcp_seq;
	tcp->ack_seq = tcp_ack;
	((__u8 *)tcp)[12] = 0x50; /* doff=5, res1=0, AE=0 */
	((__u8 *)tcp)[13] = 0x10; /* ACK only */
	tcp->window = tcp_win;
	tcp->check = 0;
	tcp->urg_ptr = 0;

	struct global_stats *gs = get_stats();
	if (orig_check != 0) {
		/* Path 1: CHECKSUM_NONE with complete UDP checksum (esp6, sw-csum UDP) -> O(1). */
		tcp->check = udp_to_tcp_csum_incr(orig_check, old_udp_len, tcp_seq, tcp_ack, tcp_win);
		if (gs)
			gs->tx_csum_incr++;
	} else {
		/* Path 2: CHECKSUM_NONE with zero UDP checksum (esp4) -> bpf_loop full checksum. */
		__u32 pseudo_sum = 0;
		if (family == FTCP_AF_INET) {
			pseudo_sum += (saddr4 & 0xffff) + (saddr4 >> 16);
			pseudo_sum += (daddr4 & 0xffff) + (daddr4 >> 16);
		} else {
			pseudo_sum += add_v6_addrs(&saddr6, &daddr6);
		}
		pseudo_sum += bpf_htons(IPPROTO_TCP);
		pseudo_sum += bpf_htons((__u16)tcp_len);

		__u16 csum = 0;
		if (compute_tcp_csum_skb(skb, pseudo_sum, tcp_off, tcp_len, &csum) < 0 ||
		    bpf_skb_store_bytes(skb, tcp_off + offsetof(struct tcphdr, check), &csum, sizeof(csum), 0) < 0) {
			if (gs)
				gs->tx_csum_err++;
			return TCX_DROP;
		}
		if (gs)
			gs->tx_csum_full++;
	}

	__sync_fetch_and_add(&val->tx_pkts, 1);
	return TCX_NEXT;
}

static __always_inline int xdp_reply_ctrl_v4(struct xdp_md *ctx, struct ethhdr *eth,
					     struct iphdr *ip, struct tcphdr *tcp,
					     __u8 flags, __be32 new_seq, __be32 new_ack,
					     __be32 tsecr, int peer_has_opts)
{
	void *data = (void *)(long)ctx->data;
	void *data_end = (void *)(long)ctx->data_end;
	long cur_len = (long)data_end - (long)data;
	int use_opts = (flags == 0x12 && peer_has_opts &&
			(void *)((__u8 *)tcp + 40) <= data_end);
	int tcp_len = use_opts ? 40 : 20;
	int ip_len = 20 + tcp_len;
	int frame_len = (int)sizeof(struct ethhdr) + ip_len;

	__u8 tmp_mac[ETH_ALEN];
	__builtin_memcpy(tmp_mac, eth->h_dest, ETH_ALEN);
	__builtin_memcpy(eth->h_dest, eth->h_source, ETH_ALEN);
	__builtin_memcpy(eth->h_source, tmp_mac, ETH_ALEN);

	__be32 orig_s = ip->saddr, orig_d = ip->daddr;
	ip->saddr = orig_d;
	ip->daddr = orig_s;
	ip->tot_len = bpf_htons((__u16)ip_len);
	ip->ttl = 64;
	ip->frag_off = bpf_htons(0x4000); /* DF=1 */
	ip->check = 0;
	ip->check = ipv4_csum(ip);

	__be16 orig_sp = tcp->source, orig_dp = tcp->dest;
	tcp->source = orig_dp;
	tcp->dest = orig_sp;
	tcp->seq = new_seq;
	tcp->ack_seq = new_ack;
	((__u8 *)tcp)[12] = use_opts ? 0xa0 : 0x50;
	((__u8 *)tcp)[13] = flags;
	tcp->window = bpf_htons(65535);
	tcp->check = 0;
	tcp->urg_ptr = 0;

	__u8 opts[20] __attribute__((aligned(2))) = {};
	if (use_opts) {
		build_syn_opts(opts, tsecr);
		__builtin_memcpy((__u8 *)tcp + 20, opts, 20);
	}
	tcp->check = tcp_hdr_csum_v4(ip->saddr, ip->daddr, tcp, use_opts ? opts : NULL);

	if (cur_len > frame_len) {
		if (bpf_xdp_adjust_tail(ctx, (int)(frame_len - cur_len)) < 0)
			return XDP_DROP;
	}
	return XDP_TX;
}

static __always_inline int xdp_reply_ctrl_v6(struct xdp_md *ctx, struct ethhdr *eth,
					     struct ipv6hdr *ip6, struct tcphdr *tcp,
					     __u8 flags, __be32 new_seq, __be32 new_ack,
					     __be32 tsecr, int peer_has_opts)
{
	void *data = (void *)(long)ctx->data;
	void *data_end = (void *)(long)ctx->data_end;
	long cur_len = (long)data_end - (long)data;
	int use_opts = (flags == 0x12 && peer_has_opts &&
			(void *)((__u8 *)tcp + 40) <= data_end);
	int tcp_len = use_opts ? 40 : 20;
	int frame_len = (int)sizeof(struct ethhdr) + (int)sizeof(struct ipv6hdr) + tcp_len;

	__u8 tmp_mac[ETH_ALEN];
	__builtin_memcpy(tmp_mac, eth->h_dest, ETH_ALEN);
	__builtin_memcpy(eth->h_dest, eth->h_source, ETH_ALEN);
	__builtin_memcpy(eth->h_source, tmp_mac, ETH_ALEN);

	struct in6_addr orig_s = ip6->saddr;
	ip6->saddr = ip6->daddr;
	ip6->daddr = orig_s;
	ip6->payload_len = bpf_htons((__u16)tcp_len);
	ip6->hop_limit = 64;

	__be16 orig_sp = tcp->source, orig_dp = tcp->dest;
	tcp->source = orig_dp;
	tcp->dest = orig_sp;
	tcp->seq = new_seq;
	tcp->ack_seq = new_ack;
	((__u8 *)tcp)[12] = use_opts ? 0xa0 : 0x50;
	((__u8 *)tcp)[13] = flags;
	tcp->window = bpf_htons(65535);
	tcp->check = 0;
	tcp->urg_ptr = 0;

	__u8 opts[20] __attribute__((aligned(2))) = {};
	if (use_opts) {
		build_syn_opts(opts, tsecr);
		__builtin_memcpy((__u8 *)tcp + 20, opts, 20);
	}
	tcp->check = tcp_hdr_csum_v6(&ip6->saddr, &ip6->daddr, tcp, use_opts ? opts : NULL);

	if (cur_len > frame_len) {
		if (bpf_xdp_adjust_tail(ctx, (int)(frame_len - cur_len)) < 0)
			return XDP_DROP;
	}
	return XDP_TX;
}

SEC("xdp")
int ftcp_xdp_ingress(struct xdp_md *ctx)
{
	struct ftcp_cfg_val *cfg = get_cfg();
	if (!cfg || !cfg->local_port)
		return XDP_PASS;

	void *data = (void *)(long)ctx->data;
	void *data_end = (void *)(long)ctx->data_end;

	struct ethhdr *eth = data;
	if ((void *)(eth + 1) > data_end)
		return XDP_PASS;

	__be16 proto = eth->h_proto;
	__u8 family = 0;
	struct iphdr *ip4 = NULL;
	struct ipv6hdr *ip6 = NULL;
	struct tcphdr *tcp = NULL;
	__u32 tcp_payload_len = 0;

	if (proto == bpf_htons(ETH_P_IP)) {
		ip4 = (void *)(eth + 1);
		if ((void *)(ip4 + 1) > data_end)
			return XDP_PASS;
		if (ip4->ihl != 5 || ip4->protocol != IPPROTO_TCP)
			return XDP_PASS;
		if (ip4->frag_off & bpf_htons(0x3fff))
			return XDP_PASS;
		__u32 tot = bpf_ntohs(ip4->tot_len);
		if (tot < 40 || (long)((__u8 *)data_end - (__u8 *)data) < (long)(sizeof(struct ethhdr) + tot))
			return XDP_PASS;
		tcp = (void *)(ip4 + 1);
		if ((void *)(tcp + 1) > data_end)
			return XDP_PASS;
		__u32 tcp_hdr_len = tcp->doff * 4u;
		if (tcp_hdr_len < 20 || 20u + tcp_hdr_len > tot)
			return XDP_PASS;
		tcp_payload_len = tot - 20u - tcp_hdr_len;
		family = FTCP_AF_INET;
	} else if (proto == bpf_htons(ETH_P_IPV6)) {
		ip6 = (void *)(eth + 1);
		if ((void *)(ip6 + 1) > data_end)
			return XDP_PASS;
		if (ip6->nexthdr != IPPROTO_TCP)
			return XDP_PASS;
		__u32 pl = bpf_ntohs(ip6->payload_len);
		if (pl < 20 || (long)((__u8 *)data_end - (__u8 *)data) < (long)(sizeof(struct ethhdr) + sizeof(struct ipv6hdr) + pl))
			return XDP_PASS;
		tcp = (void *)(ip6 + 1);
		if ((void *)(tcp + 1) > data_end)
			return XDP_PASS;
		__u32 tcp_hdr_len = tcp->doff * 4u;
		if (tcp_hdr_len < 20 || tcp_hdr_len > pl)
			return XDP_PASS;
		tcp_payload_len = pl - tcp_hdr_len;
		family = FTCP_AF_INET6;
	} else {
		return XDP_PASS;
	}

	if (tcp->dest != bpf_htons(cfg->local_port))
		return XDP_PASS;

	__u8 b12 = ((__u8 *)tcp)[12];
	__u8 flags = ((__u8 *)tcp)[13];

	/* Hot path: data ACK rewrite. Unconditional by default (recovers dynamic-IP peers
	 * without waiting for peer-map refresh); set strict_ingress=1 to enforce allowlist. */
	if (flags == 0x10 && b12 == 0x50 && tcp->urg_ptr == 0 && tcp_payload_len > 0) {
		if (cfg->strict_ingress || cfg->track_ack) {
			struct peer_key pk;
			if (family == FTCP_AF_INET)
				make_v4_key(&pk, ip4->saddr, tcp->source);
			else
				make_v6_key(&pk, &ip6->saddr, tcp->source);
			struct peer_val *pv = bpf_map_lookup_elem(&ftcp_peers, &pk);
			if (!pv && cfg->strict_ingress)
				return XDP_PASS;
			if (pv && cfg->track_ack)
				track_peer_seq(pv, bpf_ntohl(tcp->seq) + tcp_payload_len, 0);
		}
		__be16 sport = tcp->source;
		__be16 dport = tcp->dest;
		__be32 tcp_seq = tcp->seq;
		__be32 tcp_ack = tcp->ack_seq;
		__be16 tcp_win = tcp->window;
		__be16 tcp_check = tcp->check;
		struct ethhdr eth_copy = *eth;

		if (family == FTCP_AF_INET) {
			struct iphdr ip_copy = *ip4;
			__u32 new_tot = bpf_ntohs(ip_copy.tot_len) - FTCP_HDR_DIFF;
			if (bpf_xdp_adjust_head(ctx, FTCP_HDR_DIFF) < 0)
				return XDP_DROP;
			data = (void *)(long)ctx->data;
			data_end = (void *)(long)ctx->data_end;
			eth = data;
			if ((void *)(eth + 1) > data_end)
				return XDP_DROP;
			ip4 = (void *)(eth + 1);
			if ((void *)(ip4 + 1) > data_end)
				return XDP_DROP;
			struct udphdr *udp = (void *)(ip4 + 1);
			if ((void *)(udp + 1) > data_end)
				return XDP_DROP;
			*eth = eth_copy;
			ip_copy.tot_len = bpf_htons((__u16)new_tot);
			ip_copy.protocol = IPPROTO_UDP;
			ip_copy.check = 0;
			ip_copy.check = ipv4_csum(&ip_copy);
			*ip4 = ip_copy;
			udp->source = sport;
			udp->dest = dport;
			udp->len = bpf_htons((__u16)(new_tot - 20u));
			udp->check = 0;
		} else {
			struct ipv6hdr ip6_copy = *ip6;
			__u16 new_pl = (__u16)(bpf_ntohs(ip6_copy.payload_len) - FTCP_HDR_DIFF);
			__be16 new_ulen = bpf_htons(new_pl);
			if (bpf_xdp_adjust_head(ctx, FTCP_HDR_DIFF) < 0)
				return XDP_DROP;
			data = (void *)(long)ctx->data;
			data_end = (void *)(long)ctx->data_end;
			eth = data;
			if ((void *)(eth + 1) > data_end)
				return XDP_DROP;
			ip6 = (void *)(eth + 1);
			if ((void *)(ip6 + 1) > data_end)
				return XDP_DROP;
			struct udphdr *udp = (void *)(ip6 + 1);
			if ((void *)(udp + 1) > data_end)
				return XDP_DROP;
			*eth = eth_copy;
			ip6_copy.payload_len = new_ulen;
			ip6_copy.nexthdr = IPPROTO_UDP;
			*ip6 = ip6_copy;
			udp->source = sport;
			udp->dest = dport;
			udp->len = new_ulen;
			udp->check = tcp_to_udp_csum_incr(tcp_check, new_ulen, tcp_seq, tcp_ack, tcp_win);
		}

		struct global_stats *gs = get_stats();
		if (gs)
			gs->rx_data_rewritten++;
		return XDP_PASS;
	}

	/* Control packets (SYN / SYN+ACK / empty ACK / RST). */
	struct peer_key key;
	if (family == FTCP_AF_INET)
		make_v4_key(&key, ip4->saddr, tcp->source);
	else
		make_v6_key(&key, &ip6->saddr, tcp->source);

	struct peer_val *val = bpf_map_lookup_elem(&ftcp_peers, &key);

	/* SYN: mark ESTABLISHED and send stateless SYN+ACK reply (allowlisted peers only). */
	if ((flags & 0x17) == 0x02) {
		if (!val)
			return XDP_PASS;
		val->state = FTCP_STATE_EST;
		val->win_primed = 0;
		__sync_fetch_and_add(&val->ctrl_rx, 1);
		__sync_fetch_and_add(&val->ctrl_tx, 1);
		__be32 reply_ack = bpf_htonl(bpf_ntohl(tcp->seq) + 1u);
		if (cfg->track_ack)
			track_peer_seq(val, bpf_ntohl(tcp->seq) + 1u, 1);
		__be32 tsecr = 0;
		int peer_has_opts = (tcp->doff >= 10);
		if (tcp->doff > 5) {
			__u8 opt_len = (__u8)((tcp->doff - 5) * 4);
			tsecr = parse_tcp_tsval((const __u8 *)tcp + 20, data_end, opt_len);
		}
		__be32 reply_seq = bpf_htonl(FTCP_BASE_SEQ + (*(volatile __u32 *)&val->seq_ctr) - 1u);
		if (family == FTCP_AF_INET)
			return xdp_reply_ctrl_v4(ctx, eth, ip4, tcp, 0x12,
						 reply_seq, reply_ack, tsecr, peer_has_opts);
		return xdp_reply_ctrl_v6(ctx, eth, ip6, tcp, 0x12,
					 reply_seq, reply_ack, tsecr, peer_has_opts);
	}

	/* SYN+ACK: transition ESTABLISHED and emit 3rd-step ACK (allowlisted peers only). */
	if ((flags & 0x17) == 0x12) {
		if (!val)
			return XDP_DROP;
		val->state = FTCP_STATE_EST;
		__sync_fetch_and_add(&val->ctrl_rx, 1);
		__sync_fetch_and_add(&val->ctrl_tx, 1);
		__be32 reply_seq = tcp->ack_seq;
		__be32 reply_ack = bpf_htonl(bpf_ntohl(tcp->seq) + 1u);
		if (cfg->track_ack)
			track_peer_seq(val, bpf_ntohl(tcp->seq) + 1u, 1);
		if (family == FTCP_AF_INET)
			return xdp_reply_ctrl_v4(ctx, eth, ip4, tcp, 0x10, reply_seq, reply_ack, 0, 0);
		return xdp_reply_ctrl_v6(ctx, eth, ip6, tcp, 0x10, reply_seq, reply_ack, 0, 0);
	}

	/* Empty ACK (3rd handshake packet or keepalive). */
	if ((flags & 0x17) == 0x10 && tcp->doff == 5 && tcp_payload_len == 0) {
		if (val) {
			val->state = FTCP_STATE_EST;
			__sync_fetch_and_add(&val->ctrl_rx, 1);
			if (cfg->track_ack && __sync_val_compare_and_swap(&val->win_primed, 0, 1) == 0) {
				/* Emit one non-SYN ACK so strict conntrack activates WScale for C->S. */
				__sync_fetch_and_add(&val->ctrl_tx, 1);
				__be32 reply_seq = bpf_htonl(FTCP_BASE_SEQ + val->seq_ctr);
				__be32 reply_ack = bpf_htonl(val->peer_seq ? val->peer_seq : FTCP_BASE_ACK);
				if (family == FTCP_AF_INET)
					return xdp_reply_ctrl_v4(ctx, eth, ip4, tcp, 0x10, reply_seq, reply_ack, 0, 0);
				return xdp_reply_ctrl_v6(ctx, eth, ip6, tcp, 0x10, reply_seq, reply_ack, 0, 0);
			}
		}
		return XDP_DROP;
	}

	/* RST: drop without state change or ctrl_rx bump (peer kernel RSTs on unloaded
	 * FakeTCP must not look like peer liveness to ensure's fake-EST self-heal). */
	if (flags & 0x04)
		return XDP_DROP;

	return XDP_PASS;
}

static __always_inline int tcx_reply_ctrl(struct __sk_buff *skb, __u8 family, __u32 l2_len,
					  __u8 flags, __be32 new_seq, __be32 new_ack,
					  __be32 tsecr, int peer_has_opts)
{
	__u32 ip_hdr_len = (family == FTCP_AF_INET) ? sizeof(struct iphdr) : sizeof(struct ipv6hdr);
	int use_opts = (flags == 0x12 && peer_has_opts);
	int tcp_len = use_opts ? 40 : 20;
	int new_len = (int)(l2_len + ip_hdr_len) + tcp_len;

	if (bpf_skb_pull_data(skb, (unsigned int)new_len) < 0)
		return TCX_DROP;

	void *data = (void *)(long)skb->data;
	void *data_end = (void *)(long)skb->data_end;

	if (l2_len == sizeof(struct ethhdr)) {
		struct ethhdr *eth = data;
		if ((void *)(eth + 1) > data_end)
			return TCX_DROP;
		__u8 tmp_mac[ETH_ALEN];
		__builtin_memcpy(tmp_mac, eth->h_dest, ETH_ALEN);
		__builtin_memcpy(eth->h_dest, eth->h_source, ETH_ALEN);
		__builtin_memcpy(eth->h_source, tmp_mac, ETH_ALEN);
	}

	struct tcphdr *tcp = (void *)((__u8 *)data + l2_len + ip_hdr_len);
	if ((void *)(tcp + 1) > data_end)
		return TCX_DROP;

	__be16 orig_sp = tcp->source, orig_dp = tcp->dest;
	tcp->source = orig_dp;
	tcp->dest = orig_sp;
	tcp->seq = new_seq;
	tcp->ack_seq = new_ack;
	((__u8 *)tcp)[12] = use_opts ? 0xa0 : 0x50;
	((__u8 *)tcp)[13] = flags;
	tcp->window = bpf_htons(65535);
	tcp->check = 0;
	tcp->urg_ptr = 0;

	__u8 opts[20] __attribute__((aligned(2))) = {};
	if (use_opts) {
		if ((void *)((__u8 *)tcp + 40) > data_end)
			return TCX_DROP;
		build_syn_opts(opts, tsecr);
		__builtin_memcpy((__u8 *)tcp + 20, opts, 20);
	}

	if (family == FTCP_AF_INET) {
		struct iphdr *ip = (void *)((__u8 *)data + l2_len);
		if ((void *)(ip + 1) > data_end)
			return TCX_DROP;
		__be32 orig_s = ip->saddr, orig_d = ip->daddr;
		ip->saddr = orig_d;
		ip->daddr = orig_s;
		ip->tot_len = bpf_htons((__u16)(ip_hdr_len + tcp_len));
		ip->ttl = 64;
		ip->frag_off = bpf_htons(0x4000);
		ip->check = 0;
		ip->check = ipv4_csum(ip);
		tcp->check = tcp_hdr_csum_v4(ip->saddr, ip->daddr, tcp, use_opts ? opts : NULL);
	} else {
		struct ipv6hdr *ip6 = (void *)((__u8 *)data + l2_len);
		if ((void *)(ip6 + 1) > data_end)
			return TCX_DROP;
		struct in6_addr orig_s = ip6->saddr;
		ip6->saddr = ip6->daddr;
		ip6->daddr = orig_s;
		ip6->payload_len = bpf_htons((__u16)tcp_len);
		ip6->hop_limit = 64;
		tcp->check = tcp_hdr_csum_v6(&ip6->saddr, &ip6->daddr, tcp, use_opts ? opts : NULL);
	}

	if (bpf_skb_change_tail(skb, (unsigned int)new_len, 0) < 0)
		return TCX_DROP;

	return (int)bpf_redirect(skb->ifindex, 0);
}

/* TCX ingress path for L3/PPP interfaces (e.g. pppoe-wan) or non-XDP hosts. */
SEC("tc")
int ftcp_tcx_ingress(struct __sk_buff *skb)
{
	struct ftcp_cfg_val *cfg = get_cfg();
	if (!cfg || !cfg->local_port)
		return TCX_NEXT;

	__u32 l2_len = cfg->is_ppp ? 0 : sizeof(struct ethhdr);
	__be16 proto = 0;

	if (cfg->is_ppp) {
		proto = skb->protocol;
	} else {
		void *d = (void *)(long)skb->data;
		void *de = (void *)(long)skb->data_end;
		struct ethhdr *eth = d;
		if ((void *)(eth + 1) > de)
			return TCX_NEXT;
		proto = eth->h_proto;
	}

	__u32 ip_hdr_len = 0;
	__u8 family = 0;
	if (proto == bpf_htons(ETH_P_IP)) {
		ip_hdr_len = sizeof(struct iphdr);
		family = FTCP_AF_INET;
	} else if (proto == bpf_htons(ETH_P_IPV6)) {
		ip_hdr_len = sizeof(struct ipv6hdr);
		family = FTCP_AF_INET6;
	} else {
		return TCX_NEXT;
	}

	/* Fast-path filter before pulling/uncloning non-linear skbs on WAN forward path. */
	void *data = (void *)(long)skb->data;
	void *data_end = (void *)(long)skb->data_end;
	if ((void *)((__u8 *)data + l2_len + ip_hdr_len + sizeof(struct tcphdr)) > data_end) {
		if (bpf_skb_pull_data(skb, l2_len + ip_hdr_len + sizeof(struct tcphdr)) < 0)
			return TCX_NEXT;
		data = (void *)(long)skb->data;
		data_end = (void *)(long)skb->data_end;
	}

	__u32 tcp_payload_len = 0;
	__u32 old_tot_v4 = 0;
	__u16 old_pl_v6 = 0;
	struct peer_key key;
	struct tcphdr *tcp = (void *)((__u8 *)data + l2_len + ip_hdr_len);
	if ((void *)(tcp + 1) > data_end)
		return TCX_NEXT;

	if (family == FTCP_AF_INET) {
		struct iphdr *ip4 = (void *)((__u8 *)data + l2_len);
		if ((void *)(ip4 + 1) > data_end)
			return TCX_NEXT;
		if (ip4->ihl != 5 || ip4->protocol != IPPROTO_TCP)
			return TCX_NEXT;
		if (ip4->frag_off & bpf_htons(0x3fff))
			return TCX_NEXT;
		old_tot_v4 = bpf_ntohs(ip4->tot_len);
		__u32 tcp_hdr_len = tcp->doff * 4u;
		if (old_tot_v4 < 40 || skb->len < l2_len + old_tot_v4 ||
		    tcp_hdr_len < 20 || 20u + tcp_hdr_len > old_tot_v4)
			return TCX_NEXT;
		tcp_payload_len = old_tot_v4 - 20u - tcp_hdr_len;
		make_v4_key(&key, ip4->saddr, tcp->source);
	} else {
		struct ipv6hdr *ip6 = (void *)((__u8 *)data + l2_len);
		if ((void *)(ip6 + 1) > data_end)
			return TCX_NEXT;
		if (ip6->nexthdr != IPPROTO_TCP)
			return TCX_NEXT;
		old_pl_v6 = bpf_ntohs(ip6->payload_len);
		__u32 tcp_hdr_len = tcp->doff * 4u;
		if (old_pl_v6 < 20 || skb->len < l2_len + sizeof(struct ipv6hdr) + old_pl_v6 ||
		    tcp_hdr_len < 20 || tcp_hdr_len > old_pl_v6)
			return TCX_NEXT;
		tcp_payload_len = old_pl_v6 - tcp_hdr_len;
		make_v6_key(&key, &ip6->saddr, tcp->source);
	}

	if (tcp->dest != bpf_htons(cfg->local_port))
		return TCX_NEXT;

	__u8 b12 = ((__u8 *)tcp)[12];
	__u8 flags = ((__u8 *)tcp)[13];
	__u8 doff = tcp->doff;
	__be32 tcp_seq = tcp->seq;
	__be32 tcp_ack = tcp->ack_seq;
	__be16 tcp_win = tcp->window;
	__be16 tcp_check = tcp->check;
	__be16 tcp_urg = tcp->urg_ptr;
	__be16 sport = tcp->source;
	__be16 dport = tcp->dest;

	/* Hot path: data ACK rewrite. Uses bpf_skb_store_bytes(..., BPF_F_RECOMPUTE_CSUM)
	 * so CHECKSUM_COMPLETE skb->csum stays valid on NICs/drivers that supply it. */
	if (flags == 0x10 && b12 == 0x50 && tcp_urg == 0 && tcp_payload_len > 0) {
		if (skb->gso_size)
			return TCX_NEXT;
		if (cfg->strict_ingress || cfg->track_ack) {
			struct peer_val *pv = bpf_map_lookup_elem(&ftcp_peers, &key);
			if (!pv && cfg->strict_ingress)
				return TCX_NEXT;
			if (pv && cfg->track_ack)
				track_peer_seq(pv, bpf_ntohl(tcp_seq) + tcp_payload_len, 0);
		}

		if (family == FTCP_AF_INET) {
			struct iphdr ip_copy;
			if (bpf_skb_load_bytes(skb, l2_len, &ip_copy, sizeof(ip_copy)) < 0)
				return TCX_NEXT;
			if (bpf_skb_adjust_room(skb, -((int)FTCP_HDR_DIFF), BPF_ADJ_ROOM_NET, 0) < 0)
				return TCX_NEXT;
			__u32 new_tot = old_tot_v4 - FTCP_HDR_DIFF;
			ip_copy.tot_len = bpf_htons((__u16)new_tot);
			ip_copy.protocol = IPPROTO_UDP;
			ip_copy.check = 0;
			ip_copy.check = ipv4_csum(&ip_copy);
			struct udphdr udp = {
				.source = sport,
				.dest = dport,
				.len = bpf_htons((__u16)(new_tot - 20u)),
				.check = 0,
			};
			if (bpf_skb_store_bytes(skb, l2_len, &ip_copy, sizeof(ip_copy), BPF_F_RECOMPUTE_CSUM) < 0 ||
			    bpf_skb_store_bytes(skb, l2_len + sizeof(ip_copy), &udp, sizeof(udp), BPF_F_RECOMPUTE_CSUM) < 0)
				return TCX_DROP;
		} else {
			struct ipv6hdr ip6_copy;
			if (bpf_skb_load_bytes(skb, l2_len, &ip6_copy, sizeof(ip6_copy)) < 0)
				return TCX_NEXT;
			if (bpf_skb_adjust_room(skb, -((int)FTCP_HDR_DIFF), BPF_ADJ_ROOM_NET, 0) < 0)
				return TCX_NEXT;
			__be16 new_ulen = bpf_htons((__u16)(old_pl_v6 - FTCP_HDR_DIFF));
			ip6_copy.payload_len = new_ulen;
			ip6_copy.nexthdr = IPPROTO_UDP;
			struct udphdr udp = {
				.source = sport,
				.dest = dport,
				.len = new_ulen,
				.check = tcp_to_udp_csum_incr(tcp_check, new_ulen, tcp_seq, tcp_ack, tcp_win),
			};
			if (bpf_skb_store_bytes(skb, l2_len, &ip6_copy, sizeof(ip6_copy), BPF_F_RECOMPUTE_CSUM) < 0 ||
			    bpf_skb_store_bytes(skb, l2_len + sizeof(ip6_copy), &udp, sizeof(udp), BPF_F_RECOMPUTE_CSUM) < 0)
				return TCX_DROP;
		}

		struct global_stats *gs = get_stats();
		if (gs)
			gs->rx_data_rewritten++;
		return TCX_NEXT;
	}

	/* Control packets. */
	struct peer_val *val = bpf_map_lookup_elem(&ftcp_peers, &key);

	if ((flags & 0x17) == 0x02) {
		if (!val)
			return TCX_NEXT;
		val->state = FTCP_STATE_EST;
		val->win_primed = 0;
		__sync_fetch_and_add(&val->ctrl_rx, 1);
		__sync_fetch_and_add(&val->ctrl_tx, 1);
		__be32 tsecr = 0;
		int has_opts = (doff >= 10);
		if (doff > 5) {
			__u8 opt_len = (__u8)((doff - 5) * 4);
			if (bpf_skb_pull_data(skb, l2_len + ip_hdr_len + 20u + opt_len) == 0) {
				data = (void *)(long)skb->data;
				data_end = (void *)(long)skb->data_end;
				const __u8 *opts = (const __u8 *)data + l2_len + ip_hdr_len + 20u;
				tsecr = parse_tcp_tsval(opts, data_end, opt_len);
			}
		}
		__be32 reply_ack = bpf_htonl(bpf_ntohl(tcp_seq) + 1u);
		if (cfg->track_ack)
			track_peer_seq(val, bpf_ntohl(tcp_seq) + 1u, 1);
		__be32 reply_seq = bpf_htonl(FTCP_BASE_SEQ + (*(volatile __u32 *)&val->seq_ctr) - 1u);
		return tcx_reply_ctrl(skb, family, l2_len, 0x12,
				      reply_seq, reply_ack, tsecr, has_opts);
	}

	if ((flags & 0x17) == 0x12) {
		if (!val)
			return TCX_DROP;
		val->state = FTCP_STATE_EST;
		__sync_fetch_and_add(&val->ctrl_rx, 1);
		__sync_fetch_and_add(&val->ctrl_tx, 1);
		__be32 reply_ack = bpf_htonl(bpf_ntohl(tcp_seq) + 1u);
		if (cfg->track_ack)
			track_peer_seq(val, bpf_ntohl(tcp_seq) + 1u, 1);
		return tcx_reply_ctrl(skb, family, l2_len, 0x10, tcp_ack, reply_ack, 0, 0);
	}

	if ((flags & 0x17) == 0x10 && doff == 5 && tcp_payload_len == 0) {
		if (val) {
			val->state = FTCP_STATE_EST;
			__sync_fetch_and_add(&val->ctrl_rx, 1);
			if (cfg->track_ack && __sync_val_compare_and_swap(&val->win_primed, 0, 1) == 0) {
				/* Emit one non-SYN ACK so strict conntrack activates WScale for C->S. */
				__sync_fetch_and_add(&val->ctrl_tx, 1);
				__be32 reply_seq = bpf_htonl(FTCP_BASE_SEQ + val->seq_ctr);
				__be32 reply_ack = bpf_htonl(val->peer_seq ? val->peer_seq : FTCP_BASE_ACK);
				return tcx_reply_ctrl(skb, family, l2_len, 0x10, reply_seq, reply_ack, 0, 0);
			}
		}
		return TCX_DROP;
	}

	/* RST: drop without state change or ctrl_rx bump (see XDP handler). */
	if (flags & 0x04)
		return TCX_DROP;

	return TCX_NEXT;
}

char _license[] SEC("license") = "GPL";
