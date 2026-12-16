# Pre-synthesis source staging and IEEE 1735 encryption script for AWS EC2 F2 (cl_csail2019).
# Stages portable RTL from ../../rtl/, CL wrapper sources from $CL_DIR/design/, and
# unused AWS F2 Shell tie-off templates into $TARGET_DIR before synthesis.

if {![info exists TARGET_DIR]} {
  if {[info exists ::env(TARGET_DIR)] && $::env(TARGET_DIR) ne ""} {
    set TARGET_DIR $::env(TARGET_DIR)
  } elseif {[info exists ::env(CL_DIR)] && $::env(CL_DIR) ne ""} {
    set TARGET_DIR [file join $::env(CL_DIR) build src_post_encryption]
  } else {
    set TARGET_DIR [file normalize [file join [file dirname [info script]] .. src_post_encryption]]
  }
}

if {![info exists CL_DIR]} {
  if {[info exists ::env(CL_DIR)] && $::env(CL_DIR) ne ""} {
    set CL_DIR $::env(CL_DIR)
  } else {
    set CL_DIR [file normalize [file join [file dirname [info script]] .. ..]]
  }
}

if {![info exists UNUSED_TEMPLATES_DIR]} {
  if {[info exists ::env(UNUSED_TEMPLATES_DIR)] && $::env(UNUSED_TEMPLATES_DIR) ne ""} {
    set UNUSED_TEMPLATES_DIR $::env(UNUSED_TEMPLATES_DIR)
  } elseif {[info exists ::env(HDK_SHELL_DIR)] && $::env(HDK_SHELL_DIR) ne ""} {
    set UNUSED_TEMPLATES_DIR [file join $::env(HDK_SHELL_DIR) design interfaces]
  } elseif {[info exists ::env(HDK_COMMON_DIR)] && $::env(HDK_COMMON_DIR) ne ""} {
    set UNUSED_TEMPLATES_DIR [file join $::env(HDK_COMMON_DIR) shell_stable design interfaces]
  } else {
    set UNUSED_TEMPLATES_DIR ""
  }
}

if {![info exists NO_ENCRYPT]} {
  if {[info exists ::env(NO_ENCRYPT)] && $::env(NO_ENCRYPT) ne ""} {
    set NO_ENCRYPT $::env(NO_ENCRYPT)
  } else {
    set NO_ENCRYPT 0
  }
}

set REPO_ROOT [file normalize [file join $CL_DIR .. ..]]
file mkdir $TARGET_DIR

set sv_sources [list \
  [file join $REPO_ROOT rtl include csail2019_pkg.sv] \
  [file join $REPO_ROOT rtl primitives limb_mul_dsp48.sv] \
  [file join $REPO_ROOT rtl primitives col_compressor.sv] \
  [file join $REPO_ROOT rtl primitives tdp_ram_slice.sv] \
  [file join $REPO_ROOT rtl primitives reduction_table_bank.sv] \
  [file join $REPO_ROOT rtl core squarer_slice.sv] \
  [file join $REPO_ROOT rtl core horner_reducer.sv] \
  [file join $REPO_ROOT rtl core csail2019_solver_core.sv] \
  [file join $CL_DIR design csail2019_ocl_regs.sv] \
  [file join $CL_DIR design csail2019_ocl_top.sv] \
  [file join $CL_DIR design cl_csail2019.sv] \
]

set header_sources [list \
  [file join $CL_DIR design cl_csail2019_defines.vh] \
  [file join $CL_DIR design cl_id_defines.vh] \
]

set unused_templates [list \
  unused_flr_template.inc \
  unused_ddr_template.inc \
  unused_cl_sda_template.inc \
  unused_sh_bar1_template.inc \
  unused_dma_pcis_template.inc \
  unused_pcim_template.inc \
  unused_apppf_irq_template.inc \
]

# Copy all sources cleanly into $TARGET_DIR first.
foreach src [concat $sv_sources $header_sources] {
  if {![file exists $src]} {
    puts stderr "ERROR: Missing source file for staging: $src"
    exit 1
  }
  file copy -force $src [file join $TARGET_DIR [file tail $src]]
}

if {$UNUSED_TEMPLATES_DIR eq "" || ![file isdirectory $UNUSED_TEMPLATES_DIR]} {
  puts stderr "ERROR: UNUSED_TEMPLATES_DIR does not exist: '$UNUSED_TEMPLATES_DIR'"
  exit 1
}

foreach inc $unused_templates {
  set inc_src [file join $UNUSED_TEMPLATES_DIR $inc]
  if {![file exists $inc_src]} {
    puts stderr "ERROR: Missing AWS unused interface template: $inc_src"
    exit 1
  }
  file copy -force $inc_src [file join $TARGET_DIR $inc]
}

if {$NO_ENCRYPT == 1} {
  puts "INFO: \[encrypt.tcl\] NO_ENCRYPT=1 — staged unencrypted sources into $TARGET_DIR"
} else {
  set keyfile ""
  if {[info exists ::env(HDK_SHELL_DIR)] && [file exists [file join $::env(HDK_SHELL_DIR) build scripts keyfile_v2.txt]]} {
    set keyfile [file join $::env(HDK_SHELL_DIR) build scripts keyfile_v2.txt]
  } elseif {[info exists ::env(HDK_COMMON_DIR)] && [file exists [file join $::env(HDK_COMMON_DIR) shell_stable build scripts keyfile_v2.txt]]} {
    set keyfile [file join $::env(HDK_COMMON_DIR) shell_stable build scripts keyfile_v2.txt]
  } else {
    puts stderr "ERROR: AWS Vivado keyfile_v2.txt not found (set HDK_SHELL_DIR or pass NO_ENCRYPT=1)"
    exit 1
  }

  foreach src [concat $sv_sources $header_sources] {
    set dst [file join $TARGET_DIR [file tail $src]]
    encrypt -key $keyfile -lang verilog $dst
  }
  puts "INFO: \[encrypt.tcl\] Encrypted staged sources into $TARGET_DIR"
}
