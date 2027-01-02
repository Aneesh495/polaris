# Polaris Map Matching: Numerically Stable Log-Space Viterbi Trellis Decoder
# Dynamic programming trellis finding Maximum A Posteriori (MAP) road state sequence

#' Compute Network Distance Between Two Candidate Projections
#'
#' @param graph Base polaris_graph
#' @param cand1 Candidate record at t-1 (edge_id, source, target, fraction)
#' @param cand2 Candidate record at t (edge_id, source, target, fraction)
#' @return Routing distance in meters
compute_candidate_network_distance <- function(graph, cand1, cand2) {
  e1 <- graph$get_edge(cand1$edge_id)
  e2 <- graph$get_edge(cand2$edge_id)
  f1 <- cand1$fraction
  f2 <- cand2$fraction
  # Direct movement within the same segment is one candidate, not a
  # substitute for the shortest directed network route.
  best <- Inf
  if (cand1$edge_id == cand2$edge_id && (f2 >= f1 || !e1$oneway)) {
    best <- abs(f2 - f1) * e1$distance
  }
  # Each projected point can depart/arrive through the appropriate endpoint.
  # An exact junction endpoint requires no traversal against a one-way link.
  exits <- list(list(node=e1$target, cost=(1-f1)*e1$distance))
  if (!e1$oneway || f1 == 0) {
    exits[[length(exits)+1L]] <- list(node=e1$source, cost=f1*e1$distance)
  }
  entries <- list(list(node=e2$source, cost=f2*e2$distance))
  if (!e2$oneway || f2 == 1) {
    entries[[length(entries)+1L]] <- list(node=e2$target, cost=(1-f2)*e2$distance)
  }
  for (exit in exits) for (entry in entries) {
    partial <- exit$cost + entry$cost
    if (partial >= best) next
    if (exit$node == entry$node) {
      best <- partial
    } else {
      route <- polaris_dijkstra(graph, source_id=exit$node, target_id=entry$node,
                                 metric="distance")
      if (route$status == "OK") best <- min(best, partial + route$total_distance)
    }
  }
  best
}

#' Log-Space Viterbi Trellis Decoder
#'
#' Evaluates the dynamic programming trellis over temporal layers of candidate states,
#' returning the globally optimal sequence of road segments maximizing joint posterior.
#'
#' @param graph Base polaris_graph
#' @param trellis_candidates List of length T, each containing list of candidate records
#' @param gps_coords List of polaris_coordinate objects of length T
#' @param gps_bearings Numeric vector of vehicle headings (optional)
#' @param timestamps Numeric vector of timestamps (optional)
#' @param sigma Measurement error std dev (default 4.07m)
#' @param beta Transition scale parameter (default 3.0m)
#' @return List with observation-aligned optimal_path (NULL for gaps), log_likelihood,
#'   matched_edges and separate feasible segments with original point_indices
#' @export
viterbi_trellis_decode <- function(graph, trellis_candidates, gps_coords,
                                   gps_bearings = NULL,
                                   timestamps = NULL,
                                   sigma = DEFAULT_GPS_SIGMA,
                                   beta = DEFAULT_TRANSITION_BETA) {
  T_steps <- length(trellis_candidates)
  empty_result <- list(optimal_path = list(), log_likelihood = -Inf,
                       matched_edges = character(0), segments = list())
  if (T_steps == 0L) return(empty_result)
  if (!is.null(timestamps)) timestamps <- as.numeric(timestamps)

  # Each layer holds the score of a real connected prefix. An impossible
  # transition is negative infinity, not a merely unlikely transition.
  V <- vector("list", T_steps)
  B <- vector("list", T_steps)
  optimal_seq <- vector("list", T_steps)
  segments <- list()
  segment_start <- 0L
  total_score <- 0.0

  finish_segment <- function(last) {
    if (segment_start == 0L) return(invisible(NULL))
    indices <- seq.int(segment_start, last)
    idx <- which.max(V[[last]])
    score <- V[[last]][idx]
    chosen <- vector("list", length(indices))
    for (k in rev(seq_along(indices))) {
      t <- indices[k]
      chosen[[k]] <- trellis_candidates[[t]][[idx]]
      optimal_seq[[t]] <<- chosen[[k]]
      if (k > 1L) idx <- B[[t]][idx]
    }
    edges <- vapply(chosen, function(cand) cand$edge_id, character(1))
    # Remove adjacent duplicates within this connected segment only.
    edges <- edges[c(TRUE, edges[-1L] != edges[-length(edges)])]
    segments[[length(segments)+1L]] <<- list(
      point_indices = indices, optimal_path = chosen, matched_edges = edges,
      log_likelihood = score)
    total_score <<- total_score + score
    segment_start <<- 0L
    invisible(NULL)
  }

  for (t in seq_len(T_steps)) {
    cands <- trellis_candidates[[t]]
    bearing <- if (!is.null(gps_bearings) && length(gps_bearings) >= t) gps_bearings[t] else NULL
    emissions <- vapply(cands, function(cand) emission_log_prob_with_heading(
      cand$distance_meters, gps_bearing = bearing, road_bearing = cand$road_bearing,
      is_oneway = cand$oneway, sigma = sigma), numeric(1))
    emissions[!is.finite(emissions)] <- -Inf

    if (!any(is.finite(emissions))) {
      finish_segment(t-1L)
      next
    }
    if (segment_start == 0L) {
      segment_start <- t
      V[[t]] <- emissions
      B[[t]] <- integer(length(cands))
      next
    }

    # A supplied but invalid elapsed-time measurement cannot license a
    # transition. Finalize the previous prefix before scoring this layer.
    dt <- if (!is.null(timestamps) && length(timestamps) >= t) {
      timestamps[t] - timestamps[t-1L]
    } else NA_real_
    if (!is.null(timestamps) && (!is.finite(dt) || dt <= 0)) {
      finish_segment(t-1L)
      segment_start <- t
      V[[t]] <- emissions
      B[[t]] <- integer(length(cands))
      next
    }

    prev <- trellis_candidates[[t-1L]]
    d_gc <- haversine_distance(gps_coords[[t-1L]]$lat, gps_coords[[t-1L]]$lon,
                               gps_coords[[t]]$lat, gps_coords[[t]]$lon)
    scores <- rep(-Inf, length(cands))
    back <- integer(length(cands))
    for (j in which(is.finite(emissions))) {
      for (i in which(is.finite(V[[t-1L]]))) {
        distance <- compute_candidate_network_distance(graph, prev[[i]], cands[[j]])
        log_tr <- if (!is.null(timestamps)) {
          transition_log_prob_temporal(distance, d_gc, dt=dt, beta=beta)
        } else {
          transition_log_prob(distance, d_gc, beta=beta)
        }
        score <- V[[t-1L]][i] + log_tr + emissions[j]
        if (is.finite(score) && score > scores[j]) {
          scores[j] <- score
          back[j] <- i
        }
      }
    }

    if (!any(is.finite(scores))) {
      # No feasible extension: finalize the maximal connected prefix and
      # restart from independent emissions at the present observation.
      finish_segment(t-1L)
      segment_start <- t
      V[[t]] <- emissions
      B[[t]] <- integer(length(cands))
    } else {
      V[[t]] <- scores
      B[[t]] <- back
    }
  }
  finish_segment(T_steps)
  if (length(segments) == 0L) return(empty_result)

  list(optimal_path = optimal_seq, log_likelihood = total_score,
       matched_edges = unlist(lapply(segments, function(s) s$matched_edges), use.names=FALSE),
       segments = segments)
}
