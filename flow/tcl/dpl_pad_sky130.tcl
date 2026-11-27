# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
#
# Per-master horizontal cell padding (1 site on the right) for sequential, mux, and full-adder
# cells on 5-metal sky130hd. Sourced at POST_DETAIL_PLACE_TCL (after DPO wirelength optimization)
# and PRE_CTS_TCL so physical-only decap/filler/tap masters stay unpadded while detailed placement
# and CTS preserve local met1/met2 pin-access tracks inside the accumulator array.

set_placement_padding -masters {
  sky130_fd_sc_hd__df*
  sky130_fd_sc_hd__dlclkp*
  sky130_fd_sc_hd__mux*
  sky130_fd_sc_hd__fa*
} -left 0 -right 1
detailed_placement_helper -quiet
