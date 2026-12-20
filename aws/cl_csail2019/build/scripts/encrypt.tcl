# Pre-synthesis source staging and IEEE 1735 encryption script for AWS EC2 F2 (cl_csail2019).
# Compatible with both AWS HDK build_all.tcl and standalone NO_ENCRYPT=1 staging checks.

if {![info exists src_post_enc_dir]} {
  if {[info exists TARGET_DIR]} {
    set src_post_enc_dir $TARGET_DIR
  } elseif {[info exists ::env(TARGET_DIR)] && $::env(TARGET_DIR) ne ""} {
    set src_post_enc_dir $::env(TARGET_DIR)
  } elseif {[info exists ::env(CL_DIR)] && $::env(CL_DIR) ne ""} {
    set src_post_enc_dir [file join $::env(CL_DIR) build src_post_encryption]
  } else {
    set src_post_enc_dir [file normalize [file join [file dirname [info script]] .. src_post_encryption]]
  }
}

if {![info exists CL_DIR]} {
  if {[info exists ::env(CL_DIR)] && $::env(CL_DIR) ne ""} {
    set CL_DIR $::env(CL_DIR)
  } else {
    set CL_DIR [file normalize [file join [file dirname [info script]] .. ..]]
  }
}

if {![info exists design_dir]} {
  set design_dir [file join $CL_DIR design]
}

if {![info exists interfaces_dir]} {
  if {[info exists UNUSED_TEMPLATES_DIR] && $UNUSED_TEMPLATES_DIR ne ""} {
    set interfaces_dir $UNUSED_TEMPLATES_DIR
  } elseif {[info exists ::env(UNUSED_TEMPLATES_DIR)] && $::env(UNUSED_TEMPLATES_DIR) ne ""} {
    set interfaces_dir $::env(UNUSED_TEMPLATES_DIR)
  } elseif {[info exists HDK_SHELL_DESIGN_DIR] && $HDK_SHELL_DESIGN_DIR ne ""} {
    set interfaces_dir [file join $HDK_SHELL_DESIGN_DIR interfaces]
  } elseif {[info exists ::env(HDK_SHELL_DESIGN_DIR)] && $::env(HDK_SHELL_DESIGN_DIR) ne ""} {
    set interfaces_dir [file join $::env(HDK_SHELL_DESIGN_DIR) interfaces]
  } elseif {[info exists ::env(HDK_SHELL_DIR)] && $::env(HDK_SHELL_DIR) ne ""} {
    set interfaces_dir [file join $::env(HDK_SHELL_DIR) design interfaces]
  } else {
    puts stderr "ERROR: Could not resolve interfaces_dir / UNUSED_TEMPLATES_DIR"
    exit 1
  }
}

if {![info exists ENCRYPT]} {
  if {[info exists NO_ENCRYPT] && $NO_ENCRYPT == 1} {
    set ENCRYPT 0
  } elseif {[info exists ::env(NO_ENCRYPT)] && $::env(NO_ENCRYPT) eq "1"} {
    set ENCRYPT 0
  } elseif {[info exists ::env(ENCRYPT)] && $::env(ENCRYPT) ne ""} {
    set ENCRYPT $::env(ENCRYPT)
  } else {
    set ENCRYPT 1
  }
}

set repo_root [file normalize [file join $CL_DIR .. ..]]
file mkdir $src_post_enc_dir

# Remove stale staged files
set old_files [glob -nocomplain -dir $src_post_enc_dir *]
if {[llength $old_files] != 0} {
  file delete -force {*}$old_files
}

# 1. Stage AWS unused shell interface templates
foreach f [glob -nocomplain -directory $interfaces_dir *.inc] {
  file copy -force $f $src_post_enc_dir/
}

# 2. Stage portable solver RTL from ../../rtl/
set portable_sv [list \
  [file join $repo_root rtl include csail2019_pkg.sv] \
  [file join $repo_root rtl primitives limb_mul_dsp48.sv] \
  [file join $repo_root rtl primitives col_compressor.sv] \
  [file join $repo_root rtl primitives tdp_ram_slice.sv] \
  [file join $repo_root rtl primitives reduction_table_bank.sv] \
  [file join $repo_root rtl core squarer_slice.sv] \
  [file join $repo_root rtl core horner_reducer.sv] \
  [file join $repo_root rtl core csail2019_solver_core.sv] \
]
foreach f $portable_sv {
  if {![file exists $f]} {
    error "Missing portable RTL source: $f"
  }
  file copy -force $f $src_post_enc_dir/
}

# 3. Stage CL wrapper design files (.v, .sv, .vh, .svh, .inc)
foreach f [glob -nocomplain -directory $design_dir *.{v,sv,vh,svh,inc}] {
  file copy -force $f $src_post_enc_dir/
}

# Ensure staged files are writable for encryption
set staged_files [glob -nocomplain -dir $src_post_enc_dir *]
if {[llength $staged_files] > 0} {
  exec chmod +w {*}$staged_files
}

# 4. Optional IEEE 1735 encryption using AWS F2 HDK keyfiles
if {$ENCRYPT} {
  if {![info exists HDK_SHELL_DIR] && [info exists ::env(HDK_SHELL_DIR)]} {
    set HDK_SHELL_DIR $::env(HDK_SHELL_DIR)
  }
  set msg "Encryption enabled. Encrypting HDL files and DCPs."
  if {[llength [info procs print]] > 0} { print $msg } else { puts "INFO: $msg" }
  set verilog_files [glob -nocomplain -- ${src_post_enc_dir}/*.{v,sv,vh,inc}]
  set vhdl_files    [glob -nocomplain -- ${src_post_enc_dir}/*.vhd?]
  if {[llength $verilog_files] > 0} {
    encrypt -k ${HDK_SHELL_DIR}/build/scripts/vivado_keyfile.txt -lang verilog -quiet $verilog_files
  }
  if {[llength $vhdl_files] > 0} {
    encrypt -k ${HDK_SHELL_DIR}/build/scripts/vivado_vhdl_keyfile.txt -lang vhdl -quiet $vhdl_files
  }
} else {
  set msg "Encryption disabled. Staged unencrypted sources into ${src_post_enc_dir}"
  if {[llength [info procs print]] > 0} { print $msg } else { puts "INFO: $msg" }
}
