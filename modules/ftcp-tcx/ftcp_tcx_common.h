/* SPDX-License-Identifier: GPL-2.0 */
#ifndef FTCP_TCX_COMMON_H
#define FTCP_TCX_COMMON_H

#include <linux/types.h>

#define FTCP_HDR_DIFF        12u
#define FTCP_BASE_SEQ        0x100003e9u
#define FTCP_BASE_ACK        FTCP_BASE_SEQ

#define FTCP_STATE_NONE      0u
#define FTCP_STATE_EST       1u

#define FTCP_AF_INET         2u
#define FTCP_AF_INET6        10u

/* Pure-BPF ip_summed == CHECKSUM_PARTIAL oracle parameters.
 * With seed=0x0001 and diff=0x1234 (BPF_F_PSEUDO_HDR, from=0):
 *   CHECKSUM_PARTIAL -> sum + diff = 0x1235
 *   CHECKSUM_NONE    -> sum - diff = 0xedcc
 * Using a non-zero seed avoids any zero-checksum special casing. */
#define FTCP_ORACLE_SEED     0x0001u
#define FTCP_ORACLE_DIFF     0x1234u
#define FTCP_ORACLE_PARTIAL  0x1235u

/* Max outer MTU supported by csum_chunk_cb loop (24 * 64 = 1536 >= 1500). */
#define FTCP_MAX_OUTER_MTU   1500u

#define FTCP_MAX_PEERS       64u

struct ftcp_cfg_val {
	__u16 local_port;     /* host byte order */
	__u16 max_outer_mtu;  /* host byte order, clamped <= 1500 */
	__u8  is_ppp;         /* 1 = L3 skb (no Ethernet header, e.g. pppoe-wan) */
	__u8  strict_ingress; /* 1 = require peer in ftcp_peers on ingress data path */
	__u8  track_ack;      /* 1 = track peer TCP seq on ingress and echo as ack_seq */
	__u8  pad;
};

struct peer_key {
	__u8   addr[16]; /* IPv4: addr[0..3] network order, rest 0; IPv6: 16B */
	__be16 port;     /* network byte order */
	__u8   family;   /* FTCP_AF_INET or FTCP_AF_INET6 */
	__u8   pad;
};

struct peer_val {
	__u32 state;
	__u32 seq_ctr;         /* per-peer monotonic counter (stride payload_len+1) */
	__u32 peer_seq;        /* highest observed peer seq+len when track_ack=1 */
	__u32 win_primed;      /* 1 once non-SYN ACK sent/seen for WScale activation */
	__u64 tx_pkts;
	__u64 tx_partial_skip; /* skipped: ip_summed == CHECKSUM_PARTIAL */
	__u64 tx_state_skip;   /* skipped: state != STATE_EST */
	__u64 tx_failopen;     /* all egress fail-open events */
	__u64 ctrl_rx;
	__u64 ctrl_tx;
};

struct global_stats {
	__u64 rx_data_rewritten;
	__u64 tx_csum_err;
	__u64 tx_csum_incr; /* O(1) incremental checksum (esp6 / non-zero csum) */
	__u64 tx_csum_full; /* bpf_loop full checksum (esp4 check==0) */
	__u64 tx_gso_skip;
	__u64 tx_mtu_skip;
	__u64 tx_frag_skip;
};

#endif /* FTCP_TCX_COMMON_H */
