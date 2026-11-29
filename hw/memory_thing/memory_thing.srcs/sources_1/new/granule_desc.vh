// granule_desc.vh - the granule descriptor that axi_controller sends to the
// output stage once a granule's t_c is final. One AXI4-Stream beat on
// m_gr (controller) -> s_gr (output stage): TVALID = t_c is final,
// TREADY = the output stage copied t_c this clock.
//
// `include it inside a module body; it only defines localparams.
//
//   bits     field       meaning
//   [31:0]   s_a         activation scale s_a[g] (fp32)
//   [63:32]  s_w         weight scale of this granule (fp32, from its scale beat)
//   [65:64]  bank        lane p = output tile 4q+p of the current quad
//   [66]     first       g = 0
//   [67]     last_g      g = G-1: this granule completes its 16 outputs
//   [68]     last_call   last granule of the call: TLAST on its last result beat
//   [71:69]  0           (pads TDATA to whole bytes)

localparam GR_W         = 72;
localparam GR_SA        = 0;    // [GR_SA +: 32]
localparam GR_SW        = 32;   // [GR_SW +: 32]
localparam GR_BANK      = 64;   // [GR_BANK +: 2]
localparam GR_FIRST     = 66;
localparam GR_LAST_G    = 67;
localparam GR_LAST_CALL = 68;
