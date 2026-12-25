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

static void wick_udp_receive(struct socket *so, struct sockaddr_in *source)
{
    unsigned slot = 0;
    for (unsigned i = 0; i < WICK_UDP_PEERS; i++) {
        if (so->wick_port[i] == source->sin_port) {
            slot = i;
            break;
        }
        if (so->wick_until[i] < so->wick_until[slot])
            slot = i;
    }
    so->wick_port[slot] = source->sin_port;
    so->wick_until[slot] = wick_now_ns(so) + 120000000000LL;
    source->sin_addr = so->slirp->vhost_addr;
}

static int wick_udp_reply(struct socket *so, struct sockaddr_in *dest)
{
    if (dest->sin_addr.s_addr == so->slirp->vhost_addr.s_addr && dest->sin_port) {
        const int64_t now = wick_now_ns(so);
        for (unsigned i = 0; i < WICK_UDP_PEERS; i++) {
            if (so->wick_port[i] == dest->sin_port && now < so->wick_until[i]) {
                dest->sin_addr = loopback_addr;
                return 0;
            }
        }
    }
    errno = EPERM;
    return -1;
}
