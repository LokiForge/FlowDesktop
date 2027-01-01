#include <stddef.h>
struct local_reply {
    char *bytes;
    size_t size;
    long status;
};
struct local_reply local_http(const char *socket_path, const char *path, const char *body, int timeout);
long local_close_connection(const char *socket_path, const char *connection_id, int timeout);

struct flow_endpoint {
    char address[64];
    unsigned short port;
    int udp;
    int pid;
};
// Number matched, or -1 on snapshot failure. Unknown or ambiguous PIDs remain zero.
int flow_lookup_owners(struct flow_endpoint *targets, size_t count);
// Optional side output of the same TCP table walk. Addresses are in network order.
struct flow_tcp_owner {
    unsigned int destination;
    unsigned short local_port, remote_port;
    int pid;
};
int flow_lookup_with_tcp(struct flow_endpoint *targets, size_t count, unsigned int local_address,
                         struct flow_tcp_owner *tcp, size_t capacity, size_t *used);
int flow_pid_path(int pid, char *path, int capacity);
