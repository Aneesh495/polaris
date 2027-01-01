# Independent deterministic timetable/footpath oracle. No external feed.
make_walk_net <- function(ids, walks, trips = list()) {
  stop_to_idx <- as.list(seq_along(ids)); names(stop_to_idx) <- ids
  footpaths <- setNames(vector("list", length(ids)), ids)
  routes <- setNames(vector("list", length(ids)), ids)
  patterns <- arrs <- deps <- list()
  for (w in walks) {
    from <- w[[1L]]; to <- w[[2L]]; duration <- w[[3L]]
    footpaths[[from]] <- c(footpaths[[from]], list(list(to_stop = to, duration_sec = duration)))
  }
  for (i in seq_along(trips)) {
    tr <- trips[[i]]; rid <- paste0("route", i); tid <- paste0("trip", i)
    patterns[[rid]] <- list(stops = tr$stops, trip_ids = tid, non_overtaking = TRUE,
                            departures_by_stop = as.list(tr$times))
    arrs[[tid]] <- deps[[tid]] <- tr$times
    for (id in tr$stops) routes[[id]] <- c(routes[[id]], rid)
  }
  list(stop_ids = ids, idx_to_stop = ids, stop_to_idx = stop_to_idx,
       footpaths = footpaths, stop_to_routes = routes, patterns = patterns,
       trip_arrs = arrs, trip_deps = deps)
}

# Literal repeated edge relaxation independent of the production heap,
# and exhaustive boarding/alighting pairs independent of route scanning.
literal_labels <- function(net, origin, start, rounds) {
  ids <- net$stop_ids; n <- length(ids)
  close_walks <- function(labels) {
    for (pass in seq_len(n)) {
      before <- labels
      for (i in seq_len(n)) {
        for (fp in net$footpaths[[ids[i]]]) {
          v <- net$stop_to_idx[[fp$to_stop]]
          labels[v] <- min(labels[v], labels[i] + fp$duration_sec)
        }
      }
      if (identical(before, labels)) break
    }
    labels
  }
  labels <- rep(Inf, n); labels[net$stop_to_idx[[origin]]] <- start
  rows <- list(close_walks(labels))
  for (k in seq_len(rounds)) {
    previous <- rows[[k]]; labels <- previous
    for (pattern in net$patterns) {
      for (tid in pattern$trip_ids) {
        for (i in seq_along(pattern$stops)) {
          u <- net$stop_to_idx[[pattern$stops[i]]]
          if (previous[u] <= net$trip_deps[[tid]][i] && i < length(pattern$stops)) {
            for (j in seq.int(i + 1L, length(pattern$stops))) {
              v <- net$stop_to_idx[[pattern$stops[j]]]
              labels[v] <- min(labels[v], net$trip_arrs[[tid]][j])
            }
          }
        }
      }
    }
    rows[[k + 1L]] <- close_walks(labels)
  }
  rows
}

expected_frontier <- function(rows, target) {
  values <- vapply(rows, function(x) x[target], numeric(1L))
  # Walk-only and one vehicle have zero transfers; retain the faster one.
  values <- c(min(values[1L:2L]), values[-(1L:2L)])
  keep <- is.finite(values) & vapply(seq_along(values), function(i) {
    i == 1L || values[i] < min(values[seq_len(i-1L)])
  }, logical(1L))
  list(arrival = values[keep], transfers = which(keep) - 1L)
}

validate_journey <- function(net, res, origin, target, start) {
  stop <- origin; time <- start; boardings <- 0L
  for (leg in res$legs) {
    if (!identical(leg$from_stop, stop)) return(FALSE)
    if (identical(leg$type, "walk")) {
      found <- any(vapply(net$footpaths[[stop]], function(fp) {
        identical(fp$to_stop, leg$to_stop) && fp$duration_sec == leg$duration_sec
      }, logical(1L)))
      if (!found) return(FALSE)
      time <- time + leg$duration_sec
    } else if (identical(leg$type, "trip")) {
      pattern <- net$patterns[[leg$route_id]]
      i <- match(stop, pattern$stops); j <- match(leg$to_stop, pattern$stops)
      if (is.na(i) || is.na(j) || i >= j || leg$board_time < time ||
          net$trip_deps[[leg$trip_id]][i] != leg$board_time ||
          net$trip_arrs[[leg$trip_id]][j] != leg$alight_time) return(FALSE)
      time <- leg$alight_time; boardings <- boardings + 1L
    } else return(FALSE)
    stop <- leg$to_stop
  }
  identical(stop, target) && time == gtfs_time_to_seconds(res$arrival_time) &&
    max(0L, boardings - 1L) == res$transfers
}

check_query <- function(net, origin, target, start, rounds) {
  expected <- expected_frontier(literal_labels(net, origin, start, rounds),
                                net$stop_to_idx[[target]])
  actual <- polaris_raptor(net, origin, target, start, rounds)
  arrivals <- vapply(actual, function(x) gtfs_time_to_seconds(x$arrival_time), numeric(1L))
  transfers <- vapply(actual, function(x) x$transfers, integer(1L))
  identical(as.numeric(arrivals), as.numeric(expected$arrival)) &&
    identical(transfers, expected$transfers) &&
    all(vapply(actual, function(x) validate_journey(net, x, origin, target, start), logical(1L)))
}

ids <- LETTERS[1:8]
cases <- list(
  list(net = make_walk_net(ids, list(list("A","B",3),list("B","C",4))), from="A", to="C"),
  list(net = make_walk_net(ids, list(list("A","B",3),list("B","C",4)),
               list(list(stops=c("C","D"),times=c(20,30)))), from="A", to="D"),
  list(net = make_walk_net(ids, list(list("B","C",2),list("C","D",3),list("E","F",1),list("F","G",2)),
               list(list(stops=c("A","B"),times=c(10,20)),list(stops=c("D","E"),times=c(25,30)))),
       from="A", to="G"),
  list(net = make_walk_net(ids, list(list("A","B",0),list("B","A",0),list("B","C",0),
               list("A","C",9))), from="A", to="C"),
  list(net = make_walk_net(ids, list()), from="A", to="A"),
  list(net = make_walk_net(ids, list(list("B","C",0))), from="A", to="C"),
  list(net = make_walk_net(ids, list(list("A","D",40)), list(list(stops=c("A","D"),times=c(10,20)))),
       from="A", to="D")
)
observed <- vapply(cases, function(c) check_query(c$net,c$from,c$to,0,3L), logical(1L))
cat(sprintf("[WALK] literal closure and journey checks: %s\n", paste(observed,collapse=",")))
assert_true(all(observed), "Walk chains, zero cycles, no path, walk-only and faster direct itinerary")

# Structured cyclic directed controls: different initial readiness, weighted
# arcs and timetable round counts. Every returned witness is replayed.
for (seed in seq_len(24L)) {
  walks <- list()
  for (i in seq_along(ids)) for (j in seq_along(ids)) {
    if (i != j && (i * 7L + j * 11L + seed * 3L) %% 7L < 2L)
      walks <- c(walks,list(list(ids[i],ids[j],(i+j+seed) %% 6L)))
  }
  net <- make_walk_net(ids, walks, list(list(stops=c("A","D","F"),times=c(10,16,24)),
                                       list(stops=c("C","E","H"),times=c(18,26,35))))
  for (start in c(0,8,17)) for (k in 1:3)
    assert_true(check_query(net,"A","H",start,k), "Mixed directed graph literal frontier and witness")
}
cat("[WALK] 216 independent mixed frontier and witness controls passed.\n")

# Structural work on a reverse-listed directed chain. The independent
# repeated-relaxation oracle requires repeated passes in this order;
# the heap closure settles each reachable stop and scans each edge once.
chain_ids <- rev(sprintf("N%03d", seq_len(256L)))
chain_edges <- lapply(seq_len(255L), function(i)
  list(sprintf("N%03d", i), sprintf("N%03d", i+1L), 1))
chain <- make_walk_net(chain_ids, chain_edges)
work <- new.env(parent=emptyenv()); work$settled <- 0L; work$relaxations <- 0L
initial <- rep(Inf, length(chain_ids)); origin <- chain$stop_to_idx[["N001"]]
initial[origin] <- 0
closed <- raptor_walk_closure(chain, initial, vector("list", length(chain_ids)), origin, 1L, work)
expected <- literal_labels(chain, "N001", 0, 1L)[[1L]]
assert_true(identical(closed$labels, expected), "Heap closure matches reverse-chain literal distances")
assert_equal(work$settled, 256L, "Each chain stop settled once")
assert_equal(work$relaxations, 255L, "Each directed chain edge scanned once")
cat(sprintf("[WALK] chain settled=%d relaxations=%d\n", work$settled, work$relaxations))
