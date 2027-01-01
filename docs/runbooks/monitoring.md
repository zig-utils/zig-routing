# Monitoring a server

## Counters

`GET /metrics` on the listener that `zig_routing.admin_listen` names answers in
the Prometheus text format. The public listener does not have it. That listener
has one thread, so it answers nothing else while a `POST /reload` is under way.
Reload with SIGHUP if every reading matters.

| Name | What it counts |
|---|---|
| `zr_http_requests_total` | Answers by `action` and `status`. Requests that name no action have `none` |
| `zr_http_request_seconds` | A histogram of the time from the whole request to its answer, by `action` |
| `zr_http_request_phase_seconds` | A histogram of the same time by `phase`: `wait`, `parse`, `locate`, `search` and `answer`. Only heavy requests have `wait`, the time until a thread took them |
| `zr_searches_total` | Requests by what guided their search: `metric`, `scaled` (the metric of similar options) or `tables` |
| `zr_http_response_bytes_total` | Bytes of all answers, with their headers |
| `zr_http_open_connections` | Connections open now |
| `zr_heavy_requests_waiting` | Heavy requests in the queue now |
| `zr_heavy_requests_running` | Heavy requests under way now |
| `zr_heavy_requests_refused_total` | Heavy requests that got status 503 because the queue was full or too slow for their deadline |
| `zr_request_memory_peak_bytes` | The most memory that one worker held for a request, without the threads of a matrix |
| `zr_log_lines_dropped_total` | Log lines that were dropped |
| `zr_dataset_reloads_total` | Changes to a newer graph |
| `zr_metric_cache_*_total` | Hits, misses and builds of the metrics that guide searches. They start again at zero with every graph |
| `zr_metric_cache_file_bytes`, `zr_metric_cache_bytes` | Metrics and tables that are mapped from files, and those that no file could be written for |
| `zr_guide_cache_*` | Searches that used the guide of an earlier one to the same place, places that have one, evictions, and bytes of the guides that are not in use. They start again at zero with every graph |
| `zr_response_cache_*` | Hits, misses, evictions and bytes of the kept answers, if `response_cache_bytes` is set. They start again at zero with every graph |

A server with several `bundles` has the last four rows of the table and
`zr_dataset_reloads_total` for each of them, with its name in the label `bundle`.

The time to read a request from the network and to send the answer is not
counted. The trace actions count finding the streets as `search`.

With `zig_routing.server_timing` every answer has the same times in a
`Server-Timing` header, in milliseconds. Browsers show them beside the request,
and `zr bench --budgets` reads them. It is off by default, because it tells
everybody how much work a request was. Reading the clock at the end of a phase
takes 29 ns on an ARM runner of GitHub Actions, so all five take less than a
fifth of a microsecond, with or without the header.

```
Server-Timing: parse;dur=0.061250, locate;dur=1.902000, search;dur=12.377000, answer;dur=3.861000
```

Some statuses tell of the load:

- 503: the server had too much to do. Those of heavy requests are also in
  `zr_heavy_requests_refused_total`. The others waited too long for a worker.
- 504: the time for the request was over.
- 499: the client closed its connection before the answer was ready. Nothing was
  sent.

## Log

The server writes one JSON object a line to `zig_routing.log_destination`:
`stderr` (the default), `stdout` or the path of a file. It adds to a file and
never starts a new one, so rotate it by copying and truncating it. `--log-level`
sets the lowest level.

`zig_routing.log_requests` is the share of requests that get a line, from 0 (the
default) to 1. Once it is above 0, every request that the server failed with a
status of 500 or more gets one too.

```json
{"time":"2026-12-28T17:30:00.123Z","level":"info","worker":2,"action":"route","status":200,"bytes":5120,"ms":18.204,"parse_ms":0.061,"locate_ms":1.902,"search_ms":12.377,"answer_ms":3.861,"guide":"metric"}
```

Lines have nothing of the locations or the client.

Workers never wait for the log. If the destination takes no more, up to 512
lines a worker are kept, and further ones are dropped and counted.
