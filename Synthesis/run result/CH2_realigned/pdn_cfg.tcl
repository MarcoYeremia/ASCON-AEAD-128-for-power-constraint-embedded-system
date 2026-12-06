source $::env(SCRIPTS_DIR)/openroad/common/io.tcl
source $::env(SCRIPTS_DIR)/openroad/common/set_global_connections.tcl
set_global_connections

set secondary []
foreach vdd $::env(VDD_NETS) gnd $::env(GND_NETS) {
    if { $vdd != $::env(VDD_NET) } {
        lappend secondary $vdd
        set db_net [[ord::get_db_block] findNet $vdd]
        if { $db_net == "NULL" } {
            set net [odb::dbNet_create [ord::get_db_block] $vdd]
            $net setSpecial
            $net setSigType "POWER"
        }
    }
    if { $gnd != $::env(GND_NET) } {
        lappend secondary $gnd
        set db_net [[ord::get_db_block] findNet $gnd]
        if { $db_net == "NULL" } {
            set net [odb::dbNet_create [ord::get_db_block] $gnd]
            $net setSpecial
            $net setSigType "GROUND"
        }
    }
}

set_voltage_domain -name CORE -power $::env(VDD_NET) -ground $::env(GND_NET) \
    -secondary_power $secondary

set grid_args [list]
if { $::env(PDN_ENABLE_PINS) } {
    lappend grid_args -pins "$::env(PDN_VERTICAL_LAYER) $::env(PDN_HORIZONTAL_LAYER)"
}

define_pdn_grid \
    -name stdcell_grid \
    -starts_with POWER \
    -voltage_domain CORE \
    {*}$grid_args

add_pdn_stripe \
    -grid stdcell_grid \
    -layer $::env(PDN_VERTICAL_LAYER) \
    -width $::env(PDN_VWIDTH) \
    -pitch $::env(PDN_VPITCH) \
    -offset $::env(PDN_VOFFSET) \
    -spacing $::env(PDN_VSPACING) \
    -starts_with POWER

add_pdn_stripe \
    -grid stdcell_grid \
    -layer $::env(PDN_HORIZONTAL_LAYER) \
    -width $::env(PDN_HWIDTH) \
    -pitch $::env(PDN_HPITCH) \
    -offset $::env(PDN_HOFFSET) \
    -spacing $::env(PDN_HSPACING) \
    -starts_with POWER

add_pdn_connect \
    -grid stdcell_grid \
    -layers "$::env(PDN_VERTICAL_LAYER) $::env(PDN_HORIZONTAL_LAYER)"

if { $::env(PDN_ENABLE_RAILS) == 1 } {
    add_pdn_stripe \
        -grid stdcell_grid \
        -layer $::env(PDN_RAIL_LAYER) \
        -width $::env(PDN_RAIL_WIDTH) \
        -followpins

    add_pdn_connect \
        -grid stdcell_grid \
        -layers "$::env(PDN_RAIL_LAYER) $::env(PDN_VERTICAL_LAYER)"
}

proc find_default_via { tech bot_name top_name } {
    set fallback "NULL"
    foreach v [$tech getVias] {
        set b [$v getBottomLayer]
        set t [$v getTopLayer]
        if { $b == "NULL" || $t == "NULL" } {
            continue
        }
        if { [$b getName] == $bot_name && [$t getName] == $top_name } {
            if { [$v isDefault] } {
                return $v
            }
            if { $fallback == "NULL" } {
                set fallback $v
            }
        }
    }
    if { $fallback == "NULL" } {
        error "No dbTechVia found between $bot_name and $top_name"
    }
    return $fallback
}

proc add_west_bridge_post_pdn { net_name y_min_um y_max_um } {
    set block [ord::get_db_block]
    set tech [ord::get_db_tech]
    set dbu [$block getDbUnitsPerMicron]
    set mgrid [$tech getManufacturingGrid]

    set m2 [$tech findLayer "Metal2"]
    set m3 [$tech findLayer "Metal3"]
    set m4 [$tech findLayer "Metal4"]
    set m5 [$tech findLayer "Metal5"]

    set via23 [find_default_via $tech "Metal2" "Metal3"]
    set via34 [find_default_via $tech "Metal3" "Metal4"]
    set via45 [find_default_via $tech "Metal4" "Metal5"]

    set net [$block findNet $net_name]
    if { $net == "NULL" } {
        error "Power net $net_name not found after pdngen"
    }

    set y_min [expr {int(round($y_min_um * $dbu))}]
    set y_max [expr {int(round($y_max_um * $dbu))}]
    set x_bar_min [expr {int(round(0.60 * $dbu))}]
    set x_bar_max [expr {int(round(2.20 * $dbu))}]
    set overlap_x [expr {int(round(1.00 * $dbu))}]
    set dx [expr {int(round(0.30 * $dbu))}]
    set dy [expr {int(round(0.30 * $dbu))}]
    set cx_bar [expr {($x_bar_min + $x_bar_max) / 2}]

    # Find the actual Metal5 stripes created by stdcell_grid inside this pin band
    set m5_stripes [list]
    array set seen {}
    foreach sw [$net getSWires] {
        foreach box [$sw getWires] {
            if { [$box isVia] } {
                continue
            }
            set layer [$box getTechLayer]
            if { $layer != "NULL" && [$layer getName] == "Metal5" } {
                set by1 [$box yMin]
                set by2 [$box yMax]
                set key "${by1}_${by2}"
                if { $by1 >= $y_min && $by2 <= $y_max && ![info exists seen($key)] } {
                    set seen($key) 1
                    lappend m5_stripes [list [$box xMin] $by1 $by2]
                }
            }
        }
    }

    if { [llength $m5_stripes] == 0 } {
        error "No Metal5 stripes found on $net_name within Y=$y_min_um..$y_max_um um"
    }

    set swire [odb::dbSWire_create $net "ROUTED"]

    # Vertical Metal2 collector bar tying all 6 west-edge fingers together
    odb::dbSBox_create $swire $m2 $x_bar_min $y_min $x_bar_max $y_max "STRIPE"

    # Bridge each matching Metal5 stripe to the collector bar with 2x2 via stacks
    foreach s $m5_stripes {
        lassign $s sx1 sy1 sy2
        set cy [expr {($sy1 + $sy2) / 2}]
        if { $mgrid > 0 } {
            set cy [expr {int(round(double($cy) / $mgrid)) * $mgrid}]
        }
        set x_stub_max [expr {$sx1 + $overlap_x}]

        odb::dbSBox_create $swire $m5 $x_bar_min $sy1 $x_stub_max $sy2 "STRIPE"
        odb::dbSBox_create $swire $m3 $x_bar_min $sy1 $x_bar_max $sy2 "STRIPE"
        odb::dbSBox_create $swire $m4 $x_bar_min $sy1 $x_bar_max $sy2 "STRIPE"

        foreach ox [list [expr {-$dx}] $dx] {
            foreach oy [list [expr {-$dy}] $dy] {
                set vx [expr {$cx_bar + $ox}]
                set vy [expr {$cy + $oy}]
                odb::dbSBox_create $swire $via23 $vx $vy "STRIPE"
                odb::dbSBox_create $swire $via34 $vx $vy "STRIPE"
                odb::dbSBox_create $swire $via45 $vx $vy "STRIPE"
            }
        }
    }

    puts "\[INFO\] Added west-edge Metal2-to-Metal5 bridge for $net_name ([llength $m5_stripes] Metal5 straps connected)"
}

if { [info commands ::_orig_pdngen] == "" } {
    rename ::pdngen ::_orig_pdngen
    proc ::pdngen { args } {
        uplevel 1 [list ::_orig_pdngen {*}$args]
        add_west_bridge_post_pdn $::env(GND_NET) 16.36 88.64
        add_west_bridge_post_pdn $::env(VDD_NET) 716.36 788.64
    }
}