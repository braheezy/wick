/* Included privately in libslirp v4.9.8 socket.c. The poll thread owns
 * this table. socreate zeroes it and sofree retires it with the forward.
 * Never let a guest supply a host IP or register a reply destination. */
static bool wick_udp_forward(const struct socket *so)
{
    return so->so_type == IPPROTO_UDP && (so->so_state & SS_HOSTFWD) &&
           so->so_lfamily == AF_INET;
}

static int64_t wick_now_ns(const struct socket *so)
{
    return so->slirp->cb->clock_get_ns(so->slirp->opaque);
}

/* The guest relay accepts only gateway addresses. Give each peer a
 * distinct gateway port even when two clients use the same source port.
 * Advance the generation on eviction so late replies miss the new peer. */
static bool wick_udp_receive(struct socket *so, struct sockaddr_in *source)
{
    const uint32_t ip = ntohl(source->sin_addr.s_addr);
    if (!(ip >> 24) || (ip >> 24) >= 224)
        return false;
    const int64_t now = wick_now_ns(so);
    unsigned slot = 0;
    bool found = false;
    for (unsigned i = 0; i < WICK_UDP_PEERS; i++) {
        if (so->wick_port[i] == source->sin_port &&
            so->wick_addr[i].s_addr == source->sin_addr.s_addr &&
            now < so->wick_until[i]) {
            slot = i;
            found = true;
            break;
        }
        if (so->wick_until[i] < so->wick_until[slot])
            slot = i;
    }
    if (!found) {
        unsigned token = ntohs(so->wick_token[slot]) + WICK_UDP_PEERS;
        if (token < 1024 || token > UINT16_MAX)
            token = 1024 + slot;
        so->wick_token[slot] = htons(token);
        so->wick_addr[slot] = source->sin_addr;
        so->wick_port[slot] = source->sin_port;
    }
    so->wick_until[slot] = now + 120000000000LL;
    source->sin_addr = so->slirp->vhost_addr;
    source->sin_port = so->wick_token[slot];
    return true;
}

static int wick_udp_reply(struct socket *so, struct sockaddr_in *dest)
{
    if (dest->sin_addr.s_addr == so->slirp->vhost_addr.s_addr && dest->sin_port) {
        const int64_t now = wick_now_ns(so);
        for (unsigned i = 0; i < WICK_UDP_PEERS; i++) {
            if (so->wick_token[i] == dest->sin_port && now < so->wick_until[i]) {
                dest->sin_addr = so->wick_addr[i];
                dest->sin_port = so->wick_port[i];
                return 0;
            }
        }
    }
    errno = EPERM;
    return -1;
}
