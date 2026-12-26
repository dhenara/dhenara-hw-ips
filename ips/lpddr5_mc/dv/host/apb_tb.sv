module apb_tb;
  timeunit 1ns;
  timeprecision 1ps;
  import lpddr5_mc_contract_pkg::*;
  import lpddr5_mc_apb_metadata_pkg::*;
  import lpddr5_mc_apb_pkg::*;
  localparam int PUBLICATION_TIMEOUT = 900;
  logic pclk = 0;
  always #5 pclk <= ~pclk;
  logic preset_n = 0, cold_preset_n = 0;
  logic psel = 0, penable = 0, pready;
  lpddr5_mc_apb_request_t req = '0;
  lpddr5_mc_apb_response_t rsp;
  logic enabled = 0, quiesced = 1, settled = 1;
  logic [1:0] active_fsp = 0;
  logic link_fault = 0, recovery = 0, global_valid = 0, global_ready;
  lpddr5_mc_register_image_t global_status;
  logic [1:0] status_valid = 0, status_ready;
  lpddr5_mc_channel_status_t [1:0] status;
  logic [1:0] cfg_valid, cfg_ready = '1;
  lpddr5_mc_config_mailbox_t [1:0] cfg;
  lpddr5_mc_register_image_t [1:0] cfg_image, active_image;
  logic [31:0] cfg_boot, epoch;
  logic [1:0] ack_valid = 0, ack_ready;
  lpddr5_mc_publication_ack_t [1:0] ack = '0;
  logic cmd_valid, cmd_ready = 1;
  lpddr5_mc_control_command_t cmd;
  logic [2:0] protection;
  logic irq, cfg_good, fault, busy;
  int command_count = 0;
  logic [31:0] last_command_sequence = 0;
  logic [31:0] read_data;
  logic [31:0] held_sequence;
  logic [31:0] held_crc;
  lpddr5_mc_register_image_t held_image;
  int checks = 0;
  int unsigned pclk_edges = 0;
  int unsigned prepare_transfers[2] = '{default:0};
  int unsigned abort_transfers[2] = '{default:0};
  bit trace_abort = 0;

  lpddr5_mc_apb #(.PUBLICATION_TIMEOUT(PUBLICATION_TIMEOUT)) dut (
    .pclk, .preset_n, .cold_preset_n, .psel_i(psel), .penable_i(penable), .request_i(req),
    .pready_o(pready), .response_o(rsp), .enabled_i(enabled), .quiesced_i(quiesced),
    .host_settled_i(settled), .active_fsp_i(active_fsp), .posted_late_toggle_i('0), .link_fault_i(link_fault),
    .recovery_confirmed_i(recovery), .global_status_valid_i(global_valid),
    .global_status_i(global_status), .global_status_ready_o(global_ready),
    .status_valid_i(status_valid), .status_i(status), .status_ready_o(status_ready),
    .config_valid_o(cfg_valid), .config_ready_i(cfg_ready), .config_o(cfg),
    .config_image_o(cfg_image), .config_boot_epoch_o(cfg_boot),
    .config_ack_valid_i(ack_valid), .config_ack_i(ack), .config_ack_ready_o(ack_ready),
    .command_valid_o(cmd_valid), .command_ready_i(cmd_ready), .command_o(cmd),
    .last_protection_o(protection), .irq_o(irq), .configuration_valid_o(cfg_good),
    .fault_o(fault), .publication_busy_o(busy), .configuration_epoch_o(epoch),
    .active_image_o(active_image)
  );

  // Avoid the pinned simulator's invalid free at timing-coroutine cleanup by
  // keeping check messages in bounded packed values. Every message fits here.
  task automatic check(input logic condition, input logic [2047:0] explanation);
    assert(condition) else $fatal(1, "%s", explanation);
    checks++;
  endtask

  task automatic recover_publication_fault;
    @(negedge pclk); recovery = 1;
    @(negedge pclk); recovery = 0;
    check(!fault && !cfg_good && !busy, "confirmed recovery must keep the failed image invalid");
    publish(7);
  endtask

  task automatic check_skewed_negative(input int first_channel);
    logic [1:0] first, second;
    logic [31:0] previous_epoch;
    lpddr5_mc_register_image_t [1:0] previous_image;
    int prior_commands;
    int unsigned before_prepare[2], before_abort[2];
    first = 2'(1 << first_channel); second = ~first;
    previous_epoch = epoch; previous_image = active_image;
    prior_commands = command_count;
    for(int c=0;c<2;c++) begin
      before_prepare[c]=prepare_transfers[c];
      before_abort[c]=abort_transfers[c];
    end
    write_reg(18'h1000c, previous_image[0][INDEX_AGE_TICK_DIV]+1);
    write_reg(18'h20, 1);
    wait(cfg[0].prepare);
    repeat(2) @(negedge pclk);
    held_sequence = cfg[0].epoch;
    for(int c=0;c<2;c++) check(prepare_transfers[c]==before_prepare[c]+1, "PREPARE payload was not consumed exactly once");
    check(cfg_image!=previous_image, "failed-publication fixture did not change the candidate image");
    // Both PREPARE payloads were consumed. Stall the new ABORT payloads so
    // the late old-phase return must not depend on current-phase sent bits.
    cfg_ready = 0; trace_abort = 1;
    send_ack(first, LPDDR5_MC_CONFIG_PREPARE, held_sequence, 0);
    check(busy && fault && !cfg_good && cfg[0].abort_request, "first rejection must start ABORT");
    write_reg(18'h8, 8, 15, 1);
    send_ack(second, LPDDR5_MC_CONFIG_PREPARE, held_sequence, 0);
    #1;
    check(busy && fault && !cfg_good && cfg[0].abort_request,
      "late negative PREPARE must not terminate pending ABORT");
    check(epoch==previous_epoch && active_image==previous_image, "failed PREPARE changed active image/epoch");
    write_reg(18'h8, 8, 15, 1);
    check(command_count==prior_commands && !cmd_valid, "early RECOVER escaped publication ownership");
    cfg_ready = first;
    repeat(2) @(negedge pclk);
    send_ack(first, LPDDR5_MC_CONFIG_ABORT, held_sequence);
    check(busy && !cfg_good && fault, "partial ABORT acknowledgement released ownership");
    write_reg(18'h8, 8, 15, 1);
    cfg_ready = 3;
    repeat(2) @(negedge pclk);
    for(int c=0;c<2;c++) check(abort_transfers[c]==before_abort[c]+1, "missing/duplicate ABORT payload transfer");
    send_ack(second, LPDDR5_MC_CONFIG_ABORT, held_sequence);
    check(!busy && !cfg_good && fault && epoch==previous_epoch && active_image==previous_image,
      "both ABORT replies must settle idle/invalid with the old image still fenced");
    write_reg(18'h8, 8);
    repeat(2) @(negedge pclk);
    check(command_count==prior_commands+1 && fault && !cfg_good, "settled RECOVER delivery or fault fence changed");
    $display("APB_SKEWED_NEGATIVE_PASS first=%0d sequence=%0d epoch=%0d",first_channel,held_sequence,epoch);
    trace_abort = 0;
    recover_publication_fault();
  endtask

  task automatic check_bad_abort_response(input int cause);
    logic [31:0] previous_epoch;
    lpddr5_mc_register_image_t [1:0] previous_image;
    int prior_commands;
    int unsigned abort_entry_edge;
    int unsigned before_prepare[2];
    previous_epoch = epoch;
    previous_image = active_image;
    prior_commands = command_count;
    $display("APB_ABORT_REJECTION_BEGIN cause=%0d",cause);
    for(int c=0;c<2;c++) before_prepare[c]=prepare_transfers[c];
    if(cause==8) cfg_ready=1;
    write_reg(18'h1000c, previous_image[0][INDEX_AGE_TICK_DIV]+1);
    write_reg(18'h20, 1);
    wait(cfg[0].prepare);
    repeat(2) @(negedge pclk);
    held_sequence = cfg[0].epoch;
    check(prepare_transfers[0]==before_prepare[0]+1 &&
      prepare_transfers[1]==before_prepare[1]+(cause==8 ? 0 : 1), "PREPARE fault fixture transfer counts");
    send_ack(1, LPDDR5_MC_CONFIG_PREPARE, held_sequence, 0);
    abort_entry_edge = pclk_edges;
    check(busy && fault && !cfg_good, "negative PREPARE failed to fence publication");
    case(cause)
      0: send_ack(2, LPDDR5_MC_CONFIG_PREPARE, held_sequence-1, 0);
      1: begin
        @(negedge pclk);
        ack[1]='{sequence_number:held_sequence,boot_epoch:cfg_boot-1,phase:LPDDR5_MC_CONFIG_PREPARE,accepted:1'b0};
        ack_valid=2;
        @(negedge pclk);ack_valid=0;
      end
      2: send_ack(2, LPDDR5_MC_CONFIG_COMMIT, held_sequence);
      3: send_ack(2, LPDDR5_MC_CONFIG_PREPARE, held_sequence);
      4: send_ack(2, LPDDR5_MC_CONFIG_DECLINE, held_sequence, 0);
      5: send_ack(1, LPDDR5_MC_CONFIG_ABORT, held_sequence, 0);
      6: send_ack(1, LPDDR5_MC_CONFIG_PREPARE, held_sequence, 0);
      7: begin
        send_ack(2, LPDDR5_MC_CONFIG_PREPARE, held_sequence, 0);
        check(busy, "first matching late rejection released ABORT");
        send_ack(2, LPDDR5_MC_CONFIG_PREPARE, held_sequence, 0);
      end
      8: send_ack(2, LPDDR5_MC_CONFIG_PREPARE, held_sequence, 0);
      9: begin
        send_ack(1, LPDDR5_MC_CONFIG_ABORT, held_sequence);
        check(busy, "partial ABORT completed all channels");
        send_ack(1, LPDDR5_MC_CONFIG_ABORT, held_sequence);
      end
      10: send_ack(1, LPDDR5_MC_CONFIG_ABORT, held_sequence-1);
      11: begin
        // A late old-phase response and one successful ABORT response must
        // neither finish ABORT nor restart its finite timeout interval.
        send_ack(2, LPDDR5_MC_CONFIG_PREPARE, held_sequence, 0);
        send_ack(1, LPDDR5_MC_CONFIG_ABORT, held_sequence);
        write_reg(18'h8, 8, 15, 1);
        while(pclk_edges-abort_entry_edge<PUBLICATION_TIMEOUT) begin
          check(busy && fault && !cfg_good && epoch==previous_epoch && active_image==previous_image,
            "missing ABORT reply released publication before its deadline");
          @(negedge pclk);
        end
        check(pclk_edges-abort_entry_edge==PUBLICATION_TIMEOUT, "ABORT timeout interval changed");
        $display("APB_ABORT_TIMEOUT elapsed=%0d",pclk_edges-abort_entry_edge);
      end
      default: $fatal(1,"unknown ABORT fault scenario");
    endcase
    check(fault && !cfg_good && !busy && epoch==previous_epoch && active_image==previous_image,
      "malformed/duplicate/stale ABORT response or timeout lost its fault disposition");
    cfg_ready=3;
    check(command_count==prior_commands && !cmd_valid, "fault-path early RECOVER queued a command");
    write_reg(18'h8, 8);
    repeat(2) @(negedge pclk);
    check(command_count==prior_commands+1 && fault && !cfg_good, "ABORT-failure RECOVER delivery/fence changed");
    $display("APB_ABORT_REJECTION_PASS cause=%0d",cause);
    recover_publication_fault();
  endtask

  always @(posedge pclk) begin
    pclk_edges <= pclk_edges+1;
    for(int c=0;c<2;c++) begin
      if(cfg_valid[c] && cfg_ready[c] && cfg[c].prepare) prepare_transfers[c]<=prepare_transfers[c]+1;
      if(cfg_valid[c] && cfg_ready[c] && cfg[c].abort_request) abort_transfers[c]<=abort_transfers[c]+1;
      if(trace_abort && ack_valid[c] && ack_ready[c])
        $display("APB_ABORT_ACK time=%0t channel=%0d phase=%0d accepted=%0d sequence=%0d busy=%0d next_state=%0d sent=%b acked=%b",
          $time,c,ack[c].phase,ack[c].accepted,ack[c].sequence_number,busy,dut.state_d,dut.sent_q,dut.acked_q);
    end
  end

  task automatic access(input logic write, input logic [17:0] address,
      input logic [31:0] data, input logic [3:0] strobes, input logic expect_error,
      output logic [31:0] result);
    @(negedge pclk);
    psel = 1;
    penable = 0;
    req = '{address: address, write: write, data: data, strobe: strobes, protection: 3'b101};
    @(negedge pclk);
    penable = 1;
    #1;
    check(pready, "APB access did not complete");
    if(rsp.error!=expect_error) $display("APB_ERROR address=%h",address);
    check(rsp.error == expect_error, "APB error response mismatch");
    result = rsp.data;
    @(negedge pclk);
    penable = 0;
    psel = 0;
  endtask

  task automatic write_reg(input logic [17:0] address, input logic [31:0] data,
      input logic [3:0] strobe = 15, input logic error = 0);
    logic [31:0] unused_read_data;
    access(1, address, data, strobe, error, unused_read_data);
  endtask

  task automatic read_reg(input logic [17:0] address, output logic [31:0] data);
    access(0, address, 0, 0, 0, data);
  endtask

  task automatic send_ack(input logic [1:0] channels, input lpddr5_mc_publication_phase_t phase,
      input logic [31:0] sequence_number, input logic accepted = 1);
    @(negedge pclk);
    for (int c = 0; c < 2; c++)
      ack[c] = '{sequence_number: sequence_number, boot_epoch: cfg_boot, phase: phase, accepted: accepted};
    ack_valid = channels;
    @(negedge pclk);
    ack_valid = 0;
  endtask

  // Sample actual register reads independently of the traffic admission fence.
  task automatic check_visible_profile(input logic expected_valid, input logic [31:0] expected_epoch);
    logic [31:0] status_word, epoch_word;
    read_reg(18'h0c, status_word);
    read_reg(18'h24, epoch_word);
    if(status_word[0]!=expected_valid || epoch_word!=expected_epoch)
      $display("APB_PROFILE_MISMATCH valid=%b expected=%b epoch=%0d expected_epoch=%0d busy=%b status=%h",
        status_word[0],expected_valid,epoch_word,expected_epoch,busy,status_word);
    check(status_word[0]==expected_valid && epoch_word==expected_epoch,
          "software profile changed before publication completed");
  endtask

  task automatic publish(input logic [31:0] boot_epoch = 0,input bit dvfs_go=0);
    logic visible_before;
    logic [31:0] epoch_before;
    visible_before=cfg_good;epoch_before=epoch;
    if(dvfs_go) write_reg(18'h30,32'h100,2);else write_reg(18'h20, 1);
    check_visible_profile(visible_before,epoch_before);
    wait(cfg[0].prepare);
    #1;
    check(cfg[1].epoch == cfg[0].epoch && cfg[1].prepare && cfg[1].destinations == cfg[0].destinations &&
        cfg_valid == 2'b11, "prepare fanout");
    held_sequence = cfg[0].epoch;
    held_crc = cfg[0].payload_crc;
    held_image = cfg_image[0];
    if(dvfs_go) check(held_image[INDEX_DVFS]==2 && !cmd_valid,"DVFS GO lost merged target or queued a second owner");
    check(cfg_boot == boot_epoch && !cfg_good, "prepare epoch/admission fence");
    repeat(4) @(negedge pclk);
    write_reg(18'h10000, 32'h7777, 15, 1);
    check(cfg_image[0] == held_image && cfg[0].payload_crc == held_crc, "frozen snapshot changed");
    send_ack(2'b01, LPDDR5_MC_CONFIG_PREPARE, held_sequence);
    check(!cfg_good && !cfg[0].commit, "partial prepare committed");
    check_visible_profile(visible_before,epoch_before);
    send_ack(2'b10, LPDDR5_MC_CONFIG_PREPARE, held_sequence);
    wait(cfg[0].commit);
    repeat(2) @(negedge pclk);
    send_ack(2'b01, LPDDR5_MC_CONFIG_COMMIT, held_sequence);
    check(!cfg_good, "partial commit enabled admission");
    check_visible_profile(visible_before,epoch_before);
    send_ack(2'b10, LPDDR5_MC_CONFIG_COMMIT, held_sequence);
    #1;
    check(cfg_good && !fault && !busy && epoch == held_sequence, "all-channel publication failed");
    check(active_image[0] == held_image && active_image[1] == cfg_image[1], "published image differs");
    check_visible_profile(1,held_sequence);
    if(visible_before) $display("APB_PROFILE_REPLACEMENT_PASS dvfs=%b previous=%0d current=%0d",dvfs_go,epoch_before,epoch);
  endtask

  // A duplicate from the last successful COMMIT arrives on the same PCLK
  // edge as a new GO. There is no outstanding transaction to acknowledge.
  task automatic check_idle_ack_collision(input bit dvfs_go);
    logic [31:0] old_epoch, old_target, value;
    lpddr5_mc_register_image_t [1:0] old_image;
    logic access_error;
    check(cfg_good && !fault && !busy, "idle collision requires a committed profile");
    old_epoch = epoch;
    old_image = active_image;
    read_reg(18'h30, old_target);
    check(old_target == 0, "idle collision requires a distinct DVFS target");
    write_reg(18'h18, 32'h1004);
    read_reg(18'h18, value);
    check((value & 32'h1004) == 0, "publication interrupt fixture did not clear");
    @(negedge pclk);
    psel = 1;
    penable = 0;
    req = '{address: dvfs_go ? 18'h30 : 18'h20, write: 1'b1,
            data: dvfs_go ? 32'h101 : 32'h1, strobe: 4'hf, protection: 3'b101};
    @(negedge pclk);
    penable = 1;
    ack[dvfs_go] = '{sequence_number: old_epoch, boot_epoch: cfg_boot,
                     phase: LPDDR5_MC_CONFIG_COMMIT, accepted: 1'b1};
    ack_valid = dvfs_go ? 2'b10 : 2'b01;
    #1;
    check(pready && ack_ready[dvfs_go], "GO and duplicate COMMIT did not coincide");
    access_error = rsp.error;
    @(negedge pclk);
    psel = 0;
    penable = 0;
    ack_valid = 0;
    // If the DUT wrongly launched a publication, let both channels answer
    // it so the failure shows whether an epoch escaped the fault fence.
    if (busy && !access_error) begin
      wait(cfg[0].prepare || cfg[0].abort_request || !busy);
      if (cfg[0].prepare) begin
        send_ack(2'b11, LPDDR5_MC_CONFIG_PREPARE, cfg[0].epoch);
        wait(cfg[0].commit || cfg[0].abort_request || !busy);
        if (cfg[0].commit) send_ack(2'b11, LPDDR5_MC_CONFIG_COMMIT, cfg[0].epoch);
      end
    end
    if (!access_error || busy || cfg_good || !fault || epoch != old_epoch)
      $display("APB_IDLE_ACK_MISMATCH dvfs=%b error=%b busy=%b valid=%b fault=%b old=%0d current=%0d",
               dvfs_go, access_error, busy, cfg_good, fault, old_epoch, epoch);
    check(access_error && fault && !cfg_good && !busy && cfg_valid == 0,
          "duplicate COMMIT failed to fence simultaneous GO");
    check(epoch == old_epoch && active_image == old_image, "idle reply installed a new profile");
    check_visible_profile(0, old_epoch);
    read_reg(18'h30, value);
    check(value == old_target, "rejected GO changed staging");
    read_reg(18'h18, value);
    check((value & 32'h1004) == 32'h1000, "idle reply must raise only the fault event");
    write_reg(18'h18, 32'h1000);
    check(fault && !cfg_good, "interrupt clear reopened the publication fence");
    recover_publication_fault();
    check(epoch == old_epoch + 1, "rejected GO consumed a sequence");
    $display("APB_IDLE_ACK_PASS dvfs=%b rejected_at=%0d recovered=%0d",dvfs_go,old_epoch,epoch);
  endtask

  task automatic check_decline;
    lpddr5_mc_register_image_t [1:0] previous_image;
    logic [31:0] previous_epoch, declined_sequence;
    previous_image = active_image;
    previous_epoch = epoch;
    write_reg(18'h20, 1);
    wait(cfg[0].prepare);
    repeat(2) @(negedge pclk);
    held_sequence = cfg[0].epoch;
    declined_sequence = held_sequence;
    check(held_sequence > previous_epoch, "declined publication reused sequence");
    send_ack(2'b01, LPDDR5_MC_CONFIG_DECLINE, held_sequence, 0);
    repeat(5) @(negedge pclk);
    check(busy && !cfg_good && !fault && !cfg[0].commit && epoch == previous_epoch,
        "partial decline published or resumed admission");
    check_visible_profile(1,previous_epoch);
    send_ack(2'b10, LPDDR5_MC_CONFIG_DECLINE, held_sequence, 0);
    check(cfg_good && !fault && !busy && epoch == previous_epoch && active_image == previous_image,
        "unanimous normal decline lost old profile");
    check_visible_profile(1,previous_epoch);
    $display("APB_PROFILE_DECLINE_PASS retained=%0d attempted=%0d",previous_epoch,declined_sequence);
    publish(7);
    check(epoch > declined_sequence, "declined publication sequence was reused");

    write_reg(18'h20, 1);
    wait(cfg[0].prepare);
    repeat(2) @(negedge pclk);
    held_sequence = cfg[0].epoch;
    send_ack(2'b01, LPDDR5_MC_CONFIG_PREPARE, held_sequence);
    send_ack(2'b10, LPDDR5_MC_CONFIG_DECLINE, held_sequence, 0);
    check(fault && !cfg_good && cfg[0].abort_request && !cfg[0].commit,
        "mixed FSP outcome resumed without proved rollback");
    repeat(2) @(negedge pclk);
    send_ack(2'b11, LPDDR5_MC_CONFIG_ABORT, held_sequence);
    @(negedge pclk); recovery = 1;
    @(negedge pclk); recovery = 0;

    // A decline cannot manufacture a valid initial operating point.
    write_reg(18'h20, 1);
    wait(cfg[0].prepare);
    repeat(2) @(negedge pclk);
    held_sequence = cfg[0].epoch;
    send_ack(2'b11, LPDDR5_MC_CONFIG_DECLINE, held_sequence, 0);
    check(fault && !cfg_good && cfg[0].abort_request, "decline restored an invalid old profile");
    repeat(2) @(negedge pclk);
    send_ack(2'b11, LPDDR5_MC_CONFIG_ABORT, held_sequence);
    @(negedge pclk); recovery = 1;
    @(negedge pclk); recovery = 0;
    publish(7);
  endtask

  // Checks command delivery at its actual mailbox handshake, separately from
  // command completion or channel ownership changes.
  always @(posedge pclk) begin
    if (cmd_valid && cmd_ready) begin
      assert(cmd.sequence_number > last_command_sequence) else $fatal(1, "duplicate/stale command sequence");
      if (cmd.register_index == 10'(INDEX_TRAIN_ACK)) begin
        assert(cmd.boot_epoch == 7 && cmd.destinations == 0 && cmd.command_mask == 1 &&
            cmd.write_data == 1 && cmd.training_token == 7) else $fatal(1, "training command payload");
      end
      last_command_sequence <= cmd.sequence_number;
      command_count <= command_count + 1;
    end
  end

  initial begin
    for (int r = 0; r < REG_COUNT; r++) begin
      global_status[r] = 0;
      for (int c = 0; c < 2; c++) status[c].image[r] = 0;
    end
    for (int c = 0; c < 2; c++) begin
      status[c].events = 0;
      status[c].error_valid = 0;
      status[c].perf_capture = 0;
    end
    repeat(3) @(negedge pclk);
    check(!(|status_ready), "reset must fence diagnostic consumption");
    preset_n = 1; cold_preset_n = 1;
    @(negedge pclk);
    check(global_ready && &status_ready && &ack_ready, "stream readiness");
    read_reg(0, read_data);
    check(read_data == 32'h4c500200, "ID value");
    check(protection == 3'b101, "PPROT diagnostic retention");
    write_reg(0, 1, 15, 1);
    write_reg(18'h1, 1, 15, 1);
    write_reg(18'h3fffc, 1, 15, 1);
    access(0, 0, 0, 1, 1, read_data);
    write_reg(18'h1c, 32'hffffffff, 1);
    read_reg(18'h1c, read_data);
    check(read_data == 255, "PSTRB and reserved-bit masking");
    write_reg(18'h1c, 32'hffffffff);
    read_reg(18'h1c, read_data);
    check(read_data == 32'h1fff, "IRQ_MASK reserved bits13..31");
    write_reg(18'h18, 32'hffffffff);
    read_reg(18'h18, read_data);
    check(read_data == 0, "IRQ_STATUS reserved bits13..31");
    write_reg(18'h1c, 0);
    write_reg(18'h8, 32'h10);
    write_reg(18'h10000, 32'h1234);
    read_reg(18'h20000, read_data);
    check(read_data == 32'h1234, "channel-zero broadcast staging");
    write_reg(18'h20000, 1, 15, 1);
    write_reg(18'h8, 0);
    enabled = 1;
    quiesced = 0;
    write_reg(18'h28, 32'h101, 15, 1);
    write_reg(18'h10000, 1, 15, 1);
    write_reg(18'h11000, 1, 15, 1);
    write_reg(18'h11400, 1); // inactive FSP remains writable
    enabled = 0;
    quiesced = 1;
    write_reg(18'h34, 1, 15, 1); // TRAIN_ACK cannot manufacture TRAIN_DONE
    global_status[INDEX_BOOT_EPOCH] = 7;
    global_status[INDEX_TRAIN_REQUEST] = 1;
    @(negedge pclk); global_valid = 1;
    @(negedge pclk); global_valid = 0;
    write_reg(18'h48, 6);
    write_reg(18'h34, 1, 15, 1);
    write_reg(18'h48, 7);
    write_reg(18'h34, 1);
    read_reg(18'h44, read_data);
    check(read_data == 0, "TRAIN_ACK wrote hardware TRAIN_DONE");
    repeat(2) @(negedge pclk);
    check(command_count == 1, "training command not delivered exactly once");
    force dut.sequence_q = 32'hfffffffe;
    write_reg(18'h8, 32'h13, 15, 1);
    read_reg(18'h8, read_data);
    check(read_data == 0, "sequence exhaustion caused a partial command/staging effect");
    force dut.sequence_q = 32'd1;
    @(negedge pclk);
    release dut.sequence_q;
    cmd_ready = 0;
    write_reg(18'h8, 15);
    write_reg(18'h8, 15);
    write_reg(18'h8, 17, 15, 1);
    read_reg(18'h8, read_data);
    check(read_data == 0, "mailbox exhaustion caused partial RW mutation");
    cmd_ready = 1;
    repeat(10) @(negedge pclk);
    check(command_count == 9, "command queue loss or duplicate");
    // Keep PENABLE high after completion: one transfer has one side effect.
    @(negedge pclk); psel = 1; penable = 0;
    req = '{address: 18'h8, write: 1'b1, data: 32'd1, strobe: 4'hf, protection: 3'b0};
    @(negedge pclk); penable = 1;
    repeat(4) @(negedge pclk);
    psel = 0; penable = 0;
    repeat(3) @(negedge pclk);
    check(command_count == 10, "held APB access repeated a command");
    write_reg(18'h30, 3);
    write_reg(18'h30, 32'h100, 2, 1);
    write_reg(18'h30, 2);
    cmd_ready = 0;
    write_reg(18'h30, 32'h100, 2, 1);
    check(!cmd_valid && !busy,"DVFS GO bypassed complete-image validation");
    cmd_ready = 1;
    repeat(3) @(negedge pclk);

    // Independent error events keep the first detail and keep counting.
    status[0].image[INDEX_BOOT_EPOCH] = 7;
    status[0].events = 13'h20;
    status[0].error_valid = 1;
    status[0].image[INDEX_ERROR_ADDR_LO] = 32'h12345678;
    status[0].image[INDEX_ERROR_ADDR_HI] = 32'hff;
    status[0].image[INDEX_ERROR_AXI_ID] = 32'hfedc;
    status[0].image[INDEX_ERROR_TAG_LO] = 32'h89abcdef;
    status[0].image[INDEX_ERROR_TAG_HI] = 32'h12345678;
    status[0].image[INDEX_ERROR_INFO] = 32'hffffffff;
    @(negedge pclk); status_valid = 1;
    @(negedge pclk); status_valid = 0;
    status[0].image[INDEX_ERROR_ADDR_LO] = 32'hbad;
    @(negedge pclk); status_valid = 1;
    @(negedge pclk); status_valid = 0;
    read_reg(18'h10240, read_data);
    check(read_data == 32'h12345678, "first error overwritten");
    read_reg(18'h10258, read_data);
    check(read_data == 2, "CE count did not continue");
    status[0].image[INDEX_BOOT_EPOCH] = 6;
    status[0].events = 0; status[0].error_valid = 0;
    @(negedge pclk); status_valid = 1;
    @(negedge pclk); status_valid = 0;
    read_reg(18'h10258, read_data);
    check(read_data == 2, "stale boot status changed counters");
    status[0].image[INDEX_BOOT_EPOCH] = 7;
    read_reg(18'h10254, read_data);
    check(read_data == 32'h3ffff, "ERROR_INFO reserved bits");
    read_reg(18'h18, read_data);
    check(read_data[11] && read_data[5], "error/overflow events missing");
    write_reg(18'h1c, 32'h20);
    check(irq, "IRQ mask gating");
    write_reg(18'h18, 32'h20);
    // Repeated ordinary images must not replay a delivered notification.
    // A later new CE uses a fresh event record even when the bit repeats.
    status[0].events = 0;
    status[0].error_valid = 0;
    repeat(3) begin
      @(negedge pclk); status_valid = 1;
      @(negedge pclk); status_valid = 0;
    end
    read_reg(18'h18, read_data);
    check(!read_data[5] && !irq, "ordinary snapshot replayed cleared error event");
    read_reg(18'h10258, read_data);
    check(read_data == 2, "ordinary snapshot recounted corrected error");
    read_reg(18'h10240, read_data);
    check(read_data == 32'h12345678, "ordinary snapshot replaced held error detail");
    status[0].events = 13'h20;
    status[0].error_valid = 1;
    @(negedge pclk); status_valid = 1;
    @(negedge pclk); status_valid = 0;
    read_reg(18'h10240, read_data);
    check(read_data == 32'hbad, "W1C did not rearm first error");
    read_reg(18'h10258, read_data);
    check(read_data == 3 && irq, "new same-bit notification was lost after W1C");
    check(!cfg_good, "IRQ clear restored configuration trust");
    for (int r = 0; r < REG_COUNT; r++) status[0].image[r] = 0;
    status[0].events = 0;
    status[0].error_valid = 0;
    status[0].perf_capture = 0;
    status[0].image[INDEX_BOOT_EPOCH] = 7;
    status[0].perf_capture = 1;
    status[0].image[INDEX_PERF_CYCLES_0] = 32'hffffffff;
    status[0].image[INDEX_PERF_CYCLES_1] = 32'h12345678;
    @(negedge pclk); status_valid = 1;
    @(negedge pclk); status_valid = 0;
    status[0].perf_capture = 0;
    status[0].image[INDEX_PERF_CYCLES_0] = 0;
    status[0].image[INDEX_PERF_CYCLES_1] = 0;
    @(negedge pclk); status_valid = 1;
    @(negedge pclk); status_valid = 0;
    read_reg(18'h102c8, read_data);
    check(read_data == 32'hffffffff, "performance snapshot changed without capture");
    read_reg(18'h102cc, read_data);
    check(read_data == 32'h12345678, "performance high/low image torn");

    // The canonical explicit integration image, generated as test data only.
    `include "apb_fixture.svh"
    settled = 0;
    write_reg(18'h20, 1, 15, 1);
    settled = 1;
    publish(7);
    write_reg(18'h30,2);publish(7,1);
    write_reg(18'h30,0);
    check_decline();
    // A link fault accompanying the final COMMIT must beat publication.
    held_sequence=epoch;
    write_reg(18'h20,1);
    wait(cfg[0].prepare);
    send_ack(2'b11,LPDDR5_MC_CONFIG_PREPARE,cfg[0].epoch);
    wait(cfg[0].commit);
    send_ack(2'b01,LPDDR5_MC_CONFIG_COMMIT,cfg[0].epoch);
    @(negedge pclk);
    ack[1]='{sequence_number:cfg[1].epoch,boot_epoch:cfg_boot,phase:LPDDR5_MC_CONFIG_COMMIT,accepted:1};
    ack_valid=2'b10;link_fault=1;
    @(negedge pclk);
    ack_valid=0;link_fault=0;
    check(fault && busy && !cfg_good && epoch==held_sequence && cfg[0].abort_request,
          "last COMMIT published despite simultaneous link fault");
    check_visible_profile(0,held_sequence);
    send_ack(2'b11,LPDDR5_MC_CONFIG_ABORT,cfg[0].epoch);
    check(!busy && fault && !cfg_good,"link failure did not finish ABORT");
    $display("APB_PROFILE_FAULT_PASS retained=%0d",epoch);
    recover_publication_fault();
    check_idle_ack_collision(0);
    check_idle_ack_collision(1);
    check_skewed_negative(0);
    check_skewed_negative(1);
    for(int cause=0;cause<12;cause++) check_bad_abort_response(cause);
    write_reg(18'h10008, 2); // bad AGE_STEP rejects before publication
    write_reg(18'h20, 1, 15, 1);
    check(cfg_good, "invalid staging changed live validity");
    write_reg(18'h10008, 1);
    write_reg(18'h20, 1);
    wait(cfg[0].prepare);
    repeat(2) @(negedge pclk);
    held_sequence = cfg[0].epoch;
    send_ack(2'b01, LPDDR5_MC_CONFIG_PREPARE, held_sequence - 1);
    #1;
    check(fault && !cfg_good, "stale prepare ack did not fault");
    wait(cfg[0].abort_request);
    repeat(2) @(negedge pclk);
    send_ack(2'b11, LPDDR5_MC_CONFIG_ABORT, held_sequence);
    check(!busy, "abort did not settle");
    write_reg(18'h18, 32'h1000);
    check(fault && !cfg_good, "IRQ clear recovered fault");
    @(negedge pclk); recovery = 1;
    @(negedge pclk); recovery = 0;
    check(!fault && !cfg_good, "confirmed destructive recovery state");
    publish(7);
    write_reg(18'h20, 1);
    wait(cfg[0].prepare);
    repeat(2) @(negedge pclk);
    held_sequence = cfg[0].epoch;
    send_ack(2'b01, LPDDR5_MC_CONFIG_PREPARE, held_sequence);
    wait(fault);
    check(!cfg_good, "partial prepare timeout enabled traffic");
    wait(cfg[0].abort_request);
    repeat(2) @(negedge pclk);
    send_ack(2'b11, LPDDR5_MC_CONFIG_ABORT, held_sequence);
    check(!busy, "timeout abort did not settle");
    @(negedge pclk); recovery = 1;
    @(negedge pclk); recovery = 0;
    held_sequence = epoch + 1;
    write_reg(18'h20, 1);
    send_ack(2'b01, LPDDR5_MC_CONFIG_PREPARE, held_sequence);
    check(fault && !cfg_good, "ack before a prepare request was ignored");
    wait(cfg[0].abort_request);
    repeat(2) @(negedge pclk);
    send_ack(2'b11, LPDDR5_MC_CONFIG_ABORT, held_sequence);
    check(!busy, "premature-ack abort did not settle");
    // Preserve the allocator, but invalidate the active image on a warm reset.
    @(negedge pclk); preset_n = 0;
    repeat(2) @(negedge pclk); preset_n = 1;
    @(negedge pclk);
    check(epoch == 0 && !cfg_good && !busy && !fault, "warm reset retained publication");
    cmd_ready = 0;
    write_reg(18'h8, 1);
    check(cmd_valid && cmd.sequence_number > held_sequence && cmd.sequence_number > last_command_sequence,
          "common reset reused a publication or command sequence");
    $display("APB_RETIRED_RESET_PASS prior=%0d fresh=%0d", held_sequence, cmd.sequence_number);
    cmd_ready = 1;
    repeat(2) @(negedge pclk);
    $display("APB_PASS checks=%0d commands=%0d", checks, command_count);
    $finish;
  end
  initial begin
    #2000000;
    $fatal(1, "APB test deadline");
  end
endmodule
