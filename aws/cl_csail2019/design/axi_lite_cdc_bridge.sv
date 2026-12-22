`timescale 1ns/1ps

// Single-outstanding-transaction AXI4-Lite asynchronous CDC bridge.
// Uses independent Write (AW+W -> B) and Read (AR -> R) channels with 4-phase-like
// toggle-handshake synchronizers (3-FF ASYNC_REG chains) and quasi-static payload
// registers bounded by `set_max_delay -datapath_only` in cl_timing_user.xdc.
module axi_lite_cdc_bridge (
    // Slave domain (e.g., AWS Shell clk_main_a0 @ 250 MHz)
    input  logic        s_clk,
    input  logic        s_rst_n,
    input  logic        s_axi_awvalid,
    input  logic [31:0] s_axi_awaddr,
    output logic        s_axi_awready,
    input  logic        s_axi_wvalid,
    input  logic [31:0] s_axi_wdata,
    input  logic [3:0]  s_axi_wstrb,
    output logic        s_axi_wready,
    output logic        s_axi_bvalid,
    output logic [1:0]  s_axi_bresp,
    input  logic        s_axi_bready,
    input  logic        s_axi_arvalid,
    input  logic [31:0] s_axi_araddr,
    output logic        s_axi_arready,
    output logic        s_axi_rvalid,
    output logic [31:0] s_axi_rdata,
    output logic [1:0]  s_axi_rresp,
    input  logic        s_axi_rready,

    // Master domain (e.g., solver clk_core @ 200 MHz)
    input  logic        m_clk,
    input  logic        m_rst_n,
    output logic        m_axi_awvalid,
    output logic [31:0] m_axi_awaddr,
    input  logic        m_axi_awready,
    output logic        m_axi_wvalid,
    output logic [31:0] m_axi_wdata,
    output logic [3:0]  m_axi_wstrb,
    input  logic        m_axi_wready,
    input  logic        m_axi_bvalid,
    input  logic [1:0]  m_axi_bresp,
    output logic        m_axi_bready,
    output logic        m_axi_arvalid,
    output logic [31:0] m_axi_araddr,
    input  logic        m_axi_arready,
    input  logic        m_axi_rvalid,
    input  logic [31:0] m_axi_rdata,
    input  logic [1:0]  m_axi_rresp,
    output logic        m_axi_rready
);

  typedef enum logic [1:0] {
    WR_S_IDLE     = 2'd0,
    WR_S_WAIT_ACK = 2'd1,
    WR_S_RESP     = 2'd2
  } wr_s_state_e;

  typedef enum logic [0:0] {
    WR_M_IDLE = 1'd0,
    WR_M_SEND = 1'd1
  } wr_m_state_e;

  typedef enum logic [1:0] {
    RD_S_IDLE     = 2'd0,
    RD_S_WAIT_ACK = 2'd1,
    RD_S_RESP     = 2'd2
  } rd_s_state_e;

  typedef enum logic [0:0] {
    RD_M_IDLE = 1'd0,
    RD_M_SEND = 1'd1
  } rd_m_state_e;

  // -------------------------------------------------------------------------
  // Cross-domain toggle flags and quasi-static payload registers
  // -------------------------------------------------------------------------
  logic        wr_req_tog_s_q;
  logic        wr_ack_tog_m_q;
  logic [31:0] wr_addr_q;
  logic [31:0] wr_data_q;
  logic [3:0]  wr_strb_q;
  logic [1:0]  wr_resp_m_q;

  logic        rd_req_tog_s_q;
  logic        rd_ack_tog_m_q;
  logic [31:0] rd_addr_q;
  logic [31:0] rd_data_m_q;
  logic [1:0]  rd_resp_m_q;

  // 3-FF ASYNC_REG toggle synchronizers
  (* async_reg = "true", shreg_extract = "no" *) logic [2:0] wr_req_sync_m_q;
  (* async_reg = "true", shreg_extract = "no" *) logic [2:0] wr_ack_sync_s_q;
  (* async_reg = "true", shreg_extract = "no" *) logic [2:0] rd_req_sync_m_q;
  (* async_reg = "true", shreg_extract = "no" *) logic [2:0] rd_ack_sync_s_q;

  logic wr_req_pulse_m;
  logic wr_ack_pulse_s;
  logic rd_req_pulse_m;
  logic rd_ack_pulse_s;

  assign wr_req_pulse_m = wr_req_sync_m_q[2] ^ wr_req_sync_m_q[1];
  assign wr_ack_pulse_s = wr_ack_sync_s_q[2] ^ wr_ack_sync_s_q[1];
  assign rd_req_pulse_m = rd_req_sync_m_q[2] ^ rd_req_sync_m_q[1];
  assign rd_ack_pulse_s = rd_ack_sync_s_q[2] ^ rd_ack_sync_s_q[1];

  always_ff @(posedge s_clk) begin
    if (!s_rst_n) begin
      wr_ack_sync_s_q <= 3'b000;
      rd_ack_sync_s_q <= 3'b000;
    end else begin
      wr_ack_sync_s_q <= {wr_ack_sync_s_q[1:0], wr_ack_tog_m_q};
      rd_ack_sync_s_q <= {rd_ack_sync_s_q[1:0], rd_ack_tog_m_q};
    end
  end

  always_ff @(posedge m_clk) begin
    if (!m_rst_n) begin
      wr_req_sync_m_q <= 3'b000;
      rd_req_sync_m_q <= 3'b000;
    end else begin
      wr_req_sync_m_q <= {wr_req_sync_m_q[1:0], wr_req_tog_s_q};
      rd_req_sync_m_q <= {rd_req_sync_m_q[1:0], rd_req_tog_s_q};
    end
  end

  // -------------------------------------------------------------------------
  // Write channel: Slave domain (s_clk)
  // -------------------------------------------------------------------------
  wr_s_state_e wr_s_state_q;
  logic        aw_cap_q;
  logic        w_cap_q;
  logic        s_axi_bvalid_q;
  logic [1:0]  s_axi_bresp_q;

  logic aw_fire_s;
  logic w_fire_s;
  logic aw_cap_next;
  logic w_cap_next;

  assign s_axi_awready = (wr_s_state_q == WR_S_IDLE) && !aw_cap_q;
  assign s_axi_wready  = (wr_s_state_q == WR_S_IDLE) && !w_cap_q;
  assign aw_fire_s     = s_axi_awvalid && s_axi_awready;
  assign w_fire_s      = s_axi_wvalid  && s_axi_wready;
  assign aw_cap_next   = aw_cap_q || aw_fire_s;
  assign w_cap_next    = w_cap_q  || w_fire_s;

  assign s_axi_bvalid  = s_axi_bvalid_q;
  assign s_axi_bresp   = s_axi_bresp_q;

  always_ff @(posedge s_clk) begin
    if (!s_rst_n) begin
      wr_s_state_q   <= WR_S_IDLE;
      aw_cap_q       <= 1'b0;
      w_cap_q        <= 1'b0;
      wr_addr_q      <= 32'b0;
      wr_data_q      <= 32'b0;
      wr_strb_q      <= 4'b0;
      wr_req_tog_s_q <= 1'b0;
      s_axi_bvalid_q <= 1'b0;
      s_axi_bresp_q  <= 2'b00;
    end else begin
      case (wr_s_state_q)
        WR_S_IDLE: begin
          if (aw_fire_s) begin
            wr_addr_q <= s_axi_awaddr;
          end
          if (w_fire_s) begin
            wr_data_q <= s_axi_wdata;
            wr_strb_q <= s_axi_wstrb;
          end

          if (aw_cap_next && w_cap_next) begin
            aw_cap_q       <= 1'b0;
            w_cap_q        <= 1'b0;
            wr_req_tog_s_q <= ~wr_req_tog_s_q;
            wr_s_state_q   <= WR_S_WAIT_ACK;
          end else begin
            aw_cap_q <= aw_cap_next;
            w_cap_q  <= w_cap_next;
          end
        end

        WR_S_WAIT_ACK: begin
          if (wr_ack_pulse_s) begin
            s_axi_bresp_q  <= wr_resp_m_q;
            s_axi_bvalid_q <= 1'b1;
            wr_s_state_q   <= WR_S_RESP;
          end
        end

        WR_S_RESP: begin
          if (s_axi_bvalid_q && s_axi_bready) begin
            s_axi_bvalid_q <= 1'b0;
            wr_s_state_q   <= WR_S_IDLE;
          end
        end

        default: begin
          wr_s_state_q   <= WR_S_IDLE;
          aw_cap_q       <= 1'b0;
          w_cap_q        <= 1'b0;
          s_axi_bvalid_q <= 1'b0;
        end
      endcase
    end
  end

  // -------------------------------------------------------------------------
  // Write channel: Master domain (m_clk)
  // -------------------------------------------------------------------------
  wr_m_state_e wr_m_state_q;
  logic        m_axi_awvalid_q;
  logic [31:0] m_axi_awaddr_q;
  logic        m_axi_wvalid_q;
  logic [31:0] m_axi_wdata_q;
  logic [3:0]  m_axi_wstrb_q;
  logic        m_axi_bready_q;

  assign m_axi_awvalid = m_axi_awvalid_q;
  assign m_axi_awaddr  = m_axi_awaddr_q;
  assign m_axi_wvalid  = m_axi_wvalid_q;
  assign m_axi_wdata   = m_axi_wdata_q;
  assign m_axi_wstrb   = m_axi_wstrb_q;
  assign m_axi_bready  = m_axi_bready_q;

  always_ff @(posedge m_clk) begin
    if (!m_rst_n) begin
      wr_m_state_q    <= WR_M_IDLE;
      m_axi_awvalid_q <= 1'b0;
      m_axi_awaddr_q  <= 32'b0;
      m_axi_wvalid_q  <= 1'b0;
      m_axi_wdata_q   <= 32'b0;
      m_axi_wstrb_q   <= 4'b0;
      m_axi_bready_q  <= 1'b0;
      wr_resp_m_q     <= 2'b00;
      wr_ack_tog_m_q  <= 1'b0;
    end else begin
      case (wr_m_state_q)
        WR_M_IDLE: begin
          if (wr_req_pulse_m) begin
            m_axi_awvalid_q <= 1'b1;
            m_axi_awaddr_q  <= wr_addr_q;
            m_axi_wvalid_q  <= 1'b1;
            m_axi_wdata_q   <= wr_data_q;
            m_axi_wstrb_q   <= wr_strb_q;
            m_axi_bready_q  <= 1'b1;
            wr_m_state_q    <= WR_M_SEND;
          end
        end

        WR_M_SEND: begin
          if (m_axi_awvalid_q && m_axi_awready) begin
            m_axi_awvalid_q <= 1'b0;
          end
          if (m_axi_wvalid_q && m_axi_wready) begin
            m_axi_wvalid_q <= 1'b0;
          end
          if (m_axi_bvalid && m_axi_bready_q) begin
            m_axi_awvalid_q <= 1'b0;
            m_axi_wvalid_q  <= 1'b0;
            m_axi_bready_q  <= 1'b0;
            wr_resp_m_q     <= m_axi_bresp;
            wr_ack_tog_m_q  <= ~wr_ack_tog_m_q;
            wr_m_state_q    <= WR_M_IDLE;
          end
        end
      endcase
    end
  end

  // -------------------------------------------------------------------------
  // Read channel: Slave domain (s_clk)
  // -------------------------------------------------------------------------
  rd_s_state_e rd_s_state_q;
  logic        s_axi_rvalid_q;
  logic [31:0] s_axi_rdata_q;
  logic [1:0]  s_axi_rresp_q;

  assign s_axi_arready = (rd_s_state_q == RD_S_IDLE);
  assign s_axi_rvalid  = s_axi_rvalid_q;
  assign s_axi_rdata   = s_axi_rdata_q;
  assign s_axi_rresp   = s_axi_rresp_q;

  always_ff @(posedge s_clk) begin
    if (!s_rst_n) begin
      rd_s_state_q   <= RD_S_IDLE;
      rd_addr_q      <= 32'b0;
      rd_req_tog_s_q <= 1'b0;
      s_axi_rvalid_q <= 1'b0;
      s_axi_rdata_q  <= 32'b0;
      s_axi_rresp_q  <= 2'b00;
    end else begin
      case (rd_s_state_q)
        RD_S_IDLE: begin
          if (s_axi_arvalid && s_axi_arready) begin
            rd_addr_q      <= s_axi_araddr;
            rd_req_tog_s_q <= ~rd_req_tog_s_q;
            rd_s_state_q   <= RD_S_WAIT_ACK;
          end
        end

        RD_S_WAIT_ACK: begin
          if (rd_ack_pulse_s) begin
            s_axi_rdata_q  <= rd_data_m_q;
            s_axi_rresp_q  <= rd_resp_m_q;
            s_axi_rvalid_q <= 1'b1;
            rd_s_state_q   <= RD_S_RESP;
          end
        end

        RD_S_RESP: begin
          if (s_axi_rvalid_q && s_axi_rready) begin
            s_axi_rvalid_q <= 1'b0;
            rd_s_state_q   <= RD_S_IDLE;
          end
        end

        default: begin
          rd_s_state_q   <= RD_S_IDLE;
          s_axi_rvalid_q <= 1'b0;
        end
      endcase
    end
  end

  // -------------------------------------------------------------------------
  // Read channel: Master domain (m_clk)
  // -------------------------------------------------------------------------
  rd_m_state_e rd_m_state_q;
  logic        m_axi_arvalid_q;
  logic [31:0] m_axi_araddr_q;
  logic        m_axi_rready_q;

  assign m_axi_arvalid = m_axi_arvalid_q;
  assign m_axi_araddr  = m_axi_araddr_q;
  assign m_axi_rready  = m_axi_rready_q;

  always_ff @(posedge m_clk) begin
    if (!m_rst_n) begin
      rd_m_state_q    <= RD_M_IDLE;
      m_axi_arvalid_q <= 1'b0;
      m_axi_araddr_q  <= 32'b0;
      m_axi_rready_q  <= 1'b0;
      rd_data_m_q     <= 32'b0;
      rd_resp_m_q     <= 2'b00;
      rd_ack_tog_m_q  <= 1'b0;
    end else begin
      case (rd_m_state_q)
        RD_M_IDLE: begin
          if (rd_req_pulse_m) begin
            m_axi_arvalid_q <= 1'b1;
            m_axi_araddr_q  <= rd_addr_q;
            m_axi_rready_q  <= 1'b1;
            rd_m_state_q    <= RD_M_SEND;
          end
        end

        RD_M_SEND: begin
          if (m_axi_arvalid_q && m_axi_arready) begin
            m_axi_arvalid_q <= 1'b0;
          end
          if (m_axi_rvalid && m_axi_rready_q) begin
            m_axi_arvalid_q <= 1'b0;
            m_axi_rready_q  <= 1'b0;
            rd_data_m_q     <= m_axi_rdata;
            rd_resp_m_q     <= m_axi_rresp;
            rd_ack_tog_m_q  <= ~rd_ack_tog_m_q;
            rd_m_state_q    <= RD_M_IDLE;
          end
        end
      endcase
    end
  end

endmodule
