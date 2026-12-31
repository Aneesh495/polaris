# Unit Tests: GTFS Timetable Parsing, Pattern Indexing, and RAPTOR Query

# Test 1: Time Conversion Routines
assert_equal(gtfs_time_to_seconds("08:00:00"), 28800L, "08:00:00 must equal 28800 seconds")
assert_equal(gtfs_time_to_seconds("25:30:00"), 91800L, "25:30:00 must equal 91800 seconds (overnight)")
assert_equal(seconds_to_gtfs_time(28800L), "08:00:00", "28800 seconds converts to 08:00:00")

# Test 2: In-Memory Synthetic Timetable Feed
stops_df <- data.frame(
  stop_id = c("S_A", "S_B", "S_C", "S_D"),
  stop_name = c("Alpha Station", "Bravo Center", "Charlie Transit", "Delta Park"),
  stop_lat = c(37.75, 37.76, 37.77, 37.78),
  stop_lon = c(-122.45, -122.44, -122.43, -122.42),
  stringsAsFactors = FALSE
)

routes_df <- data.frame(
  route_id = c("R_LOCAL", "R_EXPRESS", "R_CONNECT"),
  route_short_name = c("1", "X", "3"),
  stringsAsFactors = FALSE
)

trips_df <- data.frame(
  route_id = c("R_LOCAL", "R_EXPRESS", "R_CONNECT"),
  trip_id = c("T_LOC_1", "T_EXP_1", "T_CON_1"),
  service_id = c("DAILY", "DAILY", "DAILY"),
  stringsAsFactors = FALSE
)

stop_times_df <- data.frame(
  trip_id = c("T_LOC_1", "T_LOC_1", "T_LOC_1",
              "T_EXP_1", "T_EXP_1",
              "T_CON_1", "T_CON_1"),
  arrival_time = c("08:00:00", "08:15:00", "08:35:00",
                   "08:05:00", "08:20:00",
                   "08:25:00", "08:45:00"),
  departure_time = c("08:00:00", "08:16:00", "08:35:00",
                     "08:05:00", "08:20:00",
                     "08:26:00", "08:45:00"),
  stop_id = c("S_A", "S_B", "S_C",
              "S_A", "S_C",
              "S_C", "S_D"),
  stop_sequence = c(1L, 2L, 3L,
                    1L, 2L,
                    1L, 2L),
  stringsAsFactors = FALSE
)

feed <- create_synthetic_gtfs(stops_df, routes_df, trips_df, stop_times_df)
raptor_net <- build_raptor_network(feed, max_transfer_walk_meters = 200.0)

assert_equal(length(raptor_net$stop_ids), 4L, "Network contains 4 stops")
assert_equal(length(raptor_net$patterns), 3L, "Network contains 3 route patterns")

# Test 3: RAPTOR Single-Leg Direct Query (S_A to S_C)
# Departs S_A at 08:00:00 (28800s).
# Local bus arrives S_C at 08:35 (30900s).
# Express bus departs S_A at 08:05 and arrives S_C at 08:20 (30000s) -> earlier!
res_ac <- polaris_raptor(raptor_net, "S_A", "S_C", departure_time_sec = 28800L, max_rounds = 2L)
assert_true(length(res_ac) >= 1L, "Must find at least 1 itinerary from A to C")
best_ac <- res_ac[[1L]]
assert_equal(best_ac$arrival_time, "08:20:00", "Express bus provides earlier arrival at 08:20:00")
assert_equal(best_ac$transfers, 0L, "Direct bus requires 0 transfers")

# Test 4: RAPTOR Multi-Leg Transfer Query (S_A to S_D)
# Express bus arrives S_C at 08:20.
# Connecting bus departs S_C at 08:26 and arrives S_D at 08:45.
res_ad <- polaris_raptor(raptor_net, "S_A", "S_D", departure_time_sec = 28800L, max_rounds = 3L)
assert_true(length(res_ad) >= 1L, "Must find connecting itinerary from A to D")
best_ad <- res_ad[[1L]]
assert_equal(best_ad$arrival_time, "08:45:00", "Connecting journey arrives at 08:45:00")
assert_equal(best_ad$transfers, 1L, "Connecting journey requires exactly 1 transfer")

# Test 5: Range-RAPTOR Window Query
range_res <- polaris_range_raptor(
  raptor_net = raptor_net,
  origin_stop_id = "S_A",
  target_stop_id = "S_D",
  start_time_sec = 28500L, # 07:55:00
  end_time_sec = 29400L,   # 08:10:00
  step_minutes = 5L
)
assert_true(length(range_res) >= 1L, "Range RAPTOR returns valid profile")

# Independent scalar objective frontier: compare all triples, retain exact
# duplicates, and return the original record identities in input order.
profile_literal <- function(rows) {
  d <- vapply(rows, function(x) gtfs_time_to_seconds(x$departure_time), numeric(1L))
  a <- vapply(rows, function(x) gtfs_time_to_seconds(x$arrival_time), numeric(1L))
  k <- vapply(rows, function(x) x$transfers, numeric(1L))
  keep <- vapply(seq_along(rows), function(i) {
    !any(d >= d[i] & a <= a[i] & k <= k[i] & (d > d[i] | a < a[i] | k < k[i]))
  }, logical(1L))
  rows[keep]
}
profile_rows <- function(d, a, k) {
  lapply(seq_along(d), function(i) list(id = i, departure_time = seconds_to_gtfs_time(d[i]),
        arrival_time = seconds_to_gtfs_time(a[i]), transfers = k[i]))
}
for (n in c(1L, 8L, 32L, 33L, 64L, 129L)) {
  for (seed in seq_len(20L)) {
    i <- seq_len(n)
    d <- 28000L + (i * (seed + 13L)) %% 21L
    a <- d + 100L + (i * (seed + 3L)) %% 50L
    k <- (i + seed) %% 8L
    rows <- profile_rows(d, a, k)
    assert_true(identical(polaris_profile_frontier(rows), profile_literal(rows)),
                "Profile skyline preserves strict three-objective dominance and stable order")
    rows <- rev(rows)
    assert_true(identical(polaris_profile_frontier(rows), profile_literal(rows)),
                "Reversed profile keeps matching original order")
  }
}
ties <- profile_rows(rep(28000L, 40L), rep(28100L, 40L), rep(0L, 40L))
assert_equal(length(polaris_profile_frontier(ties)), 40L, "Equal triples are not strict dominance")
assert_true(identical(polaris_profile_frontier(list()), list()), "Empty profile")
cat("[PROFILE] 240 ordered and reversed finite Pareto profiles, duplicate and empty controls passed.\n")

# Paired isolated timing: same parsed objectives and independently verified
# output, nine alternating samples. Small input deliberately remains direct.
for (n in c(8L, 2400L)) {
  rows <- profile_rows(28000L + seq_len(n), 28100L + seq_len(n), rep(0L, n))
  assert_true(identical(polaris_profile_frontier(rows), profile_literal(rows)), "Profile timing exact output")
  reps <- if (n == 8L) 200L else 1L
  measure <- function(fn) {
    before <- proc.time()[["elapsed"]]
    for (j in seq_len(reps)) fn(rows)
    (proc.time()[["elapsed"]] - before) / reps
  }
  measure(profile_literal)
  measure(polaris_profile_frontier)
  old <- new <- numeric(9L)
  for (j in seq_len(9L)) {
    if (j %% 2L == 1L) {
      old[j] <- measure(profile_literal); new[j] <- measure(polaris_profile_frontier)
    } else {
      new[j] <- measure(polaris_profile_frontier); old[j] <- measure(profile_literal)
    }
  }
  cat(sprintf("[PROFILE] n=%d literal_median_ms=%.3f skyline_median_ms=%.3f samples=9 reps=%d\n",
              n, median(old) * 1000, median(new) * 1000, reps))
}

# Build a real pattern containing trains with identical stops but different
# running times. Disable synthetic walking so the timetable is the only path.
overtaking_network <- function(arrivals, departures = arrivals) {
  stop_ids <- c("A", "B", "C", "D")[seq_len(ncol(arrivals))]
  trip_ids <- sprintf("T%02d", seq_len(nrow(arrivals)))
  stops <- data.frame(stop_id = stop_ids, stop_name = stop_ids,
    stop_lat = seq_along(stop_ids), stop_lon = rep(0, length(stop_ids)))
  routes <- data.frame(route_id = "R", route_short_name = "R")
  trips <- data.frame(route_id = "R", trip_id = trip_ids, service_id = "DAILY")
  times <- do.call(rbind, lapply(seq_along(trip_ids), function(i) {
    data.frame(trip_id = trip_ids[i], arrival_time = arrivals[i, ],
      departure_time = departures[i, ], stop_id = stop_ids,
      stop_sequence = seq_along(stop_ids))
  }))
  build_raptor_network(create_synthetic_gtfs(stops, routes, trips, times),
    max_transfer_walk_meters = 0)
}
literal_direct_arrival <- function(arrivals, departures, from, to, when) {
  possible <- departures[, from] >= when
  if (!any(possible)) return(Inf)
  min(arrivals[possible, to])
}
check_direct_pattern <- function(arrivals, departures, from, to, when, name) {
  net <- overtaking_network(arrivals, departures)
  ids <- net$stop_ids
  result <- polaris_raptor(net, ids[from], ids[to], when, max_rounds = 1L)
  expected <- literal_direct_arrival(arrivals, departures, from, to, when)
  actual <- if (length(result)) gtfs_time_to_seconds(result[[1L]]$arrival_time) else Inf
  assert_true(actual == expected, name)
  if (length(result)) {
    leg <- result[[1L]]$legs[[1L]]
    t <- match(leg$trip_id, sprintf("T%02d", seq_len(nrow(arrivals))))
    assert_true(length(result[[1L]]$legs) == 1L && !is.na(t) &&
        leg$from_stop == ids[from] && leg$to_stop == ids[to] &&
        leg$board_time == departures[t, from] && leg$board_time >= when &&
        leg$alight_time == arrivals[t, to] && leg$alight_time == actual,
      paste(name, "actual itinerary witness"))
  }
}
overtake <- rbind(c(28800, 29400, 32400), c(29100, 29200, 30600))
check_direct_pattern(overtake, overtake, 1L, 3L, 28740L, "Later departing train overtakes")
check_direct_pattern(overtake, overtake, 2L, 3L, 29150L, "Downstream departure order reverses")
equal_departure <- rbind(c(28800, 29400, 32400), c(28800, 29200, 30600))
check_direct_pattern(equal_departure, equal_departure, 1L, 3L, 28800L,
  "Equal-departure express reaches destination first")

# Independent board/alight enumeration across monotone and overtaking
# schedules, and a no-service control. Avoid any timing-dependent data.
for (seed in seq_len(12L)) {
  starts <- 28000L + seq_len(5L) * 60L
  arrivals <- t(vapply(seq_along(starts), function(i) {
    s <- starts[i]
    first <- if (seed %% 2L) 30L + (i * seed * 17L) %% 400L else 100L
    second <- if (seed %% 2L) 30L + (i * seed * 31L) %% 500L else 100L
    c(s, s + first, s + first + second, s + first + second + 80L)
  }, numeric(4L)))
  departures <- arrivals
  for (from in 1:3) {
    for (when in c(28000L, 28200L, 29000L)) {
      check_direct_pattern(arrivals, departures, from, 4L, when,
        sprintf("Literal direct route oracle seed=%d from=%d when=%d", seed, from, when))
    }
  }
}
cat("[RAPTOR] direct timetable oracle: 111 query comparisons and itinerary witnesses.\n")

# Two feeder paths expose a tie at a downstream stop on a non-overtaking
# pattern. A lower-ranked train must replace a later-ranked boarded train
# even when both depart that stop at the same time.
tie_stops <- data.frame(stop_id = c("O", "A", "B", "C"),
  stop_name = c("O", "A", "B", "C"), stop_lat = 1:4, stop_lon = 0)
tie_routes <- data.frame(route_id = c("FA", "FB", "R"), route_short_name = c("FA", "FB", "R"))
tie_trips <- data.frame(route_id = c("FA", "FB", "R", "R"),
  trip_id = c("FA", "FB", "T01", "T02"), service_id = "DAILY")
tie_times <- rbind(
  data.frame(trip_id = "FA", arrival_time = c(28500, 29040), departure_time = c(28500, 29040),
    stop_id = c("O", "A"), stop_sequence = 1:2),
  data.frame(trip_id = "FB", arrival_time = c(28500, 29340), departure_time = c(28500, 29340),
    stop_id = c("O", "B"), stop_sequence = 1:2),
  data.frame(trip_id = "T01", arrival_time = c(28800, 29400, 30000), departure_time = c(28800, 29400, 30000),
    stop_id = c("A", "B", "C"), stop_sequence = 1:3),
  data.frame(trip_id = "T02", arrival_time = c(29100, 29400, 30600), departure_time = c(29100, 29400, 30600),
    stop_id = c("A", "B", "C"), stop_sequence = 1:3))
tie_net <- build_raptor_network(create_synthetic_gtfs(tie_stops, tie_routes, tie_trips, tie_times),
  max_transfer_walk_meters = 0)
tie_result <- polaris_raptor(tie_net, "O", "C", 28500L, max_rounds = 2L)
assert_true(length(tie_result) == 1L && tie_result[[1L]]$arrival_time == "08:20:00",
  "Earlier rank with tied departure wins two-leg monotone journey")
assert_true(length(tie_result) == 1L &&
    identical(vapply(tie_result[[1L]]$legs, function(leg) leg$trip_id, character(1L)), c("FB", "T01")),
  "Equal downstream departure retains correct feeder and trip witness")

# Monotone per-stop departure ranks: compare the real lookup against an
# independent vector predicate, retaining the first rank on equal departures.
lookup_count <- 0L
for (n in c(0L, 1L, 8L, 32L, 257L, 4096L)) {
  departure <- sort(28000L + (seq_len(n) %/% 3L) * 4L)
  thresholds <- unique(c(27999, departure[seq.int(1L, max(1L, n), by = max(1L, n %/% 32L))], 99999))
  for (threshold in thresholds[!is.na(thresholds)]) {
    expected <- which(departure >= threshold)
    rank <- raptor_first_departure(departure, threshold)
    assert_true(rank == if (length(expected)) expected[1L] else 0L,
      "First feasible monotone departure preserves equality and missing service")
    lookup_count <- lookup_count + 1L
  }
}
cat(sprintf("[RAPTOR-LOOKUP] %d independent lower-bound checks\n", lookup_count))
work <- new.env(parent = emptyenv())
work$comparisons <- 0L
departures <- 28000L + seq_len(4096L)
for (threshold in 32000:32255) {
  expected <- which(departures >= threshold)
  assert_true(raptor_first_departure(departures, threshold, work) ==
    if (length(expected)) expected[1L] else 0L, "Late-rank work measurement")
}
cat(sprintf("[RAPTOR-LOOKUP] 4096 trips, 256 late queries, comparisons=%d\n", work$comparisons))
assert_true(work$comparisons <= 13L * 256L, "Monotone lower bound visits at most thirteen ranks per query")

# Real indexed network, not merely a helper benchmark. Use equal departure
# pairs and alternating source stops; compare actual itinerary and trip rank.
many_starts <- 28000L + (seq_len(1024L) %/% 2L) * 5L
many_arr <- cbind(many_starts, many_starts + 100L, many_starts + 200L)
many_net <- overtaking_network(many_arr)
many_pattern <- many_net$patterns[[1L]]
assert_true(isTRUE(many_pattern$non_overtaking) && length(many_pattern$departures_by_stop) == 3L,
  "Monotone network contains all prebuilt departure vectors")
for (pos in 1:3) {
  assert_true(identical(many_pattern$departures_by_stop[[pos]],
    as.numeric(many_arr[, pos])), "Prebuilt departure orders preserve ties")
}
for (from in 1:2) {
  for (threshold in c(27999L, 28000L, 28101L, 29499L, 30560L, 31000L)) {
    when <- threshold + (from - 1L) * 100L
    res <- polaris_raptor(many_net, many_net$stop_ids[from], many_net$stop_ids[3L],
      when, max_rounds = 1L)
    literal <- which(many_arr[, from] >= when)
    if (!length(literal)) {
      assert_equal(length(res), 0L, "Indexed real route has no later departure")
    } else {
      assert_true(length(res) == 1L && res[[1L]]$legs[[1L]]$trip_id ==
          sprintf("T%02d", literal[1L]) &&
          res[[1L]]$legs[[1L]]$alight_time == many_arr[literal[1L], 3L] &&
          res[[1L]]$legs[[1L]]$board_time == many_arr[literal[1L], from],
        "Indexed real route preserves first feasible rank witness")
    }
  }
}
cat("[RAPTOR-LOOKUP] 12 direct queries on a 1024-trip compiled route, including ties and missing service.\n")
