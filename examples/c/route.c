/* Print the answer to one route request.
 *
 *     route CONFIG.json REQUEST.json
 *
 * CONFIG.json names the graph, as for `zr serve`. A program with several
 * threads opens one engine, and one actor for each thread. */
#include "zig_routing.h"

#include <stdio.h>
#include <stdlib.h>

static char *read_file(const char *path, size_t *length) {
    FILE *file = fopen(path, "rb");
    if (!file) return NULL;
    char *text = NULL;
    size_t room = 0;
    *length = 0;
    do {
        room = room ? 2 * room : 4096;
        char *grown = realloc(text, room);
        if (!grown) break;
        text = grown;
        *length += fread(text + *length, 1, room - *length, file);
    } while (*length == room);
    fclose(file);
    return text;
}

int main(int argc, char **argv) {
    if (argc != 3) {
        fprintf(stderr, "usage: %s CONFIG.json REQUEST.json\n", argv[0]);
        return 2;
    }
    if (zr_abi_version() != ZR_ABI_VERSION) {
        fprintf(stderr, "the library has another version than the header\n");
        return 2;
    }
    size_t length;
    char *request = read_file(argv[2], &length);
    if (!request) {
        perror(argv[2]);
        return 2;
    }

    int code = 1;
    zr_engine *engine = zr_engine_open(argv[1], 1);
    zr_actor *actor = engine ? zr_actor_create(engine) : NULL;
    zr_response response = {0};
    if (actor && zr_route(actor, request, length, ZR_JSON, &response) == ZR_OK) {
        /* An error has a body as well, and another status. */
        fwrite(response.data, 1, response.length, stdout);
        code = response.status == 200 ? 0 : 1;
    } else {
        fprintf(stderr, "%s\n", zr_last_error());
    }
    zr_response_free(&response);
    zr_actor_free(actor);
    zr_engine_free(engine);
    free(request);
    return code;
}
