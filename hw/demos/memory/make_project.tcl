# make_project.tcl - build the memory-system demo from the main Vivado project.
#
# The demo keeps the whole memory side of memory_thing exactly as it is
# (Zynq PS at 250 MHz, weight DMAs axi_dma_0..3 on HP0/HP1/HPC1/HP3 with
# their AXIS FIFOs, activation DMA axi_dma_4 on HPC0) and swaps the compute
# part (activation_buffer, axi_controller, systolic_tile) for lane_checker.v.
#
# It does not touch hw/memory_thing. It saves a copy of the project as
# hw/demos/memory/vivado/memdemo.xpr (not committed: rerun this script to
# recreate it), edits the block design in the copy, builds the bitstream and
# copies it to hw/demos/memory/memdemo.bit, which CI packages.
#
# Run it either way:
#   * Vivado GUI: open hw/memory_thing/memory_thing.xpr, then in the Tcl
#     console:  source <repo>/hw/demos/memory/make_project.tcl
#     (the GUI then shows the memdemo copy; memory_thing stays as last saved)
#   * Batch:    vivado -mode batch -source hw/demos/memory/make_project.tcl
#
# Set build to 0 to stop after the block design (for a look before building).
set build 1

set here [file dirname [file normalize [info script]]]
set repo [file normalize [file join $here .. .. ..]]
set dest [file join $here vivado]

# ---- 1. open memory_thing and save a copy as memdemo ----------------------
# (on a rerun the memdemo copy is open: close it and start from memory_thing again)
if {![catch {current_project} p] && [get_property NAME $p] ne "memory_thing"} {
    close_project
}
if {[catch {current_project}]} {
    open_project [file join $repo hw memory_thing memory_thing.xpr]
}
# -exclude_run_results keeps old runs out of the copy; older Vivados lack it
if {[catch {save_project_as -force -exclude_run_results memdemo $dest}]} {
    save_project_as -force memdemo $dest
}
puts ">> now working in [get_property DIRECTORY [current_project]]/memdemo.xpr"

# ---- 2. take the compute blocks out of the block design ------------------
open_bd_design [get_files memthing.bd]
set compute [get_bd_cells -quiet {axi_controller_0 activation_buffer_0 systolic_tile_0 lane_checker_*}]
puts ">> removing [llength $compute] cells: $compute"
if {[llength $compute]} {
    # Their connections first: every stream, and every wire except the shared
    # clock and reset (deleting the cells takes them off those two nets).
    set keep [get_bd_nets -of_objects [get_bd_pins {zynq_ultra_ps_e_0/pl_clk0
                                                    proc_sys_reset_0/peripheral_aresetn}]]
    set intf [get_bd_intf_nets -quiet -of_objects [get_bd_intf_pins -quiet -of_objects $compute]]
    if {[llength $intf]} { delete_bd_objs $intf }
    foreach net [get_bd_nets -quiet -of_objects [get_bd_pins -quiet -of_objects $compute]] {
        if {[lsearch -exact $keep $net] < 0} { delete_bd_objs $net }
    }
    delete_bd_objs $compute
}

# ...and their sources from the project (the files stay on disk)
foreach name {axi_controller.v level2.v fp32_funcs.vh systolic_tile.v pe_mac.v
              tile_ref.v activation_buffer.v lane_checker.v
              tb_axi_controller.v tb_fp32.v tb_systolic_tile.v} {
    set f [get_files -quiet */$name]
    if {[llength $f]} { remove_files $f }
}

# ---- 3. add lane_checker and wire it up -----------------------------------
add_files -norecurse [file join $here lane_checker.v]   ;# used in place, not copied
update_compile_order -fileset sources_1
create_bd_cell -type module -reference lane_checker lane_checker_0

# weight lanes: FIFO i -> s_w<i>
for {set i 0} {$i < 4} {incr i} {
    connect_bd_intf_net [get_bd_intf_pins axis_data_fifo_$i/M_AXIS] \
                        [get_bd_intf_pins lane_checker_0/s_w$i]
}
# activation DMA: MM2S in, S2MM out
connect_bd_intf_net [get_bd_intf_pins axi_dma_4/M_AXIS_MM2S] [get_bd_intf_pins lane_checker_0/s_act]
connect_bd_intf_net [get_bd_intf_pins lane_checker_0/m_res]  [get_bd_intf_pins axi_dma_4/S_AXIS_S2MM]
# same clock and reset as the DMAs and FIFOs
connect_bd_net [get_bd_pins zynq_ultra_ps_e_0/pl_clk0]            [get_bd_pins lane_checker_0/aclk]
connect_bd_net [get_bd_pins proc_sys_reset_0/peripheral_aresetn] [get_bd_pins lane_checker_0/aresetn]

regenerate_bd_layout
validate_bd_design
save_bd_design
puts ">> block design ready"

if {!$build} { return }

# ---- 4. build the bitstream -----------------------------------------------
# memory_thing's synth run points at an incremental checkpoint of the old design
catch { set_property AUTO_INCREMENTAL_CHECKPOINT 0 [get_runs synth_1] }
catch { set_property INCREMENTAL_CHECKPOINT {} [get_runs synth_1] }
generate_target all [get_files memthing.bd]
reset_run synth_1
launch_runs impl_1 -to_step write_bitstream -jobs 8
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
    error "implementation failed, see the impl_1 log in $dest"
}
set bit [file join [get_property DIRECTORY [get_runs impl_1]] memthing_wrapper.bit]
file copy -force $bit [file join $here memdemo.bit]
puts ">> wrote [file join $here memdemo.bit] (commit it; CI packages it as the memdemo app)"
