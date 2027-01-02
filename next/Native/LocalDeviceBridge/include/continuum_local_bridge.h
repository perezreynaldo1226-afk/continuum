#ifndef CONTINUUM_LOCAL_BRIDGE_H
#define CONTINUUM_LOCAL_BRIDGE_H
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* One synchronous session; serialize all calls on one background queue.
   Input bytes are borrowed only for the duration of open. No error text is
   returned because pairing data and device responses may be sensitive. */
typedef struct ContinuumLocalSession ContinuumLocalSession;
enum {
    CLB_OK = 0, CLB_REFUSED = 1, CLB_TIMEOUT = 2, CLB_DISABLED = 3,
    CLB_BUFFER = 4, CLB_UNCERTAIN = 5
};
int32_t clb_open(const uint8_t *pairing, size_t length, const char *expected_udid,
                 ContinuumLocalSession **out);
int32_t clb_peer(ContinuumLocalSession *session, char *peer, size_t capacity);
int32_t clb_lookup(ContinuumLocalSession *session, const char *identifier,
                   char *version, size_t version_capacity, char *build, size_t build_capacity);
int32_t clb_upgrade(ContinuumLocalSession *session, const char *app_path,
                    const char *identifier, const char *staging_uuid);
void clb_close(ContinuumLocalSession *session);

#ifdef __cplusplus
}
#endif
#endif
