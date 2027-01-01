# Return the first rank whose departure is not earlier than the query.
# Work counter is optional and is not part of the public itinerary.
raptor_first_departure <- function(departure, threshold, work = NULL) {
  lo <- 1L
  hi <- length(departure) + 1L
  while (lo < hi) {
    mid <- lo + (hi - lo) %/% 2L
    if (!is.null(work)) work$comparisons <- work$comparisons + 1L
    if (departure[mid] < threshold) lo <- mid + 1L else hi <- mid
  }
  if (lo <= length(departure)) as.integer(lo) else 0L
}

# Multi-source shortest-path closure in the walking graph. Labels copied
# from the previous round are already closed, so only new improvements
# need to enter the heap. Parents retain the exact round of their witness.
raptor_walk_closure <- function(net, labels, parents, seeds, round, work = NULL) {
  n <- length(labels)
  queue <- polaris_indexed_pq(initial_capacity = max(1L, min(1024L, n)))
  settled <- rep(FALSE, n)
  improved <- rep(FALSE, n)
  for (i in seeds) {
    if (is.finite(labels[i])) {
      queue$push(as.character(i), labels[i])
      improved[i] <- TRUE
    }
  }
  while (!queue$is_empty()) {
    top <- queue$pop()
    u <- as.integer(top$element)
    if (settled[u]) next
    settled[u] <- TRUE
    if (!is.null(work)) work$settled <- work$settled + 1L
    from <- net$idx_to_stop[u]
    for (fp in net$footpaths[[from]]) {
      v <- net$stop_to_idx[[fp$to_stop]]
      duration <- fp$duration_sec
      if (is.null(v) || length(duration) != 1L || !is.finite(duration) || duration < 0)
        stop("Invalid directed footpath")
      if (!is.null(work)) work$relaxations <- work$relaxations + 1L
      arrival <- labels[u] + duration
      if (arrival < labels[v]) {
        labels[v] <- arrival
        parents[[v]] <- list(type = "walk", from_stop = from, to_stop = fp$to_stop,
                             duration_sec = duration, from_round = round)
        improved[v] <- TRUE
        queue$push(as.character(v), arrival)
      }
    }
  }
  list(labels = labels, parents = parents, improved = improved)
}

# Polaris Public Transit: RAPTOR Round-Based Public Transit Routing
# Multi-criteria Pareto-optimal journey planning: arrival time vs transfer count

#' RAPTOR Multi-Criteria Journey Planning
#'
#' Computes the complete Pareto-optimal frontier of transit itineraries
#' without edge weights, strictly trading off arrival time against transfer count.
#'
#' @param raptor_net polaris_raptor_network object from build_raptor_network()
#' @param origin_stop_id Character identifier of departure transit stop
#' @param target_stop_id Character identifier of destination transit stop
#' @param departure_time_sec Departure time in seconds past midnight (e.g. 28800 for 08:00:00)
#' @param max_rounds Maximum trip legs / rounds to explore (default 4 rounds = 3 transfers)
#' @return List of Pareto-optimal itineraries
#' @export
polaris_raptor <- function(raptor_net, origin_stop_id, target_stop_id,
                           departure_time_sec, max_rounds = 4L) {
  s_orig <- as.character(origin_stop_id)
  s_tgt <- as.character(target_stop_id)

  orig_idx <- raptor_net$stop_to_idx[[s_orig]]
  tgt_idx <- raptor_net$stop_to_idx[[s_tgt]]

  if (is.null(orig_idx)) stop(sprintf("polaris_raptor: origin stop '%s' not found", s_orig))
  if (is.null(tgt_idx)) stop(sprintf("polaris_raptor: target stop '%s' not found", s_tgt))

  n_stops <- length(raptor_net$stop_ids)
  max_k <- as.integer(max(1L, min(8L, max_rounds)))

  # Tau[k, stop_idx]: earliest arrival time at stop in round k
  Tau <- matrix(Inf, nrow = max_k + 1L, ncol = n_stops)
  # Tau_best[stop_idx]: best arrival time across all rounds
  Tau_best <- rep(Inf, n_stops)

  # Parent pointers for path reconstruction
  # parent_info[[k]][[stop_idx]] = list(type='trip'/'walk', from_stop, trip_id, board_time, alight_time)
  parent_info <- vector("list", max_k + 1L)
  for (k in seq_len(max_k + 1L)) {
    parent_info[[k]] <- vector("list", n_stops)
  }

  # Round 0: Origin initialization
  Tau[1L, orig_idx] <- departure_time_sec
  Tau_best[orig_idx] <- departure_time_sec

  # Round zero is the complete reachable walking subgraph.
  closed <- raptor_walk_closure(raptor_net, Tau[1L, ], parent_info[[1L]], orig_idx, 1L)
  Tau[1L, ] <- closed$labels
  Tau_best <- closed$labels
  parent_info[[1L]] <- closed$parents
  marked_stops <- closed$improved

  # Main RAPTOR Rounds
  for (k in 1:max_k) {
    k_curr <- k + 1L
    k_prev <- k

    # Copy previous round arrival times as upper bounds
    Tau[k_curr, ] <- Tau[k_prev, ]
    parent_info[[k_curr]] <- parent_info[[k_prev]]

    # Step 1: Accumulate routes serving any marked stop
    marked_routes <- character(0)
    marked_indices <- which(marked_stops)
    if (length(marked_indices) == 0L) break

    for (s_idx in marked_indices) {
      s_id <- raptor_net$idx_to_stop[s_idx]
      r_ids <- raptor_net$stop_to_routes[[s_id]]
      if (length(r_ids) > 0) {
        marked_routes <- c(marked_routes, r_ids)
      }
    }
    marked_routes <- unique(marked_routes)
    marked_stops[] <- FALSE

    # Step 2: Explore each marked route pattern
    for (r_id in marked_routes) {
      pattern <- raptor_net$patterns[[r_id]]
      p_stops <- pattern$stops
      p_trips <- pattern$trip_ids

      # A single onboard trip suffices only when trip order is monotone
      # at every arrival and departure. Crossing patterns retain one
      # earliest feasible boarding witness per trip instead.
      if (!isTRUE(pattern$non_overtaking)) {
        for (trip_id in p_trips) {
          board_stop <- NULL
          board_time <- 0L
          for (pos in seq_along(p_stops)) {
            p_id <- p_stops[pos]
            p_idx <- raptor_net$stop_to_idx[[p_id]]
            if (!is.null(board_stop)) {
              arr_time <- raptor_net$trip_arrs[[trip_id]][pos]
              if (!is.na(arr_time) && arr_time < min(Tau[k_curr, p_idx], Tau_best[tgt_idx])) {
                Tau[k_curr, p_idx] <- arr_time
                Tau_best[p_idx] <- min(Tau_best[p_idx], arr_time)
                marked_stops[p_idx] <- TRUE
                parent_info[[k_curr]][[p_idx]] <- list(
                  type = "trip", trip_id = trip_id, route_id = r_id,
                  from_stop = board_stop, to_stop = p_id,
                  board_time = board_time, alight_time = arr_time, from_round = k_prev)
              }
            } else {
              dep_time <- raptor_net$trip_deps[[trip_id]][pos]
              if (!is.na(dep_time) && is.finite(Tau[k_prev, p_idx]) &&
                  dep_time >= Tau[k_prev, p_idx]) {
                board_stop <- p_id
                board_time <- dep_time
              }
            }
          }
        }
        next
      }

      curr_trip_id <- NULL
      curr_trip_rank <- Inf
      board_stop_id <- NULL
      board_time_sec <- 0L

      for (pos in seq_along(p_stops)) {
        p_id <- p_stops[pos]
        p_idx <- raptor_net$stop_to_idx[[p_id]]

        # Can we alight from current trip at p_id?
        if (!is.null(curr_trip_id)) {
          arr_time <- raptor_net$trip_arrs[[curr_trip_id]][pos]
          if (arr_time < min(Tau[k_curr, p_idx], Tau_best[tgt_idx])) {
            Tau[k_curr, p_idx] <- arr_time
            Tau_best[p_idx] <- min(Tau_best[p_idx], arr_time)
            marked_stops[p_idx] <- TRUE

            parent_info[[k_curr]][[p_idx]] <- list(
              type = "trip",
              trip_id = curr_trip_id,
              route_id = r_id,
              from_stop = board_stop_id,
              to_stop = p_id,
              board_time = board_time_sec,
              alight_time = arr_time,
              from_round = k_prev
            )
          }
        }

        # Can we board an earlier trip departing p_id at or after Tau[k_prev, p_idx]?
        t_prev_arr <- Tau[k_prev, p_idx]
        if (!is.infinite(t_prev_arr)) {
          departure <- pattern$departures_by_stop[[pos]]
          if (is.null(departure)) {
            # Compatibility for hand-built networks predating the columns.
            departure <- vapply(p_trips, function(t) raptor_net$trip_deps[[t]][pos], numeric(1L))
          }
          rank <- raptor_first_departure(departure, t_prev_arr)
          if (rank != 0L && rank < curr_trip_rank) {
            curr_trip_id <- p_trips[rank]
            curr_trip_rank <- rank
            board_stop_id <- p_id
            board_time_sec <- departure[rank]
          }
        }
      }
    }

    # Step 3: Close directed walking paths without adding a vehicle round.
    closed <- raptor_walk_closure(raptor_net, Tau[k_curr, ], parent_info[[k_curr]],
                                  which(marked_stops), k_curr)
    Tau[k_curr, ] <- closed$labels
    parent_info[[k_curr]] <- closed$parents
    Tau_best <- pmin(Tau_best, closed$labels)
    marked_stops <- closed$improved
  }

  # Step 4: Extract Pareto frontier of itineraries
  itineraries <- list()
  best_arr_so_far <- Inf

  # Walking-only and one vehicle both have zero transfers. Select the
  # faster of these two rows before considering further transfer counts.
  first_row <- if (Tau[1L, tgt_idx] <= Tau[2L, tgt_idx]) 1L else 2L
  candidate_rows <- c(first_row, if (max_k >= 2L) seq.int(3L, max_k + 1L) else integer(0))
  for (k_curr in candidate_rows) {
    arr_k <- Tau[k_curr, tgt_idx]

    if (is.finite(arr_k) && arr_k < best_arr_so_far) {
      best_arr_so_far <- arr_k
      legs <- list()
      curr_stop_id <- s_tgt
      curr_k <- k_curr
      steps <- 0L
      boardings <- 0L
      while (curr_stop_id != s_orig) {
        steps <- steps + 1L
        if (curr_k < 1L || steps > (max_k + 1L) * n_stops)
          stop("Invalid RAPTOR predecessor chain")
        c_idx <- raptor_net$stop_to_idx[[curr_stop_id]]
        p_edge <- parent_info[[curr_k]][[c_idx]]
        if (is.null(p_edge)) stop("Missing RAPTOR journey predecessor")
        curr_stop_id <- p_edge$from_stop
        curr_k <- p_edge$from_round
        p_edge$from_round <- NULL
        if (p_edge$type == "trip") boardings <- boardings + 1L
        legs <- c(list(p_edge), legs)
      }
      itineraries[[length(itineraries) + 1L]] <- list(
        transfers = as.integer(max(0L, boardings - 1L)),
        departure_time = seconds_to_gtfs_time(departure_time_sec),
        arrival_time = seconds_to_gtfs_time(arr_k),
        duration_minutes = (arr_k - departure_time_sec) / 60.0,
        legs = legs
      )
    }
  }

  itineraries
}
