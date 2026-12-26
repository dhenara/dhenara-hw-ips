`timescale 1ns/1ps
// Per-port acceptance ledger is reset only by the corresponding AXI reset.
// Transport resets abort messages and trigger local complete error settlement.
module lpddr5_mc_axi_endpoint #(
  parameter int PORT_INDEX = 0,
  parameter int CHANNELS = 2,
  parameter int RANKS = 1,
  parameter int DATA_BITS = 128,
  parameter int ID_BITS = 8,
  parameter int ADDRESS_BITS = 40,
  parameter int DEPTH = 64
) (
  input logic axi_clk_i, axi_rst_ni, core_clk_i, core_rst_ni, core_link_rst_ni, cold_rst_ni,
  input logic core_enable_i, core_rearm_i, core_quiesce_request_i,
  input lpddr5_mc_host_pkg::lpddr5_mc_host_config_t core_cfg_i,
  output logic core_initialized_o, core_fault_o, core_settled_o, core_abort_settled_o, core_admission_idle_o, late_error_o,
  output logic posted_late_toggle_o,
  output logic core_quiesce_ack_o,
  output logic core_transport_reset_ready_o,
  input logic awvalid_i, arvalid_i, wvalid_i,
  output logic awready_o, arready_o, wready_o,
  input lpddr5_mc_contract_pkg::lpddr5_mc_axi_address_t aw_i, ar_i,
  input lpddr5_mc_contract_pkg::lpddr5_mc_axi_write_t w_i,
  output logic bvalid_o, rvalid_o,
  input logic bready_i, rready_i,
  output lpddr5_mc_contract_pkg::lpddr5_mc_axi_b_t b_o,
  output lpddr5_mc_contract_pkg::lpddr5_mc_axi_read_t r_o,
  output logic proposal_valid_o,
  input logic proposal_ready_i,
  output lpddr5_mc_axi_pkg::lpddr5_mc_axi_proposal_t proposal_o,
  input logic lease_valid_i,
  output logic lease_ready_o,
  input lpddr5_mc_axi_pkg::lpddr5_mc_axi_lease_command_t lease_i,
  output logic lease_ack_valid_o,
  input logic lease_ack_ready_i,
  output lpddr5_mc_axi_pkg::lpddr5_mc_axi_lease_ack_t lease_ack_o,
  output logic accepted_valid_o,
  input logic accepted_ready_i,
  output lpddr5_mc_axi_pkg::lpddr5_mc_axi_proposal_t accepted_o,
  output logic core_wvalid_o,
  input logic core_wready_i,
  output lpddr5_mc_host_pkg::lpddr5_mc_host_write_t core_w_o,
  input logic core_bvalid_i, core_rvalid_i,
  output logic core_bready_o, core_rready_o,
  input lpddr5_mc_axi_pkg::lpddr5_mc_axi_b_packet_t core_b_i,
  input lpddr5_mc_axi_pkg::lpddr5_mc_axi_r_packet_t core_r_i,
  input logic core_retire_valid_i,
  output logic core_retire_ready_o,
  input lpddr5_mc_host_pkg::lpddr5_mc_host_response_event_t core_retire_i,
  output logic core_event_valid_o,
  input logic core_event_ready_i,
  output lpddr5_mc_host_pkg::lpddr5_mc_host_response_event_t core_event_o
);
  import lpddr5_mc_contract_pkg::*;
  import lpddr5_mc_host_pkg::*;
  import lpddr5_mc_axi_pkg::*;
  typedef struct packed {
    logic valid, retired, acknowledged, exposed;
    logic [15:0] generation;
    logic [63:0] sequence_number;
    lpddr5_mc_axi_address_t address;
    logic [8:0] w_received, r_received;
    logic [1:0] error;
  } ledger_t;
  ledger_t writes [DEPTH], reads [DEPTH];
  // High bits identify a private per-port allocation epoch. The low bits
  // identify each AW/AR uniquely in that epoch, regardless of slot or ID.
  logic [63:0] sequence_q;
  logic epoch_ready, write_pending, b_feedback_pending, r_feedback_pending;
  // Validate the complete mailbox image before admission. Retain only the
  // source-side credit, mapping and identity fields; QoS/data-path policy is
  // owned by the common host engine.
  typedef struct packed {
    logic posted;
    logic [1:0][7:0] read_limit, write_limit;
    logic [31:0] boot_epoch, config_epoch;
    lpddr5_mc_host_region_t [7:0] regions;
  } endpoint_config_t;
  endpoint_config_t config_q;
  lpddr5_mc_host_config_t recovery_config_q;
  logic epoch_valid_q, ever_epoch_q, fault_q, source_settled;
  logic recovery_request_q, recovery_seen_q, recovery_ack_q, source_rearm, recovery_inflight_q;
  (* ASYNC_REG = "TRUE" *) logic [1:0] recovery_sync_q, recovery_ack_sync_q, enable_sync_q;
  (* ASYNC_REG = "TRUE" *) logic [1:0] settled_sync_q, abort_settled_sync_q, fault_sync_q, admission_idle_sync_q;
  (* ASYNC_REG = "TRUE" *) logic [1:0] quiesce_request_sync_q, quiesce_ack_sync_q;
  logic source_settled_q, source_abort_settled_q, source_admission_idle_q, source_quiesce_ack_q;
  logic axi_reset_n, source_link_reset_n, quiesce_reset_n;
  logic previous_enable_q, admission_idle;
  logic [9:0] local_faults, remote_faults;
  logic [9:0] local_reset_ready, remote_reset_ready;
  // Other queue occupancies do not own address-import settlement. Their
  // owning payload/response protocols retain their separate drain contracts.
  logic [9:0] unused_pending;
  assign unused_pending[3:2] = 0;
  assign unused_pending[8:7] = 0;
  logic operational, candidate_valid_q, candidate_sent_q, granted_q;
  logic [1:0] candidate_error_q;
  lpddr5_mc_axi_proposal_t candidate_q;
  int free_write, free_read, w_owner, synthetic_b, synthetic_r;
  int write_count, read_count;
  logic proposal_local_valid, proposal_local_ready;
  logic lease_local_valid, lease_local_ready, lease_ack_local_valid, lease_ack_local_ready;
  logic revoke_active_q, lease_ack_pending_q, lease_frozen_q, request_pending_q;
  logic [63:0] owned_mask_q;
  logic [63:0] lease_token_q;
  lpddr5_mc_axi_lease_command_t lease_local, revoke_q;
  lpddr5_mc_axi_lease_ack_t lease_ack_q;
  lpddr5_mc_axi_proposal_t selected_address, acceptance;
  logic selected_valid, selected_mapped, selected_lease_hit, revoke_drained;
  logic [1:0] acceptance_error;
  logic accepted_local_valid, accepted_local_ready, acceptance_pending, w_local_valid, w_local_ready;
  lpddr5_mc_host_write_t w_local;
  logic b_local_valid, b_local_ready, r_local_valid, r_local_ready;
  lpddr5_mc_axi_b_packet_t b_local, b_held_q;
  lpddr5_mc_axi_r_packet_t r_local, r_held_q;
  logic retire_local_valid, retire_local_ready;
  lpddr5_mc_host_response_event_t retire_local;
  logic b_active_q, r_active_q, b_exposed_q;
  logic b_event_pending_q, r_event_pending_q;
  lpddr5_mc_host_response_event_t b_event_q, r_event_q, b_event_new, r_event_new;
  logic b_event_create, r_event_create;
  logic b_event_local_valid, b_event_local_ready, r_event_local_valid, r_event_local_ready;
  lpddr5_mc_host_response_event_t b_event_local, r_event_local;
  logic b_event_remote_valid, b_event_remote_ready, r_event_remote_valid, r_event_remote_ready;
  lpddr5_mc_host_response_event_t b_event_remote, r_event_remote;
  logic event_turn_q, choose_read_event;
  logic fresh_epoch;

  initial begin
    assert (DEPTH inside {16,32,64}) else $fatal(1,"AXI endpoint DEPTH");
    assert (PORT_INDEX inside {0,1}) else $fatal(1,"AXI endpoint PORT_INDEX");
  end
  // The private endpoint accepts an asynchronous local AXI reset. Only this
  // reset may discard its authoritative accepted ledger. Remote reset/fatal
  // instead aborts transport through a separate locally released reset.
  lpddr5_mc_reset_sync axi_reset (
    .clk_i(axi_clk_i),.arst_ni(axi_rst_ni),.rst_no(axi_reset_n)
  );
  lpddr5_mc_reset_sync source_link_reset (
    .clk_i(axi_clk_i),.arst_ni(core_link_rst_ni && axi_reset_n),.rst_no(source_link_reset_n)
  );

  // This bundled initialization mailbox is independent of the aborted payload
  // FIFOs. The core freezes the complete snapshot before toggling request and
  // holds it through acknowledgement; only single-bit controls synchronize.
  always_ff @(posedge core_clk_i or negedge core_link_rst_ni) begin
    if (!core_link_rst_ni) begin
      recovery_request_q <= 0;
      recovery_config_q <= '0;
      recovery_ack_sync_q <= 0;
      core_initialized_o <= 0;
      recovery_inflight_q <= 0;
      event_turn_q <= 0;
    end else begin
      recovery_ack_sync_q <= {recovery_ack_sync_q[0],recovery_ack_q};
      if (core_rearm_i) begin
        recovery_config_q <= core_cfg_i;
        recovery_request_q <= ~recovery_request_q;
        core_initialized_o <= 0;
        recovery_inflight_q <= 1;
      end else if (recovery_inflight_q && recovery_request_q == recovery_ack_sync_q[1]
                   && !(|remote_faults) && !fault_sync_q[1]) begin
        core_initialized_o <= 1; recovery_inflight_q <= 0;
      end
      if (core_event_valid_o && core_event_ready_i) event_turn_q <= ~choose_read_event;
    end
  end
  // Fatal fencing resets payload transport, but must not prevent observation
  // of actual surviving host settlement while fatal remains asserted.
  always_ff @(posedge core_clk_i or negedge core_rst_ni) begin
    if (!core_rst_ni) begin
      settled_sync_q <= 0; abort_settled_sync_q <= 0; admission_idle_sync_q <= 0; fault_sync_q <= 2'b11;
      quiesce_ack_sync_q <= 0;
    end else begin
      settled_sync_q <= {settled_sync_q[0],source_settled_q};
      // Combine before synchronization: independent settled/fault bit pipelines
      // could otherwise join a stale healthy "empty" with a new abort.
      abort_settled_sync_q <= {abort_settled_sync_q[0],source_abort_settled_q};
      admission_idle_sync_q <= {admission_idle_sync_q[0],source_admission_idle_q};
      fault_sync_q <= {fault_sync_q[0],fault_q};
      quiesce_ack_sync_q <= {quiesce_ack_sync_q[0],source_quiesce_ack_q};
    end
  end
  // Observe two consecutive resolved samples. Stage zero of enable_sync_q
  // drives only the second synchronizer stage.
  assign admission_idle = !enable_sync_q[1] && !previous_enable_q
    && !candidate_valid_q && !acceptance_pending && !request_pending_q
    && !revoke_active_q && !lease_ack_pending_q && !lease_local_valid;
  // Only source flops drive control synchronizers. Registering the reductions
  // prevents a decode glitch when several ledger bits change at one edge.
  always_ff @(posedge axi_clk_i or negedge axi_reset_n) begin
    if (!axi_reset_n) begin
      source_settled_q <= 0; source_abort_settled_q <= 0; source_admission_idle_q <= 0;
    end else begin
      source_settled_q <= source_settled;
      source_abort_settled_q <= fault_q && source_settled;
      source_admission_idle_q <= admission_idle;
    end
  end
  // A new disable generation needs a new acknowledgement even if an old idle
  // level is still visible while this source clock is stopped. This control
  // handshake survives payload abort, but raw core reset starts a fresh one.
  lpddr5_mc_reset_sync quiesce_reset (
    .clk_i(axi_clk_i),.arst_ni(core_rst_ni && axi_reset_n),.rst_no(quiesce_reset_n)
  );
  always_ff @(posedge axi_clk_i or negedge quiesce_reset_n) begin
    if (!quiesce_reset_n) begin
      quiesce_request_sync_q <= 0; source_quiesce_ack_q <= 0;
    end else begin
      quiesce_request_sync_q <= {quiesce_request_sync_q[0],core_quiesce_request_i};
      if (admission_idle) source_quiesce_ack_q <= quiesce_request_sync_q[1];
    end
  end
  assign core_settled_o = settled_sync_q[1];
  assign core_abort_settled_o = abort_settled_sync_q[1];
  assign core_admission_idle_o = admission_idle_sync_q[1];
  assign core_quiesce_ack_o = quiesce_ack_sync_q[1];
  assign core_transport_reset_ready_o = &remote_reset_ready;
  assign core_fault_o = fault_sync_q[1] || (core_initialized_o && |remote_faults);
  always_ff @(posedge axi_clk_i or negedge source_link_reset_n) begin
    if (!source_link_reset_n) begin recovery_sync_q <= 0; recovery_seen_q <= 0; recovery_ack_q <= 0; end
    else begin
      recovery_sync_q <= {recovery_sync_q[0],recovery_request_q};
      if (source_rearm) begin
        recovery_seen_q <= recovery_sync_q[1];
        recovery_ack_q <= recovery_sync_q[1];
      end
    end
  end
  always_ff @(posedge axi_clk_i or negedge axi_reset_n) begin
    if (!axi_reset_n) begin enable_sync_q <= 0; previous_enable_q <= 1; end
    else begin
      enable_sync_q <= {enable_sync_q[0],core_enable_i};
      previous_enable_q <= enable_sync_q[1];
    end
  end
  assign fresh_epoch = !ever_epoch_q || recovery_config_q.boot_epoch > config_q.boot_epoch
    || (!fault_q && recovery_config_q.boot_epoch == config_q.boot_epoch
        && recovery_config_q.config_epoch > config_q.config_epoch);
  // Healthy epoch replacement must consume every old retirement before slot
  // generations can restart. After a fault, transport reset has discarded that
  // retirement queue, so the surviving host-handshake ledger owns settlement.
  assign source_rearm = source_link_reset_n && recovery_sync_q[1] != recovery_seen_q
    && (&local_reset_ready) && source_settled && (fault_q || revoke_drained) && fresh_epoch
    && configuration_valid(recovery_config_q,CHANNELS,RANKS,ADDRESS_BITS);
  assign operational = epoch_valid_q && !fault_q && !(|local_faults) && source_link_reset_n;

`define AXI_L2C(NAME, INDEX, TYPE, SIZE, SV, SR, SD, DV, DR, DD, WP) \
  lpddr5_mc_async_fifo #(.WIDTH($bits(TYPE)),.DEPTH(SIZE)) NAME ( \
    .wclk_i(axi_clk_i),.wrst_ni(axi_reset_n),.w_enable_i(1'b1),.w_rearm_i(source_rearm), \
    .w_rearm_ready_o(local_reset_ready[INDEX]),.w_pending_o(WP), \
    .wvalid_i(SV),.wready_o(SR),.wdata_i(SD),.w_fault_o(local_faults[INDEX]), \
    .rclk_i(core_clk_i),.rrst_ni(core_link_rst_ni),.r_enable_i(1'b1),.r_rearm_i(core_rearm_i), \
    .r_rearm_ready_o(remote_reset_ready[INDEX]), \
    .rvalid_o(DV),.rready_i(DR),.rdata_o(DD),.r_fault_o(remote_faults[INDEX]) \
  );
`define AXI_C2L(NAME, INDEX, TYPE, SIZE, SV, SR, SD, DV, DR, DD) \
  lpddr5_mc_async_fifo #(.WIDTH($bits(TYPE)),.DEPTH(SIZE)) NAME ( \
    .wclk_i(core_clk_i),.wrst_ni(core_link_rst_ni),.w_enable_i(1'b1),.w_rearm_i(core_rearm_i), \
    .w_rearm_ready_o(remote_reset_ready[INDEX]),.w_pending_o(unused_pending[INDEX]), \
    .wvalid_i(SV),.wready_o(SR),.wdata_i(SD),.w_fault_o(remote_faults[INDEX]), \
    .rclk_i(axi_clk_i),.rrst_ni(axi_reset_n),.r_enable_i(1'b1),.r_rearm_i(source_rearm), \
    .r_rearm_ready_o(local_reset_ready[INDEX]), \
    .rvalid_o(DV),.rready_i(DR),.rdata_o(DD),.r_fault_o(local_faults[INDEX]) \
  );
  `AXI_L2C(proposals,0,lpddr5_mc_axi_proposal_t,2,proposal_local_valid,proposal_local_ready,candidate_q,
    proposal_valid_o,proposal_ready_i,proposal_o,unused_pending[0])
  `AXI_C2L(lease_commands,1,lpddr5_mc_axi_lease_command_t,2,lease_valid_i,lease_ready_o,lease_i,
    lease_local_valid,lease_local_ready,lease_local)
  `AXI_L2C(acceptances,2,lpddr5_mc_axi_proposal_t,2,accepted_local_valid,accepted_local_ready,acceptance,
    accepted_valid_o,accepted_ready_i,accepted_o,acceptance_pending)
  `AXI_L2C(write_data,3,lpddr5_mc_host_write_t,16,w_local_valid,w_local_ready,w_local,
    core_wvalid_o,core_wready_i,core_w_o,write_pending)
  `AXI_C2L(write_responses,4,lpddr5_mc_axi_b_packet_t,DEPTH,core_bvalid_i,core_bready_o,core_b_i,
    b_local_valid,b_local_ready,b_local)
  `AXI_C2L(read_responses,5,lpddr5_mc_axi_r_packet_t,DEPTH,core_rvalid_i,core_rready_o,core_r_i,
    r_local_valid,r_local_ready,r_local)
  `AXI_C2L(retirements,6,lpddr5_mc_host_response_event_t,DEPTH,core_retire_valid_i,core_retire_ready_o,core_retire_i,
    retire_local_valid,retire_local_ready,retire_local)
  `AXI_L2C(b_events,7,lpddr5_mc_host_response_event_t,DEPTH,b_event_local_valid,b_event_local_ready,b_event_local,
    b_event_remote_valid,b_event_remote_ready,b_event_remote,b_feedback_pending)
  `AXI_L2C(r_events,8,lpddr5_mc_host_response_event_t,DEPTH,r_event_local_valid,r_event_local_ready,r_event_local,
    r_event_remote_valid,r_event_remote_ready,r_event_remote,r_feedback_pending)
  `AXI_L2C(lease_acks,9,lpddr5_mc_axi_lease_ack_t,2,lease_ack_local_valid,lease_ack_local_ready,lease_ack_q,
    lease_ack_valid_o,lease_ack_ready_i,lease_ack_o,unused_pending[9])
`undef AXI_L2C
`undef AXI_C2L

  always_comb begin
    free_write = -1; free_read = -1; w_owner = -1; synthetic_b = -1; synthetic_r = -1;
    write_count = 0; read_count = 0; source_settled = !candidate_valid_q && !b_active_q && !r_active_q;
    for (int i=0;i<DEPTH;i++) begin
      if (!writes[i].valid && free_write < 0) free_write = i;
      if (!reads[i].valid && free_read < 0) free_read = i;
      if (writes[i].valid) begin
        write_count++;
        source_settled &= writes[i].acknowledged;
        if (writes[i].w_received <= {1'b0,writes[i].address.len}
            && (w_owner < 0 || writes[i].sequence_number < writes[w_owner].sequence_number)) w_owner = i;
        if (!writes[i].acknowledged && (synthetic_b < 0 || writes[i].sequence_number < writes[synthetic_b].sequence_number))
          synthetic_b = i;
      end
      if (reads[i].valid) begin
        read_count++;
        source_settled &= reads[i].acknowledged;
        if (!reads[i].acknowledged && (synthetic_r < 0 || reads[i].sequence_number < reads[synthetic_r].sequence_number))
          synthetic_r = i;
      end
    end
    // A retirement proves that the core has consumed the source handshake
    // and completed integrity. Fence only new addresses at the boundary so
    // outstanding W, R, B and CDC feedback can always finish. Publication
    // witnesses include FIFO entries until the other clock consumes them.
    revoke_drained = !b_active_q && !r_active_q && write_count == 0 && read_count == 0;
    epoch_ready = sequence_q[15:0] != 0
      || (revoke_drained && !acceptance_pending && !write_pending
          && !b_event_pending_q && !r_event_pending_q
          && !b_feedback_pending && !r_feedback_pending
          && !b_local_valid && !r_local_valid && !retire_local_valid);
    selected_address = '0;
    selected_valid = 0;
    if (awvalid_i && free_write >= 0 && write_count < int'(config_q.write_limit[PORT_INDEX])) begin
      selected_address.address.axi = aw_i;
      selected_address.address.slot = 6'(free_write);
      selected_address.address.generation = sequence_q[15:0];
      selected_address.write_access = 1;
      selected_valid = 1;
    end else if (arvalid_i && free_read >= 0 && read_count < int'(config_q.read_limit[PORT_INDEX])) begin
      selected_address.address.axi = ar_i;
      selected_address.address.slot = 6'(free_read);
      selected_address.address.generation = sequence_q[15:0];
      selected_valid = 1;
    end
    selected_address.address.sequence_number = sequence_q;
    selected_address.boot_epoch = config_q.boot_epoch;
    selected_address.config_epoch = config_q.config_epoch;
    selected_mapped = burst_mapped(selected_address.address.axi,config_q.regions,DATA_BITS,ID_BITS,ADDRESS_BITS);
    selected_address.footprint = burst_footprint(selected_address.address.axi,selected_mapped);
    selected_lease_hit = !lease_frozen_q
      && (selected_address.footprint & owned_mask_q) == selected_address.footprint;
    // An exposed revoke fences READY on its consumption edge as well. W and
    // response traffic keep draining until every old acceptance is retired.
    lease_local_ready = operational && !revoke_active_q && !lease_ack_pending_q;
    lease_ack_local_valid = operational && lease_ack_pending_q;
    proposal_local_valid = candidate_valid_q && !candidate_sent_q && operational && enable_sync_q[1];
    acceptance = candidate_valid_q ? candidate_q : selected_address;
    acceptance_error = candidate_valid_q ? candidate_error_q : (selected_mapped ? 2'b00 : 2'b11);
    accepted_local_valid = operational && epoch_ready && sequence_q != '1
      && !(lease_local_valid && lease_local.revoke)
      && !lease_frozen_q
      && (candidate_valid_q ? (granted_q && (candidate_q.write_access ? awvalid_i : arvalid_i))
                            : (enable_sync_q[1] && selected_valid && selected_lease_hit));
    awready_o = accepted_local_valid && acceptance.write_access && accepted_local_ready;
    arready_o = accepted_local_valid && !acceptance.write_access && accepted_local_ready;
    w_local = '0;
    wready_o = 0;
    if (w_owner >= 0) begin
      w_local.axi = w_i;
      w_local.slot = 6'(w_owner);
      w_local.generation = writes[w_owner].generation;
      wready_o = operational ? w_local_ready : fault_q;
    end
    w_local_valid = wvalid_i && wready_o && operational;
    bvalid_o = b_active_q; b_o = b_held_q.axi;
    rvalid_o = r_active_q; r_o = r_held_q.axi;
    b_local_ready = !b_active_q && !b_event_pending_q && b_event_local_ready;
    r_local_ready = (!r_active_q || rready_i) && !r_event_pending_q && r_event_local_ready;
    if (!operational) begin b_local_ready = 1; r_local_ready = 1; end
    retire_local_ready = 1;

    b_event_new = '0; r_event_new = '0;
    b_event_new.slot = b_held_q.slot; b_event_new.generation = b_held_q.generation;
    b_event_new.write_response = 1; b_event_new.response = b_held_q.axi.response;
    b_event_new.exposed = b_active_q && !b_exposed_q;
    b_event_new.handshaken = b_active_q && bready_i;
    b_event_create = b_event_new.exposed || b_event_new.handshaken;
    r_event_new.slot = r_held_q.slot; r_event_new.generation = r_held_q.generation;
    r_event_new.response = r_held_q.axi.response;
    if (r_active_q && int'(r_held_q.slot)<DEPTH)
      r_event_new.exposed = !reads[$clog2(DEPTH)'(r_held_q.slot)].exposed;
    r_event_new.handshaken = r_active_q && rready_i && r_held_q.axi.last;
    r_event_create = r_event_new.exposed || r_event_new.handshaken;
    b_event_local_valid = operational && (b_event_pending_q || b_event_create);
    r_event_local_valid = operational && (r_event_pending_q || r_event_create);
    b_event_local = b_event_pending_q ? b_event_q : b_event_new;
    r_event_local = r_event_pending_q ? r_event_q : r_event_new;
    choose_read_event = r_event_remote_valid && (!b_event_remote_valid || event_turn_q);
    core_event_valid_o = b_event_remote_valid || r_event_remote_valid;
    core_event_o = choose_read_event ? r_event_remote : b_event_remote;
    b_event_remote_ready = core_event_ready_i && !choose_read_event;
    r_event_remote_ready = core_event_ready_i && choose_read_event;
  end

  // Control entries are immutable until their actual FIFO handshake. Reset
  // and fatal fencing explicitly abort an old transport generation.
  assert property (@(posedge axi_clk_i) disable iff (!operational)
    lease_ack_local_valid && !lease_ack_local_ready |=> lease_ack_local_valid && $stable(lease_ack_q));
  assert property (@(posedge axi_clk_i) disable iff (!operational)
    lease_local_valid && !lease_local_ready |=> lease_local_valid && $stable(lease_local));
  assert property (@(posedge core_clk_i) disable iff (!core_initialized_o)
    lease_ack_valid_o && !lease_ack_ready_i |=> lease_ack_valid_o && $stable(lease_ack_o));

  // This endpoint is the authority for B exposure, including a consumed B
  // whose retirement has not crossed back. One posted-loss indication per
  // abort survives local and operational resets, even with PCLK stopped.
  // Only a new APB-driven recovery and publication can enable another epoch.
  logic cold_axi_reset_n, exposed_okay, posted_loss_seen_q;
  lpddr5_mc_reset_sync cold_axi_reset (
    .clk_i(axi_clk_i),.arst_ni(cold_rst_ni),.rst_no(cold_axi_reset_n)
  );
  always_comb begin
    exposed_okay = b_active_q && b_held_q.axi.response == 0;
    // A completed entry stays valid for one cycle after local retirement.
    // Its posted write is already safe if an abort arrives in that cycle.
    for (int i=0;i<DEPTH;i++)
      exposed_okay |= writes[i].valid && !writes[i].retired && writes[i].exposed && writes[i].error == 0;
  end
  always_ff @(posedge axi_clk_i or negedge cold_axi_reset_n) begin
    if (!cold_axi_reset_n) begin
      posted_late_toggle_o <= 0;
      posted_loss_seen_q <= 0;
    end else if (source_rearm) posted_loss_seen_q <= 0;
    else if (epoch_valid_q && (|local_faults) && config_q.posted && exposed_okay && !posted_loss_seen_q) begin
      posted_late_toggle_o <= ~posted_late_toggle_o;
      posted_loss_seen_q <= 1;
    end
  end

  always_ff @(posedge axi_clk_i or negedge axi_reset_n) begin : ledger
    if (!axi_reset_n) begin
      for (int i=0;i<DEPTH;i++) begin writes[i] <= '0; reads[i] <= '0; end
      config_q <= '0; epoch_valid_q <= 0; ever_epoch_q <= 0; fault_q <= 1; sequence_q <= 0; late_error_o <= 0;
      candidate_valid_q <= 0; candidate_sent_q <= 0; granted_q <= 0;
      candidate_q <= '0; candidate_error_q <= 0;
      owned_mask_q <= 0; lease_token_q <= 0; lease_frozen_q <= 1; request_pending_q <= 0;
      revoke_active_q <= 0; revoke_q <= '0; lease_ack_pending_q <= 0; lease_ack_q <= '0;
      b_active_q <= 0; r_active_q <= 0; b_exposed_q <= 0;
      b_held_q <= '0; r_held_q <= '0;
      b_event_pending_q <= 0; r_event_pending_q <= 0; b_event_q <= '0; r_event_q <= '0;
    end else begin
      if (fault_q) begin
        candidate_valid_q <= 0; granted_q <= 0; request_pending_q <= 0;
        owned_mask_q <= 0; lease_frozen_q <= 1; revoke_active_q <= 0; lease_ack_pending_q <= 0;
      end
      if (!enable_sync_q[1] && candidate_valid_q && !candidate_sent_q)
        candidate_valid_q <= 0;
      if (epoch_valid_q && (|local_faults)) begin
        fault_q <= 1; candidate_valid_q <= 0; granted_q <= 0;
        b_event_pending_q <= 0; r_event_pending_q <= 0;
        for (int i=0;i<DEPTH;i++) begin
          if (writes[i].valid && writes[i].error == 0) writes[i].error <= 2'b10;
          if (reads[i].valid && reads[i].error == 0) reads[i].error <= 2'b10;
        end
        if (exposed_okay) late_error_o <= 1;
      end
      if (source_rearm) begin
        config_q <= '{posted: recovery_config_q.posted, read_limit: recovery_config_q.read_limit, write_limit: recovery_config_q.write_limit,
          boot_epoch: recovery_config_q.boot_epoch, config_epoch: recovery_config_q.config_epoch,
          regions: recovery_config_q.regions};
        epoch_valid_q <= 1; ever_epoch_q <= 1; fault_q <= 0;
        candidate_valid_q <= 0; granted_q <= 0; candidate_sent_q <= 0;
        owned_mask_q <= 0; lease_token_q <= 0; lease_frozen_q <= 1; request_pending_q <= 0;
        revoke_active_q <= 0; lease_ack_pending_q <= 0;
        b_event_pending_q <= 0; r_event_pending_q <= 0;
        if (!ever_epoch_q || recovery_config_q.boot_epoch > config_q.boot_epoch) begin
          sequence_q <= 0;
          for (int i=0;i<DEPTH;i++) begin writes[i] <= '0; reads[i] <= '0; end
        end
      end
      // Only exhaustion of the full sequence requires a fresh boot.
      // The next 16-bit generation can restart after per-port drain.
      if (operational && enable_sync_q[1] && sequence_q == '1 && (awvalid_i || arvalid_i))
        fault_q <= 1;
      if (operational && enable_sync_q[1] && !candidate_valid_q && selected_valid
          && !selected_lease_hit && epoch_ready && sequence_q != '1) begin
        candidate_q <= selected_address;
        candidate_valid_q <= 1; candidate_sent_q <= 0; granted_q <= 0;
        candidate_error_q <= selected_mapped ? 2'b00 : 2'b11;
      end
      if (proposal_local_valid && proposal_local_ready) begin
        candidate_sent_q <= 1; request_pending_q <= 1;
      end
      if (lease_ack_pending_q && lease_ack_local_ready) lease_ack_pending_q <= 0;
      if (lease_local_valid && lease_local_ready) begin
        if (lease_local.boot_epoch != config_q.boot_epoch || lease_local.config_epoch != config_q.config_epoch
            || lease_token_q == '1 || lease_local.token != lease_token_q+1) fault_q <= 1;
        else begin
          lease_token_q <= lease_local.token;
          if (lease_local.revoke) begin
            owned_mask_q <= 0; lease_frozen_q <= 1;
            revoke_q <= lease_local; revoke_active_q <= 1;
          end else if (lease_local.mask == 0 || !candidate_valid_q || !candidate_sent_q
              || (lease_local.mask & candidate_q.footprint) != candidate_q.footprint) fault_q <= 1;
          else begin
            owned_mask_q <= lease_local.mask; lease_frozen_q <= 0; granted_q <= 1;
            lease_ack_q.command <= lease_local; lease_ack_q.accepted_next_sequence <= sequence_q;
            lease_ack_pending_q <= 1;
          end
        end
      end
      if (revoke_active_q && revoke_drained) begin
        lease_ack_q.command <= revoke_q; lease_ack_q.accepted_next_sequence <= sequence_q;
        lease_ack_pending_q <= 1; revoke_active_q <= 0;
      end
      if (candidate_valid_q && operational
          && ((candidate_q.write_access && awvalid_i && aw_i != candidate_q.address.axi)
              || (!candidate_q.write_access && arvalid_i && ar_i != candidate_q.address.axi))) fault_q <= 1;
      if (awready_o || arready_o) begin
        ledger_t entry;
        entry = '0; entry.valid = 1; entry.address = acceptance.address.axi;
        entry.generation = acceptance.address.generation; entry.sequence_number = sequence_q; entry.error = acceptance_error;
        if (awready_o) writes[$clog2(DEPTH)'(acceptance.address.slot)] <= entry;
        else reads[$clog2(DEPTH)'(acceptance.address.slot)] <= entry;
        sequence_q <= sequence_q+1;
        candidate_valid_q <= 0; candidate_sent_q <= 0; granted_q <= 0; request_pending_q <= 0;
      end
      if (wvalid_i && wready_o && w_owner >= 0) begin
        writes[w_owner].w_received <= writes[w_owner].w_received+1;
        if (w_i.last != (writes[w_owner].w_received == {1'b0,writes[w_owner].address.len}) && writes[w_owner].error == 0)
          writes[w_owner].error <= 2'b10;
      end
      if (retire_local_valid && retire_local_ready && operational && int'(retire_local.slot)<DEPTH) begin
        // Every effect, including a reported error, belongs to this exact live
        // generation. A stale same-slot retirement cannot modify a new owner.
        if (retire_local.write_response && writes[$clog2(DEPTH)'(retire_local.slot)].valid
            && writes[$clog2(DEPTH)'(retire_local.slot)].generation == retire_local.generation) begin
          if (retire_local.exposed || retire_local.handshaken) fault_q <= 1;
          else begin
            writes[$clog2(DEPTH)'(retire_local.slot)].retired <= 1;
            if (retire_local.response != 0 && writes[$clog2(DEPTH)'(retire_local.slot)].error == 0)
              writes[$clog2(DEPTH)'(retire_local.slot)].error <= retire_local.response;
          end
        end
        if (!retire_local.write_response && reads[$clog2(DEPTH)'(retire_local.slot)].valid
            && reads[$clog2(DEPTH)'(retire_local.slot)].generation == retire_local.generation) begin
          if (retire_local.exposed || retire_local.handshaken) fault_q <= 1;
          else begin
            reads[$clog2(DEPTH)'(retire_local.slot)].retired <= 1;
            if (retire_local.response != 0 && reads[$clog2(DEPTH)'(retire_local.slot)].error == 0)
              reads[$clog2(DEPTH)'(retire_local.slot)].error <= retire_local.response;
          end
        end
      end
      for (int i=0;i<DEPTH;i++) begin
        if (writes[i].valid && writes[i].acknowledged && writes[i].retired) writes[i].valid <= 0;
        if (reads[i].valid && reads[i].acknowledged && reads[i].retired) reads[i].valid <= 0;
      end
      if (b_event_pending_q && b_event_local_ready) b_event_pending_q <= 0;
      if (r_event_pending_q && r_event_local_ready) r_event_pending_q <= 0;
      if (b_event_create && operational && (b_event_pending_q || !b_event_local_ready)) begin
        b_event_pending_q <= 1; b_event_q <= b_event_new;
        if (b_event_pending_q && !b_event_local_ready) begin
          b_event_q.exposed <= b_event_q.exposed || b_event_new.exposed;
          b_event_q.handshaken <= b_event_q.handshaken || b_event_new.handshaken;
        end
      end
      if (r_event_create && operational && (r_event_pending_q || !r_event_local_ready)) begin
        r_event_pending_q <= 1; r_event_q <= r_event_new;
        if (r_event_pending_q && !r_event_local_ready) begin
          r_event_q.exposed <= r_event_q.exposed || r_event_new.exposed;
          r_event_q.handshaken <= r_event_q.handshaken || r_event_new.handshaken;
        end
      end
      if (b_active_q) begin
        b_exposed_q <= 1;
        writes[$clog2(DEPTH)'(b_held_q.slot)].exposed <= 1;
        if (bready_i) begin b_active_q <= 0; writes[$clog2(DEPTH)'(b_held_q.slot)].acknowledged <= 1; end
      end
      if (r_active_q) begin
        reads[$clog2(DEPTH)'(r_held_q.slot)].exposed <= 1;
        if (rready_i) begin
          r_active_q <= 0;
          reads[$clog2(DEPTH)'(r_held_q.slot)].r_received <= reads[$clog2(DEPTH)'(r_held_q.slot)].r_received+1;
          if (r_held_q.axi.last) reads[$clog2(DEPTH)'(r_held_q.slot)].acknowledged <= 1;
        end
      end
      if (!b_active_q) begin
        if (operational && b_local_valid && b_local_ready) begin
          if (int'(b_local.slot)<DEPTH && writes[$clog2(DEPTH)'(b_local.slot)].valid
              && writes[$clog2(DEPTH)'(b_local.slot)].generation == b_local.generation && !writes[$clog2(DEPTH)'(b_local.slot)].acknowledged) begin
            b_held_q <= b_local; b_active_q <= 1; b_exposed_q <= 0;
            if (b_local.axi.response != 0) writes[$clog2(DEPTH)'(b_local.slot)].error <= b_local.axi.response;
          end else fault_q <= 1;
        end else if (!operational && fault_q && synthetic_b >= 0
            && writes[synthetic_b].w_received > {1'b0,writes[synthetic_b].address.len}) begin
          b_held_q.axi.id <= writes[synthetic_b].address.id;
          b_held_q.axi.response <= writes[synthetic_b].error == 3 ? 2'b11 : 2'b10;
          b_held_q.slot <= 6'(synthetic_b); b_held_q.generation <= writes[synthetic_b].generation;
          b_active_q <= 1; b_exposed_q <= 0;
        end
      end
      // Elastic replacement observes the old ledger on this edge. Exclude
      // the just-consumed final identity explicitly; its acknowledged bit is
      // not visible until the nonblocking updates below this edge commit.
      if (!r_active_q || (rready_i && operational)) begin
        if (operational && r_local_valid && r_local_ready) begin
          if (int'(r_local.slot)<DEPTH && reads[$clog2(DEPTH)'(r_local.slot)].valid
              && reads[$clog2(DEPTH)'(r_local.slot)].generation == r_local.generation && !reads[$clog2(DEPTH)'(r_local.slot)].acknowledged
              && !(r_active_q && rready_i && r_held_q.axi.last
                   && r_local.slot == r_held_q.slot && r_local.generation == r_held_q.generation)) begin
            r_held_q <= r_local; r_active_q <= 1;
            if (r_local.axi.response != 0) reads[$clog2(DEPTH)'(r_local.slot)].error <= r_local.axi.response;
          end else fault_q <= 1;
        end else if (!operational && fault_q && synthetic_r >= 0) begin
          r_held_q.axi.id <= reads[synthetic_r].address.id; r_held_q.axi.data <= 0;
          r_held_q.axi.response <= reads[synthetic_r].error == 3 ? 2'b11 : 2'b10;
          r_held_q.axi.last <= reads[synthetic_r].r_received == {1'b0,reads[synthetic_r].address.len};
          r_held_q.slot <= 6'(synthetic_r); r_held_q.generation <= reads[synthetic_r].generation; r_active_q <= 1;
        end
      end
    end
  end
endmodule
