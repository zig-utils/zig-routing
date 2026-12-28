# Expansion

`/expansion` answers a request of `/route`, `/isochrone` or
`/sources_to_targets` with the street edges that its search looked at, as
GeoJSON lines. It helps to see why a route takes the way it does, or why a
request is slow. An answer can be very large.

```json
{"action":"route","costing":"auto","locations":[{"lat":52.103948,"lon":5.06813},{"lat":52.095273,"lon":5.115891}],"dedupe":true,"expansion_properties":["edge_id","edge_status","cost"]}
```

`action` names the endpoint, and the rest of the request is what that endpoint
takes, with its limits and errors. These can be added:

| Field | Meaning |
| --- | --- |
| `expansion_properties` | What to say about each edge. Nothing if it is left out. |
| `skip_opposites` | Leave out an edge if the other direction of its street came first. |
| `dedupe` | Show each edge once, with its last status. |
| `generalize` | How many metres a line may be off by, 10 if it is left out. |

| Property | Meaning |
| --- | --- |
| `cost`, `duration`, `distance` | From the start of the search to the end of the edge, in seconds and metres. |
| `edge_status` | `r` when the search reaches the edge and `s` when it settles it. |
| `edge_id`, `pred_edge_id` | The edge and the one before it on the path. 70368744177663 is no edge. |
| `expansion_type` | 0 for a search that runs forward and 1 for one that runs backward. |
| `expansion_index` | The source that a matrix searched from, or the target if it ran backward. |
| `travel_mode` | `drive`, `bicycle` or `pedestrian`. |
| `flow_sources` | Where the speed came from: `flow_mask_current`, `flow_mask_predicted`, `flow_mask_free_flow` and `flow_mask_constrained`. |

`"format": "pbf"` has the same as an `Expansion` message. A route that does not
exist is no error here: the answer shows how far the search came.

## Differences from Valhalla

- The searches differ, so the edges do. Ours search from one end with a better
  estimate of the rest, and see fewer edges. `algorithm` is
  `unidirectional_astar` for a route and a matrix.
- The edges of an isochrone are the same, and are only listed when they are
  settled.
- An edge ID is the number of the edge in this graph. A graph that is built
  again can number its edges differently.
- A matrix is searched pair by pair here, also when `/sources_to_targets` would
  use tables, since these do not look at streets.
