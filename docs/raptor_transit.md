# Polaris RAPTOR Public Transit Routing Specification

## 1. Overview & Data Primitives

RAPTOR (Round-Based Public Transit Routing) is a schedule-based multi-criteria transit routing algorithm. Unlike graph-based search algorithms that construct time-expanded or time-dependent networks, RAPTOR operates directly on timetable data organized by route patterns.

```
Round 0: Origin Stop Marked
Round 1: Stops reachable with 1 transit vehicle + walking transfers
Round 2: Stops reachable with 2 transit vehicles (1 transfer) + walking transfers
...
Round k: Stops reachable with k transit vehicles
```

---

## 2. Transit Network Representation

Polaris represents timetable feeds using high-density tabular arrays:
1. Stops: Array of physical transit stations with latitude, longitude, and stop identifier.
2. Route Patterns: Sequences of trips that visit the exact same ordered sequence of stops. Grouping trips into patterns allows linear array sweeps instead of searching individual trips.
3. Stop Times: Arrival and departure seconds relative to midnight for each stop along a trip. Trips within a pattern are sorted by first-stop departure. The builder also verifies that every adjacent pair is nondecreasing in arrival and departure at every stop; only patterns satisfying this condition admit the single-current-trip optimization.
4. Footpaths: Pedestrian transfer edges between nearby stops within maximum walking distance (default 500m), synthesized using pairwise geographical distances.

---

## 3. Algorithmic Procedure

### 3.1 Round Execution
Let $\tau_k(p)$ denote the earliest arrival time at stop $p$ using at most $k$ transit trips.
At initialization:
$$\tau_0(p) = \infty \quad \forall p \ne s, \quad \tau_0(s) = t_{\text{departure}}$$
Mark source stop $s$.

In round $k$:
1. Accumulate Routes: Identify all route patterns $R$ that contain at least one stop marked in round $k-1$.
2. Traverse Routes: For each active route $R$:
   - Scan stops $p_i$ along $R$ starting from the earliest marked board stop.
   - Maintain the earliest reachable trip $T$ whose scheduled departure at the current stop is $\ge \tau_{k-1}(p_i)$.
   - For subsequent stops $p_j$, update arrival time:
     $$\tau_k(p_j) = \min \{ \tau_{k-1}(p_j), \text{arrivalTime}(T, p_j) \}$$
3. Relax Footpaths: Run a multi-source shortest-path closure over directed nonnegative walking edges, seeded by the stops improved in the current round. For every edge $(p,p')$:
   $$\tau_k(p') = \min \{ \tau_k(p'), \tau_k(p) + \text{walkDuration}(p, p') \}$$
4. Mark updated stops for round $k+1$.
5. Terminate when no stops are updated or round limit (typically $k=4$ or $5$) is reached.

---

## 4. Range-RAPTOR Departure Time Windows

For flexible departure time queries $[t_{\text{start}}, t_{\text{end}}]$, Range-the current implementation evaluates successive RAPTOR passes on a configured departure-time sample grid:
1. Evaluates the sampled departure times in the window.
2. Self-prunes dominated itineraries using the current Pareto frontier.
3. Returns the non-dominated sampled options by later departure, earlier arrival and fewer transfers. This is not an exact continuous-time profile.

### Overtaking-safe route scan

For an ordered pattern with previous-round arrival labels A(p), one trip
dominates a later trip when its arrival and departure times are no later at
every stop. Boarding the first reachable trip and maintaining the lowest
reachable rank is sufficient: a higher-ranked reachable trip cannot improve
any later alighting on that route. Compare ranks even when departures tie
at one stop, since downstream arrivals may differ.

A crossing pattern violates this condition, so selecting the earliest
departure is not sufficient. Scan each trip independently and remember its
first position whose departure is at least A(p). Once boarded, every later
alighting on that same trip is feasible. Any later feasible boarding on that
trip reaches a subset of those positions with the same scheduled arrival
times, so storing one boarding witness does not lose an arrival improvement.
Apply the minimum over those trip witnesses to the current round. Each
witness stores the exact trip, stop IDs and timetable times.

The builder checks adjacent trip pairs at all P positions in O(TP) time
for T trips. The crossing-pattern scan examines TP stop events in one
round with O(1) per-trip boarding state, rather than explicitly enumerating
all O(TP^2) boarding/alighting pairs. Monotone patterns retain the existing
single-trip scan. This guarantee concerns complete nonmissing timetable
rows within one scanned pattern, not unsampled departure profiles or an external GTFS service guarantee.

The native direct-route tests independently enumerate boardable trips and
compare earliest arrivals across equal departures, overtaking and reordered
downstream stops, monotone schedules and no-service cases. The selected
itinerary must name a real trip with the exact feasible departure and
arrival times. No external GTFS feed or measured network latency is claimed.

### Indexed monotone departure search

For a proved non-overtaking pattern, adjacent trip ranks have nondecreasing
arrival and departure times at every stop. At construction, transpose the
departure sequences into one numeric vector per stop in that same rank
order. The predicate departure >= readiness is therefore monotone. A
lower-bound binary search returns the first feasible rank, including equal
departure ties; it returns no candidate after the final departure. The
existing route scan still uses the earliest-ranked boarded trip and
retains the independent per-trip path for crossing patterns.

The index requires O(TP) additional scalar storage for T trips and P stops
and O(TP) transposition work after the rank proof. Readiness lookup is
O(log T) scalar comparisons instead of O(T), without per-query vector
materialization for compiled patterns. The instrumented native tests
compare literal rank predicates across empty, small, duplicate and large
vectors and count comparisons for 256 late queries over 4,096 trips.
Actual queries over a 1,024-trip compiled timetable verify first-rank
journey witnesses and no-service controls. These counts are algorithmic
work, not wall-clock or end-to-end throughput claims.

### Directed walking closure and round-qualified witnesses

At round zero, a multi-source addressable-heap relaxation seeded by the
origin computes all directed walking paths. At later rounds, the previous
labels are already closed under walking; only stops with improved transit
labels need to seed the queue. For each nonnegative walking edge the
standard Dijkstra invariant applies: extracting the globally minimum
unsettled arrival fixes it because another unsettled predecessor cannot
reach it earlier. A strict relaxation records the predecessor, and
zero-duration cycles cannot introduce an equal-cost parent cycle. Reached
invalid or negative-duration walking edges are rejected. The worst-case
closure examines O(E + V) vertices/edges and incurs O((E + V) log V) heap
work per round; this describes the algorithm, not measured runtime.

A copied arrival label retains its predecessor from an earlier row.
Trip parent edges record the previous boarding row; walking edges use the
current row. Backtracking follows those explicit row references rather
than assuming every label was created in its displayed round, and refuses
a missing or cyclic witness. Walking-only and one-vehicle journeys both
have zero transfers; the earlier arrival represents this objective bucket.
Later return rows strictly improve arrival with additional transfers, and
the output count is derived from the actual reconstructed boarded trips.

The independent native oracle uses repeated edge relaxation and exhaustive
board/alight pairs, not the heap or route scan. It tests chained origin and
post-ride walks, zero cycles, no path, origin=destination, walking versus
direct transit, and 216 bounded mixed directed timetable queries with
replayed witnesses. The input fixtures are synthetic; no pedestrian
accessibility, arbitrary waiting policy, real-world schedule, or exact
continuous-time profile is claimed.
