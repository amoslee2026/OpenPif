# Timing-first guard for optimize_netlist -area.
# Run area optimization only when pre-opt setup slack is known and >= 0;
# keep it only if post-opt setup slack remains >= 0, otherwise restore the snapshot.
proc area_slack_max {} {
  set paths [get_timing_paths -delay_type max -max_paths 1 -nworst 1]
  if {[sizeof_collection $paths] == 0} { return "" }
  set worst ""
  foreach s [get_attribute $paths slack] {
    if {[string is double -strict $s] && ($worst eq "" || $s < $worst)} { set worst $s }
  }
  return $worst
}

proc area_opt_safe {top} {
  file mkdir netlist
  set pre ""
  if {[catch {set pre [area_slack_max]} e]} {
    puts "INFO-AREA: skip area opt (pre-slack query failed: $e)"
    return 0
  }
  if {$pre eq "" || ![string is double -strict $pre] || $pre < 0.0} {
    puts "INFO-AREA: skip area opt (pre-slack=$pre < 0 or unknown)"
    return 0
  }
  set snap "netlist/${top}.pre_area.ddc"
  if {[catch {write -format ddc -hierarchy -output $snap} e]} {
    puts "INFO-AREA: skip area opt (snapshot failed: $e)"
    return 0
  }
  puts "INFO-AREA: pre-slack=$pre run optimize_netlist -area"
  if {[catch {optimize_netlist -area} e]} {
    puts "INFO-AREA: optimize_netlist -area failed: $e; restoring"
    catch {remove_design -all}
    catch {read_ddc $snap}
    catch {current_design $top}
    return 0
  }
  set post ""
  catch {set post [area_slack_max]}
  if {$post eq "" || ![string is double -strict $post] || $post < 0.0} {
    puts "INFO-AREA: post-slack=$post violates timing; restoring pre-area ddc"
    catch {remove_design -all}
    catch {read_ddc $snap}
    catch {current_design $top}
    catch {set_verification_top}
    puts "INFO-AREA: restored pre-area ddc (slack=$pre)"
  } else {
    puts "INFO-AREA: area opt kept (slack $pre -> $post)"
  }
  return 0
}
