// The header has to be valid C++ too.
#include "zig_routing.h"

int routes(zr_actor *actor, const char *request, size_t length) {
    zr_response response{};
    const zr_result result = zr_route(actor, request, length, ZR_JSON, &response);
    zr_response_free(&response);
    return result == ZR_OK;
}
