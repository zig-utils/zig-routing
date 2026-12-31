/* The C interface of zig-routing. Written by `zig build c-header`. */
#ifndef ZIG_ROUTING_H
#define ZIG_ROUTING_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/** Goes up with every change that breaks programs built with an older header.
 * Compare it with `zr_abi_version()`. */
#define ZR_ABI_VERSION 1

/** What came of a call. */
typedef enum zr_result {
    /** There is a response. Its status tells whether it is an answer or an
     * error of the request. */
    ZR_OK = 0,
    /** The actor is cancelled. */
    ZR_CANCELLED = 1,
    ZR_OUT_OF_MEMORY = 2,
    /** `zr_last_error()` says which. */
    ZR_INVALID_ARGUMENT = 3
} zr_result;

/** How a request is written. */
typedef enum zr_format {
    ZR_JSON = 0,
    /** A `valhalla.Api` message. */
    ZR_PROTOBUF = 1
} zr_format;

/** The graph and all that is derived from it. Any number of threads may use
 * one at once. */
typedef struct zr_engine zr_engine;

/** Answers one request at a time. Threads that ask at the same time need one
 * each. It keeps the memory of its largest request. */
typedef struct zr_actor zr_actor;

/** An answer. The memory belongs to the library until `zr_response_free()`. */
typedef struct zr_response {
    /** The body. A zero byte follows it, which is not counted. Null if there
     * is no response. */
    char *data;
    size_t length;
    /** The status that the server would answer with, such as 200 or 400. */
    int status;
    const char *content_type;
} zr_response;

/** The `ZR_ABI_VERSION` that the library was built with. */
uint32_t zr_abi_version(void);

/** The version of zig-routing, such as "0.1.0". */
const char *zr_version(void);

/** Why the last call of this thread failed, or an empty text. It stays until
 * the next failure. */
const char *zr_last_error(void);

/** Open the graph that a configuration names. `config_json` is the text of a
 * valhalla.json, and `max_actors` how many actors there can be at once.
 * Environment variables are not read. Null if it fails. */
zr_engine *zr_engine_create(const char *config_json, size_t length, uint32_t max_actors);

/** The same with the path of the configuration file. */
zr_engine *zr_engine_open(const char *config_path, uint32_t max_actors);

/** Give up an engine. It closes once its actors are gone too. Null does
 * nothing. */
void zr_engine_free(zr_engine *engine);

/** An actor for one thread at a time. Null if there are `max_actors` already. */
zr_actor *zr_actor_create(zr_engine *engine);

/** Null does nothing. No call may be under way. */
void zr_actor_free(zr_actor *actor);

/** Have the call that is under way end soon, and further ones at once, until
 * `zr_actor_resume()`. Any thread may do this. */
void zr_actor_cancel(zr_actor *actor);

/** Let a cancelled actor answer again. */
void zr_actor_resume(zr_actor *actor);

/** Give back the memory of a response, which is empty afterwards. */
void zr_response_free(zr_response *response);

/** A route with its directions. `request` is what a client would post to
 * `/route`, and `length` its size in bytes. The actions below work the same. */
zr_result zr_route(zr_actor *actor, const char *request, size_t length, zr_format format, zr_response *response);

/** The streets and nodes near places. */
zr_result zr_locate(zr_actor *actor, const char *request, size_t length, zr_format format, zr_response *response);

/** Heights along a line. */
zr_result zr_height(zr_actor *actor, const char *request, size_t length, zr_format format, zr_response *response);

/** Times and distances between many places. */
zr_result zr_sources_to_targets(zr_actor *actor, const char *request, size_t length, zr_format format, zr_response *response);

/** A route through places in the best order. */
zr_result zr_optimized_route(zr_actor *actor, const char *request, size_t length, zr_format format, zr_response *response);

/** What can be reached within a time or a distance. */
zr_result zr_isochrone(zr_actor *actor, const char *request, size_t length, zr_format format, zr_response *response);

/** The route that a recorded track followed. */
zr_result zr_trace_route(zr_actor *actor, const char *request, size_t length, zr_format format, zr_response *response);

/** The streets of a recorded track. */
zr_result zr_trace_attributes(zr_actor *actor, const char *request, size_t length, zr_format format, zr_response *response);

/** Whether there is public transport near places. */
zr_result zr_transit_available(zr_actor *actor, const char *request, size_t length, zr_format format, zr_response *response);

/** The streets that a search looks at. */
zr_result zr_expansion(zr_actor *actor, const char *request, size_t length, zr_format format, zr_response *response);

/** Where to meet, coming from several places. */
zr_result zr_centroid(zr_actor *actor, const char *request, size_t length, zr_format format, zr_response *response);

/** What the engine is and has. */
zr_result zr_status(zr_actor *actor, const char *request, size_t length, zr_format format, zr_response *response);

/** The graph as a vector tile. */
zr_result zr_tile(zr_actor *actor, const char *request, size_t length, zr_format format, zr_response *response);

#ifdef __cplusplus
}
#endif

#endif
