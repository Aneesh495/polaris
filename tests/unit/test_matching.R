# Unit Tests: GPS Map Matching, Kalman Filtering, and Viterbi Trellis Decoding

# Test 1: Kalman Filter Noise Reduction & Outlier Flagging
set.seed(123)
n_pts <- 25
true_lats <- seq(37.75, 37.77, length.out = n_pts)
true_lons <- seq(-122.45, -122.43, length.out = n_pts)
timestamps <- seq(0, by = 5, length.out = n_pts)

# Add Gaussian noise (~15 meters std dev)
noisy_lats <- true_lats + rnorm(n_pts, mean = 0, sd = 0.00015)
noisy_lons <- true_lons + rnorm(n_pts, mean = 0, sd = 0.00015)

# Insert an obvious multipath outlier at point 15
noisy_lats[15] <- noisy_lats[15] + 0.005 # ~550m spike

kf_res <- polaris_kalman_filter(noisy_lats, noisy_lons, timestamps, gps_noise_sigma = 5.0)
assert_equal(nrow(kf_res), n_pts, "Kalman filter output rows match input")
assert_true(kf_res$is_outlier[15], "Point 15 must be flagged as innovation outlier")

# Test 2: Emission Probability Monotonicity
e0 <- emission_log_prob_gaussian(0.0, sigma = 4.0)
e5 <- emission_log_prob_gaussian(5.0, sigma = 4.0)
e20 <- emission_log_prob_gaussian(20.0, sigma = 4.0)

assert_true(e0 > e5, "Emission log prob at 0m must be strictly greater than at 5m")
assert_true(e5 > e20, "Emission log prob at 5m must be strictly greater than at 20m")

# Test 3: Transition Probability Discrepancy Penalty
t_exact <- transition_log_prob(route_distance = 100.0, great_circle_distance = 100.0)
t_detour <- transition_log_prob(route_distance = 250.0, great_circle_distance = 100.0)
assert_true(t_exact > t_detour, "Matching route distance has higher transition probability than detour")

# Test 4: End-to-End Viterbi Map Matcher on Known Corridor
# Build a corridor graph: n1 -> n2 -> n3 -> n4
corr_g <- polaris_graph()
corr_g$add_node("n1", 37.750, -122.450)
corr_g$add_node("n2", 37.755, -122.450)
corr_g$add_node("n3", 37.760, -122.450)
corr_g$add_node("n4", 37.765, -122.450)

# Also add an erroneous parallel street 50m to the west: p1 -> p2 -> p3 -> p4
corr_g$add_node("p1", 37.750, -122.451)
corr_g$add_node("p2", 37.755, -122.451)
corr_g$add_node("p3", 37.760, -122.451)
corr_g$add_node("p4", 37.765, -122.451)

corr_g$add_edge("corr_1", "n1", "n2", distance = 555.0, oneway = TRUE)
corr_g$add_edge("corr_2", "n2", "n3", distance = 555.0, oneway = TRUE)
corr_g$add_edge("corr_3", "n3", "n4", distance = 555.0, oneway = TRUE)

corr_g$add_edge("par_1", "p1", "p2", distance = 555.0, oneway = TRUE)
corr_g$add_edge("par_2", "p2", "p3", distance = 555.0, oneway = TRUE)
corr_g$add_edge("par_3", "p3", "p4", distance = 555.0, oneway = TRUE)

corr_g$build_csr()

# Generate noisy GPS trace along corridor n1 -> n2 -> n3 -> n4 with slight eastern bias
trace_df <- data.frame(
  lat = c(37.751, 37.753, 37.757, 37.759, 37.762, 37.764),
  lon = c(-122.4499, -122.4501, -122.4498, -122.4502, -122.4500, -122.4499),
  timestamp = c(10, 20, 30, 40, 50, 60),
  bearing = c(0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
)

match_result <- polaris_map_match(corr_g, trace_df, search_radius_meters = 150.0)
assert_equal(match_result$status, "SUCCESS", "Map matching must succeed")
assert_equal(length(match_result$matched_points), 6L, "All 6 pings must be snapped")

# The matched edge sequence must be corr_1 -> corr_2 -> corr_3
assert_true("corr_1" %in% match_result$matched_edges, "corr_1 must be matched")
assert_true("corr_2" %in% match_result$matched_edges, "corr_2 must be matched")
assert_true("corr_3" %in% match_result$matched_edges, "corr_3 must be matched")
assert_true(!("par_1" %in% match_result$matched_edges), "Parallel road must not be matched")

# Independent two-road tree: the only cross-road connection is their common
# source. Enumerate direction flags and exact projection fractions. The old
# exit-through-target/enter-through-source shortcut incorrectly treats
# a bidirectional road as one-way in this calculation.
failures <- character()
checks <- 0L
for (one_a in c(FALSE, TRUE)) for (one_b in c(FALSE, TRUE)) {
  tree <- polaris_graph()
  tree$add_node("j", 0, 0)
  tree$add_node("a", 0, 0.001)
  tree$add_node("b", 0.002, 0)
  tree$add_edge("a-road", "j", "a", distance = 100, oneway = one_a)
  tree$add_edge("b-road", "j", "b", distance = 200, oneway = one_b)
  tree$build_csr()
  for (f in c(0, 0.1, 0.5, 1)) for (g in c(0, 0.25, 0.7, 1)) {
    a <- list(edge_id = "a-road", fraction = f)
    b <- list(edge_id = "b-road", fraction = g)
    cases <- list(
      list(a,b,if (!one_a || f == 0) f*100+g*200 else Inf),
      list(b,a,if (!one_b || g == 0) g*200+f*100 else Inf),
      list(a,list(edge_id="a-road",fraction=g),if (!one_a || g>=f) abs(g-f)*100 else Inf))
    for (case in cases) {
      got <- compute_candidate_network_distance(tree, case[[1]], case[[2]])
      expected <- case[[3]]
      checks <- checks + 1L
      if (!isTRUE(all.equal(got, expected, tolerance=1e-10)))
        failures <- c(failures, sprintf("got %.2f want %.2f at %.2f/%.2f",got,expected,f,g))
    }
  }
}
cat(sprintf("Partial directed edge distance: %d / %d mismatches; %s\n",
            length(failures), checks, paste(head(failures,4),collapse="; ")))
assert_true(length(failures)==0L,"Projection distance must use every legal endpoint")


# A one-layer trellis contains emissions only; no transition is necessary.
# Compare the selected state against an explicitly enumerated emission oracle.
gps <- polaris_coordinate(37.751, -122.450)
candidates <- find_candidate_segments(corr_g, gps$lat, gps$lon,
                                     gps_bearing=0, max_radius_meters=150,
                                     max_candidates=8L)
assert_true(length(candidates)>1L,"Singleton test requires competing road states")
scores <- vapply(candidates,function(cand)
  emission_log_prob_with_heading(cand$distance_meters, gps_bearing=0,
                                 road_bearing=cand$road_bearing,
                                 is_oneway=cand$oneway, sigma=4.07),numeric(1))
single <- tryCatch(viterbi_trellis_decode(corr_g,list(candidates),list(gps),
                                         gps_bearings=0,sigma=4.07),
                   error=function(e) e)
assert_true(!inherits(single,"error"),"Single-layer trellis must not attempt a nonexistent transition")
assert_equal(length(single$optimal_path),1L,"One candidate must be selected")
assert_equal(single$optimal_path[[1L]]$edge_id,candidates[[which.max(scores)]]$edge_id,
             "Singleton selects maximal emission")
assert_true(isTRUE(all.equal(single$log_likelihood,max(scores),tolerance=1e-12)),
            "Singleton likelihood equals maximum emission")
empty <- viterbi_trellis_decode(corr_g,list(list()),list(gps))
assert_equal(length(empty$optimal_path),0L,"No-candidate singleton has no path")
assert_true(identical(empty$log_likelihood,-Inf),"No-candidate likelihood is negative infinity")

one_ping <- polaris_map_match(corr_g,trace_df[1L,,drop=FALSE],search_radius_meters=150)
assert_equal(one_ping$status,"SUCCESS","Public matcher accepts one ping")
assert_equal(length(one_ping$matched_points),1L,"Public singleton yields one projected point")
assert_equal(one_ping$matched_points[[1L]]$edge_id,"corr_1","Singleton projects to correct road")
gapped <- trace_df[c(1L,3L,5L),,drop=FALSE]
gapped$timestamp <- c(1,500,1000)
gap_result <- polaris_map_match(corr_g,gapped,search_radius_meters=150,max_gap_seconds=120)
assert_equal(gap_result$status,"SUCCESS","Temporal gaps can yield singleton segments")
assert_equal(length(gap_result$matched_points),3L,"All independent singleton segments retained")
assert_equal(vapply(gap_result$matched_points,function(p) p$edge_id,character(1)),
             c("corr_1","corr_2","corr_3"),"Every singleton projects independently")
cat("Singleton map matching: exact emission, no candidate, public single ping and three separated pings passed\n")


# Missing evidence is a break in a trajectory, not a reason to discard
# every later observation or to fabricate a road between components.
gps_a <- polaris_coordinate(37.751,-122.450)
gps_b <- polaris_coordinate(37.757,-122.450)
gps_remote <- polaris_coordinate(37.757,-122.451)
a <- Filter(function(x) x$edge_id=="corr_1",
            find_candidate_segments(corr_g,gps_a$lat,gps_a$lon,max_radius_meters=100))[[1L]]
b <- Filter(function(x) x$edge_id=="corr_2",
            find_candidate_segments(corr_g,gps_b$lat,gps_b$lon,max_radius_meters=100))[[1L]]
remote <- Filter(function(x) x$edge_id=="par_2",
                 find_candidate_segments(corr_g,gps_remote$lat,gps_remote$lon,max_radius_meters=100))[[1L]]
gap <- viterbi_trellis_decode(corr_g,list(list(a),list(),list(b)),
                              list(gps_a,gps_a,gps_b))
assert_equal(length(gap$optimal_path),3L,"Candidate-free layer must retain observation slots")
assert_true(is.null(gap$optimal_path[[2L]]),"Missing observation is an explicit NULL")
assert_equal(length(gap$segments),2L,"Candidate-free layer splits paths")
assert_equal(gap$segments[[1L]]$point_indices,1L,"First segment original index")
assert_equal(gap$segments[[2L]]$point_indices,3L,"Second segment original index")
assert_equal(gap$optimal_path[[3L]]$edge_id,"corr_2","Later segment is recovered")
expected_gap <- emission_log_prob_gaussian(a$distance_meters)+emission_log_prob_gaussian(b$distance_meters)
assert_true(isTRUE(all.equal(gap$log_likelihood, expected_gap,tolerance=1e-12)),
            "Missing layer has no artificial transition probability")
disjoint <- viterbi_trellis_decode(corr_g,list(list(a),list(remote)),list(gps_a,gps_remote))
assert_equal(length(disjoint$segments),2L,"Disconnected road components cannot form one MAP path")
assert_equal(disjoint$segments[[2L]]$matched_edges,"par_2","Disconnected result is separate")
too_fast <- viterbi_trellis_decode(corr_g,list(list(a),list(b)),list(gps_a,gps_b),
                                   timestamps=c(0,1))
assert_equal(length(too_fast$segments),2L,"Physically impossible temporal path splits")
assert_true(identical(transition_log_prob(Inf,1),-Inf),"Impossible transition is zero probability")
assert_true(identical(transition_log_prob_temporal(1000,100,1),-Inf),
            "Impossible speed is zero probability")

# Public path uses original observation positions, including a remote miss.
gap_trace <- data.frame(lat=c(37.751,38.0,37.757),lon=c(-122.450,-122.450,-122.450),
                        timestamp=c(0,10,20))
matched_gap <- polaris_map_match(corr_g,gap_trace,search_radius_meters=20)
assert_equal(length(matched_gap$matched_points),2L,"Public matcher retains both valid sides")
assert_equal(vapply(matched_gap$matched_points,function(x) x$ping_index,integer(1)),
             c(1L,3L),"Original source observation indices retained")
assert_equal(vapply(matched_gap$matched_points,function(x) x$segment_id,integer(1)),
             c(1L,2L),"Unconnected output has explicit segment identity")
assert_equal(length(matched_gap$segments),2L,"Public segment metadata is explicit")
only_miss <- polaris_map_match(corr_g,gap_trace[2L,,drop=FALSE],search_radius_meters=20)
assert_equal(only_miss$status,"NO_MATCH","No candidate is not successful")
assert_true(identical(only_miss$log_likelihood,-Inf),"No-match likelihood is not zero")

# A connected pair with known unique route retains its original joint
# likelihood and is not split merely because a lower-scoring alternative exists.
connected <- viterbi_trellis_decode(corr_g,list(list(a),list(b)),list(gps_a,gps_b))
assert_equal(length(connected$segments),1L,"Reachable pair remains one segment")
d_route <- compute_candidate_network_distance(corr_g,a,b)
d_gc <- haversine_distance(gps_a$lat,gps_a$lon,gps_b$lat,gps_b$lon)
joint <- expected_gap+transition_log_prob(d_route,d_gc)
assert_true(isTRUE(all.equal(connected$log_likelihood,joint,tolerance=1e-12)),
            "Connected joint likelihood is unchanged")
cat("Segmented Viterbi: missing layer, disconnection, impossible speed, source indices and connected likelihood passed\n")


# Untimed GPS pings have ordering but no elapsed-second measurements.
# An arbitrary synthetic one-second interval must not create a speed limit.
untimed <- data.frame(lat=c(37.751,37.757),lon=c(-122.450,-122.450))
timed <- transform(untimed,timestamp=c(0,30))
untimed_result <- polaris_map_match(corr_g,untimed,search_radius_meters=20)
timed_result <- polaris_map_match(corr_g,timed,search_radius_meters=20)
assert_equal(length(untimed_result$segments),1L,"No timestamp: do not invent an impossible speed")
assert_equal(length(timed_result$segments),1L,"Measured feasible speed remains connected")
assert_equal(untimed_result$matched_edges,timed_result$matched_edges,"Untimed and feasible timed road path")
assert_true(isTRUE(all.equal(untimed_result$log_likelihood,timed_result$log_likelihood,tolerance=1e-12)),
            "Untimed inference uses the spatial transition density")

# An explicit invalid clock is not an untimed trace: split at every
# untrusted interval and keep independently matchable observations.
for (clock in list(c(10,10), c(10,9), c(NA_real_,30),
                   c(0,Inf), c(Inf,Inf), c(0,NA_real_))) {
  bad <- tryCatch(viterbi_trellis_decode(corr_g,list(list(a),list(b)),
                                         list(gps_a,gps_b),timestamps=clock),
                  error=function(e) e)
  assert_true(!inherits(bad,"error"),"Invalid measured interval cannot throw")
  assert_equal(length(bad$segments),2L,"Invalid measured interval cannot imply continuity")
  assert_equal(bad$segments[[1L]]$point_indices,1L,"First source index retained")
  assert_equal(bad$segments[[2L]]$point_indices,2L,"Second source index retained")
  assert_true(isTRUE(all.equal(bad$log_likelihood,expected_gap,tolerance=1e-12)),
              "Independent emissions only across invalid clock")
}
clock_trace <- trace_df
clock_trace$timestamp <- c(0,30,NA,90,120,120)
for (filter in c(FALSE,TRUE)) {
  broken <- tryCatch(polaris_map_match(corr_g,clock_trace,search_radius_meters=150,
                                       use_kalman=filter),error=function(e) e)
  assert_true(!inherits(broken,"error"),"Public matcher handles missing/decreasing timestamps")
  assert_equal(length(broken$matched_points),6L,"Every spatially valid ping retained")
  assert_equal(lapply(broken$segments,function(seg) seg$point_indices),
               list(1:2,3L,4:5,6L),"Kalman must not bridge invalid measured intervals")
}
# Without timestamps the public filter option may not invent seconds or
# a heading. Independently compare the no-filter spatial result.
untimed_filtered <- polaris_map_match(corr_g,untimed,search_radius_meters=20,use_kalman=TRUE)
assert_equal(untimed_filtered$segments,untimed_result$segments,
             "Untimed trace must stay spatial even when requesting a kinematic filter")
cat("Clock validity: six malformed intervals, filter reset at every boundary, untimed spatial inference\n")

# POSIXct subtraction can produce a difftime in minutes rather than
# seconds. The exported filter promises epoch seconds in either form.
latitudes <- c(37.751,37.752,37.753)
longitudes <- rep(-122.450,3)
epoch_seconds <- c(0,120,240)
clock_numeric <- polaris_kalman_filter(latitudes,longitudes,epoch_seconds)
clock_posix <- polaris_kalman_filter(latitudes,longitudes,
  as.POSIXct(epoch_seconds,origin="1970-01-01",tz="UTC"))
assert_true(isTRUE(all.equal(clock_numeric,clock_posix,tolerance=1e-12)),
            "POSIXct and numeric clocks must produce identical states")
expected_speed <- abs(latitudes[2L]-latitudes[1L])*pi/180*EARTH_RADIUS_MEAN/120
assert_true(isTRUE(all.equal(clock_posix$speed_mps[1L],expected_speed,tolerance=1e-10)),
            "Initial velocity is metres per actual second")

# A positive measured interval is not an arbitrary minimum duration.
tiny_lats <- c(37.751,37.751000001)
tiny <- polaris_kalman_filter(tiny_lats,rep(-122.450,2),c(0,0.001))
expected_tiny <- abs(diff(tiny_lats))*pi/180*EARTH_RADIUS_MEAN/0.001
assert_true(isTRUE(all.equal(tiny$speed_mps[1L],as.numeric(expected_tiny),tolerance=1e-10)),
            "Positive sub-second interval preserves measured velocity")
for (bad in list(c(0,0),c(1,0),c(0,Inf),c(0,NA),0)) {
  failure <- tryCatch(polaris_kalman_filter(tiny_lats,rep(-122.450,2),bad),
                      error=function(e) e)
  assert_true(inherits(failure,"error"),"Standalone kinematic inference rejects invalid time intervals")
}
cat("Kalman clock units: numeric/POSIXct agreement, sub-second velocity and five invalid intervals\n")

# When measurement variance is tiny relative to the initial velocity
# uncertainty, K rounds to one. The covariance must still retain the
# measurement noise and prior position uncertainty instead of collapsing.
sigma <- 1e-8
rvar <- sigma^2
innovation <- 3*sigma
north_m <- c(0,1,2+innovation)
metric_lats <- north_m / EARTH_RADIUS_MEAN * 180/pi
tiny_cov <- polaris_kalman_filter(metric_lats,rep(0,3),c(0,1,2),
  gps_noise_sigma=sigma,accel_noise_sigma=0,outlier_threshold_nis=4)
# Scalar one-axis reference: for the first prediction P=[100+r,100;100,100].
# Its posterior position/cross/velocity entries are
# r*(100+r)/(100+2r), r*100/(100+2r), 200*r/(100+2r)
# without subtracting nearly equal numbers. The next predicted variance
# is their weighted sum, yielding this second-update gain and NIS.
pred_var <- rvar*(500+rvar)/(100+2*rvar)
expected_nis <- innovation^2/(pred_var+rvar)
expected_correction <- innovation*pred_var/(pred_var+rvar)
observed <- tiny_cov$lat[3L]*pi/180*EARTH_RADIUS_MEAN-2
assert_true(expected_nis<4 && !tiny_cov$is_outlier[3L],
            "Resolved covariance must not falsely reject the third observation")
assert_true(abs(observed-expected_correction)<1e-12,
            "Third-state correction matches independent stable scalar covariance")
cat("Kalman covariance: retained measurement and initial uncertainty, scalar reference\n")

# On a local equatorial route, crossing the antimeridian is a short
# signed arc, not almost a full lap. The longitude-shifted reference
# trace traverses the same local geometry without crossing the seam.
for (direction in c(1,-1)) {
  seam <- direction*c(179.999,-179.999,-179.997)
  ordinary <- direction*c(0,0.002,0.004)
  seconds <- c(0,20,40)
  across <- polaris_kalman_filter(rep(0,3),seam,seconds)
  reference <- polaris_kalman_filter(rep(0,3),ordinary,seconds)
  expect_speed <- EARTH_RADIUS_MEAN*0.002*pi/180/20
  assert_true(abs(across$speed_mps[1L]-expect_speed)<1e-8,
              "Dateline initialization must use the short equatorial arc")
  assert_true(max(abs(across$speed_mps-reference$speed_mps))<1e-8,
              "Dateline path has the same velocity as a longitude-shifted trace")
  assert_true(all(!across$is_outlier),"Dateline crossing is not a GPS outlier")
  expected_heading <- if(direction==1) 90 else 270
  assert_true(max(abs(across$heading_deg-expected_heading))<1e-8,
              "Short arc preserves east/west heading")
  assert_true(all(across$lon>=-180 & across$lon<180),"Output longitudes remain canonical")
  lon_error <- ((across$lon-seam+180)%%360)-180
  assert_true(max(abs(lon_error))<1e-8,"Local prediction wraps to the observed longitude")
}
cat("Kalman longitude seam: equivalent shifted traces in both directions\n")
