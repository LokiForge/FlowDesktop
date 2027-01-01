#include "LocalHTTP.h"
#include <curl/curl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static pthread_once_t once = PTHREAD_ONCE_INIT;
static void setup(void) { curl_global_init(CURL_GLOBAL_DEFAULT); }

static size_t receive_bytes(void *data, size_t size, size_t count, void *context) {
    struct local_reply *reply = context;
    size_t n = size * count;
    if (n > 16 * 1024 * 1024 - reply->size) return 0;
    void *next = realloc(reply->bytes, reply->size + n);
    if (!next) return 0;
    reply->bytes = next;
    memcpy(reply->bytes + reply->size, data, n);
    reply->size += n;
    return n;
}

static struct local_reply request(const char *socket_path, const char *path, const char *body,
                                  int timeout, int deleting) {
    struct local_reply reply = {0};
    pthread_once(&once, setup);
    CURL *curl = curl_easy_init();
    if (!curl) return reply;
    if (curl_easy_setopt(curl, CURLOPT_UNIX_SOCKET_PATH, socket_path) == CURLE_OK) {
        curl_easy_setopt(curl, CURLOPT_PROXY, "");
        curl_easy_setopt(curl, CURLOPT_URL, path);
        curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
        curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, (long)timeout);
        curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, receive_bytes);
        curl_easy_setopt(curl, CURLOPT_WRITEDATA, &reply);
        if (deleting) {
            curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, "DELETE");
        } else if (body) {
            curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, "PUT");
            curl_easy_setopt(curl, CURLOPT_POSTFIELDS, body);
        }
        if (curl_easy_perform(curl) == CURLE_OK) {
            curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &reply.status);
        }
    }
    curl_easy_cleanup(curl);
    return reply;
}

struct local_reply local_http(const char *socket_path, const char *path, const char *body, int timeout) {
    return request(socket_path, path, body, timeout, 0);
}

long local_close_connection(const char *socket_path, const char *connection_id, int timeout) {
    // DELETE on the collection would close every connection. Only allow individual IDs.
    if (!connection_id || strlen(connection_id) != 36 ||
        strspn(connection_id, "0123456789abcdefABCDEF-") != 36) return 0;
    char url[80];
    snprintf(url, sizeof(url), "http://localhost/connections/%s", connection_id);
    struct local_reply reply = request(socket_path, url, NULL, timeout, 1);
    free(reply.bytes);
    return reply.status;
}
