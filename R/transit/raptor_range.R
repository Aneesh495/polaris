# Polaris Public Transit: Range RAPTOR Departure Window Profile Queries
# Computes Pareto-optimal journeys across arbitrary departure time windows

#' Range RAPTOR Profile Query
#'
#' Evaluates RAPTOR queries across an entire departure window (e.g. 07:00 to 09:00),
#' uncovering frequency-based wait times and non-dominated departure options.
#'
#' @param raptor_net polaris_raptor_network object
#' @param origin_stop_id Departure transit stop ID
#' @param target_stop_id Arrival transit stop ID
#' @param start_time_sec Window start in seconds past midnight
#' @param end_time_sec Window end in seconds past midnight
#' @param step_minutes Sampling step interval in minutes (default 10 mins)
#' @param max_rounds Max transfers to explore per query
#' @return List of non-dominated journey profiles across the departure window
#' @export
polaris_range_raptor <- function(raptor_net, origin_stop_id, target_stop_id,
                                 start_time_sec, end_time_sec,
                                 step_minutes = 10L, max_rounds = 4L) {
  step_sec <- as.integer(max(1L, step_minutes) * 60L)
  dep_times <- seq(start_time_sec, end_time_sec, by = step_sec)

  all_itineraries <- list()

  for (dep_t in dep_times) {
    res <- polaris_raptor(
      raptor_net = raptor_net,
      origin_stop_id = origin_stop_id,
      target_stop_id = target_stop_id,
      departure_time_sec = dep_t,
      max_rounds = max_rounds
    )
    if (length(res) > 0) {
      all_itineraries <- c(all_itineraries, res)
    }
  }

  if (length(all_itineraries) == 0L) {
    return(list())
  }

  polaris_profile_frontier(all_itineraries)
}

# Stable sampled profile frontier. Equal triples are all retained because
# dominance requires strict improvement on at least one objective.
polaris_profile_frontier <- function(itineraries) {
  n <- length(itineraries)
  if (n == 0L) return(list())
  dep <- vapply(itineraries, function(x) gtfs_time_to_seconds(x$departure_time), numeric(1L))
  arr <- vapply(itineraries, function(x) gtfs_time_to_seconds(x$arrival_time), numeric(1L))
  transfers <- vapply(itineraries, function(x) x$transfers, numeric(1L))
  if (anyNA(dep) || anyNA(arr) || anyNA(transfers)) stop("Invalid profile objective")

  # The direct vector comparison is cheaper on very small profiles.
  if (n <= 32L) {
    keep <- vapply(seq_len(n), function(i) {
      !any(dep >= dep[i] & arr <= arr[i] & transfers <= transfers[i] &
           (dep > dep[i] | arr < arr[i] | transfers < transfers[i]))
    }, logical(1L))
    return(itineraries[keep])
  }

  # Process later departure groups first. For each transfer count, keep
  # the minimum arrival in previous groups and in the current group.
  # Within a departure group, order by transfers then arrival; duplicates
  # at identical count and arrival are not strict improvements.
  rank <- match(transfers, sort(unique(transfers)))
  nrank <- max(rank)
  prior <- rep(Inf, nrank)
  same <- rep(Inf, nrank)
  keep <- rep(TRUE, n)
  previous_dep <- NULL
  for (i in order(-dep, rank, arr, seq_len(n))) {
    if (!is.null(previous_dep) && dep[i] != previous_dep) {
      prior <- pmin(prior, same)
      same[] <- Inf
    }
    previous_dep <- dep[i]
    r <- rank[i]
    earlier_group <- min(prior[seq_len(r)]) <= arr[i]
    same_count <- same[r] < arr[i]
    fewer_transfers <- r > 1L && min(same[seq_len(r - 1L)]) <= arr[i]
    keep[i] <- !(earlier_group || same_count || fewer_transfers)
    same[r] <- min(same[r], arr[i])
  }
  itineraries[keep]
}
