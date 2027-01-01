#include "LocalHTTP.h"
#include <arpa/inet.h>
#include <errno.h>
#include <libproc.h>
#include <netinet/tcp_fsm.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

// XNU bsd/netinet/in_pcblist.c, get_pcblist_n. Each PCB consists of
// variable-size, 8-byte aligned records. Only inspect known fields in
// their documented prefixes, never assume an entire PCB has a fixed size.
enum { socket_kind = 1, ip_kind = 16, tcp_kind = 32 };
enum { ipv4_flag = 1, ipv6_flag = 2 };

static uint32_t word(const uint8_t *p) {
    uint32_t result;
    memcpy(&result, p, sizeof(result));
    return result;
}

static const uint8_t *block(const uint8_t **cursor, const uint8_t *end,
                            int kind, size_t minimum) {
    const uint8_t *start = *cursor;
    size_t available = end - start;
    if (available < 8) return NULL;
    size_t size = word(start);
    size_t aligned = (size + 7) & ~(size_t)7;
    if (size < minimum || aligned > available || (kind && word(start + 4) != (uint32_t)kind))
        return NULL;
    *cursor += aligned;
    return start;
}

struct request {
    struct flow_endpoint *target;
    struct request *next;
    struct in6_addr address;
    int flag;
};

struct capture {
    uint32_t local;
    struct flow_tcp_owner *items;
    size_t capacity, count;
};

static int match(const uint8_t *bytes, size_t length, int udp, struct request **ports,
                 struct capture *capture) {
    const uint8_t *cursor = bytes, *end = bytes + length;
    // xinpgen marks the start and end of the kernel snapshot.
    if (!block(&cursor, end, 0, 24)) return -1;
    while (end - cursor > 24) {
        const uint8_t *ip = block(&cursor, end, ip_kind, 80);   // xinpcb_n
        const uint8_t *so = block(&cursor, end, socket_kind, 72); // xsocket_n
        if (!ip || !so || !block(&cursor, end, 2, 8) || !block(&cursor, end, 4, 8) ||
            !block(&cursor, end, 8, 8)) return -1;
        if (!udp) {
            const uint8_t *tcp = block(&cursor, end, tcp_kind, 40); // xtcpcb_n
            if (!tcp) return -1;
            uint32_t state = word(tcp + 36);
            if (state != TCPS_ESTABLISHED && state != TCPS_SYN_SENT) continue;
        }
        // inp_lport is stored in network byte order. IPv4 is the last
        // four bytes of inp_dependladdr, not an IPv4-mapped IPv6 address.
        uint16_t port = ((uint16_t)ip[18] << 8) | ip[19];
        int pid = (int)word(so + 68); // so_last_pid
        if (pid <= 0) continue;
        if (capture && (ip[44] & ipv4_flag) && word(ip + 76) == capture->local) {
            // inp_fport and the IPv4 tail of inp_dependfaddr in xinpcb_n.
            if (capture->count < capture->capacity) {
                capture->items[capture->count] = (struct flow_tcp_owner){
                    word(ip + 60), port, ((uint16_t)ip[16] << 8) | ip[17], pid
                };
            }
            capture->count++;
        }
        for (struct request *r = ports[port]; r; r = r->next) {
            if (!!r->target->udp != udp || !(ip[44] & r->flag)) continue;
            size_t skip = r->flag == ipv4_flag ? 12 : 0;
            if (memcmp(ip + 64 + skip, r->address.s6_addr + skip, 16 - skip)) continue;
            int previous = r->target->pid;
            r->target->pid = previous && previous != pid ? -1 : pid;
        }
    }
    return cursor == end || (end - cursor == 24 && word(cursor) == 24) ? 0 : -1;
}

static int lookup(int udp, struct request **ports, struct capture *capture) {
    const char *name = udp ? "net.inet.udp.pcblist_n" : "net.inet.tcp.pcblist_n";
    for (int attempt = 0; attempt < 3; ++attempt) {
        size_t size = 0;
        if (sysctlbyname(name, NULL, &size, NULL, 0) || size > 64 * 1024 * 1024) return -1;
        size += 8192;
        uint8_t *bytes = malloc(size);
        if (!bytes) return -1;
        if (sysctlbyname(name, bytes, &size, NULL, 0) == 0) {
            int result = match(bytes, size, udp, ports, capture);
            free(bytes);
            return result;
        }
        int failure = errno;
        free(bytes);
        if (failure != ENOMEM) return -1;
    }
    return -1;
}

int flow_lookup_owners(struct flow_endpoint *targets, size_t count) {
    return flow_lookup_with_tcp(targets, count, 0, NULL, 0, NULL);
}

int flow_lookup_with_tcp(struct flow_endpoint *targets, size_t count, unsigned int local_address,
                         struct flow_tcp_owner *tcp, size_t capacity, size_t *used) {
    if (used) *used = 0;
    if (!count) return 0;
    if (!targets || count > 65536) return -1;
    for (size_t i = 0; i < count; i++) targets[i].pid = 0;
    struct request *requests = calloc(count, sizeof(*requests));
    struct request **ports = calloc(65536, sizeof(*ports));
    if (!requests || !ports) {
        free(requests);
        free(ports);
        return -1;
    }
    int need[2] = {0};
    for (size_t i = 0; i < count; i++) {
        struct flow_endpoint *target = targets + i;
        if (!target->port || !memchr(target->address, 0, sizeof(target->address))) continue;
        struct request *r = requests + i;
        if (inet_pton(AF_INET, target->address, r->address.s6_addr + 12) == 1)
            r->flag = ipv4_flag;
        else if (inet_pton(AF_INET6, target->address, &r->address) == 1)
            r->flag = IN6_IS_ADDR_V4MAPPED(&r->address) ? ipv4_flag : ipv6_flag;
        else continue;
        if (IN6_IS_ADDR_UNSPECIFIED(&r->address)) continue;
        need[!!target->udp] = 1;
        r->target = target;
        r->next = ports[target->port];
        ports[target->port] = r;
    }
    struct capture capture = {local_address, tcp, capacity, 0};
    int failures[2] = {need[0] && lookup(0, ports, tcp ? &capture : NULL),
                       need[1] && lookup(1, ports, NULL)};
    // A partial table could hide a conflicting owner.
    if (used && !failures[0] && capture.count <= capacity) *used = capture.count;
    free(requests);
    free(ports);
    int found = 0;
    for (size_t i = 0; i < count; i++) {
        if (failures[!!targets[i].udp] || targets[i].pid < 0) targets[i].pid = 0;
        if (targets[i].pid > 0) ++found;
    }
    return found || !(failures[0] || failures[1]) ? found : -1;
}

int flow_pid_path(int pid, char *path, int capacity) {
    if (!path || capacity <= 0) return 0;
    path[0] = 0;
    char buffer[PROC_PIDPATHINFO_MAXSIZE];
    if (pid <= 0 || proc_pidpath(pid, buffer, sizeof(buffer)) <= 0) return 0;
    size_t size = strnlen(buffer, sizeof(buffer));
    if (size == sizeof(buffer) || size >= (size_t)capacity) return 0;
    memcpy(path, buffer, size + 1);
    return (int)size;
}
