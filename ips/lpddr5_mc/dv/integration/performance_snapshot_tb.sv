// Channel-zero software-visible snapshot in the composed controller. The two
// seeded captures test routing, coherent transfer and retention of every bit.
module performance_snapshot_tb;
  timeunit 1ns;
  timeprecision 1ps;
  import lpddr5_mc_channel_pkg::*;
  import lpddr5_mc_contract_pkg::*;

  logic ck=0, pclk=0, axi_clk=0, rst_n=0;
  always #2 ck = !ck;
  always #7 pclk = !pclk;
  always #5 axi_clk = !axi_clk;
  logic psel=0, penable=0, pready;
  lpddr5_mc_apb_request_t request='0;
  lpddr5_mc_apb_response_t response;
  lpddr5_mc_channel_status_t [0:0] status;

  // Cold and idle is a legal APB snapshot state. Unused traffic and PHY inputs
  // stay idle. Only the source counter state is seeded for high-half coverage.
  /* verilator lint_off PINCONNECTEMPTY */
  lpddr5_mc #(.PORTS(1), .CHANNELS(1), .RANKS(1), .DEPTH(16)) dut (
    .clk_ck_i(ck), .pclk_i(pclk), .rst_ni(rst_n), .psel_i(psel),
    .penable_i(penable), .apb_i(request), .pready_o(pready), .apb_o(response), .irq_o(),
    .qualified_profiles_i('0), .external_fault_i('0), .destructive_reset_request_o(),
    .destructive_reset_confirmed_i('0), .axi_clk_i(axi_clk), .axi_rst_ni(rst_n),
    .awvalid_i('0), .arvalid_i('0), .wvalid_i('0), .awready_o(), .arready_o(), .wready_o(),
    .aw_i('0), .ar_i('0), .w_i('0), .bvalid_o(), .rvalid_o(), .bready_i('1), .rready_i('1),
    .b_o(), .r_o(), .management_i('0), .rank_report_valid_i('0), .rank_self_refresh_i('0),
    .phy_refresh_done_i('0), .management_o(), .ca_o(), .wck_o(), .write_o(), .read_request_o(),
    .return_i('0), .enabled_o(), .fault_o(), .host_settled_o(), .status_o(status)
  );
  /* verilator lint_on PINCONNECTEMPTY */

  int captures=0, deliveries=0, ordinary=0;
  logic [63:0] natural_cycles;
  always @(posedge ck) begin
    if (dut.perf_snapshot[0] && dut.perf_ready[0]) begin
      if (captures==0) natural_cycles <= status[0].performance.cycles;
      captures <= captures+1;
    end
  end
  always @(posedge pclk) begin
    if (dut.p_status_valid[0] && dut.p_status_ready[0]) begin
      if (dut.p_status[0].perf_capture) deliveries <= deliveries+1;
      else ordinary <= ordinary+1;
    end
  end

  task automatic apb(input bit write_access, input logic [17:0] addr,
                     input logic [31:0] value, output logic [31:0] read_value);
    @(negedge pclk);
    psel=1; penable=0;
    request='{address:addr, write:write_access, data:value, strobe:write_access ? 4'hf : 4'h0, protection:0};
    @(negedge pclk); penable=1;
    do @(posedge pclk); while (!pready);
    if (response.error) $fatal(1,"APB error address=%h write=%b",addr,write_access);
    read_value=response.data;
    @(negedge pclk); psel=0; penable=0;
  endtask

  task automatic capture(input int sequence_number);
    logic [31:0] unused_read;
    apb(1,18'h10280,1,unused_read);
    wait (captures==sequence_number);
  endtask

  task automatic wait_for_retention(input int sequence_number);
    int delivered_before;
    wait (deliveries==sequence_number);
    delivered_before=ordinary;
    // Ordinary live status crosses as well, after the explicitly held image.
    wait (ordinary>=delivered_before+2);
  endtask

  // Fixed software offsets are taken from the published APB register table.
  // Do not use the implementation's packing helper or its index-to-offset map.
  task automatic check_word(input logic [17:0] addr, input logic [31:0] expected);
    logic [31:0] observed;
    apb(0,addr,0,observed);
    if (observed!==expected)
      $fatal(1,"snapshot mismatch capture=%0d address=%h expected=%08h observed=%08h",captures,addr,expected,observed);
  endtask

  // Each named owner receives a different high and low half. The pattern
  // differs across captures even if a stale or ordinary image is substituted.
  function automatic logic [63:0] pair_value(input int epoch, input int pair);
    logic [63:0] tagged_pair;
    tagged_pair = 64'h8a71_0000_2b4d_0000 ^ (64'(pair)*64'h0101_0101_0101_0101);
    case (epoch)
      1: return tagged_pair;
      2: return ~tagged_pair; // Both polarities reach each of the 512 software-visible bits.
      3: return tagged_pair ^ 64'h5555_5555_5555_5555;
      default: return tagged_pair ^ 64'haaaa_aaaa_aaaa_aaaa;
    endcase
  endfunction
  lpddr5_mc_channel_performance_t seeded;
  task automatic set_sources(input int epoch);
    seeded.payload_read=pair_value(epoch,0);
    seeded.payload_write=pair_value(epoch,1);
    seeded.commands=pair_value(epoch,2);
    seeded.replays=pair_value(epoch,3);
    seeded.maintenance_ck=pair_value(epoch,4);
    seeded.max_latency_ck=pair_value(epoch,5);
    seeded.max_wait_ck=pair_value(epoch,6);
    seeded.cycles=pair_value(epoch,7);
    force dut.datapath.channels[0].channel.performance_q = seeded;
    force dut.datapath.channels[0].channel.backend.scheduler.replayed_o = seeded.replays;
    force dut.datapath.channels[0].channel.backend.scheduler.max_wait_o = seeded.max_wait_ck;
    @(negedge ck);
    if (status[0].performance!==seeded) $fatal(1,"channel source seeding failed epoch=%0d",epoch);
  endtask

  initial begin
    logic [63:0] expected;
    repeat(8) @(negedge pclk); rst_n=1;
    wait (dut.c_started_q && dut.p_started_q && ordinary>=2);
    capture(1);
    wait_for_retention(1);
    if (natural_cycles==0 || status[0].performance.cycles<=natural_cycles)
      $fatal(1,"natural channel clock counter did not advance after capture");
    check_word(18'h102c8,natural_cycles[31:0]);
    check_word(18'h102cc,natural_cycles[63:32]);
    for (int epoch=1;epoch<=2;epoch++) begin
      @(negedge ck); set_sources(epoch);
      capture(epoch+1);
      @(negedge ck); set_sources(epoch+2);
      wait_for_retention(epoch+1);
      for (int pair=0;pair<8;pair++) begin
        expected=pair_value(epoch,pair);
        check_word(18'(32'h10290+8*pair),expected[31:0]);
        check_word(18'(32'h10294+8*pair),expected[63:32]);
      end
    end
    if (captures!=3 || deliveries!=3) $fatal(1,"unexpected capture/return count");
    $display("PERFORMANCE_SNAPSHOT_PASS channel=0 captures=%0d all_pairs=8 seeded_words=32 natural_cycle_words=2", captures);
    $finish;
  end
  initial begin
    #50000;
    $fatal(1,"snapshot deadline captures=%0d deliveries=%0d ordinary=%0d",captures,deliveries,ordinary);
  end
endmodule
